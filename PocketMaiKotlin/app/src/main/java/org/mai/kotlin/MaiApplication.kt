package org.mai.kotlin

import android.app.Application
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.io.File
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors

data class Message(
    val id: String, val role: String, val text: String, val status: String = "",
    val attachments: List<Attachment> = emptyList(), val remoteID: String = "", val isPartialReply: Boolean = false,
    val isPinned: Boolean = false,
)
data class ChatSummary(
    val id: String, val title: String, val subtitle: String, val updated: Long,
    val cwd: String = "", val folderID: String = "unfiled", val isPinned: Boolean = false,
    val isArchived: Boolean = false,
    val canManageRemotely: Boolean = false, val canOrganizeRemotely: Boolean = false,
)
data class ProviderInfo(val id: String, val name: String, val baseURL: String, val apiKey: String, val model: String,
    val kind: String = "openai")
data class SettingsUpdateReceipt(val id: String, val error: String) {
    companion object {
        fun decode(json: JSONObject?) = json?.let { SettingsUpdateReceipt(it.getString("id"), it.getString("error")) }
    }
}
data class ChatFolder(val id: String, val name: String)
data class ToolGroupInfo(val id: String, val name: String, val description: String, val enabled: Boolean, val tools: List<String>)
data class Prompt(val id: String, val name: String, val text: String)
data class ChatDeletion(val id: String, val target: ChatTarget)
data class WorktreeOpenReceipt(val id: String, val error: String, val created: Boolean)
data class Host(val id: String, val name: String, val address: String, val pinned: Boolean, val connected: Boolean)
data class HostChatAgent(val id: String, val name: String, val detail: String)
data class Folder(val cwd: String, val name: String)
data class ConsoleEntry(val id: String, val command: String, val output: String, val error: Boolean, val complete: Boolean)
data class RemoteFile(val path: String, val name: String, val directory: Boolean)
data class TerminalResult(val id: String = "", val output: String = "", val running: Boolean = false, val isError: Boolean = false)
data class AgentToolInfo(val name: String, val description: String, val enabled: Boolean)
data class SkillInfo(val name: String, val description: String, val body: String, val toolName: String, val enabled: Boolean)
data class McpInfo(val id: String, val name: String, val url: String, val enabled: Boolean, val hasToken: Boolean)
data class LocalApproval(val id: String, val name: String, val description: String, val arguments: String)
data class ReplyRetry(val attempt: Int, val limit: Int, val delaySeconds: Double, val error: String) {
    companion object {
        internal fun decode(json: JSONObject?) = json?.let {
            ReplyRetry(it.getInt("attempt"), it.getInt("limit"), it.getDouble("delaySeconds"), it.getString("error"))
        }
    }
}
data class AgentState(val question: JSONObject? = null, val enabled: Boolean = false, val loading: Boolean = false, val error: String = "",
    val tools: List<AgentToolInfo> = emptyList(), val servers: List<McpInfo> = emptyList(),
    val skills: List<SkillInfo> = emptyList(), val activity: List<Message> = emptyList(), val approvals: List<LocalApproval> = emptyList(), val groups: List<ToolGroupInfo> = emptyList(),
    val remindersWriteEnabled: Boolean = true)
data class RemotePromptDelivery(val id: String, val target: ChatTarget)

