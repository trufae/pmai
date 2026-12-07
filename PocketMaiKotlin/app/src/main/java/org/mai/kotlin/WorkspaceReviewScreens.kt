package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.RadioButtonUnchecked
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import org.json.JSONObject

data class ChangedFile(val id: Int, val path: String)
data class DiffLine(val text: String, val kind: String)
data class FileDiff(val path: String, val lines: List<DiffLine>, val truncated: Boolean)
data class WorkspaceChangesState(
    val loaded: Boolean = false, val error: String = "", val fileCount: Int = 0,
    val files: List<ChangedFile> = emptyList(), val selection: FileDiff? = null,
) {
    companion object {
        fun decode(json: JSONObject?): WorkspaceChangesState {
            if (json == null) return WorkspaceChangesState()
            return WorkspaceChangesState(
                loaded = json.optBoolean("loaded"), error = json.optString("error"), fileCount = json.optInt("fileCount"),
                files = json.optJSONArray("files").objects().map { ChangedFile(it.getInt("id"), it.getString("path")) },
                selection = json.optJSONObject("selection")?.let { diff ->
                    FileDiff(diff.getString("path"), diff.optJSONArray("lines").objects().map {
                        DiffLine(it.getString("text"), it.getString("kind"))
                    }, diff.getBoolean("truncated"))
                },
            )
        }
    }
}

data class WorkspaceTodo(val title: String, val done: Boolean)
data class WorkspaceTodosState(val loaded: Boolean = false, val error: String = "", val items: List<WorkspaceTodo> = emptyList()) {
    companion object {
        fun decode(json: JSONObject?): WorkspaceTodosState {
            if (json == null) return WorkspaceTodosState()
            return WorkspaceTodosState(json.optBoolean("loaded"), json.optString("error"),
                json.optJSONArray("items").objects().map { WorkspaceTodo(it.getString("title"), it.getBoolean("done")) })
        }
    }
}

@Composable internal fun WorkspaceTodosPane(state: WorkspaceTodosState) {
    when {
        !state.loaded -> LinearProgressIndicator(Modifier.fillMaxWidth())
        state.error.isNotBlank() -> SelectionContainer {
            Text(state.error, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
        }
        state.items.isEmpty() -> Text("No to-dos in this project.", Modifier.padding(16.dp))
        else -> LazyColumn {
            items(state.items) { todo ->
                ListItem(headlineContent = { Text(todo.title) }, leadingContent = {
                    Icon(if (todo.done) Icons.Outlined.CheckCircle else Icons.Outlined.RadioButtonUnchecked,
                        if (todo.done) "Completed" else "Open")
                })
            }
        }
    }
}

@Composable internal fun WorkspaceChangesPane(
    state: WorkspaceChangesState, heading: String = "Unstaged changes", empty: String = "No unstaged changes.",
    onSelect: (Int) -> Unit,
) {
    when {
        !state.loaded -> LinearProgressIndicator(Modifier.fillMaxWidth())
        state.error.isNotBlank() -> SelectionContainer {
            Text(state.error, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error)
        }
        state.selection != null -> key(state.selection.path) { WorkspaceDiff(state.selection) }
        state.files.isEmpty() -> Text(empty, Modifier.padding(16.dp))
        else -> LazyColumn {
            item {
                Text(heading, Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                    style = MaterialTheme.typography.labelLarge)
            }
            items(state.files, key = { it.id }) { file ->
                ListItem(headlineContent = { Text(file.path) },
                    leadingContent = { Icon(Icons.AutoMirrored.Outlined.InsertDriveFile, null) },
                    modifier = Modifier.clickable { onSelect(file.id) })
            }
            if (state.fileCount > state.files.size) item {
                Text("Showing ${state.files.size} of ${state.fileCount} changed files.", Modifier.padding(16.dp))
            }
        }
    }
}

@Composable private fun WorkspaceDiff(diff: FileDiff) {
    val colors = MaterialTheme.colorScheme
    val patch = remember(diff, colors) {
        buildAnnotatedString {
            diff.lines.forEach { line ->
                val color = when (line.kind) {
                    "addition" -> colors.primary
                    "deletion" -> colors.error
                    "hunk" -> colors.secondary
                    else -> colors.onSurface
                }
                withStyle(SpanStyle(color = color)) { appendLine(line.text) }
            }
        }
    }
    Column(Modifier.fillMaxWidth()) {
        Text(diff.path, Modifier.padding(16.dp), style = MaterialTheme.typography.titleSmall)
        SelectionContainer(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
            Text(patch, Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp),
                style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace), softWrap = false)
        }
        if (diff.truncated) Text("Diff preview shortened.", Modifier.padding(16.dp))
    }
}
