@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.animation.core.*
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroidSize
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.*
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffoldDefaults
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfo
import androidx.compose.material3.adaptive.layout.AnimatedPane
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffold
import androidx.compose.material3.adaptive.layout.PaneAdaptedValue
import androidx.compose.material3.adaptive.layout.PaneScaffoldDirective
import androidx.compose.material3.adaptive.layout.ThreePaneScaffoldValue
import androidx.compose.material3.adaptive.layout.calculatePaneScaffoldDirective
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.window.core.layout.WindowSizeClass
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.abs


internal fun Modifier.pinchToResizeFont(onZoom: (Float) -> Unit, onFinished: () -> Unit) = pointerInput(Unit) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        var zoom = 1f
        var pinching = false
        try {
            do {
                // Intercept a pinch before selectable Markdown TextViews or the list consume it.
                val event = awaitPointerEvent(PointerEventPass.Initial)
                if (event.changes.count { it.pressed && it.previousPressed } >= 2) {
                    val change = event.calculateZoom()
                    zoom *= change
                    if (!pinching && abs(1 - zoom) * event.calculateCentroidSize(useCurrent = false) > viewConfiguration.touchSlop) {
                        pinching = true
                        onZoom(zoom)
                    } else if (pinching) onZoom(change)
                } else if (!pinching) zoom = 1f
                if (pinching) event.changes.forEach { it.consume() }
            } while (event.changes.any { it.pressed })
        } finally {
            if (pinching) onFinished()
        }
    }
}

private enum class Destination(val label: String, val icon: ImageVector) {
    Chats("Chats", Icons.AutoMirrored.Outlined.Chat),
    Apps("Apps", Icons.Outlined.Widgets),
    Settings("Settings", Icons.Outlined.Settings),
}

private enum class ProviderRoute { ChooseModel, SetUp }

private val workspaceLocationSaver = listSaver<RemoteWorkspaceLocation?, String>(
    save = { it?.let { location -> listOf(location.hostID, location.cwd, location.chatID) }.orEmpty() },
    restore = { if (it.size == 3) RemoteWorkspaceLocation(it[0], it[1], it[2]) else null },
)