data class RemoteState(
    val batteryPercent: Int = -1, val pluggedIn: Boolean = false,
    val hostID: String = "", val folder: String = "", val conversationID: String = "",
    val backend: String = "acp",
    val connected: Boolean = false, val busy: Boolean = false, val discovering: Boolean = false, val status: String = "",
    val connectingConversation: Boolean = false, val reconnectScheduled: Boolean = false,
    val activeReplyID: String = "",
    val error: String = "", val hosts: List<Host> = emptyList(), val folders: List<Folder> = emptyList(),
    val replyError: String = "", val replyRetry: ReplyRetry? = null,
    val retryPromptID: String = "",
    val sessions: List<ChatSummary> = emptyList(), val messages: List<Message> = emptyList(),
    val permission: JSONObject? = null,
    val permissionID: String = "",
    val browserPath: String = ".", val downloadPath: String = "", val files: List<RemoteFile> = emptyList(),
    val options: List<RemoteChatOption> = emptyList(),
    val canRewind: Boolean = false,
    val canPinMessages: Boolean = false,
    val canInspectAgents: Boolean = false,
    val newChatAgents: List<HostChatAgent> = emptyList(),
    val loadingNewChatAgents: Boolean = false,
    val newChatAgentsError: String = "",
    val canReplayPrompt: Boolean = false,
    val canAttachImages: Boolean = false,
    val canOrganizeSessions: Boolean = false,
    val canForkWorktreeChat: Boolean = false,
    val workspaceLocation: RemoteWorkspaceLocation? = null,
    val browserRoot: String = "", val workspaceBusy: Boolean = false, val workspaceError: String = "",
    val changes: WorkspaceChangesState = WorkspaceChangesState(),
    val git: WorkspaceGitState = WorkspaceGitState(),
    val todos: WorkspaceTodosState = WorkspaceTodosState(),
    val writeEnabled: Boolean = false, val showHidden: Boolean = false, val hasMoreFiles: Boolean = false,
    val filePath: String = "", val previewPath: String = "", val previewText: String? = null,
    val terminalRunning: Boolean = false, val terminalHistory: List<String> = emptyList(),
    val terminalEntries: List<ConsoleEntry> = emptyList(),
    val terminal: TerminalResult = TerminalResult(),
    val completedReply: ChatReplyCompletion? = null,
    val deliveredPrompt: RemotePromptDelivery? = null,
)
data class AppState(
    val ready: Boolean = false, val awake: Boolean = false, val error: String = "", val baseURL: String = "",
    val apiKey: String = "", val model: String = "", val chatID: String = "",
    val incognito: Boolean = false,
    val title: String = "New chat", val generating: Boolean = false, val loadingModels: Boolean = false,
    val localReplyID: String = "",
    val privateReplyCompletionID: String = "",
    val hasDiscoveredModels: Boolean = false, val modelDiscoveryError: String = "",
    val streamed: String = "", val reasoning: String = "", val status: String = "",
    val replyError: String = "", val replyRetry: ReplyRetry? = null,
    val retryPromptID: String = "",
    val reasoningEffort: String = "automatic", val reasoningLevels: List<Pair<String, String>> = emptyList(),
    val thinkingBudget: String = "", val supportsBudget: Boolean = false, val budgetHint: String = "",
    val selectedPromptID: String = "", val models: List<String> = emptyList(),
    val prompts: List<Prompt> = emptyList(), val messages: List<Message> = emptyList(),
    val savedPrompts: List<Prompt> = emptyList(),
    val chats: List<ChatSummary> = emptyList(), val remote: RemoteState = RemoteState(),
    val agent: AgentState = AgentState(),
    val providers: List<ProviderInfo> = emptyList(), val selectedProviderID: String = "",
    val hasUnavailableProvider: Boolean = false,
    val providerUpdateReceipt: SettingsUpdateReceipt? = null,
    val agentSaveReceipt: SettingsUpdateReceipt? = null,
    val folders: List<ChatFolder> = emptyList(), val folderID: String = "all",
    val pebble: PebbleState = PebbleState(),
    val sendReceiptID: String = "", val sendAccepted: Boolean = false,
    val completedReply: ChatReplyCompletion? = null, val alertOpenReceipt: ChatAlertReceipt? = null,
    val worktreeOpenReceipt: WorktreeOpenReceipt? = null,
    val deletedChat: ChatDeletion? = null,
    val agentProfiles: List<AgentProfile> = emptyList(),
    val currentAgentName: String = "",
    val webXdcApps: List<XdcApp> = emptyList(),
    val webXdcUpdateReceipt: SettingsUpdateReceipt? = null,
    val webXdcHelloWorldPrompt: String = "",
) {
    val isRemote get() = remote.hostID.isNotEmpty()
    val isIncognito get() = incognito && !isRemote
    val busy get() = if (isRemote) remote.busy else generating || loadingModels
    val activeMessages get() = if (isRemote) remote.messages else messages
    val activeReplyID get() = if (isRemote) remote.activeReplyID else localReplyID
    val replyCompletion get() = if (isRemote) remote.completedReply else completedReply
    val activeTitle get() = when {
        isRemote -> remote.sessions.firstOrNull { it.id == remote.conversationID }?.title ?: "Remote chat"
        isIncognito -> "Incognito Chat"
        else -> title
    }

    companion object {
        fun decode(j: JSONObject): AppState {
            val r = j.optJSONObject("remote") ?: JSONObject()
            val a = j.optJSONObject("agent") ?: JSONObject()
            val terminal = r.optJSONObject("terminal") ?: JSONObject()
            val organization = j.optJSONObject("organization") ?: JSONObject()
            val receipt = j.optJSONObject("sendReceipt")
            fun messages(a: JSONArray?) = a.objects().map {
                Message(it.getString("id"), it.getString("role"), it.getString("text"), it.optString("status"),
                    it.optJSONArray("attachments").objects().map { attachment -> Attachment(attachment.optString("path"), attachment.getString("name"), attachment.getString("mime")) },
                    it.optString("remoteID"), it.optBoolean("partialReply"), it.optBoolean("pinned"))
            }
            return AppState(
                ready = j.optBoolean("ready"), awake = j.optBoolean("awake"), error = j.optString("error"),
                providerUpdateReceipt = SettingsUpdateReceipt.decode(j.optJSONObject("providerUpdateReceipt")),
                agentSaveReceipt = SettingsUpdateReceipt.decode(j.optJSONObject("agentSaveReceipt")),
                hasUnavailableProvider = j.optBoolean("hasUnavailableProvider"),
                pebble = PebbleState.decode(j.optJSONObject("pebble")),
                sendReceiptID = receipt?.optString("id").orEmpty(), sendAccepted = receipt?.optBoolean("accepted") == true,
                completedReply = ChatReplyCompletion.decode(j.optJSONObject("completedReply")),
                alertOpenReceipt = j.optJSONObject("alertOpenReceipt")?.let { ChatAlertReceipt(it.getString("id"), it.getBoolean("opened")) },
                worktreeOpenReceipt = j.optJSONObject("worktreeOpenReceipt")?.let {
                    WorktreeOpenReceipt(it.getString("id"), it.getString("error"), it.optBoolean("created"))
                },
                deletedChat = j.optJSONObject("deletedChat")?.let { deletion ->
                    ChatTarget.parse(deletion.getString("chatID"), deletion.getString("hostID"))
                        ?.let { ChatDeletion(deletion.getString("id"), it) }
                },
                agentProfiles = j.optJSONArray("agentProfiles").objects().map(AgentProfile::decode),
                currentAgentName = j.optString("currentAgentName"),
                webXdcApps = j.optJSONArray("webXdcApps").objects().map {
                    XdcApp(it.getString("id"), it.getString("name"), it.optString("description"), it.getInt("revision"),
                        it.optJSONArray("revisions").objects().map { revision ->
                            XdcRevision(revision.getInt("number"), revision.optString("note"), revision.getDouble("date"))
                        })
                },
                webXdcUpdateReceipt = SettingsUpdateReceipt.decode(j.optJSONObject("webXdcUpdateReceipt")),
                webXdcHelloWorldPrompt = j.optString("webXdcHelloWorldPrompt"),
                baseURL = j.optString("baseURL"), apiKey = j.optString("apiKey"), model = j.optString("model"),
                chatID = j.optString("chatID"), title = j.optString("title", "New chat"),
                incognito = j.optBoolean("incognito"),
                generating = j.optBoolean("isGenerating"), loadingModels = j.optBoolean("isLoadingModels"),
                localReplyID = j.optString("activeReplyID"),
                privateReplyCompletionID = j.optString("privateReplyCompletionID"),
                hasDiscoveredModels = j.optBoolean("hasDiscoveredModels"), modelDiscoveryError = j.optString("modelDiscoveryError"),
                streamed = j.optString("streamedText"), reasoning = j.optString("streamedReasoning"),
                replyError = j.optString("replyError"), replyRetry = ReplyRetry.decode(j.optJSONObject("replyRetry")),
                retryPromptID = j.optString("retryPromptID"),
                status = j.optString("status"), selectedPromptID = j.optString("selectedPromptID"),
                reasoningEffort = j.optString("reasoningEffort", "automatic"),
                reasoningLevels = j.optJSONArray("reasoningLevels").objects().map { it.getString("id") to it.getString("name") },
                thinkingBudget = j.optString("thinkingBudget"), supportsBudget = j.optBoolean("supportsBudget"),
                budgetHint = j.optString("budgetHint"),
                models = j.optJSONArray("models").objects().map { it.getString("id") },
                prompts = j.optJSONArray("prompts").objects().map { Prompt(it.getString("id"), it.getString("name"), it.getString("text")) },
                savedPrompts = j.optJSONArray("savedPrompts").objects().map {
                    Prompt(it.getString("id"), it.getString("name"), it.getString("text"))
                },
                messages = messages(j.optJSONArray("messages")),
                chats = j.optJSONArray("chats").objects().map {
                    ChatSummary(it.getString("id"), it.getString("title"), it.optString("model"),
                        (it.optDouble("updatedAt") * 1000).toLong(), folderID = it.optString("folderID", "unfiled"),
                        isPinned = it.optBoolean("pinned"), isArchived = it.optBoolean("archived"))
                },
                remote = RemoteState(
                    batteryPercent = r.optInt("batteryPercent", -1), pluggedIn = r.optBoolean("pluggedIn"),
                    hostID = r.optString("selectedHostID"), folder = r.optString("selectedFolder"), conversationID = r.optString("conversationID"),
                    backend = r.optString("selectedBackend", "acp"),
                    connected = r.optBoolean("connected"), busy = r.optBoolean("busy"), discovering = r.optBoolean("discovering"),
                    connectingConversation = r.optBoolean("connectingConversation"), reconnectScheduled = r.optBoolean("reconnectScheduled"),
                    status = r.optString("status"), error = r.optString("error"),
                    activeReplyID = r.optString("activeReplyID"),
                    replyError = r.optString("replyError"), replyRetry = ReplyRetry.decode(r.optJSONObject("replyRetry")),
                    retryPromptID = r.optString("retryPromptID"),
                    hosts = r.optJSONArray("hosts").objects().map { Host(it.getString("id"), it.getString("name"), it.getString("address"), it.getBoolean("pinned"), it.getBoolean("connected")) },
                    folders = r.optJSONArray("folders").objects().map { Folder(it.getString("cwd"), it.getString("name")) },
                    sessions = r.optJSONArray("sessions").objects().map {
                        ChatSummary(it.getString("id"), it.getString("title"), it.getString("cwd"),
                            (it.optDouble("updatedAt") * 1000).toLong(), cwd = it.getString("cwd"),
                            isPinned = it.optBoolean("pinned"), isArchived = it.optBoolean("archived"),
                            canManageRemotely = it.optBoolean("canManage"), canOrganizeRemotely = it.optBoolean("canOrganize"))
                    },
                    messages = messages(r.optJSONArray("messages")), permission = r.optJSONObject("permission"),
                    permissionID = r.optString("permissionID"),
                    browserPath = r.optString("browserPath", "."), downloadPath = r.optString("downloadPath"),
                    files = r.optJSONArray("files").objects().map { RemoteFile(it.getString("path"), it.getString("name"), it.getBoolean("directory")) },
                    options = r.optJSONArray("options").objects().map(RemoteChatOption::decode),
                    canRewind = r.optBoolean("canRewind"),
                    canPinMessages = r.optBoolean("canPinMessages"),
                    canInspectAgents = r.optBoolean("canInspectAgents"),
                    newChatAgents = r.optJSONArray("newChatAgents").objects().map {
                        HostChatAgent(it.getString("id"), it.getString("name"), it.optString("detail"))
                    },
                    loadingNewChatAgents = r.optBoolean("loadingNewChatAgents"),
                    newChatAgentsError = r.optString("newChatAgentsError"),
                    canReplayPrompt = r.optBoolean("canReplayPrompt"),
                    canAttachImages = r.optBoolean("canAttachImages"),
                    canOrganizeSessions = r.optBoolean("canOrganizeSessions"),
                    canForkWorktreeChat = r.optBoolean("canForkWorktreeChat"),
                    completedReply = ChatReplyCompletion.decode(r.optJSONObject("completedReply")),
                    deliveredPrompt = r.optJSONObject("deliveredPrompt")?.let { receipt ->
                        ChatTarget.parse(receipt.optString("chatID"), receipt.optString("hostID"))
                            ?.let { RemotePromptDelivery(receipt.optString("id"), it) }
                    },
                    browserRoot = r.optString("browserRoot"), workspaceBusy = r.optBoolean("workspaceBusy"),
                    workspaceLocation = r.optString("workspaceHostID").takeIf(String::isNotEmpty)?.let { hostID ->
                        RemoteWorkspaceLocation(hostID, r.optString("workspaceCwd"), r.optString("workspaceChatID"))
                    },
                    changes = WorkspaceChangesState.decode(r.optJSONObject("workspaceChanges")),
                    git = WorkspaceGitState.decode(r.optJSONObject("workspaceGit")),
                    todos = WorkspaceTodosState.decode(r.optJSONObject("workspaceTodos")),
                    workspaceError = r.optString("workspaceError"), writeEnabled = r.optBoolean("writeEnabled"),
                    showHidden = r.optBoolean("showHidden"), hasMoreFiles = r.optBoolean("hasMoreFiles"),
                    filePath = r.optString("filePath"), previewPath = r.optString("previewPath"),
                    previewText = if (r.isNull("previewText")) null else r.optString("previewText"),
                    terminalRunning = r.optBoolean("terminalRunning"),
                    terminalHistory = r.optJSONArray("terminalHistory")?.let { values -> (0 until values.length()).map { values.getString(it) } } ?: emptyList(),
                    terminalEntries = r.optJSONArray("terminalEntries").objects().map {
                        ConsoleEntry(it.getString("id"), it.getString("command"), it.getString("output"), it.getBoolean("isError"), it.getBoolean("isComplete"))
                    },
                    terminal = TerminalResult(terminal.optString("id"), terminal.optString("output"),
                        terminal.optBoolean("running"), terminal.optBoolean("isError")),
                ),
                agent = AgentState(question = a.optJSONObject("question"), enabled = a.optBoolean("enabled"), loading = a.optBoolean("loading"), error = a.optString("error"),
                    remindersWriteEnabled = a.optBoolean("remindersWriteEnabled", true),
                    tools = a.optJSONArray("tools").objects().map { AgentToolInfo(it.getString("name"), it.getString("description"), it.getBoolean("enabled")) },
                    servers = a.optJSONArray("servers").objects().map { McpInfo(it.getString("id"), it.getString("name"), it.getString("url"), it.getBoolean("enabled"), it.getBoolean("hasToken")) },
                    skills = a.optJSONArray("skills").objects().map { SkillInfo(it.getString("name"), it.getString("description"), it.getString("body"), it.getString("toolName"), it.getBoolean("enabled")) },
                    activity = a.optJSONArray("activity").objects().map { Message(it.getString("id"), "tool", it.getString("name") + "\n" + it.getString("text"), it.getString("state")) },
                    approvals = a.optJSONArray("approvals").objects().map { LocalApproval(it.getString("id"), it.getString("name"), it.getString("description"), it.getString("arguments")) },
                    groups = a.optJSONArray("groups").objects().map { group -> ToolGroupInfo(group.getString("id"), group.getString("name"), group.getString("description"), group.getBoolean("enabled"),
                        group.getJSONArray("tools").let { names -> (0 until names.length()).map { names.getString(it) } }) }),
                providers = j.optJSONArray("providers").objects().map { ProviderInfo(it.getString("id"), it.getString("name"),
                    it.getString("baseURL"), it.getString("apiKey"), it.getString("model"), it.optString("kind", "openai")) },
                selectedProviderID = j.optString("selectedProviderID"), folderID = organization.optString("selected", "all"),
                folders = organization.optJSONArray("folders").objects().map { ChatFolder(it.getString("id"), it.getString("name")) },
            )
        }
    }
}

