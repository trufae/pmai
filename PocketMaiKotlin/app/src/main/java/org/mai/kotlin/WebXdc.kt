@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
package org.mai.kotlin

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.webkit.*
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.core.content.FileProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.io.ByteArrayInputStream
import java.io.File
import java.security.MessageDigest
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

data class XdcRevision(val number: Int, val note: String, val date: Double)

data class XdcApp(val id: String, val name: String, val description: String, val revision: Int? = null,
    val revisions: List<XdcRevision> = emptyList(), val installationID: String? = null) {
    internal val permissionStore get() = "xdc-${installationID ?: id}"
    internal val webHost get() = installationID?.let { "pocketmai-$it.invalid" } ?: "${id.lowercase(Locale.ROOT)}.webxdc.local"
}

internal const val webXdcMime = "application/webxdc+zip"
internal fun isWebXdcMime(mime: String?): Boolean =
    webXdcMime.equals(mime, ignoreCase = true) || "application/x-webxdc".equals(mime, ignoreCase = true)

internal class XdcLibrary(private val context: Context) {
    private val root = context.filesDir.resolve("webxdc").apply { mkdirs() }
    fun directory(id: String): File {
        require(id.matches(Regex("[a-f0-9]{40}"))) { "Invalid app ID" }
        return root.resolve(id)
    }
    fun directory(app: XdcApp): File {
        if (app.revision == null) return directory(app.id)
        require(UUID.fromString(app.id).toString().equals(app.id, ignoreCase = true)) { "Invalid app ID" }
        return context.filesDir.resolve("pocketmai/webxdc").resolve(app.id)
    }
    fun contentDirectory(app: XdcApp): File = directory(app).resolve(app.revision?.let { "rev-$it" } ?: "content")

    suspend fun export(app: XdcApp): File {
        val folder = context.cacheDir.resolve("exports/webxdc-${UUID.randomUUID()}")
        check(folder.mkdirs()) { "Could not prepare the app archive." }
        val stem = app.name.replace(Regex("[^A-Za-z0-9._-]+"), "-").take(100).trim('.', '-').ifEmpty { "App" }
        val suffix = app.revision?.let { "-r$it" }.orEmpty()
        val archive = folder.resolve("$stem$suffix.xdc")
        try {
            archive.outputStream().use { XdcArchive.pack(contentDirectory(app), it) }
            require(archive.length() <= XdcArchive.maxTotalBytes) { "This app is too large to share as a .xdc file." }
            return archive
        } catch (failure: Exception) {
            folder.deleteRecursively()
            throw failure
        }
    }

    fun app(id: String): XdcApp {
        val metadata = JSONObject(directory(id).resolve("metadata.json").readText())
        val installationID = metadata.optString("installationID").takeIf { value ->
            runCatching { UUID.fromString(value).toString() == value }.getOrDefault(false)
        }
        return XdcApp(id, metadata.getString("name"), metadata.optString("description"), installationID = installationID)
    }
    fun apps(): List<XdcApp> = root.listFiles().orEmpty().filter { it.name.matches(Regex("[a-f0-9]{40}")) }
        .map { app(it.name) }.sortedBy { it.name.lowercase() }
    fun import(uri: Uri): XdcApp {
        val archive = context.cacheDir.resolve("webxdc-${java.util.UUID.randomUUID()}.xdc")
        try {
            requireNotNull(context.contentResolver.openInputStream(uri)) { "Cannot open archive" }.use { input ->
                archive.outputStream().use { output ->
                    val buffer = ByteArray(16 * 1024); var size = 0
                    while (true) {
                        val n = input.read(buffer); if (n == -1) break
                        size += n; require(size <= XdcArchive.maxTotalBytes) { "Archive is too large" }
                        output.write(buffer, 0, n)
                    }
                }
            }
            val digest = MessageDigest.getInstance("SHA-256")
            archive.inputStream().use { stream ->
                val buffer = ByteArray(16 * 1024)
                while (true) { val n = stream.read(buffer); if (n == -1) break; digest.update(buffer, 0, n) }
            }
            val id = digest.digest().take(20).joinToString("") { "%02x".format(it) }
            if (directory(id).exists()) return app(id)
            val staging = root.resolve("import-${java.util.UUID.randomUUID()}")
            try {
                archive.inputStream().use { XdcArchive.extract(it, staging.resolve("content")) }
                val manifest = staging.resolve("content/manifest.toml").takeIf { it.isFile }?.readText().orEmpty()
                fun field(name: String) = Regex("(?m)^\\s*$name\\s*=\\s*\"([^\"]*)\"").find(manifest)?.groupValues?.get(1)
                val metadata = JSONObject().put("name", field("name") ?: "WebXDC app")
                    .put("description", field("description").orEmpty())
                    .put("installationID", UUID.randomUUID().toString())
                staging.resolve("metadata.json").writeText(metadata.toString())
                val destination = directory(id)
                check(staging.renameTo(destination) || destination.isDirectory) { "Cannot save imported app" }
            } finally { staging.deleteRecursively() }
            return app(id)
        } finally { archive.delete() }
    }
    fun remove(id: String) { check(directory(id).deleteRecursively()) { "Cannot remove app" } }

