@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

data class RemoteWorkspaceLocation(val hostID: String, val cwd: String, val chatID: String = "") {
    fun matches(remote: RemoteState): Boolean = this == (if (chatID.isEmpty()) remote.projectWorkspace else remote.chatWorkspace)

    fun command(model: MaiViewModel, action: String, vararg fields: Pair<String, String>) =
        model.command(action, "hostID" to hostID, "cwd" to cwd, "chatID" to chatID, *fields)
}

internal val RemoteState.projectWorkspace: RemoteWorkspaceLocation?
    get() = folder.takeIf { hostID.isNotBlank() && it.isNotBlank() }?.let { RemoteWorkspaceLocation(hostID, it) }

internal val RemoteState.chatWorkspace: RemoteWorkspaceLocation?
    get() = sessions.firstOrNull { it.id == conversationID && it.cwd.isNotBlank() }
        ?.let { RemoteWorkspaceLocation(hostID, it.cwd, it.id) }

internal fun RemoteState.workspaceLabel(cwd: String = folder): String {
    val host = hosts.firstOrNull { it.id == hostID }?.name ?: "Remote host"
    val project = folders.firstOrNull { it.cwd == cwd }?.name
        ?: cwd.trimEnd('/').substringAfterLast('/').ifEmpty { cwd }
    return if (project.isBlank()) host else "$host · $project"
}

@Composable internal fun WorkspaceButton(location: RemoteWorkspaceLocation?, label: String, open: (RemoteWorkspaceLocation) -> Unit) {
    IconButton(onClick = { location?.let(open) }, enabled = location != null) {
        Icon(Icons.Outlined.Folder, label)
    }
}

internal enum class WorkspaceTab(val label: String) {
    Files("Files"), Changes("Changes"), Git("Git"), Todos("To-dos"), Subagents("Subagents"),
}