internal fun JSONArray?.objects(): List<JSONObject> =
    if (this == null) emptyList() else (0 until length()).map { getJSONObject(it) }

class MaiApplication : Application() {
    val repository: MaiRepository by lazy { MaiRepository(this) }
    override fun onCreate() {
        super.onCreate()
        ReminderNotifications.start(this)
    }
}

/** Process-owned: rotating an Activity never loses or restarts a Swift request. */
class MaiRepository(application: Application) {
    private val mutableState = MutableStateFlow(AppState())
    val state = mutableState.asStateFlow()
    private val main = Handler(Looper.getMainLooper())
    private val snapshots = Executors.newSingleThreadExecutor()
    internal val drafts = ChatDrafts(application)
    internal val chatNotifications = ChatNotifications(application)
    private data class PendingSend(val id: String, val key: String, val attachments: List<Attachment>, val queued: Boolean = false)
    private data class FollowUpWait(val key: String, val replyID: String)
    private var pending by mutableStateOf<PendingSend?>(null)
    private var waitForReply by mutableStateOf<FollowUpWait?>(null)
    internal val advancingFollowUpsKey get() = waitForReply?.key
    internal val inFlightFollowUpID get() = pending?.takeIf { it.queued }?.id
    internal val hasPendingSend get() = pending != null
    internal val terminals = TerminalSessions(application) { action, fields -> execute(action, *fields) }
    init {
        try {
            System.loadLibrary("SwiftJava")
            System.loadLibrary("MaiKotlinBridge")
            val identity = ForwirohIdentity.load(application)
            MaiKotlinBridge.maiStart(application, application.filesDir.resolve("pocketmai").path, identity) { json ->
                snapshots.execute {
                    try {
                        val payload = JSONObject(json)
                        val incoming = AppState.decode(payload)
                        val previous = mutableState.value
                        val decoded = incoming.copy(
                            chats = incoming.chats.takeUnless { it == previous.chats } ?: previous.chats,
                            remote = incoming.remote.copy(
                                sessions = incoming.remote.sessions.takeUnless { it == previous.remote.sessions } ?: previous.remote.sessions
                            )
                        )
                        val shells = payload.optJSONArray("shells")
                        mutableState.value = decoded
                        main.post {
                            reconcileSend(decoded)
                            decoded.deletedChat?.takeUnless { it.id == previous.deletedChat?.id }?.let { deletion ->
                                val key = deletion.target.key
                                val attachments = drafts.state.value[key]?.referencedAttachments.orEmpty()
                                drafts.update(key) { ChatDraft() }
                                deleteUnusedAttachments(key, attachments)
                            }
                            if (decoded === state.value) advanceFollowUps(decoded)
                            previous.draftKey?.takeIf { it.isIncognitoDraft() && it != decoded.draftKey }
                                ?.let(drafts::leaveIncognito)
                            chatNotifications.receive(previous, decoded)
                            terminals.restore()
                            terminals.receive(shells)
                        }
                    }
                    catch (error: Exception) { mutableState.value = AppState(error = "Cannot read application state: ${error.localizedMessage}") }
                }
            }
        } catch (error: Exception) {
            mutableState.value = AppState(error = "Could not open saved data: ${error.localizedMessage}")
        } catch (error: UnsatisfiedLinkError) {
            mutableState.value = AppState(error = "Native library could not load: ${error.localizedMessage}")
        }
    }
    fun openTerminal() = terminals.open(state.value)