@OptIn(ExperimentalMaterial3AdaptiveApi::class)
@Composable internal fun PocketMaiApp(
    state: AppState, drafts: Map<String, ChatDraft>, model: MaiViewModel, theme: String, onTheme: (String) -> Unit,
    invitation: String, consumeInvitation: () -> Unit,
) {
    val terminal = model.terminals.visible
    val pickAttachments = rememberDraftAttachmentPicker(state, model)
    val navigation = key("mainNavigation") { rememberSaveable { mutableStateOf(Destination.Chats.name) } }
    var destinationName by navigation
    val destination = Destination.entries.firstOrNull { it.name == destinationName } ?: Destination.Chats
    fun navigate(to: Destination) { destinationName = to.name }
    var settingsEntrySection by rememberSaveable { mutableStateOf<String?>(null) }
    var detail by rememberSaveable { mutableStateOf(false) }
    var showHosts by rememberSaveable { mutableStateOf(false) }
    var incognitoReturnHost by rememberSaveable { mutableStateOf("") }
    var addingHost by rememberSaveable { mutableStateOf(false) }
    var hostInvitation by rememberSaveable { mutableStateOf("") }
    var workspaceTarget by rememberSaveable(stateSaver = workspaceLocationSaver) { mutableStateOf<RemoteWorkspaceLocation?>(null) }
    val workspace = workspaceTarget?.takeIf { it.matches(state.remote) }
    val worktreeChatRequest = model.worktreeChatRequest
    var worktreeChatError by remember(workspace, state.remote.git.worktree?.path) {
        mutableStateOf("")
    }
    var workspaceTab by rememberSaveable { mutableStateOf(WorkspaceTab.Files) }
    var runningApp by rememberSaveable { mutableStateOf("") }
    var providerRoute by rememberSaveable { mutableStateOf<ProviderRoute?>(null) }
    var remoteSettingsTarget by rememberSaveable { mutableStateOf<String?>(null) }
    val showRemoteSettings = state.isRemote && remoteSettingsTarget != null && remoteSettingsTarget == state.draftKey
    var conversationFiles by rememberSaveable { mutableStateOf(false) }
    val launchChatKey = model.launchChatKey
    var openingLocalChatID by rememberSaveable { mutableStateOf<String?>(null) }
    var openingWebXdcChatID by rememberSaveable { mutableStateOf<String?>(null) }
    val screenState = rememberSaveableStateHolder()
    val windowInfo = currentWindowAdaptiveInfo()
    val paneDirective = calculatePaneScaffoldDirective(windowInfo)
    val splitChats = !state.isIncognito && paneDirective.maxHorizontalPartitions > 1 &&
        windowInfo.windowSizeClass.isHeightAtLeastBreakpoint(WindowSizeClass.HEIGHT_DP_MEDIUM_LOWER_BOUND)
    LaunchedEffect(invitation) {
        if (invitation.isNotEmpty()) {
            model.finishLaunchNavigation()
            model.terminals.dismiss()
            openingLocalChatID = null
            openingWebXdcChatID = null
            providerRoute = null
            remoteSettingsTarget = null
            hostInvitation = invitation
            addingHost = true
            showHosts = true
            navigate(Destination.Chats)
            consumeInvitation()
        }
    }
    if (!state.ready) {
        Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.Center) {
            if (state.error.isEmpty()) CircularProgressIndicator()
            else EmptyState(Icons.Outlined.ErrorOutline, "PocketMai could not start", state.error)
        }
        return
    }
    val worktreeReceipt = state.worktreeOpenReceipt
    LaunchedEffect(workspaceTarget, workspace, launchChatKey) {
        if (workspace == null && launchChatKey == null) workspaceTarget = null
    }
    LaunchedEffect(worktreeChatRequest, worktreeReceipt, workspace) {
        if (worktreeReceipt != null && worktreeReceipt.id == worktreeChatRequest) {
            model.finishWorktreeChatRequest(worktreeReceipt.id)
            worktreeChatError = worktreeReceipt.error
            if (worktreeReceipt.error.isEmpty()) {
                workspaceTarget = null
                navigate(Destination.Chats)
                detail = true
            } else if (worktreeReceipt.created && workspace != null) {
                workspace.command(model, "workspaceGit")
            }
        }
    }
    val backFromChat = {
        if (!state.isIncognito || !state.busy) {
            if (state.isIncognito) {
                model.command("closeIncognito", "hostID" to incognitoReturnHost)
                incognitoReturnHost = ""
            }
            detail = false
        }
    }
    LaunchedEffect(state.draftKey) {
        if (remoteSettingsTarget != state.draftKey) remoteSettingsTarget = null
    }
    ConversationFileDialogs(state, model.conversationFiles, conversationFiles,
        closeSettings = { conversationFiles = false }, viewChats = {
            model.command("local")
            model.command("selectFolder", "id" to "all")
            detail = false
            navigate(Destination.Chats)
        })
    BackHandler(enabled = !terminal && (showRemoteSettings || providerRoute != null || runningApp.isNotEmpty() ||
        (detail && !splitChats) || destination != Destination.Chats)) {
        when {
            showRemoteSettings -> remoteSettingsTarget = null
            providerRoute != null -> providerRoute = null
            runningApp.isNotEmpty() -> runningApp = ""
            destination != Destination.Chats -> {
                settingsEntrySection = null
                navigate(Destination.Chats)
            }
            else -> backFromChat()
        }
    }
    val snackbar = remember { SnackbarHostState() }
    val lowBattery = state.remote.connected && !state.remote.pluggedIn && state.remote.batteryPercent in 0..15
    LaunchedEffect(state.remote.hostID, lowBattery) {
        if (lowBattery) {
            val name = state.remote.hosts.find { it.id == state.remote.hostID }?.name ?: "remote host"
            snackbar.showSnackbar("Low battery on $name (${state.remote.batteryPercent}%). Plug it in to stay connected.",
                duration = SnackbarDuration.Long)
        }
    }
    val scope = rememberCoroutineScope()
    val alertKey by model.chatAlert.collectAsStateWithLifecycle()
    val share by model.incomingShares.state.collectAsStateWithLifecycle()
    val hasLaunchIntent = alertKey != null || invitation.isNotEmpty() || share.content != null || share.error != null
    LaunchedEffect(launchChatKey, hasLaunchIntent) {
        if (launchChatKey == null) return@LaunchedEffect
        val target = ChatTarget.fromKey(launchChatKey)
        if (hasLaunchIntent || state.isIncognito || target == null) {
            model.finishLaunchNavigation()
            return@LaunchedEffect
        }
        val hasDraft = target.hostID.isEmpty() && target.key in drafts
        detail = if (hasDraft && state.draftKey != target.key) {
            openingLocalChatID = target.chatID
            model.command("open", "id" to target.chatID, "restoreDraft" to "true")
            false
        } else if (target.hostID.isNotEmpty() || hasDraft || state.chats.any { it.id == target.chatID }) {
            model.openSavedChat(target)
        } else false
        model.finishLaunchNavigation()
        if (target.hostID.isNotEmpty() && !detail) {
            scope.launch { snackbar.showSnackbar("This remote chat could not be opened.") }
        }
    }
    val chatKey = state.draftKey.takeIf { detail }
    val canSaveChat = !state.isIncognito && launchChatKey == null && openingLocalChatID == null && openingWebXdcChatID == null
    LaunchedEffect(chatKey, canSaveChat) {
        if (canSaveChat) model.lastChatKey = chatKey
    }
    LaunchedEffect(alertKey) {
        val target = alertKey?.let(ChatTarget::fromKey) ?: return@LaunchedEffect
        openingLocalChatID = null
        openingWebXdcChatID = null
        val opened = model.openSavedChat(target)
        model.dismissChatAlert(target)
        if (opened) {
            model.terminals.dismiss()
            providerRoute = null
            remoteSettingsTarget = null
            workspaceTarget = null
            runningApp = ""
            addingHost = false
            showHosts = false
            conversationFiles = false
            navigate(Destination.Chats)
            detail = true
        } else snackbar.showSnackbar("This conversation could not be opened.")
    }
    IncomingShareReview(share, state.draftKey.takeUnless { state.isIncognito },
        state.activeTitle.takeUnless { state.isIncognito }.orEmpty(),
        currentChatAcceptsImages = state.canAttachImagesTo(state.draftKey),
        addToDraft = { key -> model.incomingShares.addToDraft(key, state.canAttachImagesTo(key)) },
        importArchive = model.conversationFiles::import, importWebXdc = model.incomingShares::importWebXdc,
        dismiss = model.incomingShares::dismiss,
        extractDocumentText = model.incomingShares::extractDocumentText, useOriginalDocuments = model.incomingShares::useOriginalDocuments,
        transcriptionProviders = state.providers.filter { it.kind == "openai" && it.baseURL.isNotBlank() },
        selectedProviderID = state.selectedProviderID, transcribeAudio = model.incomingShares::transcribeAudio,
        transcribeOnDevice = model.incomingShares::transcribeOnDevice,
        skipAudio = model.incomingShares::skipAudio, cancelTextExtraction = model.incomingShares::cancelTextExtraction)
    LaunchedEffect(share.installedWebXdcID) {
        if (share.installedWebXdcID != null) {
            model.terminals.dismiss()
            providerRoute = null
            remoteSettingsTarget = null
            workspaceTarget = null
            runningApp = ""
            addingHost = false
            showHosts = false
            conversationFiles = false
            navigate(Destination.Apps)
        }
    }
    LaunchedEffect(share.added) {
        val target = share.added ?: return@LaunchedEffect
        model.incomingShares.takeDraft()
        val newID = target.newChatID
        if (newID != null && (state.generating || (state.isRemote && state.remote.busy))) {
            snackbar.showSnackbar("Shared content saved as a new local draft.")
        } else if (newID != null || state.draftKey == target.key) {
            openingWebXdcChatID = null
            model.terminals.dismiss()
            providerRoute = null
            remoteSettingsTarget = null
            workspaceTarget = null
            runningApp = ""
            addingHost = false
            showHosts = false
            conversationFiles = false
            navigate(Destination.Chats)
            if (newID == null) detail = true
            else {
                if (state.isRemote) model.command("local")
                model.command("selectFolder", "id" to "all")
                model.command("open", "id" to newID, "restoreDraft" to "true")
                openingLocalChatID = newID
                detail = false
            }
        } else {
            snackbar.showSnackbar("Shared content saved in the selected draft.")
        }
    }
    LaunchedEffect(state.draftKey, openingLocalChatID) {
        val id = openingLocalChatID ?: return@LaunchedEffect
        if (state.draftKey == localDraftKey(id)) {
            detail = true
            openingLocalChatID = null
        }
    }
    LaunchedEffect(state.draftKey, openingWebXdcChatID) {
        val id = openingWebXdcChatID ?: return@LaunchedEffect
        val key = localDraftKey(id)
        if (state.draftKey == key) {
            if (model.drafts.value[key]?.text.isNullOrEmpty()) {
                model.draft(state.webXdcHelloWorldPrompt, key)
            }
            openingWebXdcChatID = null
            navigate(Destination.Chats)
            detail = true
        }
    }
    val localError = state.error.takeUnless { providerRoute != null && it == state.modelDiscoveryError }.orEmpty()
    val error = if (state.isRemote) state.remote.error.ifEmpty { localError }
        else localError.ifEmpty { state.agent.error }
    LaunchedEffect(error) {
        if (error.isNotEmpty()) {
            openingLocalChatID = null
            openingWebXdcChatID = null
            snackbar.showSnackbar(error, actionLabel = "Dismiss", duration = SnackbarDuration.Long)
            model.command("dismissError")
        }
    }
    if (launchChatKey != null) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        return
    }
    PendingToolApproval(state, model)
    if (runningApp.isNotEmpty()) {
        WebXdcRunner(runningApp, state, model, onClose = { runningApp = "" })
        return
    }
    if (workspace != null && !terminal) {
        RemoteWorkspaceScreen(state.remote, workspace, model, tab = workspaceTab, onTab = { workspaceTab = it },
            onTerminal = { model.openTerminal(workspace) }, onClose = { workspaceTarget = null },
            openingWorktreeChat = worktreeChatRequest != null, worktreeChatError = worktreeChatError,
            canForkWorktreeChat = workspace.chatID.isNotEmpty() && state.remote.canForkWorktreeChat,
            worktreeCreationFailureID = worktreeReceipt?.takeIf { it.created && it.error.isNotEmpty() }?.id,
            onCreateWorktreeChat = { name, base, fork ->
                if (worktreeChatRequest == null) {
                    worktreeChatError = ""
                    model.createWorktreeChat(workspace, name, base, fork)
                }
            },
            onOpenWorktreeChat = { path, sessionID, fork ->
                if (worktreeChatRequest == null) {
                    worktreeChatError = ""
                    model.openWorktreeChat(workspace, path, sessionID, fork)
                }
            })
        return
    }
    val hideNavigation = showRemoteSettings || providerRoute != null || (destination == Destination.Chats && detail && !splitChats)
    if (terminal) TerminalScreen(model)
    else NavigationSuiteScaffold(layoutType = if (hideNavigation) NavigationSuiteType.None
        else NavigationSuiteScaffoldDefaults.calculateFromAdaptiveInfo(windowInfo), navigationSuiteItems = {
        Destination.entries.forEach { item ->
            item(selected = destination == item, onClick = { settingsEntrySection = null; navigate(item) },
                icon = { Icon(item.icon, contentDescription = null) }, label = { Text(item.label) })
        }
    }) {
        Scaffold(snackbarHost = { SnackbarHost(snackbar) }, contentWindowInsets = WindowInsets(0)) { padding ->
            Box(Modifier.fillMaxSize().padding(padding)) {
                if (showRemoteSettings) {
                    SettingsScreen(state, model, theme, onTheme, onProviders = {}, onConversationFiles = {},
                        onBack = { remoteSettingsTarget = null })
                    return@Box
                }
                providerRoute?.let { route ->
                    ProvidersScreen(state, model, startSetup = route == ProviderRoute.SetUp, onClose = { providerRoute = null })
                    return@Box
                }
                screenState.SaveableStateProvider(destination.name) {
                    when (destination) {
                        Destination.Chats -> ChatsScreen(state, drafts, model, detail, paneDirective, splitChats, pickAttachments,
                            onDetail = { if (it) detail = true else backFromChat() },
                            onHosts = { showHosts = true }, onSettings = {
                                if (state.isRemote) remoteSettingsTarget = state.draftKey
                                else {
                                    settingsEntrySection = null
                                    navigate(Destination.Settings)
                                }
                            },
                            onPairHost = {
                                showHosts = true
                                addingHost = true
                            },
                            onIncognito = {
                                incognitoReturnHost = state.remote.hostID
                                model.command("newIncognito")
                                detail = true
                            },
                            onManageAgents = {
                                settingsEntrySection = "Agents"
                                navigate(Destination.Settings)
                            },
                            onProviders = {
                                providerRoute = if (state.model.isBlank()) ProviderRoute.SetUp else ProviderRoute.ChooseModel
                            },
                            onWorkspace = { workspaceTab = WorkspaceTab.Files; workspaceTarget = it })
                        Destination.Apps -> WebXdcLibrary(state, model,
                            canCreate = openingWebXdcChatID == null && !state.generating && !state.loadingModels &&
                                !state.remote.busy && !state.remote.discovering,
                            onCreate = {
                                if (openingWebXdcChatID == null) openingWebXdcChatID = model.startWebXdcChat()
                            },
                            onOpen = { runningApp = it }, installedAppID = share.installedWebXdcID,
                            onReviewInstalledApp = model.incomingShares::takeInstalledWebXdc)
                        Destination.Settings -> key(state.remote.hostID, state.remote.conversationID) {
                            SettingsScreen(state, model, theme, onTheme,
                                onProviders = { providerRoute = ProviderRoute.ChooseModel },
                                onConversationFiles = { conversationFiles = true }, initialSection = settingsEntrySection,
                                onBack = if (settingsEntrySection != null) ({
                                    settingsEntrySection = null
                                    navigate(Destination.Chats)
                                }) else null)
                        }
                    }
                }
            }
        }
    }
    if (showHosts && !addingHost && destination == Destination.Chats && !terminal) {
        HostsSheet(state, model, onDismiss = { showHosts = false }, onAdd = { addingHost = true }, onSelect = { id ->
            showHosts = false
            if (id != state.remote.hostID) {
                if (id.isEmpty()) model.command("local") else model.command("host", "id" to id)
                detail = false
            }
        })
    }
    if (addingHost) AddHostSheet(hostInvitation, state.remote.busy, onDismiss = {
        addingHost = false; hostInvitation = ""
    }) { invitationText, name ->
        model.command("pair", "invitation" to invitationText.trim(), "name" to name)
        addingHost = false; hostInvitation = ""; showHosts = false; detail = false
    }
}