@Composable internal fun RemoteWorkspaceScreen(remote: RemoteState, location: RemoteWorkspaceLocation, model: MaiViewModel,
    archivesOnly: Boolean = false, tab: WorkspaceTab = WorkspaceTab.Files,
    onTab: (WorkspaceTab) -> Unit = {}, onTerminal: (() -> Unit)? = null,
    openingWorktreeChat: Boolean = false, worktreeChatError: String = "", canForkWorktreeChat: Boolean = false,
    worktreeCreationFailureID: String? = null,
    onCreateWorktreeChat: (name: String, base: String, fork: Boolean) -> Unit = { _, _, _ -> },
    onOpenWorktreeChat: (path: String, sessionID: String, fork: Boolean) -> Unit = { _, _, _ -> }, onClose: () -> Unit) {
    val workspaceChatID = location.chatID
    val workspaceReady = remote.workspaceLocation == location
    val tabs = buildList {
        add(WorkspaceTab.Files)
        if (!archivesOnly) {
            add(WorkspaceTab.Changes)
            if (remote.backend != "openCode") {
                add(WorkspaceTab.Git)
                add(WorkspaceTab.Todos)
            }
            if (workspaceChatID.isNotEmpty() &&
                (remote.canInspectAgents || tab == WorkspaceTab.Subagents && !remote.connected)) {
                add(WorkspaceTab.Subagents)
            }
        }
    }
    val activeTab = if (tab in tabs) tab else WorkspaceTab.Files
    var subagentID by rememberSaveable(location) { mutableStateOf<String?>(null) }
    var agentRefresh by remember { mutableIntStateOf(0) }
    fun command(action: String, vararg fields: Pair<String, String>) = location.command(model, action, *fields)
    fun todoRequest(action: String, vararg fields: Pair<String, String>) =
        command("workspaceTodos", "todoAction" to action, *fields)
    val reconnectTodos = activeTab == WorkspaceTab.Todos && workspaceChatID.isNotEmpty() && remote.connected
    DisposableEffect(location) {
        onDispose { command("workspaceDismiss") }
    }
    LaunchedEffect(location, activeTab, reconnectTodos) {
        when (activeTab) {
            WorkspaceTab.Files -> command("workspaceOpen", "kind" to "files",
                "path" to remote.browserPath.takeIf { workspaceReady }.orEmpty())
            WorkspaceTab.Changes -> command("workspaceChanges")
            WorkspaceTab.Git -> command("workspaceGit")
            WorkspaceTab.Todos -> todoRequest("list")
            WorkspaceTab.Subagents -> Unit
        }
    }
    val back = {
        when {
            workspaceReady && activeTab == WorkspaceTab.Changes && remote.changes.selection != null -> command("workspaceChangesSelect")
            workspaceReady && activeTab == WorkspaceTab.Git && remote.git.changes.selection != null -> command("workspaceGitFile")
            workspaceReady && activeTab == WorkspaceTab.Git && remote.git.commit != null -> command("workspaceGitCloseCommit")
            activeTab == WorkspaceTab.Subagents && subagentID != null -> subagentID = null
            else -> onClose()
        }
    }
    BackHandler(onBack = back)
    Scaffold(topBar = { TopAppBar(title = { Column {
        Text(if (archivesOnly) "Import an app" else "Workspace")
        Text(remote.workspaceLabel(location.cwd), style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    } }, navigationIcon = { IconButton(onClick = back) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } },
        actions = {
            when (activeTab) {
                WorkspaceTab.Changes -> IconButton(enabled = workspaceReady && remote.changes.loaded,
                    onClick = { command("workspaceChanges") }) { Icon(Icons.Outlined.Refresh, "Refresh changes") }
                WorkspaceTab.Git -> if (remote.git.commit == null || !workspaceReady) IconButton(enabled = workspaceReady && !remote.git.loading,
                    onClick = { command("workspaceGit") }) { Icon(Icons.Outlined.Refresh, "Refresh Git") }
                WorkspaceTab.Todos -> IconButton(enabled = workspaceReady && remote.todos.loaded,
                    onClick = { todoRequest("list") }) { Icon(Icons.Outlined.Refresh, "Refresh to-dos") }
                WorkspaceTab.Subagents -> IconButton(enabled = remote.connected,
                    onClick = { agentRefresh++ }) { Icon(Icons.Outlined.Refresh, "Refresh subagents") }
                WorkspaceTab.Files -> Unit
            }
            if (onTerminal != null) IconButton(onClick = onTerminal) { Icon(Icons.Outlined.Terminal, "Open terminal") }
        }) }) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).imePadding()) {
            if (!archivesOnly) SecondaryScrollableTabRow(selectedTabIndex = tabs.indexOf(activeTab), edgePadding = 12.dp) {
                tabs.forEach { entry -> Tab(selected = activeTab == entry, onClick = { onTab(entry) }, text = { Text(entry.label) }) }
            }
            if (!workspaceReady && activeTab != WorkspaceTab.Subagents) LinearProgressIndicator(Modifier.fillMaxWidth())
            else when (activeTab) {
                WorkspaceTab.Files -> {
                    if (remote.workspaceError.isNotEmpty()) SelectionContainer {
                        Text(remote.workspaceError, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
                    }
                    key(location) { RemoteFiles(remote, location, model, archivesOnly, Modifier.weight(1f)) }
                }
                WorkspaceTab.Changes -> WorkspaceChangesPane(remote.changes) { id ->
                    command("workspaceChangesSelect", "id" to id.toString())
                }
                WorkspaceTab.Git -> WorkspaceGitPane(remote.git, location, model, remote.busy || remote.discovering,
                    openingWorktreeChat, worktreeChatError, canForkWorktreeChat, worktreeCreationFailureID,
                    onCreateWorktreeChat, onOpenWorktreeChat)
                WorkspaceTab.Todos -> WorkspaceTodosPane(remote.todos,
                    add = { title, requestID -> todoRequest("add", "title" to title, "requestID" to requestID) },
                    setDone = { index, done, revision -> todoRequest("setDone", "index" to index.toString(),
                        "done" to done.toString(), "revision" to revision) },
                    delete = { index, revision -> todoRequest("delete", "index" to index.toString(), "revision" to revision) },
                )
                WorkspaceTab.Subagents -> WorkspaceSubagentsPane(remote, model, workspaceChatID, subagentID, agentRefresh,
                    onSelect = { subagentID = it }, onRetry = { agentRefresh++ })
            }
        }
    }
}