    private fun canSend(current: AppState): Boolean = current.ready && !current.busy && pending == null &&
        current.draftKey?.let { drafts.state.value[it]?.pendingHostPrompt } == null &&
        (if (current.isRemote) current.remote.connected else current.model.isNotBlank())

    private fun newSendID() = UUID.randomUUID().toString().uppercase(Locale.ROOT)

    fun send(key: String?) {
        val current = state.value
        if (key == null || key != current.draftKey || !canSend(current)) return
        reconcileSend(current)
        val draft = drafts.state.value[key] ?: return
        if (draft.text.isBlank() && draft.attachments.isEmpty()) return
        val id = newSendID()
        drafts.update(key) { currentDraft ->
            currentDraft.copy(submittedID = id,
                pendingHostPrompt = if (current.isRemote) PendingHostPrompt(id, draft.text, draft.attachments) else null)
        }
        dispatch(current, PendingSend(id, key, draft.attachments), draft.text)
    }

    internal fun queueFollowUp(key: String, replyID: String) {
        val current = state.value
        if (key != current.draftKey || replyID.isBlank() || hasPendingSend) return
        val draft = drafts.state.value[key] ?: return
        if (draft.text.isBlank() && draft.attachments.isEmpty()) return
        val item = QueuedFollowUp(newSendID(), draft.text, draft.attachments)
        drafts.update(key) { it.copy(text = "", attachments = emptyList(), submittedID = null, followUps = it.followUps + item) }
        if (draft.followUps.isEmpty()) {
            waitForReply = FollowUpWait(key, replyID)
            advanceFollowUps(current)
        }
    }