@OptIn(ExperimentalMaterial3AdaptiveApi::class)
@Composable private fun ChatsScreen(
    state: AppState, drafts: Map<String, ChatDraft>, model: MaiViewModel, detail: Boolean,
    directive: PaneScaffoldDirective, splitChats: Boolean, pickAttachments: (String, DraftAttachmentSource) -> Unit,
    onDetail: (Boolean) -> Unit, onHosts: () -> Unit, onPairHost: () -> Unit, onSettings: () -> Unit, onProviders: () -> Unit,
    onWorkspace: (RemoteWorkspaceLocation) -> Unit, onIncognito: () -> Unit, onManageAgents: () -> Unit,
) {
    var managingChatID by rememberSaveable(state.remote.hostID) { mutableStateOf<String?>(null) }
    val manageChat: (String) -> Unit = { managingChatID = it }
    val starting = !detail && !state.isRemote && state.chats.isEmpty() && state.model.isBlank() &&
        drafts.keys.none { it.startsWith("local:") }
    val expanded = splitChats && !starting
    val paneCount = if (expanded) 2 else 1
    ListDetailPaneScaffold(
        directive = directive.copy(maxHorizontalPartitions = paneCount),
        // A scaffold navigation target requests focus, which would open the search or composer keyboard.
        value = ThreePaneScaffoldValue(
            primary = if (expanded || detail) PaneAdaptedValue.Expanded else PaneAdaptedValue.Hidden,
            secondary = if (expanded || !detail) PaneAdaptedValue.Expanded else PaneAdaptedValue.Hidden,
            tertiary = PaneAdaptedValue.Hidden,
        ),
        listPane = {
            AnimatedPane(Modifier.preferredWidth(340.dp)) {
                ChatList(state, drafts, model, Modifier.fillMaxWidth(), showSelection = !expanded || detail,
                    onOpen = { onDetail(true) }, onManageChat = manageChat, onHosts = onHosts, onWorkspace = onWorkspace,
                    starting = starting, onSetUp = {
                        onDetail(true)
                        onProviders()
                    },
                    onPairHost = onPairHost, onIncognito = onIncognito, onManageAgents = onManageAgents)
            }
        },
        detailPane = {
            AnimatedPane {
                if (expanded && !detail) {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        EmptyState(Icons.AutoMirrored.Outlined.Chat, "Select a chat", "Open a conversation or start a new chat.")
                    }
                } else key(state.draftKey) {
                    ConversationScreen(state, drafts[state.draftKey] ?: ChatDraft(), model, Modifier.fillMaxWidth(), pickAttachments,
                        showBack = !expanded, onBack = { onDetail(false) }, onSettings = onSettings, onProviders = onProviders,
                        onWorkspace = onWorkspace, onManageChat = manageChat)
                }
            }
        },
    )
    val chats = if (state.isRemote) state.remote.sessions else state.chats
    managingChatID?.let { id ->
        val saved = chats.firstOrNull { it.id == id && it.hasHistoryActions(state) }
        val draft = if (!state.isRemote && !state.isIncognito) drafts[localDraftKey(id)] else null
        val chat = saved ?: draft?.let { ChatSummary(id, "New chat", it.preview, updated = 0) }
        if (chat != null) ChatHistorySheet(state, chat, model, draftOnly = saved == null,
            onDismiss = { managingChatID = null }, onDelete = { target ->
                if (target.key == state.draftKey) onDetail(false)
                model.command("deleteChat", "id" to target.chatID, "hostID" to target.hostID)
            })
    }
}

private data class SidebarChatRow(val chat: ChatSummary, val heading: String?)