@Composable private fun RemoteFiles(remote: RemoteState, location: RemoteWorkspaceLocation, model: MaiViewModel,
    archivesOnly: Boolean, modifier: Modifier) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var localError by remember { mutableStateOf("") }
    var viewing by rememberSaveable { mutableStateOf(false) }
    var editing by rememberSaveable { mutableStateOf(false) }
    var text by remember { mutableStateOf("") }
    var folderName by rememberSaveable { mutableStateOf<String?>(null) }
    var path by rememberSaveable { mutableStateOf(remote.browserPath) }
    var pickerPath by rememberSaveable(location) { mutableStateOf<String?>(null) }
    var stagingUpload by remember { mutableStateOf(false) }
    fun command(action: String, vararg fields: Pair<String, String>) = location.command(model, action, *fields)
    LaunchedEffect(remote.browserPath) { path = remote.browserPath }
    LaunchedEffect(remote.filePath) {
        if (remote.filePath.isNotEmpty()) { viewing = true; editing = false; text = remote.previewText.orEmpty() }
    }
    BackHandler(enabled = viewing) { viewing = false; editing = false }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        if (uri != null) scope.launch {
            try { withContext(Dispatchers.IO) {
                requireNotNull(context.contentResolver.openOutputStream(uri)).use { out -> File(remote.filePath).inputStream().use { it.copyTo(out) } }
            } } catch (e: Exception) { localError = e.localizedMessage.orEmpty() }
        }
    }
    val upload = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        val destination = pickerPath
        pickerPath = null
        if (uri != null && destination != null) scope.launch {
            localError = ""
            stagingUpload = true
            var staged: Attachment? = null
            try {
                val file = withContext(Dispatchers.IO) { stageAttachment(context, uri).also { staged = it } }
                command("fileUpload", "path" to file.path, "name" to file.name, "directory" to destination)
                staged = null
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                localError = e.localizedMessage ?: "PocketMai could not read the selected file."
            } finally {
                staged?.let { File(it.path).delete() }
                stagingUpload = false
            }
        }
    }
    Column(modifier.fillMaxWidth()) {
        if (remote.workspaceBusy || stagingUpload) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (localError.isNotEmpty()) Text(localError, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
        if (viewing) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { viewing = false; editing = false }) { Text("Files") }
                Spacer(Modifier.weight(1f))
                if (remote.writeEnabled && remote.previewText != null) TextButton(enabled = !remote.workspaceBusy, onClick = {
                    if (editing) { command("fileSave", "text" to text); editing = false } else editing = true
                }) { Text(if (editing) "Save" else "Edit") }
                IconButton(onClick = { save.launch(File(remote.previewPath).name) }) { Icon(Icons.Outlined.Download, "Save to device") }
                IconButton(onClick = {
                    scope.launch {
                        try {
                            val uri = withContext(Dispatchers.IO) {
                                val folder = File(context.cacheDir, "exports").apply { mkdirs() }
                                val copy = File(folder, File(remote.previewPath).name)
                                File(remote.filePath).copyTo(copy, overwrite = true)
                                FileProvider.getUriForFile(context, context.packageName + ".files", copy)
                            }
                            context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                                type = "application/octet-stream"; putExtra(Intent.EXTRA_STREAM, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }, "Share file"))
                        } catch (e: Exception) { localError = e.localizedMessage.orEmpty() }
                    }
                }) { Icon(Icons.Outlined.Share, "Share file") }
            }
            Text(remote.previewPath, Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.labelSmall)
            if (editing) OutlinedTextField(text, { text = it }, Modifier.fillMaxSize().padding(12.dp),
                textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace))
            else if (remote.previewText != null) SelectionContainer(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(16.dp)) {
                Text(remote.previewText, fontFamily = FontFamily.Monospace)
            } else Text("Preview unavailable for this file. Save it or share it to open in another app.", Modifier.padding(16.dp))
        } else {
            Row(Modifier.padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                IconButton(enabled = !remote.workspaceBusy && remote.browserRoot.isNotEmpty() && remote.browserPath != remote.browserRoot,
                    onClick = { command("filesUp") }) { Icon(Icons.Outlined.ArrowUpward, "Parent folder") }
                OutlinedTextField(path, { path = it }, Modifier.weight(1f), singleLine = true, label = { Text("Path") })
                IconButton(enabled = !remote.workspaceBusy, onClick = { command("browse", "path" to path) }) { Icon(Icons.Outlined.Refresh, "Open folder") }
            }
            Row(Modifier.padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                FilterChip(selected = remote.showHidden, onClick = { command("filesHidden", "enabled" to (!remote.showHidden).toString()) },
                    label = { Text("Hidden files") }, enabled = !remote.workspaceBusy)
                Spacer(Modifier.weight(1f))
                if (remote.writeEnabled) {
                    IconButton(enabled = !remote.workspaceBusy, onClick = { folderName = "" }) { Icon(Icons.Outlined.CreateNewFolder, "New folder") }
                    IconButton(enabled = !remote.workspaceBusy && !stagingUpload, onClick = {
                        pickerPath = remote.browserPath
                        try {
                            upload.launch(arrayOf("*/*"))
                        } catch (_: ActivityNotFoundException) {
                            pickerPath = null
                            localError = "Android could not open a file picker."
                        }
                    }) { Icon(Icons.Outlined.Upload, "Upload file") }
                } else Text("Read only", style = MaterialTheme.typography.labelSmall)
            }
            LazyColumn(Modifier.weight(1f)) {
                items(remote.files.filter { !archivesOnly || it.directory || it.name.endsWith(".xdc", true) }, key = { it.path }) { file ->
                    ListItem(headlineContent = { Text(file.name) }, leadingContent = { Icon(if (file.directory) Icons.Outlined.Folder else Icons.AutoMirrored.Outlined.InsertDriveFile, null) },
                        modifier = Modifier.clickable(enabled = !remote.workspaceBusy) {
                            command(if (file.directory) "browse" else if (archivesOnly) "downloadXdc" else "fileOpen", "path" to file.path)
                        })
                }
                if (remote.hasMoreFiles) item { TextButton(enabled = !remote.workspaceBusy,
                    onClick = { command("filesMore") }, modifier = Modifier.fillMaxWidth()) { Text("Load more files") } }
                if (remote.files.isEmpty() && !remote.workspaceBusy) item { Text("This folder is empty.", Modifier.padding(24.dp)) }
            }
        }
    }
    folderName?.let { name -> AlertDialog(onDismissRequest = { folderName = null }, title = { Text("New folder") },
        text = { OutlinedTextField(name, { folderName = it }, singleLine = true, label = { Text("Name") }) },
        confirmButton = { TextButton(enabled = name.isNotBlank() && !name.contains('/') && !name.contains('\\'), onClick = {
            command("fileMkdir", "name" to name); folderName = null
        }) { Text("Create") } }, dismissButton = { TextButton(onClick = { folderName = null }) { Text("Cancel") } }) }
}

private fun stageAttachment(context: Context, uri: Uri): Attachment {
    val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    }?.substringAfterLast('/')?.substringAfterLast('\\') ?: "file"
    val output = File(context.cacheDir, "upload-${java.util.UUID.randomUUID()}")
    try {
        requireNotNull(context.contentResolver.openInputStream(uri)).use { input ->
            output.outputStream().use { stream ->
                var size = 0
                val buffer = ByteArray(16384)
                while (true) {
                    val count = input.read(buffer); if (count < 0) break
                    size += count; require(size <= 32_000_000) { "Files are limited to 32 MB." }
                    stream.write(buffer, 0, count)
                }
            }
        }
        return Attachment(output.path, name, "application/octet-stream")
    } catch (error: Exception) { output.delete(); throw error }
}