    fun clearPermissions(app: XdcApp) {
        val prefs = context.getSharedPreferences(app.permissionStore, Context.MODE_PRIVATE)
        if (prefs.all.isNotEmpty() && !context.deleteSharedPreferences(app.permissionStore)) {
            check(prefs.edit().clear().commit()) { "App removed. PocketMai could not clear its old permissions." }
        }
    }
}

@Composable fun WebXdcLibrary(state: AppState, model: MaiViewModel, canCreate: Boolean, onCreate: () -> Unit,
    onOpen: (String) -> Unit, installedAppID: String? = null, onReviewInstalledApp: () -> Unit = {}) {
    val context = LocalContext.current
    val library = remember { XdcLibrary(context) }
    var apps by remember { mutableStateOf(emptyList<XdcApp>()) }
    val allApps = remember(apps, state.webXdcApps) { (apps + state.webXdcApps).sortedBy { it.name.lowercase() } }
    var error by remember { mutableStateOf("") }
    var importing by remember { mutableStateOf(false) }
    var reviewingID by rememberSaveable { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<XdcApp?>(null) }
    var deleting by remember { mutableStateOf(false) }
    var browsing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(installedAppID) {
        if (installedAppID == null && apps.isNotEmpty()) return@LaunchedEffect
        try {
            apps = withContext(Dispatchers.IO) { library.apps() }
            if (installedAppID != null) {
                if (apps.any { it.id == installedAppID }) reviewingID = installedAppID
                else error = "The imported app could not be opened."
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            error = failure.localizedMessage ?: "PocketMai could not load your apps."
        }
        if (installedAppID != null) onReviewInstalledApp()
    }
    LaunchedEffect(state.remote.downloadPath) {
        if (state.remote.downloadPath.isNotEmpty()) {
            importing = true
            try {
                val app = withContext(Dispatchers.IO) { library.import(Uri.fromFile(File(state.remote.downloadPath))) }
                apps = withContext(Dispatchers.IO) { library.apps() }
                browsing = false
                reviewingID = app.id
            } catch (e: Exception) { error = e.localizedMessage.orEmpty() }
            finally { importing = false; model.command("consumeDownload") }
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) scope.launch {
            importing = true
            try {
                val app = withContext(Dispatchers.IO) { library.import(uri) }
                apps = withContext(Dispatchers.IO) { library.apps() }
                reviewingID = app.id
            } catch (e: Exception) { error = e.localizedMessage.orEmpty() }
            finally { importing = false }
        }
    }
    val workspace = state.remote.projectWorkspace
    Scaffold(topBar = { TopAppBar(title = { Text("Apps") }) }) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(bottom = 16.dp)) {
            item {
                FlowRow(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = onCreate, enabled = canCreate && !importing) {
                        Icon(Icons.Outlined.Add, null)
                        Spacer(Modifier.width(8.dp))
                        Text("Create")
                    }
                    OutlinedButton(onClick = { picker.launch(arrayOf("*/*")) }, enabled = !importing) {
                        Icon(Icons.Outlined.FileOpen, null)
                        Spacer(Modifier.width(8.dp))
                        Text("Import .xdc")
                    }
                    if (state.isRemote) OutlinedButton(onClick = { browsing = true },
                        enabled = workspace != null && !state.remote.busy && !importing) {
                        Icon(Icons.Outlined.Dns, null)
                        Spacer(Modifier.width(8.dp))
                        Text("Import from remote host")
                    }
                }
            }
            if (importing) item { LinearProgressIndicator(Modifier.fillMaxWidth().padding(20.dp)) }
            if (error.isNotEmpty()) item { Text(error, Modifier.padding(20.dp), color = MaterialTheme.colorScheme.error) }
            if (allApps.isEmpty() && !importing) item {
                Text("No apps yet.", Modifier.padding(20.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            items(allApps, key = { it.id }) { app ->
                ListItem(headlineContent = { Text(app.name) }, supportingContent = if (app.description.isNotBlank()) ({
                    Text(app.description, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }) else null, leadingContent = { Icon(Icons.Outlined.Widgets, null) },
                    modifier = Modifier.clickable(role = Role.Button, onClickLabel = "App details") { reviewingID = app.id },
                    trailingContent = {
                        IconButton(onClick = { onOpen(app.id) }) { Icon(Icons.Outlined.PlayArrow, "Run ${app.name}") }
                    })
            }
        }
    }
    if (browsing && workspace != null) androidx.compose.ui.window.Dialog(onDismissRequest = { browsing = false },
        properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false)) {
        RemoteWorkspaceScreen(state.remote, workspace, model, archivesOnly = true, onClose = { browsing = false })
    }
    val reviewing = allApps.firstOrNull { it.id == reviewingID }
    if (reviewing != null && removing == null) WebXdcAppDetails(reviewing, library, state.webXdcUpdateReceipt, model,
        onDismiss = { reviewingID = null }, onRun = { reviewingID = null; onOpen(reviewing.id) },
        onRemove = { removing = reviewing })
    removing?.let { app ->
        AlertDialog(onDismissRequest = { if (!deleting) removing = null }, title = { Text("Remove ${app.name}?") },
            text = { Text("Its saved status updates and permissions will also be deleted.") },
            confirmButton = {
                TextButton(enabled = !deleting, onClick = {
                    if (deleting) return@TextButton
                    deleting = true
                    error = ""
                    scope.launch {
                        try {
                            if (app.revision == null) {
                                withContext(Dispatchers.IO) { library.remove(app.id) }
                                apps = apps.filterNot { it.id == app.id }
                            } else {
                                val requestID = UUID.randomUUID().toString().uppercase(Locale.ROOT)
                                model.command("removeWebXdcApp", "id" to app.id, "requestID" to requestID)
                                val receipt = requireNotNull(model.state.first {
                                    it.webXdcUpdateReceipt?.id == requestID
                                }.webXdcUpdateReceipt)
                                check(receipt.error.isEmpty()) { receipt.error }
                            }
                            reviewingID = null
                            withContext(Dispatchers.IO) { library.clearPermissions(app) }
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            reviewingID = null
                            error = failure.localizedMessage ?: "PocketMai could not remove this app."
                        } finally {
                            deleting = false
                            removing = null
                        }
                    }
                }) { Text(if (deleting) "Removing…" else "Remove") }
            }, dismissButton = {
                TextButton(enabled = !deleting, onClick = { removing = null }) { Text("Cancel") }
            })
    }
}

@Composable private fun WebXdcAppDetails(app: XdcApp, library: XdcLibrary, receipt: SettingsUpdateReceipt?, model: MaiViewModel,
    onDismiss: () -> Unit, onRun: () -> Unit, onRemove: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember(app.permissionStore) { context.getSharedPreferences(app.permissionStore, Context.MODE_PRIVATE) }
    var inference by remember(prefs) { mutableStateOf(prefs.getBoolean("inference", false)) }
    var internet by remember(prefs) { mutableStateOf(prefs.getBoolean("internet", false)) }
    var chatBridge by remember(prefs) { mutableStateOf(prefs.getBoolean("chat", false)) }
    var revisionRequest by remember(app.id) { mutableStateOf<String?>(null) }
    var sharing by remember(app.id) { mutableStateOf(false) }
    var error by rememberSaveable(app.id) { mutableStateOf("") }
    val revisions = remember(app.revisions) { app.revisions.sortedByDescending(XdcRevision::number) }
    val formatter = remember { DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT) }
    LaunchedEffect(receipt, revisionRequest) {
        if (receipt != null && receipt.id == revisionRequest) {
            revisionRequest = null
            error = receipt.error
        }
    }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 16.dp)) {
            item {
                Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(app.name, style = MaterialTheme.typography.titleLarge)
                    if (app.description.isNotBlank()) Text(app.description, style = MaterialTheme.typography.bodyMedium)
                    app.revision?.let { Text("Revision $it", style = MaterialTheme.typography.labelLarge) }
                    if (error.isNotBlank()) Text(error, color = MaterialTheme.colorScheme.error)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = onRun, enabled = revisionRequest == null && !sharing) {
                            Icon(Icons.Outlined.PlayArrow, null)
                            Spacer(Modifier.width(8.dp))
                            Text("Run")
                        }
                        OutlinedButton(enabled = revisionRequest == null && !sharing, onClick = {
                            error = ""
                            sharing = true
                            scope.launch {
                                try {
                                    val file = withContext(Dispatchers.IO) { library.export(app) }
                                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)
                                    val send = Intent(Intent.ACTION_SEND).apply {
                                        type = webXdcMime
                                        putExtra(Intent.EXTRA_STREAM, uri)
                                        clipData = ClipData.newRawUri(file.name, uri)
                                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    }
                                    context.startActivity(Intent.createChooser(send, "Share .xdc"))
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (failure: Exception) {
                                    error = failure.localizedMessage ?: "PocketMai could not share this app."
                                } finally { sharing = false }
                            }
                        }) {
                            Icon(Icons.Outlined.Share, null)
                            Spacer(Modifier.width(8.dp))
                            Text(if (sharing) "Preparing .xdc…" else "Share .xdc")
                        }
                    }
                }
            }
            if (revisions.size > 1) {
                item {
                    SectionLabel("Revisions")
                    if (revisionRequest != null) LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 24.dp))
                }
                items(revisions, key = XdcRevision::number) { revision ->
                    val active = revision.number == app.revision
                    ListItem(headlineContent = { Text("Revision ${revision.number}") }, supportingContent = {
                        val date = formatter.format(Date((revision.date * 1000).toLong()))
                        Text(listOf(date, revision.note).filter(String::isNotBlank).joinToString(" · "))
                    }, leadingContent = { RadioButton(active, onClick = null) },
                        modifier = Modifier.selectable(active, enabled = revisionRequest == null && !sharing, role = Role.RadioButton) {
                            if (!active && revisionRequest == null && !sharing) {
                                val requestID = UUID.randomUUID().toString().uppercase(Locale.ROOT)
                                revisionRequest = requestID
                                error = ""
                                model.command("selectWebXdcRevision", "id" to app.id,
                                    "revision" to revision.number.toString(), "requestID" to requestID)
                            }
                        })
                }
            }
            item {
                SectionLabel("Permissions")
                PermissionSwitch("Inference", "Use your configured provider and model", inference) {
                    inference = it
                    prefs.edit().putBoolean("inference", it).apply()
                }
                PermissionSwitch("Internet", "Allow HTTPS requests to other services", internet) {
                    internet = it
                    prefs.edit().putBoolean("internet", it).apply()
                }
                PermissionSwitch("Chat bridge", "Let the app propose text for your composer", chatBridge) {
                    chatBridge = it
                    prefs.edit().putBoolean("chat", it).apply()
                }
                HorizontalDivider()
                TextButton(onClick = onRemove, enabled = revisionRequest == null && !sharing,
                    modifier = Modifier.padding(horizontal = 12.dp)) { Text("Remove app") }
            }
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable fun WebXdcRunner(id: String, state: AppState, model: MaiViewModel, onClose: () -> Unit) {
    val context = LocalContext.current
    val library = remember { XdcLibrary(context) }
    val app = state.webXdcApps.firstOrNull { it.id == id } ?: remember(id) { runCatching { library.app(id) }.getOrNull() }
    if (app == null) {
        Scaffold(topBar = { TopAppBar(title = { Text("App") }, navigationIcon = {
            IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Close app") }
        }) }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding)) {
                EmptyState(Icons.Outlined.ErrorOutline, "App unavailable", "Open an app from your library.")
            }
        }
        return
    }
    val directory = remember(app.id) { library.directory(app) }
    val content = remember(app.id, app.revision) { library.contentDirectory(app) }
    val prefs = remember(app.permissionStore) { context.getSharedPreferences(app.permissionStore, Context.MODE_PRIVATE) }
    var inference by remember(prefs) { mutableStateOf(prefs.getBoolean("inference", false)) }
    var internet by remember(prefs) { mutableStateOf(prefs.getBoolean("internet", false)) }
    var chatBridge by remember(prefs) { mutableStateOf(prefs.getBoolean("chat", false)) }
    var permissions by remember { mutableStateOf(false) }
    var requestedPermission by remember { mutableStateOf<JSONObject?>(null) }
    var draftToChat by remember { mutableStateOf("") }
    var error by remember { mutableStateOf("") }
    val latestModel by rememberUpdatedState(model)
    val host = app.webHost
    val origin = "https://$host"
    val supported = remember { WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER) && WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT) }
    val pending = remember(host, internet, app.revision) { mutableSetOf<String>() }
    var webView by remember { mutableStateOf<WebView?>(null) }
    val updatesFile = remember { directory.resolve("updates.json") }
    fun updates(): JSONArray = if (updatesFile.exists()) JSONArray(updatesFile.readText()) else JSONArray()
    fun js(function: String, argument: Any) {
        webView?.evaluateJavascript("window.$function && window.$function($argument)", null)
    }
    fun reply(request: JSONObject, result: Any? = null, code: String? = null, message: String = "") {
        val reply = JSONObject().put("id", request.optString("id"))
        if (code == null) reply.put("result", result ?: JSONObject.NULL)
        else reply.put("error", JSONObject().put("code", code).put("message", message))
        js("__pocketmaiReply", reply)
    }
    fun capabilities() = JSONObject().put("host", "pocketmai").put("version", 1)
        .put("permissions", JSONObject().put("inference", inference).put("synthesis", false).put("transcription", false))
        .put("features", JSONObject().put("streaming", true).put("cancellation", true).put("providerAPIs", true).put("chat", false).put("tools", false).put("microphone", false))
    Scaffold(topBar = { TopAppBar(title = { Text(app.name) }, navigationIcon = {
        IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Close app") }
    }, actions = {
        IconButton(onClick = { permissions = true }) { Icon(Icons.Outlined.Security, "App permissions") }
        IconButton(onClick = { webView?.reload() }) { Icon(Icons.Outlined.Refresh, "Reload app") }
    }) }) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            if (error.isNotEmpty()) Text(error, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
            if (!supported) EmptyState(Icons.Outlined.Update, "Update Android System WebView", "This app needs document-start scripts and origin-scoped messaging to run WebXDC securely.")
            else key(host, internet, app.revision) {
                AndroidView(modifier = Modifier.fillMaxSize(), factory = {
                    val loader = WebViewAssetLoader.Builder().setDomain(host)
                        .addPathHandler("/", WebViewAssetLoader.InternalStoragePathHandler(context, content)).build()
                    WebView(it).apply {
                        webView = this
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        settings.javaScriptCanOpenWindowsAutomatically = false
                        settings.mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                        settings.setSupportMultipleWindows(false)
                        settings.mediaPlaybackRequiresUserGesture = true
                        settings.blockNetworkLoads = !internet
                        CookieManager.getInstance().setAcceptThirdPartyCookies(this, false)
                        webChromeClient = object : WebChromeClient() {
                            override fun onPermissionRequest(request: PermissionRequest) { request.deny() }
                            override fun onGeolocationPermissionsShowPrompt(origin: String, callback: GeolocationPermissions.Callback) { callback.invoke(origin, false, false) }
                        }
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                                request.url.scheme != "https" || request.url.host != host
                            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                                if (request.url.scheme == "https" && request.url.host == host) {
                                    if (request.url.path == "/webxdc.js") return WebResourceResponse("text/javascript", "UTF-8", ByteArrayInputStream(ByteArray(0)))
                                    return loader.shouldInterceptRequest(request.url)?.apply {
                                        val remoteSources = if (internet) " https: wss:" else ""
                                        responseHeaders = responseHeaders.orEmpty() + mapOf(
                                            "Content-Security-Policy" to "default-src 'self' data: blob:$remoteSources; script-src 'self' 'unsafe-inline' 'unsafe-eval'$remoteSources; connect-src 'self'$remoteSources; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'self'",
                                            "Permissions-Policy" to "camera=(), microphone=(), geolocation=()")
                                    } ?: blocked()
                                }
                                return if (internet && request.url.scheme == "https") null else blocked()
                            }
                            override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: android.net.http.SslError) { handler.cancel() }
                        }
                        WebViewCompat.addWebMessageListener(this, "PocketMaiHost", setOf(origin)) { _, message, source, mainFrame, _ ->
                            if (!mainFrame || source.toString().trimEnd('/') != origin) return@addWebMessageListener
                            try {
                                val body = JSONObject(message.data ?: return@addWebMessageListener)
                                when (body.optString("type")) {
                                    "ready" -> {
                                        val serial = body.optInt("serial")
                                        val all = updates(); val newer = JSONArray()
                                        for (i in 0 until all.length()) if (all.getJSONObject(i).getInt("serial") > serial) newer.put(all.getJSONObject(i))
                                        js("__webxdcDeliver", newer)
                                    }
                                    "sendUpdate" -> {
                                        val all = updates()
                                        require(all.length() < 10000 && updatesFile.length() < 8_000_000) { "App status update storage is full" }
                                        val payload = body.optString("payload", "null")
                                        require(payload.toByteArray().size <= 64000) { "Status update is too large" }
                                        val entry = JSONObject().put("serial", all.length() + 1).put("payloadJSON", payload)
                                        listOf("info", "document", "summary").forEach { key -> if (!body.isNull(key)) entry.put(key, body.getString(key).take(4096)) }
                                        all.put(entry)
                                        val temporary = directory.resolve("updates.tmp")
                                        temporary.writeText(all.toString()); check(temporary.renameTo(updatesFile)) { "Cannot save status update" }
                                        js("__webxdcDeliver", JSONArray().put(entry))
                                    }
                                    "sendToChat" -> if (chatBridge) draftToChat = body.optString("text").take(256000)
                                    "pocketmai" -> {
                                        val method = body.optString("method")
                                        when {
                                            method == "capabilities" -> reply(body, capabilities())
                                            method == "requestPermissions" -> {
                                                val requested = body.optJSONObject("options")?.optJSONArray("capabilities") ?: JSONArray()
                                                if (requested.length() !in 1..3 || (0 until requested.length()).any { requested.getString(it) != "inference" }) reply(body, code = "NotSupportedError", message = "This Android version supports inference; speech APIs are not implemented yet.")
                                                else if (inference) reply(body, capabilities()) else requestedPermission = body
                                            }
                                            method in listOf("providers", "models", "complete", "cancel") -> {
                                                val requestID = body.optString("id")
                                                if (method == "cancel" && requestID !in pending) return@addWebMessageListener
                                                if (!inference && method != "cancel") { reply(body, code = "NotAllowedError", message = "Allow inference in App permissions first."); return@addWebMessageListener }
                                                if (method != "cancel") pending.add(requestID)
                                                MaiKotlinBridge.maiWebRequest(body.toString()) { response -> post {
                                                    if (requestID in pending) {
                                                        val json = JSONObject(response)
                                                        if (!json.has("event")) pending.remove(requestID)
                                                        js("__pocketmaiReply", json)
                                                    }
                                                } }
                                            }
                                            else -> reply(body, code = "NotSupportedError", message = "This PocketMai API is not available on Android yet.")
                                        }
                                    }
                                }
                            } catch (e: Exception) { error = e.localizedMessage.orEmpty() }
                        }
                        val bootstrap = context.assets.open("webxdc.js").bufferedReader().use { it.readText() }
                        val sdk = context.assets.open("pocketmai.js").bufferedReader().use { it.readText() }
                        WebViewCompat.addDocumentStartJavaScript(this, bootstrap + "\n" + sdk, setOf(origin))
                        loadUrl("$origin/index.html")
                    }
                }, onRelease = { view ->
                    pending.toList().forEach { requestID -> MaiKotlinBridge.maiWebRequest(JSONObject().put("id", requestID).put("method", "cancel").toString()) { _ -> } }
                    pending.clear()
                    view.stopLoading(); view.removeAllViews(); view.destroy()
                    if (webView === view) webView = null
                })
            }
        }
    }
    if (permissions) AlertDialog(onDismissRequest = { permissions = false }, title = { Text("${app.name} permissions") },
        text = { Column {
            PermissionSwitch("Inference", "Use your configured provider and model", inference) { allowed ->
                inference = allowed; prefs.edit().putBoolean("inference", allowed).apply()
                if (!allowed) {
                    pending.toList().forEach { requestID ->
                        js("__pocketmaiReply", JSONObject().put("id", requestID).put("error", JSONObject().put("code", "AbortError").put("message", "Inference permission was revoked.")))
                        MaiKotlinBridge.maiWebRequest(JSONObject().put("id", requestID).put("method", "cancel").toString()) { _ -> }
                    }
                    pending.clear()
                }
            }
            PermissionSwitch("Internet", "Allow HTTPS requests to other services", internet) { internet = it; prefs.edit().putBoolean("internet", it).apply() }
            PermissionSwitch("Chat bridge", "Let the app propose text for your composer", chatBridge) { chatBridge = it; prefs.edit().putBoolean("chat", it).apply() }
            Text("Changing internet access restarts this app. Camera, microphone and location access are disabled.", style = MaterialTheme.typography.bodySmall)
        } }, confirmButton = { TextButton(onClick = { permissions = false }) { Text("Done") } })
    requestedPermission?.let { request -> AlertDialog(onDismissRequest = { reply(request, code = "NotAllowedError", message = "Permission denied"); requestedPermission = null },
        title = { Text("Allow ${app.name} to use inference?") }, text = { Text("It can send its input to your configured provider. Your API key stays in the native engine.") },
        confirmButton = { TextButton(onClick = {
            // Grant without restarting before the permission response is delivered.
            prefs.edit().putBoolean("inference", true).apply()
            inference = true
            reply(request, capabilities().put("permissions", JSONObject().put("inference", true).put("transcription", false).put("synthesis", false)))
            requestedPermission = null
        }) { Text("Allow") } }, dismissButton = { TextButton(onClick = { reply(request, code = "NotAllowedError", message = "Permission denied"); requestedPermission = null }) { Text("Deny") } }) }
    if (draftToChat.isNotEmpty()) AlertDialog(onDismissRequest = { draftToChat = "" }, title = { Text("Add this to your chat?") },
        text = { Text(draftToChat.take(2000)) }, confirmButton = { TextButton(onClick = { latestModel.draft(draftToChat); draftToChat = ""; onClose() }) { Text("Add to composer") } },
        dismissButton = { TextButton(onClick = { draftToChat = "" }) { Text("Cancel") } })
}

private fun blocked() = WebResourceResponse("text/plain", "UTF-8", 403, "Blocked", emptyMap(), ByteArrayInputStream(ByteArray(0)))
@Composable private fun PermissionSwitch(title: String, description: String, checked: Boolean, change: (Boolean) -> Unit) {
    ListItem(headlineContent = { Text(title) }, supportingContent = { Text(description) }, trailingContent = { Switch(checked, change) })
}