@Composable private fun ChatList(
    state: AppState, drafts: Map<String, ChatDraft>, model: MaiViewModel, modifier: Modifier, onOpen: () -> Unit, onHosts: () -> Unit,
    onWorkspace: (RemoteWorkspaceLocation) -> Unit, starting: Boolean, showSelection: Boolean, onSetUp: () -> Unit, onPairHost: () -> Unit,
    onManageChat: (String) -> Unit, onIncognito: () -> Unit, onManageAgents: () -> Unit,
) {
    var query by rememberSaveable { mutableStateOf("") }
    var newChatOptions by rememberSaveable(state.remote.hostID) { mutableStateOf(false) }
    val host = state.remote.hosts.firstOrNull { it.id == state.remote.hostID }
    val remote = state.isRemote
    val folder = if (remote) state.remote.folder else state.folderID
    val source = if (remote) state.remote.sessions else state.chats
    var showRemoteArchive by rememberSaveable(state.remote.hostID) {
        mutableStateOf(state.remote.sessions.any { it.id == state.remote.conversationID && it.isArchived })
    }
    val showArchive = if (remote) showRemoteArchive else folder == archivedFolderID
    val search = query
    val draftOnly = remember(drafts, remote, folder, source, search) {
        if (remote || folder != "all") emptyList()
        else {
            val savedKeys = source.mapTo(mutableSetOf()) { localDraftKey(it.id) }
            drafts.entries.filter { (key, draft) ->
                key.startsWith("local:") && key !in savedKeys && draft.preview.contains(search, ignoreCase = true)
            }
        }
    }
    var chats by remember(state.remote.hostID, folder, showArchive) { mutableStateOf(emptyList<SidebarChatRow>()) }
    LaunchedEffect(source, state.remote.hostID, folder, showArchive, search) {
        chats = withContext(Dispatchers.Default) {
            var previous: String? = null
            val pinned = mutableListOf<SidebarChatRow>()
            val recent = buildList {
                for (chat in source) {
                    ensureActive()
                    val inFolder = when {
                        remote -> chat.cwd == folder && chat.isArchived == showArchive
                        showArchive -> chat.isArchived
                        else -> !chat.isArchived && (folder == "all" || chat.folderID == folder)
                    }
                    if (!inFolder) continue
                    if (!chat.title.contains(search, ignoreCase = true) && !chat.subtitle.contains(search, ignoreCase = true)) continue
                    if (chat.isPinned) {
                        pinned.add(SidebarChatRow(chat, "Pinned".takeIf { pinned.isEmpty() }))
                        continue
                    }
                    val group = dateGroup(chat.updated)
                    add(SidebarChatRow(chat, group.takeIf { it != previous }))
                    previous = group
                }
            }
            pinned + recent
        }
    }
    Scaffold(modifier.fillMaxHeight(), topBar = {
        TopAppBar(title = {
            Row(Modifier.clickable(role = Role.Button, onClickLabel = "Choose host", onClick = onHosts)
                .heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (state.awake) AwakeIndicator()
                Column(Modifier.weight(1f, fill = false)) {
                    Text("Chats")
                    Text(host?.name ?: "On this device", style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Icon(Icons.Outlined.ArrowDropDown, null, Modifier.size(20.dp))
            }
        }, actions = {
            if (remote) WorkspaceButton(state.remote.projectWorkspace, "Open project workspace", onWorkspace)
            else IconButton(onClick = model::openTerminal) { Icon(Icons.Outlined.Terminal, "Open terminal") }
        })
    }, floatingActionButton = {
        if (!starting) ExtendedFloatingActionButton(onClick = { newChatOptions = true },
            icon = { Icon(Icons.Outlined.Add, null) }, text = { Text("New chat") })
    }) { padding ->
        if (starting) {
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
                Column(Modifier.widthIn(max = 400.dp).verticalScroll(rememberScrollState()).padding(24.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("Start a chat", style = MaterialTheme.typography.headlineSmall)
                    Text("Connect a model provider or use an agent on your computer.",
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Button(onClick = onSetUp, modifier = Modifier.fillMaxWidth()) { Text("Set up a provider") }
                    val hasHosts = state.remote.hosts.isNotEmpty()
                    OutlinedButton(onClick = if (hasHosts) onHosts else onPairHost, modifier = Modifier.fillMaxWidth()) {
                        Text(if (hasHosts) "Choose a host" else "Pair a host")
                    }
                }
            }
            return@Scaffold
        }
        Column(Modifier.fillMaxSize().padding(padding)) {
            if (!state.isRemote) FolderSelector(state, model)
            OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                placeholder = { Text("Search chats") }, leadingIcon = { Icon(Icons.Outlined.Search, null) }, singleLine = true,
                shape = RoundedCornerShape(28.dp))
            if (state.isRemote) {
                LazyRowFolders(state.remote, showArchive = showArchive, onToggleArchive = { showRemoteArchive = !showRemoteArchive },
                    onSelect = { model.command("folder", "cwd" to it) })
                if (state.remote.busy || state.remote.discovering) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (state.remote.status.isNotEmpty()) Text(state.remote.status,
                    Modifier.padding(horizontal = 20.dp, vertical = 6.dp), style = MaterialTheme.typography.labelMedium)
            }
            if (chats.isEmpty() && draftOnly.isEmpty()) {
                Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    if (showArchive && query.isEmpty()) {
                        EmptyState(Icons.Outlined.Archive, "No archived chats", "Use Organize chat to archive a conversation.")
                    } else EmptyState(Icons.Outlined.ChatBubbleOutline,
                        if (query.isNotEmpty()) "No matching chats" else "A fresh start",
                        if (state.isRemote) "Choose a workspace or start a chat with this host." else "Start a conversation. Your chats are saved on this device.")
                }
            } else LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(bottom = 100.dp)) {
                if (draftOnly.isNotEmpty()) item(key = "drafts") { SectionLabel("Drafts") }
                items(draftOnly, key = { it.key }) { (key, draft) ->
                    val id = key.removePrefix("local:")
                    ListItem(headlineContent = { Text("New chat") },
                        supportingContent = { Text(draft.preview, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        leadingContent = { Icon(Icons.Outlined.Edit, null) },
                        trailingContent = { IconButton(onClick = { onManageChat(id) }) {
                            Icon(Icons.Outlined.MoreVert, "Draft actions")
                        } },
                        modifier = Modifier.combinedClickable(role = Role.Button, onLongClickLabel = "Draft actions",
                            onLongClick = { onManageChat(id) }, onClick = {
                                model.command("open", "id" to id, "restoreDraft" to "true")
                                onOpen()
                            }))
                }
                chats.forEach { (chat, heading) ->
                    if (heading != null) item(key = "group-${chat.id}") { SectionLabel(heading) }
                    item(key = chat.id) {
                        val selected = showSelection && chat.id == if (remote) state.remote.conversationID else state.chatID
                        val draft = drafts[if (remote) remoteDraftKey(state.remote.hostID, chat.id) else localDraftKey(chat.id)]
                        val shape = RoundedCornerShape(20.dp)
                        val actions: (() -> Unit)? = if (chat.hasHistoryActions(state)) ({ onManageChat(chat.id) }) else null
                        Surface(color = if (selected) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surface,
                            shape = shape, modifier = Modifier.padding(horizontal = 10.dp, vertical = 2.dp).clip(shape)
                                .combinedClickable(role = Role.Button, onLongClick = actions, onLongClickLabel = "Chat actions",
                                    onClick = {
                                        if (remote) model.command("remoteOpen", "id" to chat.id, "cwd" to chat.cwd)
                                        else model.command("open", "id" to chat.id)
                                        onOpen()
                                    })
                                .semantics {
                                    this.selected = selected
                                    if (chat.isPinned) stateDescription = "Pinned"
                                }) {
                            ListItem(headlineContent = { Text(chat.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                                supportingContent = { Text(draft?.preview?.takeIf(String::isNotEmpty)?.let { "Draft · $it" } ?: chat.subtitle,
                                    maxLines = 1, overflow = TextOverflow.Ellipsis) },
                                leadingContent = { Icon(if (chat.isPinned) Icons.Outlined.PushPin else Icons.Outlined.ChatBubbleOutline, null) },
                                trailingContent = if (actions != null) ({
                                    IconButton(onClick = actions) {
                                        Icon(Icons.Outlined.MoreVert, "Actions for ${chat.title}")
                                    }
                                }) else null,
                                colors = ListItemDefaults.colors(containerColor = androidx.compose.ui.graphics.Color.Transparent))
                        }
                    }
                }
            }
        }
    }
    if (newChatOptions) NewChatSheet(state, model,
        onDismiss = { newChatOptions = false },
        onStart = { agentID ->
            newChatOptions = false
            if (remote) {
                showRemoteArchive = false
                model.command("remoteOpen", "cwd" to state.remote.folder, "hostID" to state.remote.hostID, "agentID" to agentID)
            } else model.command("new", "agentID" to agentID)
            onOpen()
        },
        onIncognito = { newChatOptions = false; onIncognito() },
        onManageAgents = { newChatOptions = false; onManageAgents() },
    )
}

@Composable private fun LazyRowFolders(remote: RemoteState, showArchive: Boolean, onToggleArchive: () -> Unit, onSelect: (String) -> Unit) {
    androidx.compose.foundation.lazy.LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (remote.canOrganizeSessions || remote.sessions.any { it.isArchived }) item {
            FilterChip(selected = showArchive, onClick = onToggleArchive,
                label = { Text("Archived") }, leadingIcon = { Icon(Icons.Outlined.Archive, null) })
        }
        items(remote.folders, key = { it.cwd }) { folder ->
            FilterChip(selected = folder.cwd == remote.folder, onClick = { onSelect(folder.cwd) },
                label = { Text(folder.name) }, leadingIcon = { Icon(Icons.Outlined.Folder, null, Modifier.size(18.dp)) })
        }
    }
}

@Composable private fun ConversationScreen(
    state: AppState, draft: ChatDraft, model: MaiViewModel, modifier: Modifier,
    pickAttachments: (String, DraftAttachmentSource) -> Unit,
    showBack: Boolean, onBack: () -> Unit, onSettings: () -> Unit, onProviders: () -> Unit,
    onWorkspace: (RemoteWorkspaceLocation) -> Unit,
    onManageChat: (String) -> Unit,
) {
    val context = LocalContext.current
    val appearance = remember(context) { context.getSharedPreferences("appearance", Context.MODE_PRIVATE) }
    var fontSize by remember { mutableFloatStateOf(appearance.getFloat("messageFontSize", 16f).coerceIn(6f, 43f)) }
    var pinching by remember { mutableStateOf(false) }
    val scrollScope = rememberCoroutineScope()
    val draftKey = state.draftKey
    val list = remember(draftKey) { LazyListState() }
    val savedChats = if (state.isRemote) state.remote.sessions else state.chats
    val chatID = if (state.isRemote) state.remote.conversationID else state.chatID
    val savedChat = remember(chatID, savedChats) { savedChats.firstOrNull { it.id == chatID } }
    val chatWorkspace = state.remote.chatWorkspace
    val editor = rememberDraftEditor(draftKey, model)
    val composerFocus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    var focusComposer by remember(draftKey) { mutableStateOf(false) }
    val importingAttachments = draftKey != null && model.importingAttachmentsFor == draftKey
    val dictation = rememberChatDictation(draftKey)
    val playback = rememberReplyPlayback(draftKey)
    val speechMarkdown = remember(context) { transcriptMarkdown(context) }
    var voiceMode by remember(draftKey) { mutableStateOf(false) }
    var spokenReplyID by remember(draftKey) { mutableStateOf<String?>(null) }
    fun enterVoiceMode() {
        spokenReplyID = state.replyCompletion?.id
        voiceMode = true
        keyboard?.hide()
    }
    fun exitVoiceMode() {
        voiceMode = false
        dictation.interrupt(showNotice = false)
        playback.stop()
    }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { voiceMode = false }
    val dictating = dictation.phase != DictationPhase.Idle
    val hostDisconnected = state.isRemote && !state.remote.connected && state.remote.conversationID.isNotEmpty()
    val unconfirmedPrompt = draft.pendingHostPrompt?.takeUnless { state.busy || model.hasPendingSend }
    var reviewPromptID by rememberSaveable(draftKey) { mutableStateOf<String?>(null) }
    val composerReady = draftKey != null && !dictating && !importingAttachments && !model.hasPendingSend
    val canSendNow = composerReady && !state.busy && draft.pendingHostPrompt == null &&
        (if (state.isRemote) state.remote.connected else state.model.isNotBlank())
    val canQueue = composerReady && !hostDisconnected && state.activeReplyID.isNotEmpty()
    val hasDraft = editor.field.text.isNotBlank() || draft.attachments.isNotEmpty()
    val showVoiceAction = canSendNow && !hasDraft && !state.isIncognito
    val advancingFollowUps = draftKey != null && model.advancingFollowUpsKey == draftKey
    var showSavedPrompts by rememberSaveable(draftKey) { mutableStateOf(false) }
    var showFollowUps by rememberSaveable(draftKey) { mutableStateOf(false) }
    LaunchedEffect(draft.followUps.isEmpty()) {
        if (draft.followUps.isEmpty()) showFollowUps = false
    }
    var dictationOptions by remember(draftKey) { mutableStateOf<DictationOptions?>(null) }
    var downloadingDictationModel by remember(draftKey) { mutableStateOf(false) }
    val dictationStarter = if (state.isIncognito) null else rememberDictationStarter(
        dictation, draftKey, dictationOptions, { dictationOptions = it },
        onStart = { playback.stop(); if (voiceMode) keyboard?.hide() }, onText = editor::insertDictation,
    )
    val beginDictation = dictationStarter.takeUnless { downloadingDictationModel }
    val speechMessages = remember(draftKey) { SnackbarHostState() }
    LaunchedEffect(dictation.error) {
        if (dictation.error.isNotEmpty()) {
            val language = dictation.missingModelLanguage
            val result = speechMessages.showSnackbar(dictation.error,
                actionLabel = language?.let { "Download model" }, withDismissAction = language != null)
            if (result == SnackbarResult.ActionPerformed && language != null) {
                downloadingDictationModel = true
                val modelDownload = try { context.downloadDictationModel(language) } finally { downloadingDictationModel = false }
                speechMessages.showSnackbar(when (modelDownload) {
                    DictationModelDownload.Ready -> "Speech model ready. Tap the microphone to dictate."
                    DictationModelDownload.Requested -> "Speech model requested. Try dictating again when it’s ready."
                    DictationModelDownload.Failed -> "Android couldn’t download the speech model. Check your connection or speech settings."
                })
            }
        }
    }
    LaunchedEffect(playback.error) {
        if (playback.error.isNotEmpty()) {
            val installVoice = playback.installVoiceIntent
            val result = speechMessages.showSnackbar(playback.error,
                actionLabel = installVoice?.let { "Install voice" }, withDismissAction = installVoice != null)
            if (result == SnackbarResult.ActionPerformed && installVoice != null) {
                try {
                    context.startActivity(installVoice)
                } catch (_: ActivityNotFoundException) {
                    speechMessages.showSnackbar("Open Android’s text-to-speech settings to install an offline voice.")
                } catch (_: SecurityException) {
                    speechMessages.showSnackbar("Open Android’s text-to-speech settings to install an offline voice.")
                }
            }
        }
    }
    val messages = state.activeMessages
    val replyCompletion = state.replyCompletion
    LaunchedEffect(voiceMode, replyCompletion, dictating, state.busy) {
        if (voiceMode && !dictating && !state.busy && replyCompletion != null &&
            replyCompletion.target.key == draftKey && replyCompletion.id != spokenReplyID) {
            messages.lastOrNull {
                (replyCompletion.messageID == null || it.id == replyCompletion.messageID) &&
                    it.role == "assistant" && !it.isPartialReply && it.text.isNotBlank()
            }?.let { reply ->
                spokenReplyID = replyCompletion.id
                playback.start(speechMarkdown.toMarkdown(reply.text).toString())
            }
        }
    }
    val pinnedMessages = remember(messages) { messages.filter { it.isPinned } }
    var showPinnedMessages by rememberSaveable(draftKey) { mutableStateOf(false) }
    LaunchedEffect(pinnedMessages.isEmpty()) {
        if (pinnedMessages.isEmpty()) showPinnedMessages = false
    }
    val runs = remember(messages) { toolMessageRuns(messages) }
    val activity = remember(state.agent.activity, state.reasoning) {
        state.agent.activity + if (state.reasoning.isEmpty()) emptyList()
            else listOf(Message("active-reasoning", "thought", state.reasoning))
    }
    var selectedMessage by remember(draftKey) { mutableStateOf<Message?>(null) }
    var showActions by remember { mutableStateOf(false) }
    var exportOptions by rememberSaveable(draftKey) { mutableStateOf(false) }
    var searchOpen by rememberSaveable { mutableStateOf(false) }
    var followLatest by rememberFollowLatest(draftKey, model.readingPositions, list, runs, searchOpen, pinching)
    val savedQuery = rememberSaveable { mutableStateOf("") }
    val privateQuery = remember { mutableStateOf("") }
    var searchQuery by if (state.isIncognito) privateQuery else savedQuery
    var searchIndex by rememberSaveable { mutableIntStateOf(0) }
    val results = rememberChatSearch(runs, searchOpen, searchQuery.trim())
    val matches = results?.hits.orEmpty()
    val selectedIndex = searchIndex.coerceAtMost((matches.size - 1).coerceAtLeast(0))
    val hit = matches.getOrNull(selectedIndex)
    val closeSearch = { searchOpen = false; searchQuery = ""; searchIndex = 0 }
    LaunchedEffect(focusComposer, selectedMessage, searchOpen, showSavedPrompts) {
        if (focusComposer && selectedMessage == null && !searchOpen && !showSavedPrompts) {
            withFrameNanos { }
            composerFocus.requestFocus()
            keyboard?.show()
            focusComposer = false
        }
    }
    BackHandler(enabled = searchOpen, onBack = closeSearch)
    BackHandler(enabled = voiceMode, onBack = ::exitVoiceMode)
    BackHandler(enabled = dictating && !voiceMode, onBack = dictation::cancel)
    LaunchedEffect(searchOpen) {
        if (searchOpen) {
            if (voiceMode) exitVoiceMode() else dictation.cancel()
        }
    }
    LaunchedEffect(hit) {
        if (hit != null && list.layoutInfo.visibleItemsInfo.none { it.index == hit.row }) list.scrollToItem(hit.row)
    }
    val showActivity = !state.isRemote && !state.isIncognito && state.generating && activity.isNotEmpty()
    val showStream = !state.isRemote && state.streamed.isNotEmpty()
    val retry = if (state.isRemote) state.remote.replyRetry else state.replyRetry.takeUnless { state.isIncognito }
    val replyError = if (state.isRemote) state.remote.replyError else state.replyError
    val retryPromptID = (if (state.isRemote) state.remote.retryPromptID else state.retryPromptID)
        .takeUnless { state.busy }.orEmpty()
    val canChangeModel = !state.isIncognito && !state.busy && if (state.isRemote) {
        state.remote.connected && state.remote.options.any { option ->
            (option.category == "model" || option.id == "model" || option.id == "provider")
                && option.choices.any { it.id != option.current }
        }
    } else true
    val showIssue = retry != null || replyError.isNotEmpty()
    val showWorking = state.busy && !hostDisconnected && retry == null
    val endIndex = runs.size + listOf(showActivity, showStream, showWorking, showIssue).count { it }
    val submitDraft = {
        if (draftKey != null && hasDraft && (canSendNow || canQueue)) {
            editor.saveEdits()
            followLatest = true
            if (canQueue) {
                model.queueFollowUp(draftKey, state.activeReplyID)
                editor.reconcile()
            } else model.send(draftKey)
        }
    }
    val viewportHeight by remember { derivedStateOf { list.layoutInfo.viewportSize.height } }
    val scroll = remember(list) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput && available.y > 0 && list.canScrollBackward) followLatest = false
                return Offset.Zero
            }

            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput && consumed.y < 0 && !list.canScrollForward) followLatest = true
                return Offset.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                if (consumed.y < 0 && !list.canScrollForward) followLatest = true
                return Velocity.Zero
            }
        }
    }
    val contentKey = messages.lastOrNull()?.text?.length ?: 0
    LaunchedEffect(followLatest, searchOpen, pinching, endIndex, state.streamed.length, state.reasoning.length,
        contentKey, viewportHeight, retry, replyError) {
        if (followLatest && !searchOpen && !pinching && endIndex > 0) list.scrollToItem(endIndex)
    }
    Scaffold(modifier.fillMaxHeight(), snackbarHost = { SnackbarHost(speechMessages) }, topBar = { Column {
        if (searchOpen) ChatSearchBar(searchQuery, onQueryChange = { searchQuery = it; searchIndex = 0 },
            selected = selectedIndex, resultCount = results?.hits?.size,
            onPrevious = { searchIndex = (selectedIndex + matches.size - 1) % matches.size },
            onNext = { searchIndex = (selectedIndex + 1) % matches.size }, onClose = closeSearch)
        else TopAppBar(title = {
            val titleAction = Modifier.clickable(
                role = Role.Button, onClickLabel = if (state.isRemote) "Open host settings" else "Choose provider and model",
                onClick = if (state.isRemote) onSettings else onProviders,
            )
            Row(titleAction.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (state.awake) AwakeIndicator()
                Column(Modifier.weight(1f, fill = false)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (state.isRemote) HostBattery(state.remote)
                        Text(state.activeTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    val contextLabel = if (state.isRemote) {
                        val agent = state.remote.options.firstOrNull { it.id == "agent" }?.displayValue.orEmpty()
                        listOf(agent, state.remote.workspaceLabel(chatWorkspace?.cwd.orEmpty()))
                            .filter(String::isNotBlank).joinToString(" · ")
                    } else listOf(state.currentAgentName, state.model).filter(String::isNotBlank).joinToString(" · ")
                        .ifBlank { if (state.hasUnavailableProvider) "Choose a provider" else "Choose a model" }
                    val subtitle = if (savedChat?.isArchived == true) "Archived · $contextLabel" else contextLabel
                    Text(subtitle,
                        style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Icon(Icons.Outlined.ArrowDropDown, null, Modifier.size(20.dp))
            }
        }, navigationIcon = {
            if (showBack) IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back to chats") }
        }, actions = {
            if (state.isRemote) WorkspaceButton(chatWorkspace, "Open chat workspace", onWorkspace)
            else if (!state.isIncognito) {
                IconButton(onClick = model::openTerminal) { Icon(Icons.Outlined.Terminal, "Open terminal") }
            }
            Box {
                IconButton(onClick = { showActions = true }) { Icon(Icons.Outlined.MoreVert, "Chat actions") }
                DropdownMenu(expanded = showActions, onDismissRequest = { showActions = false }) {
                    if (messages.isNotEmpty()) DropdownMenuItem(text = { Text("Find in chat") },
                        leadingIcon = { Icon(Icons.Outlined.Search, null) },
                        onClick = { showActions = false; followLatest = false; searchOpen = true })
                    if (messages.isNotEmpty() && !state.isIncognito) DropdownMenuItem(text = { Text("Export conversation") },
                        leadingIcon = { Icon(Icons.Outlined.Share, null) }, onClick = { showActions = false; exportOptions = true })
                    if (savedChat?.hasHistoryActions(state) == true) {
                        DropdownMenuItem(text = { Text("Organize chat") }, leadingIcon = { Icon(Icons.Outlined.Folder, null) },
                            onClick = { showActions = false; onManageChat(chatID) })
                    }
                    DropdownMenuItem(text = { Text("Keep screen awake") },
                        trailingIcon = { Checkbox(checked = state.awake, onCheckedChange = null) },
                        onClick = { showActions = false; model.command("awake", "enabled" to (!state.awake).toString()) })
                    if (draftKey != null && !state.isIncognito) DropdownMenuItem(text = { Text("Voice mode") },
                        leadingIcon = { Icon(Icons.Outlined.GraphicEq, null) },
                        trailingIcon = { Checkbox(checked = voiceMode, onCheckedChange = null) },
                        enabled = voiceMode || canSendNow,
                        onClick = {
                            showActions = false
                            if (voiceMode) exitVoiceMode() else enterVoiceMode()
                        })
                    if (draftKey != null && !state.isIncognito) DropdownMenuItem(text = { Text("Dictation options") },
                        leadingIcon = { Icon(Icons.Outlined.Mic, null) }, enabled = !dictating && !downloadingDictationModel,
                        onClick = { showActions = false; dictationOptions = DictationOptions.ChangeMode })
                    if (state.isIncognito) DropdownMenuItem(text = { Text("Close Incognito Chat") },
                        enabled = !state.busy, onClick = {
                            showActions = false
                            onBack()
                        })
                    else DropdownMenuItem(text = { Text("Settings") }, leadingIcon = { Icon(Icons.Outlined.Settings, null) },
                        onClick = { showActions = false; onSettings() })
                }
            }
        })
        if (!searchOpen && pinnedMessages.isNotEmpty()) {
            PinnedMessagesBar(pinnedMessages.size) { showPinnedMessages = true }
        }
    } }, bottomBar = { Column {
        if (playback.phase != ReplyPlaybackPhase.Idle) Surface(tonalElevation = 3.dp) {
            Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(when (playback.phase) {
                    ReplyPlaybackPhase.Preparing -> "Preparing audio…"
                    ReplyPlaybackPhase.Paused -> "Reading paused"
                    else -> "Reading aloud"
                }, Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
                    style = MaterialTheme.typography.labelLarge)
                when (playback.phase) {
                    ReplyPlaybackPhase.Reading -> IconButton(onClick = playback::pause) {
                        Icon(Icons.Outlined.Pause, "Pause reading")
                    }
                    ReplyPlaybackPhase.Paused -> IconButton(onClick = playback::resume) {
                        Icon(Icons.Outlined.PlayArrow, "Resume reading")
                    }
                    else -> Unit
                }
                IconButton(onClick = playback::stop) {
                    Icon(Icons.Outlined.Stop, "Stop reading")
                }
            }
        }
        if (searchOpen) Spacer(Modifier.windowInsetsBottomHeight(WindowInsets.ime.union(WindowInsets.navigationBars)))
        else Surface(tonalElevation = 3.dp) {
            Column(Modifier.imePadding().navigationBarsPadding().padding(horizontal = 12.dp, vertical = 8.dp)) {
                if (!state.isRemote && state.model.isEmpty()) TextButton(onClick = onProviders) {
                    Icon(Icons.Outlined.Settings, null)
                    Spacer(Modifier.width(8.dp))
                    Text(if (state.hasUnavailableProvider) "Choose another provider" else "Set up a provider")
                }
                if (hostDisconnected) RemoteConnectionBanner(state.remote, model)
                if (unconfirmedPrompt != null) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("Delivery unconfirmed", Modifier.weight(1f), style = MaterialTheme.typography.labelMedium)
                        TextButton(onClick = { reviewPromptID = unconfirmedPrompt.id }) { Text("Review message") }
                    }
                }
                if (voiceMode) Row(Modifier.fillMaxWidth().padding(start = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Outlined.GraphicEq, null, Modifier.size(20.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Voice mode", Modifier.weight(1f), style = MaterialTheme.typography.labelLarge)
                    TextButton(onClick = ::exitVoiceMode) { Text("Done") }
                }
                if (draft.followUps.isNotEmpty()) QueuedFollowUpsBar(draft.followUps.size, advancingFollowUps) { showFollowUps = true }
                if (draftKey != null) ComposerAttachments(draft.attachments) { item -> model.removeAttachment(draftKey, item) }
                if (downloadingDictationModel) Text("Preparing offline dictation…",
                    Modifier.padding(horizontal = 8.dp, vertical = 4.dp), style = MaterialTheme.typography.labelMedium)
                if (dictating) {
                    Text(if (dictation.phase == DictationPhase.Listening) "Listening…" else "Transcribing…",
                        Modifier.padding(horizontal = 8.dp, vertical = 4.dp), style = MaterialTheme.typography.labelMedium)
                    if (dictation.partialText.isNotEmpty()) Text(dictation.partialText,
                        Modifier.padding(horizontal = 8.dp, vertical = 4.dp), maxLines = 2, overflow = TextOverflow.Ellipsis,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (!state.isIncognito) {
                        AttachmentButton(state, model.importingAttachmentsFor != null, pickAttachments,
                            onWorkspace = chatWorkspace?.let { location -> { onWorkspace(location) } },
                            onSavedPrompts = if (composerReady) ({
                                keyboard?.hide()
                                showSavedPrompts = true
                            }) else null)
                    }
                    OutlinedTextField(
                        state = editor.field, modifier = Modifier.weight(1f).focusRequester(composerFocus)
                            .handleHardwareEnter(submitDraft, editor::insertNewLine),
                        placeholder = { Text("Message") }, lineLimits = TextFieldLineLimits.MultiLine(maxHeightInLines = 6),
                        shape = RoundedCornerShape(28.dp),
                        keyboardOptions = if (state.isIncognito) KeyboardOptions(autoCorrectEnabled = false) else KeyboardOptions.Default,
                        trailingIcon = if (state.isIncognito || (voiceMode && showVoiceAction)) null
                            else ({ DictationControl(dictation, beginDictation) }),
                        enabled = draftKey != null)
                    if (state.busy && canQueue && hasDraft) {
                        IconButton(onClick = { model.stopReply(draftKey) }) { Icon(Icons.Outlined.Stop, "Stop reply") }
                        FilledIconButton(onClick = submitDraft, modifier = Modifier.size(56.dp)
                            .semantics { contentDescription = "Queue follow-up" }) { Icon(Icons.Outlined.ScheduleSend, null) }
                    } else if (state.busy && !hostDisconnected) {
                        FilledIconButton(onClick = { model.stopReply(draftKey) },
                            modifier = Modifier.size(56.dp)) {
                            Icon(Icons.Outlined.Stop, "Stop reply")
                        }
                    } else if (showVoiceAction) {
                        FilledTonalIconButton(enabled = beginDictation != null, onClick = {
                            if (!voiceMode) enterVoiceMode()
                            beginDictation?.invoke()
                        }, modifier = Modifier.size(56.dp)) {
                            if (voiceMode) Icon(Icons.Outlined.Mic, "Speak")
                            else Icon(Icons.Outlined.GraphicEq, "Start voice mode")
                        }
                    } else FilledIconButton(onClick = submitDraft, enabled = canSendNow && hasDraft,
                        modifier = Modifier.size(56.dp)) { Icon(Icons.AutoMirrored.Outlined.Send, "Send message") }
                }
            }
        }
    } }) { padding ->
        Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
            if (messages.isEmpty() && !state.busy) Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                EmptyState(Icons.Outlined.AutoAwesome, "What’s on your mind?",
                    if (state.isIncognito) "This chat stays in memory. Tools and chat history are off."
                    else if (state.isRemote) "Your remote host runs the agent. You stay in control of tool approvals."
                    else "Ask a question, work through an idea, or start something new.")
            }
            CompositionLocalProvider(LocalMessageFontSize provides fontSize) {
                LazyColumn(Modifier.widthIn(max = 900.dp).fillMaxSize().nestedScroll(scroll).pinchToResizeFont(onZoom = {
                    pinching = true
                    fontSize = (fontSize * it).coerceIn(6f, 43f)
                }, onFinished = {
                    pinching = false
                    appearance.edit().putFloat("messageFontSize", fontSize).apply()
                }), state = list,
                    contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(20.dp)) {
                    items(runs, key = { it.first().id }) { run ->
                        if (run.first().isActivity) ToolActivity(run, onLongPress = { selectedMessage = it })
                        else MessageCard(run.first(), onActions = { selectedMessage = it },
                            searchHit = hit?.takeIf { it.messageID == run.first().id })
                    }
                    if (showActivity) item("activity") {
                        ToolActivity(activity)
                    }
                    if (showStream) item("stream") {
                        MessageCard(Message("stream", "assistant", state.streamed))
                    }
                    if (showWorking) item("working") { Row(verticalAlignment = Alignment.CenterVertically) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                        Text(if (state.isRemote) state.remote.status else state.status.ifEmpty { "Working…" },
                            Modifier.padding(start = 10.dp), style = MaterialTheme.typography.labelMedium)
                    } }
                    if (showIssue) item("reply-issue") {
                        ReplyIssue(retry, replyError,
                            onRetry = if (retryPromptID.isNotEmpty()) ({
                                followLatest = true
                                if (state.isRemote) model.command("remoteRetryFailedReply", "id" to retryPromptID,
                                    "hostID" to state.remote.hostID, "conversationID" to state.remote.conversationID)
                                else model.command("retryFailedReply", "id" to retryPromptID, "conversationID" to state.chatID)
                            }) else null,
                            onChangeModel = (if (state.isRemote) onSettings else onProviders).takeIf { canChangeModel })
                    }
                    // A fixed anchor keeps the bottom visible even when the last message is taller than the viewport.
                    item("latest") { Spacer(Modifier.height(1.dp)) }
                }
            }
            if (!searchOpen && !followLatest && list.canScrollForward) {
                val label = when {
                    retry != null -> "Show retry status"
                    replyError.isNotEmpty() -> "Show reply error"
                    else -> "Jump to latest"
                }
                FilledTonalButton(onClick = { followLatest = true },
                    modifier = Modifier.align(Alignment.BottomCenter).padding(8.dp)
                        .semantics { if (showIssue) liveRegion = LiveRegionMode.Polite }) {
                    Icon(if (replyError.isNotEmpty() && retry == null) Icons.Outlined.ErrorOutline
                        else Icons.Outlined.ArrowDownward, null, Modifier.size(18.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(label)
                }
            }
        }
    }
    if (exportOptions && !state.isIncognito && chatID.isNotEmpty()) ConversationExportSheet(local = !state.isRemote,
        archiveEnabled = !state.generating && state.chats.any { it.id == state.chatID },
        close = { exportOptions = false }, export = { format, saveToFiles ->
            model.conversationFiles.exportDocument(ChatTarget(chatID, state.remote.hostID), format, saveToFiles)
        },
    )
    if (showSavedPrompts && draftKey != null && !state.isIncognito) {
        SavedPromptsSheet(state.savedPrompts, state.remote.takeIf { state.isRemote }, model,
            canInsert = composerReady && !advancingFollowUps,
            onDismiss = { showSavedPrompts = false }, onInsert = { text ->
                if (model.state.value.draftKey == draftKey && !model.hasPendingSend) {
                    editor.appendPrompt(text)
                    focusComposer = true
                }
                showSavedPrompts = false
            })
    }
    if (draftKey != null && unconfirmedPrompt != null && unconfirmedPrompt.id == reviewPromptID) {
        val canRestore = !importingAttachments && draft.attachmentsWithPendingPrompt.size <= maxDraftAttachments
        AlertDialog(onDismissRequest = { reviewPromptID = null }, title = { Text("Delivery unconfirmed") }, text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Check the conversation before sending this message again.")
                if (unconfirmedPrompt.text.isNotBlank()) Text(unconfirmedPrompt.text, maxLines = 5, overflow = TextOverflow.Ellipsis)
                if (unconfirmedPrompt.attachments.isNotEmpty()) Text(unconfirmedPrompt.attachments.joinToString { it.name },
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (!importingAttachments && !canRestore) Text("Remove some attachments from the current draft to restore this message.")
            }
        }, confirmButton = {
            TextButton(enabled = canRestore, onClick = {
                editor.saveEdits()
                model.resolveHostPrompt(draftKey, unconfirmedPrompt.id, restore = true)
                editor.reconcile()
                reviewPromptID = null
                focusComposer = true
            }) { Text("Restore to draft") }
        }, dismissButton = {
            TextButton(onClick = { reviewPromptID = null }) { Text("Close") }
            TextButton(onClick = {
                model.resolveHostPrompt(draftKey, unconfirmedPrompt.id, restore = false)
                reviewPromptID = null
            }) { Text("Discard copy") }
        })
    }
    if (draftKey != null && showFollowUps && draft.followUps.isNotEmpty()) {
        QueuedFollowUpsSheet(draft.followUps, model.inFlightFollowUpID,
            canResume = canSendNow && !advancingFollowUps,
            canEdit = { !importingAttachments && draft.attachments.size + it.attachments.size <= maxDraftAttachments },
            onDismiss = { showFollowUps = false },
            onResume = {
                showFollowUps = false
                followLatest = true
                model.resumeFollowUps(draftKey)
            },
            onEdit = { item ->
                editor.saveEdits()
                model.removeFollowUp(draftKey, item, moveToDraft = true)
                editor.reconcile()
                showFollowUps = false
                focusComposer = true
            },
            onRemove = { item -> model.removeFollowUp(draftKey, item, moveToDraft = false) },
        )
    }
    if (showPinnedMessages && pinnedMessages.isNotEmpty()) {
        PinnedMessagesSheet(state, pinnedMessages, model, onDismiss = { showPinnedMessages = false }) { message ->
            val row = runs.indexOfFirst { run -> run.any { it.id == message.id } }
            if (row >= 0) {
                followLatest = false
                showPinnedMessages = false
                scrollScope.launch { list.scrollToItem(row) }
            }
        }
    }
    selectedMessage?.let { selected ->
        val index = messages.indexOfFirst { it.id == selected.id }
        val message = messages.getOrNull(index) ?: selected
        val retryPrompt = when {
            index < 0 -> null
            message.role == "user" -> message
            message.role == "assistant" -> messages.subList(0, index).lastOrNull { it.role == "user" }
            else -> null
        }
        MessageActions(message, retryPrompt, state, model, onReadAloud = {
            dictation.cancel()
            playback.start(speechMarkdown.toMarkdown(message.text).toString())
        }, onQuote = if (index >= 0 && draftKey != null && message.role == "assistant" && message.text.isNotBlank()) ({
            dictation.cancel()
            if (searchOpen) closeSearch()
            editor.prependQuote(message.text)
            focusComposer = true
        }) else null, onDismiss = { selectedMessage = null })
    }
}

