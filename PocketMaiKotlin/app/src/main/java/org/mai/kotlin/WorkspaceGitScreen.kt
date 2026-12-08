@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.AccountTree
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date

data class WorkspaceBranch(val ref: String, val name: String, val remote: Boolean)
data class WorkspaceWorktree(val path: String, val branch: String, val current: Boolean, val canOpen: Boolean)
data class WorktreeChat(val id: String, val title: String, val cwd: String)
data class WorkspaceWorktreeChats(val path: String, val branch: String, val loaded: Boolean, val chats: List<WorktreeChat>)
data class WorkspaceCommit(val id: String, val subject: String, val author: String, val time: Long) {
    val title get() = subject.ifBlank { "Commit ${id.take(7)}" }

    internal companion object {
        fun decode(json: JSONObject) = WorkspaceCommit(json.getString("id"), json.getString("subject"),
            json.getString("author"), json.getLong("time") * 1000)
    }
}

data class WorkspaceGitState(
    val loading: Boolean = true, val error: String = "", val search: String = "",
    val hasRepository: Boolean = false, val hasHead: Boolean = false, val hasMore: Boolean = false,
    val canCreateWorktree: Boolean = false,
    val currentBranch: String = "", val branchCount: Int = 0, val worktreeCount: Int = 0,
    val branches: List<WorkspaceBranch> = emptyList(), val worktrees: List<WorkspaceWorktree> = emptyList(),
    val commits: List<WorkspaceCommit> = emptyList(), val commit: WorkspaceCommit? = null,
    val changes: WorkspaceChangesState = WorkspaceChangesState(),
    val worktree: WorkspaceWorktreeChats? = null,
) {
    internal companion object {
        fun decode(json: JSONObject?): WorkspaceGitState {
            if (json == null) return WorkspaceGitState()
            return WorkspaceGitState(
                loading = json.optBoolean("loading", true), error = json.optString("error"),
                search = json.optString("search"), hasRepository = json.optBoolean("hasRepository"),
                hasHead = json.optBoolean("hasHead"), hasMore = json.optBoolean("hasMore"),
                canCreateWorktree = json.optBoolean("canCreateWorktree"),
                currentBranch = json.optString("currentBranch"), branchCount = json.optInt("branchCount"),
                worktreeCount = json.optInt("worktreeCount"),
                branches = json.optJSONArray("branches").objects().map {
                    WorkspaceBranch(it.getString("ref"), it.getString("name"), it.getBoolean("remote"))
                },
                worktrees = json.optJSONArray("worktrees").objects().map {
                    WorkspaceWorktree(it.getString("path"), it.getString("branch"),
                        it.getBoolean("current"), it.optBoolean("canOpen"))
                },
                commits = json.optJSONArray("commits").objects().map(WorkspaceCommit::decode),
                commit = json.optJSONObject("commit")?.let(WorkspaceCommit::decode),
                changes = WorkspaceChangesState.decode(json.optJSONObject("commitChanges")),
                worktree = json.optJSONObject("worktree")?.let { tree ->
                    WorkspaceWorktreeChats(tree.getString("path"), tree.getString("branch"), tree.getBoolean("loaded"),
                        tree.optJSONArray("chats").objects().map {
                            WorktreeChat(it.getString("id"), it.getString("title"), it.getString("cwd"))
                        })
                },
            )
        }
    }
}

private enum class GitSection(val title: String) { Commits("Commits"), Branches("Branches"), Worktrees("Worktrees") }