    internal fun resumeFollowUps(key: String) {
        val current = state.value
        if (key == current.draftKey && canSend(current)) sendNextFollowUp(key, current)
    }

    private fun advanceFollowUps(current: AppState) {
        val waiting = waitForReply ?: return
        if (waiting.key != current.draftKey) {
            waitForReply = null
            return
        }
        if (current.busy || pending != null) return
        waitForReply = null
        val completion = current.replyCompletion
        val completed = if (current.isIncognito) current.privateReplyCompletionID == waiting.replyID
            else completion?.id == waiting.replyID && completion.target.key == waiting.key
        if (canSend(current) && completed) {
            sendNextFollowUp(waiting.key, current)
        }
    }

    private fun sendNextFollowUp(key: String, current: AppState) {
        val first = drafts.state.value[key]?.followUps?.firstOrNull() ?: return
        // After a process interruption an unconfirmed submission can be reviewed
        // in the draft. Sending it automatically could duplicate it on the host.
        if (first.submitted) return
        drafts.update(key) {
            it.copy(followUps = listOf(first.copy(submitted = true)) + it.followUps.drop(1),
                pendingHostPrompt = if (current.isRemote) PendingHostPrompt(first.id, first.text, first.attachments) else null)
        }
        waitForReply = FollowUpWait(key, first.id)
        dispatch(current, PendingSend(first.id, key, first.attachments, queued = true), first.text)
    }