@Composable private fun ToolActivity(messages: List<Message>, onLongPress: ((Message) -> Unit)? = null) {
    var expanded by rememberSaveable(messages.first().id) { mutableStateOf(false) }
    val failed = messages.count { it.toolFailed }
    val running = messages.count { it.status.lowercase() in listOf("running", "pending", "in_progress") }
    Column(Modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button) { expanded = !expanded }
                .semantics { stateDescription = if (expanded) "Expanded" else "Collapsed" },
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text("Activity · ${messages.size} updates", Modifier.weight(1f), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (failed > 0) Text("· $failed failed", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.error)
            if (running > 0) CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
            Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (expanded) messages.forEach { message -> key(message.id) {
            if (message.role == "tool") ToolActivityRow(message, onLongPress)
            else MessageCard(message, onLongPress)
        } }
    }
}

@Composable private fun ToolActivityRow(message: Message, onLongPress: ((Message) -> Unit)?) {
    val context = LocalContext.current
    var expanded by rememberSaveable(message.id) { mutableStateOf(false) }
    val title = remember(message.text) { message.text.lineSequence().firstOrNull { it.isNotBlank() }?.take(180) ?: "Tool" }
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .combinedClickable(role = Role.Button, onClick = { expanded = !expanded }, onLongClick = onLongPress?.let { { it(message) } })
            .semantics { stateDescription = if (expanded) "Expanded" else "Collapsed" },
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (message.toolFailed) Icon(Icons.Outlined.ErrorOutline, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.error)
            Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis,
                color = if (message.toolFailed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface)
            if (message.status.isNotBlank()) Text(message.status, style = MaterialTheme.typography.labelSmall,
                color = if (message.toolFailed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
            Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (expanded) Surface(color = MaterialTheme.colorScheme.surfaceContainerLow, shape = RoundedCornerShape(12.dp)) {
            Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                MessageAttachments(message.attachments)
                Markdown(message.text, onLongPress = onLongPress?.let { { it(message) } })
                TextButton(onClick = { copyText(context, message.text) }) {
                    Icon(Icons.Outlined.ContentCopy, null, Modifier.size(16.dp))
                    Spacer(Modifier.width(8.dp)); Text("Copy tool details")
                }
            }
        }
    }
}