@Composable internal fun WorkspaceGitPane(
    state: WorkspaceGitState, location: RemoteWorkspaceLocation, model: MaiViewModel, hostBusy: Boolean, openingChat: Boolean,
    chatError: String, canForkChat: Boolean, creationFailureID: String?,
    onCreateWorktree: (name: String, base: String, fork: Boolean) -> Unit,
    onOpenChat: (path: String, sessionID: String, fork: Boolean) -> Unit,
) {
    var section by rememberSaveable { mutableStateOf(GitSection.Commits) }
    var showNewWorktree by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(creationFailureID) {
        if (creationFailureID != null) showNewWorktree = false
    }
    val commitList = key(state.search) { rememberLazyListState() }
    val context = LocalContext.current
    if (state.worktree == null && !showNewWorktree) {
        if (chatError.isNotBlank() && section != GitSection.Worktrees) GitError(chatError)
        else if (openingChat) LinearProgressIndicator(Modifier.fillMaxWidth())
    }
    val commit = state.commit
    if (commit != null) {
        Column(Modifier.fillMaxSize()) {
            ListItem(
                headlineContent = { Text(commit.title) },
                supportingContent = { Text(commitDetails(commit)) },
                trailingContent = {
                    IconButton(onClick = { copyText(context, commit.id) }) {
                        Icon(Icons.Outlined.ContentCopy, "Copy commit ID")
                    }
                },
            )
            Box(Modifier.weight(1f)) {
                WorkspaceChangesPane(state.changes, heading = "Changed files", empty = "No file changes in this commit.") {
                    location.command(model, "workspaceGitFile", "id" to it.toString())
                }
            }
        }
        return
    }
    if (!state.hasRepository) {
        when {
            state.loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
            state.error.isNotBlank() -> GitError(state.error)
            else -> Text("This project is outside a Git repository.", Modifier.padding(16.dp))
        }
        return
    }
    Column(Modifier.fillMaxSize()) {
        if (state.currentBranch.isNotBlank()) {
            Row(Modifier.padding(start = 16.dp, end = 16.dp, top = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.AccountTree, "Current checkout", Modifier.size(18.dp), tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.width(8.dp))
                Text(state.currentBranch, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
            GitSection.entries.forEachIndexed { index, item ->
                SegmentedButton(selected = item == section, onClick = { section = item },
                    shape = SegmentedButtonDefaults.itemShape(index, GitSection.entries.size)) {
                    Text(item.title, maxLines = 1)
                }
            }
        }
        when (section) {
            GitSection.Commits -> GitCommits(state, location, model, commitList)
            GitSection.Branches -> LazyColumn {
                items(state.branches, key = { it.ref }) { branch ->
                    val subtitle = when {
                        branch.remote -> "Remote branch"
                        branch.name == state.currentBranch -> "Current branch"
                        else -> null
                    }
                    ListItem(headlineContent = { Text(branch.name) },
                        supportingContent = subtitle?.let { { Text(it) } },
                        trailingContent = {
                            IconButton(onClick = { copyText(context, branch.name) }) {
                                Icon(Icons.Outlined.ContentCopy, "Copy branch name")
                            }
                        },
                    )
                }
                if (state.branchCount > state.branches.size) item {
                    Text("Showing ${state.branches.size} of ${state.branchCount} branches.", Modifier.padding(16.dp))
                }
            }
            GitSection.Worktrees -> LazyColumn(contentPadding = PaddingValues(bottom = 40.dp)) {
                if (!showNewWorktree && chatError.isNotBlank()) item { GitError(chatError) }
                item {
                    FilledTonalButton(
                        onClick = { showNewWorktree = true },
                        enabled = state.canCreateWorktree && !hostBusy && !openingChat,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    ) {
                        Icon(Icons.Outlined.Add, null)
                        Spacer(Modifier.width(8.dp))
                        Text("New worktree")
                    }
                }
                items(state.worktrees, key = { it.path }) { worktree ->
                    ListItem(headlineContent = { Text(worktree.branch) },
                        supportingContent = { Text(worktree.path, maxLines = 1, overflow = TextOverflow.MiddleEllipsis) },
                        overlineContent = if (worktree.current) ({ Text("Current worktree") }) else null,
                        modifier = Modifier.clickable(enabled = worktree.canOpen && !state.loading,
                            onClickLabel = "Open worktree chats") {
                            location.command(model, "workspaceGitWorktree", "path" to worktree.path)
                        },
                        trailingContent = {
                            if (worktree.canOpen) Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null)
                            else IconButton(onClick = { copyText(context, worktree.path) }) {
                                Icon(Icons.Outlined.ContentCopy, "Copy worktree path")
                            }
                        },
                    )
                }
                if (state.worktreeCount > state.worktrees.size) item {
                    Text("Showing ${state.worktrees.size} of ${state.worktreeCount} worktrees.", Modifier.padding(16.dp))
                }
            }
        }
    }
    state.worktree?.let { worktree ->
        WorktreeChatsSheet(worktree, hostBusy, openingChat, chatError.ifEmpty { state.error },
            canForkChat = canForkChat,
            onDismiss = { if (!openingChat) location.command(model, "workspaceGitCloseWorktree") },
            onOpenChat = { sessionID -> onOpenChat(worktree.path, sessionID, false) },
            onForkChat = { onOpenChat(worktree.path, "", true) })
    }
    if (showNewWorktree) {
        NewWorktreeSheet(canForkChat, openingChat, chatError,
            onDismiss = { if (!openingChat) showNewWorktree = false }, onCreate = onCreateWorktree)
    }
}

@Composable private fun NewWorktreeSheet(
    canForkChat: Boolean, creating: Boolean, error: String, onDismiss: () -> Unit,
    onCreate: (String, String, Boolean) -> Unit,
) {
    var name by rememberSaveable { mutableStateOf("") }
    var base by rememberSaveable { mutableStateOf("") }
    val focus = LocalFocusManager.current
    val gitInput = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false)
    val create: (Boolean) -> Unit = { fork ->
        focus.clearFocus()
        onCreate(name, base, fork)
    }
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text("New worktree", style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(name, { name = it }, Modifier.fillMaxWidth(),
                label = { Text("Name (optional)") }, enabled = !creating, singleLine = true, keyboardOptions = gitInput)
            OutlinedTextField(base, { base = it }, Modifier.fillMaxWidth(), label = { Text("Base branch or commit") },
                placeholder = { Text("HEAD") }, enabled = !creating, singleLine = true, keyboardOptions = gitInput)
            if (creating) LinearProgressIndicator(Modifier.fillMaxWidth())
            else if (error.isNotBlank()) SelectionContainer {
                Text(error, color = MaterialTheme.colorScheme.error)
            }
            Button(onClick = { create(false) }, enabled = !creating, modifier = Modifier.fillMaxWidth()) {
                Text("Create and open chat")
            }
            if (canForkChat) OutlinedButton(onClick = { create(true) }, enabled = !creating,
                modifier = Modifier.fillMaxWidth()) {
                Text("Create and fork chat")
            }
        }
    }
}