    internal fun stopReply(key: String?) {
        if (key != state.value.draftKey) return
        if (key == advancingFollowUpsKey) waitForReply = null
        execute(if (state.value.isRemote) "remoteStop" else "stop")
    }

    internal fun removeFollowUp(key: String, item: QueuedFollowUp, moveToDraft: Boolean) {
        if (pending?.id == item.id) return
        val current = drafts.state.value[key] ?: return
        if (current.followUps.none { it.id == item.id }) return
        if (moveToDraft && current.attachments.size + item.attachments.size > maxDraftAttachments) return
        drafts.update(key) { draft ->
            val remaining = draft.followUps.filterNot { it.id == item.id }
            if (moveToDraft) draft.copy(
                text = listOf(item.text, draft.text).filter(String::isNotEmpty).joinToString("\n\n"),
                attachments = item.attachments + draft.attachments, submittedID = null, followUps = remaining,
            ) else draft.copy(followUps = remaining)
        }
        deleteUnusedAttachments(key, item.attachments)
    }

    private fun dispatch(current: AppState, sent: PendingSend, text: String) {
        pending = sent
        execute(if (current.isRemote) "remoteSend" else "send",
            "requestID" to sent.id, "hostID" to current.remote.hostID,
            "conversationID" to if (current.isRemote) current.remote.conversationID else current.chatID,
            "text" to text, "attachments" to Attachment.encode(sent.attachments))
    }

    fun removeAttachment(key: String, item: Attachment) {
        drafts.update(key) { it.copy(attachments = it.attachments - item, submittedID = null) }
        val sent = pending
        if (sent?.key != key || item !in sent.attachments) deleteUnusedAttachments(key, listOf(item))
    }

    private fun reconcileSend(snapshot: AppState) {
        val sent = pending
        if (sent != null && snapshot.sendReceiptID == sent.id) {
            finishSend(sent, snapshot.sendAccepted)
            pending = null
        }
        reconcileRestoredSend(snapshot, sent)
        snapshot.remote.deliveredPrompt?.let { delivery ->
            resolveHostPrompt(delivery.target.key, delivery.id, restore = false)
        }
        if (snapshot.isRemote && snapshot.remote.connected && !snapshot.remote.busy) {
            val key = snapshot.draftKey ?: return
            val id = drafts.state.value[key]?.pendingHostPrompt?.id ?: return
            if (snapshot.remote.messages.any { it.role == "user" && it.remoteID.equals(id, ignoreCase = true) }) {
                resolveHostPrompt(key, id, restore = false)
            }
        }
    }

    private fun reconcileRestoredSend(snapshot: AppState, sent: PendingSend?) {
        val key = snapshot.draftKey ?: return
        if (sent?.key == key) return
        // Android may have stopped after Swift saved the message but before the receipt reached Kotlin.
        val draft = drafts.state.value[key] ?: return
        val canCheckHistory = !snapshot.isRemote || (snapshot.remote.connected && !snapshot.remote.busy)
        draft.submittedID?.let { id ->
            val retained = draft.pendingHostPrompt?.takeIf { it.id == id }
            if (retained != null || canCheckHistory) {
                finishSend(PendingSend(id, key, retained?.attachments ?: draft.attachments),
                    accepted = retained != null || snapshot.activeMessages.any { it.role == "user" && it.id == id })
            }
        }
        for (item in draft.followUps) {
            if (item.submitted && (draft.pendingHostPrompt?.id == item.id ||
                (canCheckHistory && snapshot.activeMessages.any { it.role == "user" && it.id == item.id }))) {
                finishSend(PendingSend(item.id, key, item.attachments, queued = true), accepted = true)
            }
        }
    }