@Composable private fun MessageCard(
    message: Message, onActions: ((Message) -> Unit)? = null, searchHit: ChatSearchHit? = null,
) {
    val openActions = onActions?.let { { it(message) } }
    if (message.role == "user") {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            if (message.isPinned) Icon(Icons.Outlined.PushPin, "Pinned", Modifier.padding(top = 16.dp).size(18.dp))
            if (openActions != null) MessageActionButton("Prompt actions", openActions)
            Surface(Modifier.weight(1f, fill = false), color = MaterialTheme.colorScheme.secondaryContainer,
                shape = RoundedCornerShape(24.dp, 24.dp, 4.dp, 24.dp)) {
                Column(Modifier.padding(16.dp)) {
                    MessageAttachments(message.attachments)
                    Markdown(message.text, onLongPress = openActions,
                        colorOverride = MaterialTheme.colorScheme.onSecondaryContainer, searchHit = searchHit)
                }
            }
        }
    } else {
        val reasoning = message.role == "thought"
        var expanded by remember(message.id) { mutableStateOf(!reasoning) }
        Column(Modifier.fillMaxWidth()) {
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                val label = when {
                    reasoning -> "Reasoning"
                    message.isPartialReply -> "Partial reply"
                    else -> "PocketMai"
                }
                Text(label, Modifier.weight(1f),
                    style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                if (message.isPinned) Icon(Icons.Outlined.PushPin, "Pinned", Modifier.size(18.dp))
                if (reasoning) TextButton(onClick = { expanded = !expanded }) { Text(if (expanded) "Hide" else "Show") }
                if (openActions != null) {
                    val label = when (message.role) {
                        "assistant" -> "Reply actions"
                        "thought" -> "Reasoning actions"
                        else -> "Message actions"
                    }
                    MessageActionButton(label, openActions)
                }
            }
            if (expanded) {
                MessageAttachments(message.attachments)
                Markdown(message.text, onLongPress = openActions, searchHit = searchHit)
            }
        }
    }
}