@Composable private fun WorktreeChatsSheet(
    worktree: WorkspaceWorktreeChats, hostBusy: Boolean, openingChat: Boolean, error: String,
    canForkChat: Boolean, onDismiss: () -> Unit, onOpenChat: (String) -> Unit, onForkChat: () -> Unit,
) {
    val context = LocalContext.current
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        ListItem(
            headlineContent = { Text(worktree.branch, style = MaterialTheme.typography.titleLarge) },
            supportingContent = { Text(worktree.path, maxLines = 1, overflow = TextOverflow.MiddleEllipsis) },
            trailingContent = {
                IconButton(onClick = { copyText(context, worktree.path) }) {
                    Icon(Icons.Outlined.ContentCopy, "Copy worktree path")
                }
            },
        )
        val canOpen = worktree.loaded && !hostBusy && !openingChat
        if (error.isNotBlank()) GitError(error)
        else if (!worktree.loaded || openingChat) LinearProgressIndicator(Modifier.fillMaxWidth())
        else if (hostBusy) {
            Text("Wait for the current host operation to finish.", Modifier.padding(horizontal = 24.dp, vertical = 8.dp))
        }
        FilledTonalButton(enabled = canOpen, onClick = { onOpenChat("") },
            modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp)) {
            Text("New chat here")
        }
        if (canForkChat) OutlinedButton(enabled = canOpen, onClick = onForkChat,
            modifier = Modifier.padding(horizontal = 24.dp)) {
            Text("Fork current chat here")
        }
        LazyColumn(Modifier.heightIn(min = 160.dp, max = 400.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
            if (worktree.loaded && worktree.chats.isEmpty()) item {
                Text("No saved chats in this worktree.", Modifier.padding(horizontal = 24.dp, vertical = 8.dp))
            }
            if (worktree.chats.isNotEmpty()) item { SectionLabel("Saved chats") }
            items(worktree.chats, key = { it.id }) { chat ->
                ListItem(
                    headlineContent = { Text(chat.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                    supportingContent = if (chat.cwd != worktree.path) ({
                        Text(chat.cwd, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                    }) else null,
                    leadingContent = { Icon(Icons.Outlined.ChatBubbleOutline, null) },
                    modifier = Modifier.clickable(enabled = canOpen) { onOpenChat(chat.id) },
                )
            }
        }
    }
}

@Composable private fun GitCommits(
    state: WorkspaceGitState, location: RemoteWorkspaceLocation, model: MaiViewModel, list: LazyListState,
) {
    val focus = LocalFocusManager.current
    var query by rememberSaveable(state.search) { mutableStateOf(state.search) }
    val search = {
        focus.clearFocus()
        location.command(model, "workspaceGitSearch", "query" to query)
    }
    if (state.hasHead) OutlinedTextField(
        query, { query = it.take(160) }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
        enabled = !state.loading, label = { Text("Search commit messages") }, singleLine = true,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        keyboardActions = KeyboardActions(onSearch = { search() }),
        trailingIcon = {
            IconButton(onClick = search, enabled = !state.loading) { Icon(Icons.Outlined.Search, "Search commits") }
        },
    )
    if (state.loading) LinearProgressIndicator(Modifier.fillMaxWidth())
    LazyColumn(state = list, contentPadding = PaddingValues(bottom = 40.dp)) {
        if (state.error.isNotBlank()) item { GitError(state.error) }
        if (!state.loading && state.error.isBlank() && state.commits.isEmpty()) item {
            Text(if (state.search.isBlank()) "No commits yet." else "No matching commits.", Modifier.padding(16.dp))
        }
        items(state.commits, key = { it.id }) { commit ->
            ListItem(headlineContent = { Text(commit.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                supportingContent = { Text(commitDetails(commit), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                modifier = Modifier.clickable(enabled = !state.loading) {
                    location.command(model, "workspaceGitCommit", "id" to commit.id)
                },
            )
        }
        if (state.hasMore && !state.loading) item {
            TextButton(onClick = { location.command(model, "workspaceGitMore") }, modifier = Modifier.fillMaxWidth()) {
                Text(if (state.error.isBlank()) "Load older commits" else "Retry loading commits")
            }
        }
    }
}

@Composable private fun commitDetails(commit: WorkspaceCommit): String {
    val date = remember(commit.time) { DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(commit.time)) }
    return listOf(commit.id.take(7), commit.author, date).filter(String::isNotBlank).joinToString(" · ")
}

@Composable private fun GitError(error: String) {
    SelectionContainer {
        Text(error, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
    }
}