    private fun finishSend(sent: PendingSend, accepted: Boolean) {
        if (sent.key.isIncognitoDraft() && sent.key != state.value.draftKey) return
        drafts.update(sent.key) { current ->
            val retained = current.pendingHostPrompt?.takeUnless { !accepted && it.id == sent.id }
            if (sent.queued) return@update current.copy(followUps = current.followUps.mapNotNull { item ->
                when {
                    item.id != sent.id -> item
                    accepted -> null
                    else -> item.copy(submitted = false)
                }
            }, pendingHostPrompt = retained)
            val matches = current.submittedID == sent.id
            current.copy(
                text = if (accepted && matches) "" else current.text,
                attachments = if (accepted) current.attachments - sent.attachments.toSet() else current.attachments,
                submittedID = if (matches) null else current.submittedID,
                pendingHostPrompt = retained,
            )
        }
        if (sent.queued && !accepted && waitForReply?.replyID == sent.id) waitForReply = null
        deleteUnusedAttachments(sent.key, sent.attachments)
    }

    internal fun resolveHostPrompt(key: String, id: String, restore: Boolean) {
        val draft = drafts.state.value[key] ?: return
        val prompt = draft.pendingHostPrompt?.takeIf { it.id == id } ?: return
        if (restore && draft.attachmentsWithPendingPrompt.size > maxDraftAttachments) return
        drafts.update(key) { current ->
            if (restore) current.copy(
                text = if (current.submittedID == id) current.text
                    else listOf(prompt.text, current.text).filter(String::isNotEmpty).joinToString("\n\n"),
                attachments = current.attachmentsWithPendingPrompt,
                submittedID = null, pendingHostPrompt = null,
            ) else current.copy(pendingHostPrompt = null)
        }
        deleteUnusedAttachments(key, prompt.attachments)
    }

    private fun deleteUnusedAttachments(key: String, candidates: List<Attachment>) {
        val keptPaths = drafts.state.value[key]?.referencedAttachments.orEmpty().mapTo(mutableSetOf()) { it.path }
        for (candidate in candidates) {
            if (candidate.path !in keptPaths) File(candidate.path).delete()
        }
    }

    fun execute(action: String, vararg fields: Pair<String, String>) {
        if (!state.value.ready) return
        val command = JSONObject().put("action", action)
        fields.forEach { (key, value) -> command.put(key, value) }
        MaiKotlinBridge.maiExecute(command.toString())
    }
}

class MaiViewModel(application: Application, private val saved: SavedStateHandle) : AndroidViewModel(application) {
    private val repository = (application as MaiApplication).repository
    private val navigation = application.getSharedPreferences("navigation", Context.MODE_PRIVATE)
    val state = repository.state
    internal val terminals = repository.terminals
    internal val drafts = repository.drafts.state
    internal val readingPositions = ChatReadingPositions(saved)
    internal val advancingFollowUpsKey get() = repository.advancingFollowUpsKey
    internal val inFlightFollowUpID get() = repository.inFlightFollowUpID
    internal val hasPendingSend get() = repository.hasPendingSend
    internal val conversationFiles = ConversationFiles(application, viewModelScope)
    internal val incomingShares = IncomingShares(application, repository.drafts, saved, viewModelScope)
    internal val chatNotifications = repository.chatNotifications
    internal val chatAlert = saved.getStateFlow<String?>("chatAlert", null)
    internal var lastChatKey: String?
        get() = navigation.getString("openChat", null)
            ?: navigation.getString("openLocalChat", null)?.let(::localDraftKey)
        set(value) {
            if (value != lastChatKey) navigation.edit().remove("openLocalChat").putString("openChat", value).apply()
        }
    internal var launchChatKey by mutableStateOf<String?>(null)
        private set
    private var initializedNavigation = false
    internal var importingAttachmentsFor by mutableStateOf<String?>(null)
        private set
    internal var attachmentError by mutableStateOf<String?>(null)
        private set
    private var restored = false

    init {
        viewModelScope.launch {
            state.collect { current ->
                val key = current.draftKey ?: return@collect
                if (!current.ready) return@collect
                restoreDraft(key)
            }
        }
    }

    private fun restoreDraft(key: String) {
        if (key.isIncognitoDraft()) return
        if (!restored) {
            restored = true
            // The previous app kept one draft in the saved Activity state.
            val text = saved.remove<String>("draft")
            val files = saved.remove<String>("attachments")
            if (text != null || files != null) {
                repository.drafts.update(key) { draft ->
                    if (draft.isEmpty) ChatDraft(text.orEmpty(), Attachment.decode(files ?: "[]")) else draft
                }
            }
            val selected = saved.get<String>("draftConversation")
            // An unsent local chat may have had no transcript file when Android stopped the process.
            if (selected != null && selected != key && selected.startsWith("local:") && drafts.value.containsKey(selected)) {
                command("open", "id" to selected.removePrefix("local:"), "restoreDraft" to "true")
                return
            }
        }
        if (saved.get<String>("draftConversation") != key) saved["draftConversation"] = key
    }

    fun openTerminal() = repository.openTerminal()

    internal fun openTerminal(location: RemoteWorkspaceLocation) {
        val current = state.value
        if (location.matches(current.remote)) terminals.open(current, cwd = location.cwd)
    }