@Composable private fun MessageActionButton(label: String, onClick: () -> Unit) {
    IconButton(onClick, modifier = Modifier.size(48.dp)) {
        Icon(Icons.Outlined.MoreVert, label, tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable private fun NewChatSheet(state: AppState, model: MaiViewModel,
    onDismiss: () -> Unit, onStart: (String) -> Unit, onIncognito: () -> Unit, onManageAgents: () -> Unit) {
    val remote = state.isRemote
    val location = if (remote) state.remote.workspaceLabel() else "On this device"
    val canStart = if (remote) !state.remote.busy && !state.remote.discovering else !state.generating
    val canStartIncognito = !state.generating && !state.remote.busy
    val host = state.remote
    fun loadHostAgents() = model.command("remoteNewChatAgents", "hostID" to host.hostID, "cwd" to host.folder)
    LaunchedEffect(host.hostID, host.folder, host.discovering) {
        if (remote && !host.discovering) loadHostAgents()
    }
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 16.dp)) {
            item {
                Text("New chat", Modifier.padding(horizontal = 24.dp, vertical = 8.dp), style = MaterialTheme.typography.titleLarge)
                ListItem(headlineContent = { Text("Regular chat") }, supportingContent = { Text(location) },
                    leadingContent = { Icon(Icons.AutoMirrored.Outlined.Chat, null) },
                    modifier = Modifier.clickable(enabled = canStart, role = Role.Button) { onStart("") })
                ListItem(headlineContent = { Text("Incognito chat") },
                    supportingContent = { Text("Runs on this device without saving chat history") },
                    leadingContent = { Icon(Icons.Outlined.Lock, null) },
                    modifier = Modifier.clickable(enabled = canStartIncognito, role = Role.Button, onClick = onIncognito))
            }
            if (remote) {
                if (host.loadingNewChatAgents) item {
                    LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 24.dp))
                }
                if (host.newChatAgentsError.isNotEmpty()) item {
                    ListItem(headlineContent = { Text("Couldn’t load host agents") },
                        supportingContent = { Text(host.newChatAgentsError, maxLines = 3, overflow = TextOverflow.Ellipsis) },
                        trailingContent = { TextButton(onClick = ::loadHostAgents) { Text("Retry") } })
                }
                if (host.newChatAgents.isNotEmpty()) item { HorizontalDivider(); SectionLabel("Host agents") }
                items(host.newChatAgents, key = { it.id }) { agent ->
                    ListItem(headlineContent = { Text(agent.name) }, supportingContent = {
                        if (agent.detail.isNotBlank()) Text(agent.detail, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }, leadingContent = { Icon(Icons.Outlined.PersonOutline, null) },
                        modifier = Modifier.clickable(enabled = canStart, role = Role.Button) { onStart(agent.id) })
                }
            } else {
                if (state.agentProfiles.isNotEmpty()) item { HorizontalDivider(); SectionLabel("Agents") }
                items(state.agentProfiles, key = { it.id }) { profile ->
                    ListItem(headlineContent = { Text(profile.name) }, supportingContent = { Text(profile.summary(state)) },
                        leadingContent = { Icon(Icons.Outlined.PersonOutline, null) },
                        modifier = Modifier.clickable(enabled = canStart && profile.available(state), role = Role.Button) { onStart(profile.id) })
                }
                item {
                    ListItem(headlineContent = { Text("Manage agents") }, leadingContent = { Icon(Icons.Outlined.Tune, null) },
                        modifier = Modifier.clickable(role = Role.Button, onClick = onManageAgents))
                }
            }
        }
    }
}