    internal fun startWebXdcChat(): String {
        val id = UUID.randomUUID().toString().uppercase(Locale.ROOT)
        command("newWebXdcChat", "id" to id)
        return id
    }

    internal fun initializeNavigation(restoreChat: Boolean) {
        if (initializedNavigation) return
        initializedNavigation = true
        if (restoreChat) launchChatKey = lastChatKey
    }

    internal fun finishLaunchNavigation() { launchChatKey = null }

    internal fun requestChatAlert(target: ChatTarget) { saved["chatAlert"] = target.key }

    internal fun dismissChatAlert(target: ChatTarget) {
        if (chatAlert.value == target.key) saved["chatAlert"] = null
    }

    internal suspend fun openSavedChat(target: ChatTarget): Boolean {
        val current = state.first { it.ready && (it.draftKey == target.key || (!it.generating && !it.remote.busy)) }
        if (current.draftKey == target.key) return true
        val id = UUID.randomUUID().toString().uppercase(Locale.ROOT)
        command("openAlertChat", "requestID" to id, "chatID" to target.chatID, "hostID" to target.hostID)
        return state.first { it.alertOpenReceipt?.id == id }.alertOpenReceipt?.opened == true
    }

    internal var worktreeChatRequest by mutableStateOf<String?>(null)
        private set

    internal fun openWorktreeChat(location: RemoteWorkspaceLocation, path: String, sessionID: String, fork: Boolean) =
        requestWorktreeChat("workspaceOpenWorktreeChat", location, fork, "path" to path, "sessionID" to sessionID)

    internal fun createWorktreeChat(location: RemoteWorkspaceLocation, name: String, base: String, fork: Boolean) =
        requestWorktreeChat("workspaceCreateWorktreeChat", location, fork, "name" to name.trim(),
            "base" to base.trim().ifEmpty { "HEAD" })

    private fun requestWorktreeChat(
        action: String, location: RemoteWorkspaceLocation, fork: Boolean, vararg fields: Pair<String, String>,
    ) {
        if (worktreeChatRequest != null) return
        val requestID = UUID.randomUUID().toString().uppercase(Locale.ROOT)
        worktreeChatRequest = requestID
        location.command(this, action, "requestID" to requestID, "fork" to fork.toString(), *fields)
    }

    internal fun finishWorktreeChatRequest(id: String) {
        if (worktreeChatRequest == id) worktreeChatRequest = null
    }
    fun draft(value: String, key: String? = state.value.draftKey) {
        val current = state.value
        if (key != null && (key == current.draftKey || (!key.isIncognitoDraft() && key != current.deletedChat?.target?.key))) {
            repository.drafts.update(key) { it.copy(text = value, submittedID = null) }
        }
    }

    fun command(action: String, vararg fields: Pair<String, String>) = repository.execute(action, *fields)

    internal fun importDraftAttachments(key: String, uris: List<Uri>, canAttachImages: Boolean, mimeHint: String?) {
        if (key.isIncognitoDraft() || uris.isEmpty() || importingAttachmentsFor != null) return
        importingAttachmentsFor = key
        attachmentError = null
        viewModelScope.launch {
            val staged = mutableListOf<Attachment>()
            var applied = false
            try {
                val context = getApplication<Application>()
                withContext(Dispatchers.IO) {
                    for (uri in uris) {
                        ensureActive()
                        staged += AttachmentImporter.import(context, uri, canAttachImages, mimeHint)
                        require(staged.size <= maxDraftAttachments) { "Attach at most $maxDraftAttachments items per message." }
                    }
                }
                val current = state.value
                if (key != current.draftKey && key == current.deletedChat?.target?.key) return@launch
                repository.drafts.update(key) { it.appendingAttachments(staged) }
                applied = true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                attachmentError = failure.localizedMessage ?: "PocketMai could not read the selected files."
            } finally {
                if (!applied) withContext(NonCancellable + Dispatchers.IO) {
                    staged.forEach { File(it.path).delete() }
                }
                importingAttachmentsFor = null
            }
        }
    }

    internal fun attachmentPickerUnavailable() {
        attachmentError = "Android could not open a file picker."
    }

    internal fun dismissAttachmentError() { attachmentError = null }

    fun removeAttachment(key: String, item: Attachment) = repository.removeAttachment(key, item)
    internal fun queueFollowUp(key: String, replyID: String) {
        if (key != importingAttachmentsFor) repository.queueFollowUp(key, replyID)
    }

    internal fun resumeFollowUps(key: String) {
        if (key != importingAttachmentsFor) repository.resumeFollowUps(key)
    }

    internal fun removeFollowUp(key: String, item: QueuedFollowUp, moveToDraft: Boolean) =
        repository.removeFollowUp(key, item, moveToDraft)

    internal fun stopReply(key: String?) = repository.stopReply(key)

    internal fun resolveHostPrompt(key: String, id: String, restore: Boolean) {
        if (state.value.draftKey == key && (key != importingAttachmentsFor || !restore)) {
            repository.resolveHostPrompt(key, id, restore)
        }
    }

    fun send(key: String?) {
        if (key != importingAttachmentsFor) repository.send(key)
    }
}