@Composable private fun HostsSheet(state: AppState, model: MaiViewModel, onDismiss: () -> Unit, onAdd: () -> Unit,
    onSelect: (String) -> Unit) {
    var renaming by remember { mutableStateOf<Host?>(null) }
    var removing by remember { mutableStateOf<Host?>(null) }
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 16.dp)) {
            item {
                Row(Modifier.fillMaxWidth().padding(horizontal = 24.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("Choose host", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                    TextButton(onClick = onAdd) { Text("Add host") }
                }
            }
            item { ListItem(headlineContent = { Text("On this device") },
                supportingContent = { Text("Local providers and chats") },
                leadingContent = { Icon(Icons.Outlined.PhoneAndroid, null) },
                trailingContent = if (!state.isRemote) ({ Icon(Icons.Outlined.Check, "Selected") }) else null,
                modifier = Modifier.clickable(role = Role.Button) { onSelect("") }) }
            val groups = listOf("Pinned" to state.remote.hosts.filter { it.pinned },
                "Connected" to state.remote.hosts.filter { !it.pinned && it.connected },
                "Saved hosts" to state.remote.hosts.filter { !it.pinned && !it.connected })
            groups.forEach { (name, hosts) -> if (hosts.isNotEmpty()) {
                item { SectionLabel(name) }
                items(hosts, key = { it.id }) { host ->
                    var menu by remember { mutableStateOf(false) }
                    ListItem(headlineContent = {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(host.name)
                            if (host.id == state.remote.hostID) HostBattery(state.remote)
                        }
                    }, supportingContent = {
                        Text(if (host.connected) "Connected" else host.address, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }, leadingContent = { Icon(if (host.pinned) Icons.Outlined.PushPin else Icons.Outlined.Dns, null,
                        tint = if (host.connected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant) },
                        modifier = Modifier.clickable(role = Role.Button) { onSelect(host.id) },
                        trailingContent = { Row(verticalAlignment = Alignment.CenterVertically) {
                            if (host.id == state.remote.hostID) Icon(Icons.Outlined.Check, "Selected")
                            Box {
                                IconButton(onClick = { menu = true }) { Icon(Icons.Outlined.MoreVert, "Options for ${host.name}") }
                                DropdownMenu(menu, { menu = false }) {
                                    DropdownMenuItem(text = { Text(if (host.pinned) "Unpin" else "Pin to top") }, onClick = { menu = false; model.command("pinHost", "id" to host.id) })
                                    DropdownMenuItem(text = { Text("Rename") }, onClick = { menu = false; renaming = host })
                                    DropdownMenuItem(text = { Text("Reconnect") }, onClick = { menu = false; model.command("host", "id" to host.id) })
                                    if (host.connected) DropdownMenuItem(text = { Text("Disconnect") }, onClick = { menu = false; model.command("disconnect") })
                                    DropdownMenuItem(text = { Text("Remove host") }, onClick = { menu = false; removing = host })
                                }
                            }
                        } })
                }
            } }
            if (state.remote.busy || state.remote.discovering) item {
                Row(Modifier.padding(20.dp), verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                    Text(state.remote.status, Modifier.weight(1f).padding(horizontal = 12.dp))
                    TextButton(onClick = { model.command("disconnect") }) { Text("Cancel") }
                }
            }
        }
    }
    renaming?.let { host ->
        var name by remember(host.id) { mutableStateOf(host.name) }
        AlertDialog(onDismissRequest = { renaming = null }, title = { Text("Rename host") },
            text = { OutlinedTextField(name, { name = it }, label = { Text("Host name") }, singleLine = true) },
            confirmButton = { TextButton(onClick = { model.command("renameHost", "id" to host.id, "name" to name); renaming = null }, enabled = name.isNotBlank()) { Text("Save") } },
            dismissButton = { TextButton(onClick = { renaming = null }) { Text("Cancel") } })
    }
    removing?.let { host -> AlertDialog(onDismissRequest = { removing = null }, title = { Text("Remove ${host.name}?") },
        text = { Text("This removes its saved connection and cached chats from this device.") },
        confirmButton = { TextButton(onClick = {
            model.command("removeHost", "id" to host.id)
            removing = null
            if (host.id == state.remote.hostID) onSelect("")
        }) { Text("Remove") } },
        dismissButton = { TextButton(onClick = { removing = null }) { Text("Cancel") } }) }
}

@Composable private fun AddHostSheet(initial: String, busy: Boolean, onDismiss: () -> Unit, onPair: (String, String) -> Unit) {
    val context = LocalContext.current
    var invitation by rememberSaveable { mutableStateOf(initial) }
    var name by rememberSaveable { mutableStateOf("") }
    var scanning by remember { mutableStateOf(false) }
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Text("Connect a remote host", style = MaterialTheme.typography.headlineSmall)
            Text("Scan the QR code or paste the connection link, then approve this device on the host.")
            OutlinedButton(onClick = { scanning = true }, modifier = Modifier.fillMaxWidth()) {
                Icon(Icons.Outlined.QrCodeScanner, null); Spacer(Modifier.width(8.dp)); Text("Scan host QR code")
            }
            OutlinedTextField(invitation, { invitation = it }, label = { Text("Connection link") },
                minLines = 2, maxLines = 5, modifier = Modifier.fillMaxWidth(), trailingIcon = {
                    IconButton(onClick = {
                        val clip = (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip
                        invitation = clip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty()
                    }) { Icon(Icons.Outlined.ContentPaste, "Paste link") }
                })
            OutlinedTextField(name, { name = it }, label = { Text("Host name (optional)") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            Button(onClick = { onPair(invitation, name) }, enabled = invitation.trim().startsWith("pmai-acp://connect/") && !busy,
                modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text("Pair host") }
            Text("Run /remote serve --protocol forwiroh in pmai or opencode pair --remote in your terminal.",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
    if (scanning) ScanHostQr(onClose = { scanning = false }, onResult = { value ->
        invitation = value; scanning = false
    })
}

@Composable private fun SettingsScreen(
    state: AppState, model: MaiViewModel, theme: String, onTheme: (String) -> Unit, onProviders: () -> Unit,
    onConversationFiles: () -> Unit, onBack: (() -> Unit)? = null, initialSection: String? = null,
) {
    var section by rememberSaveable { mutableStateOf(initialSection ?: if (state.isRemote) "Host" else "General") }
    LaunchedEffect(initialSection) {
        if (initialSection != null) section = initialSection
    }
    var editingPrompt by remember { mutableStateOf<Prompt?>(null) }
    var addingPrompt by remember { mutableStateOf(false) }
    val sections = if (state.isRemote) listOf("Host", "Tools", "App") else listOf("General", "Agents", "Tools", "MCP", "Skills", "Pebble")
    Scaffold(topBar = { Column {
        TopAppBar(title = { Text(if (state.isRemote) "Remote chat settings" else "Settings") }, navigationIcon = {
            if (onBack != null) IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back to chat") }
        })
        SecondaryScrollableTabRow(selectedTabIndex = sections.indexOf(section).coerceAtLeast(0), edgePadding = 12.dp) {
            sections.forEach { name -> Tab(selected = name == section, onClick = { section = name }, text = { Text(name) }) }
        }
    } }) { padding ->
        if (state.isRemote && section != "App") {
            RemoteChatSettings(state.remote, tools = section == "Tools", model = model, modifier = Modifier.padding(padding))
            return@Scaffold
        }
        if (section == "Pebble") {
            PebbleSettings(state.pebble, model, Modifier.padding(padding))
            return@Scaffold
        }
        if (section == "Agents") {
            AgentProfilesSettings(state, model, Modifier.padding(padding))
            return@Scaffold
        }
        if (!state.isRemote && section != "General") {
            AgentSettings(state, model, section, Modifier.padding(padding))
            return@Scaffold
        }
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            if (!state.isRemote) item {
                ListItem(headlineContent = { Text("Providers & models") },
                    supportingContent = { Text(state.model.ifBlank { "Set up a provider or choose a model" }) },
                    leadingContent = { Icon(Icons.Outlined.Tune, null) },
                    trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) },
                    modifier = Modifier.clickable(onClick = onProviders))
                ListItem(headlineContent = { Text("Conversation files") },
                    supportingContent = { Text("Import and share local conversations") },
                    leadingContent = { Icon(Icons.Outlined.FolderOpen, null) },
                    trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) },
                    modifier = Modifier.clickable(onClick = onConversationFiles))
            }
            item { SpeechLanguageSettings() }
            item { ChatNotificationSettings(model.chatNotifications); HorizontalDivider() }
            item { Text("Appearance", style = MaterialTheme.typography.titleMedium) }
            item { SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                listOf("system", "light", "dark").forEachIndexed { index, item ->
                    SegmentedButton(selected = theme == item, onClick = { onTheme(item) }, shape = SegmentedButtonDefaults.itemShape(index, 3)) { Text(item.replaceFirstChar { it.uppercase() }) }
                }
            } }
            if (!state.isRemote) item { HorizontalDivider(); Spacer(Modifier.height(16.dp)); Row(verticalAlignment = Alignment.CenterVertically) {
                Text("System prompts", style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                IconButton(onClick = { addingPrompt = true }, enabled = !state.generating) { Icon(Icons.Outlined.Add, "Add prompt") }
            } }
            if (!state.isRemote) items(state.prompts, key = { it.id }) { prompt ->
                ListItem(headlineContent = { Text(prompt.name) }, supportingContent = { Text(prompt.text, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                    leadingContent = { RadioButton(selected = prompt.id == state.selectedPromptID, onClick = null) },
                    trailingContent = { IconButton(onClick = { editingPrompt = prompt }, enabled = !state.generating) { Icon(Icons.Outlined.Edit, "Edit prompt") } },
                    modifier = Modifier.clickable(enabled = !state.generating) { model.command("selectPrompt", "id" to prompt.id) })
            }
            item { Text("PocketMai · Kotlin + MaiCore", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(vertical = 24.dp)) }
        }
    }
    if (addingPrompt || editingPrompt != null) {
        var name by remember(editingPrompt?.id) { mutableStateOf(editingPrompt?.name.orEmpty()) }
        var text by remember(editingPrompt?.id) { mutableStateOf(editingPrompt?.text.orEmpty()) }
        ModalBottomSheet(onDismissRequest = { addingPrompt = false; editingPrompt = null }) {
            Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(if (addingPrompt) "New system prompt" else "Edit system prompt", style = MaterialTheme.typography.headlineSmall)
                OutlinedTextField(name, { name = it }, label = { Text("Name") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(text, { text = it }, label = { Text("Instructions") }, minLines = 5, maxLines = 12, modifier = Modifier.fillMaxWidth())
                Button(onClick = { model.command("prompt", "id" to editingPrompt?.id.orEmpty(), "name" to name, "text" to text); addingPrompt = false; editingPrompt = null },
                    enabled = name.isNotBlank(), modifier = Modifier.fillMaxWidth()) { Text("Save prompt") }
            }
        }
    }
}

@Composable internal fun EmptyState(icon: ImageVector, title: String, description: String) {
    Column(Modifier.widthIn(max = 420.dp).padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Surface(shape = RoundedCornerShape(28.dp), color = MaterialTheme.colorScheme.secondaryContainer) {
            Icon(icon, null, Modifier.padding(22.dp).size(36.dp), tint = MaterialTheme.colorScheme.onSecondaryContainer)
        }
        Text(title, style = MaterialTheme.typography.headlineSmall)
        Text(description, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}
@Composable internal fun SectionLabel(text: String) { Text(text, Modifier.padding(horizontal = 20.dp, vertical = 14.dp), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary) }
private fun dateGroup(timestamp: Long): String {
    val date = Instant.ofEpochMilli(timestamp).atZone(ZoneId.systemDefault()).toLocalDate()
    val today = LocalDate.now()
    return when { date == today -> "Today"; date == today.minusDays(1) -> "Yesterday"; date >= today.minusDays(7) -> "Previous 7 days"; else -> "Earlier" }
}
internal fun copyText(context: Context, text: String) {
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("PocketMai", text))
}
@Composable private fun HostBattery(remote: RemoteState) {
    if (!remote.connected || remote.batteryPercent !in 0..100) return
    val color = when {
        remote.pluggedIn -> androidx.compose.ui.graphics.Color(0xFF31B86A)
        remote.batteryPercent <= 15 -> MaterialTheme.colorScheme.error
        remote.batteryPercent <= 30 -> androidx.compose.ui.graphics.Color(0xFFFF9800)
        else -> MaterialTheme.colorScheme.onSurface
    }
    Icon(if (remote.pluggedIn) Icons.Outlined.BatteryChargingFull else Icons.Outlined.BatteryStd,
        if (remote.pluggedIn) "Host plugged in" else "Host on battery", Modifier.size(18.dp), tint = color)
    Text("${remote.batteryPercent}%", Modifier.padding(end = 4.dp), color = color, style = MaterialTheme.typography.labelSmall)
}

@Composable private fun AwakeIndicator() {
    val transition = rememberInfiniteTransition(label = "awake")
    val opacity by transition.animateFloat(initialValue = 0.35f, targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(1800), RepeatMode.Reverse), label = "breath")
    Box(Modifier.size(8.dp).alpha(opacity).background(MaterialTheme.colorScheme.primary, CircleShape)
        .semantics { contentDescription = "Keep awake enabled" })
}
