package org.mai.kotlin

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import org.json.JSONObject
import java.util.UUID

data class WorkspaceTodo(val title: String, val done: Boolean)
data class WorkspaceTodosState(
    val loaded: Boolean = false, val error: String = "", val items: List<WorkspaceTodo> = emptyList(),
    val revision: String = "", val canAdd: Boolean = false, val canEdit: Boolean = false,
    val addedRequestID: String = "",
) {
    companion object {
        fun decode(json: JSONObject?): WorkspaceTodosState {
            if (json == null) return WorkspaceTodosState()
            return WorkspaceTodosState(
                loaded = json.optBoolean("loaded"), error = json.optString("error"), revision = json.optString("revision"),
                canAdd = json.optBoolean("canAdd"), canEdit = json.optBoolean("canEdit"),
                addedRequestID = json.optString("addedRequestID"),
                items = json.optJSONArray("items").objects().map { WorkspaceTodo(it.getString("title"), it.getBoolean("done")) },
            )
        }
    }
}

@Composable internal fun WorkspaceTodosPane(
    state: WorkspaceTodosState,
    add: (title: String, requestID: String) -> Unit,
    setDone: (index: Int, done: Boolean, revision: String) -> Unit,
    delete: (index: Int, revision: String) -> Unit,
) {
    var title by rememberSaveable { mutableStateOf("") }
    var pendingAddID by rememberSaveable { mutableStateOf("") }
    var submittedInput by rememberSaveable { mutableStateOf("") }
    val focus = LocalFocusManager.current
    val enteredTitle = title.lineSequence().joinToString(" ").trim()
    val canSubmit = state.canAdd && state.loaded && enteredTitle.isNotEmpty()
    val submit = {
        if (canSubmit) {
            submittedInput = title
            pendingAddID = UUID.randomUUID().toString()
            focus.clearFocus()
            add(enteredTitle, pendingAddID)
        }
    }
    LaunchedEffect(state.addedRequestID) {
        if (pendingAddID.isNotEmpty() && state.addedRequestID == pendingAddID) {
            if (title == submittedInput) title = ""
            pendingAddID = ""
        }
    }
    Column(Modifier.fillMaxSize()) {
        if (state.canAdd) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(title, { title = it }, Modifier.weight(1f), label = { Text("New to-do") },
                    singleLine = true, keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { submit() }))
                FilledIconButton(onClick = submit, enabled = canSubmit) { Icon(Icons.Outlined.Add, "Add to-do") }
            }
        }
        if (!state.loaded) LinearProgressIndicator(Modifier.fillMaxWidth())
        val ordered = remember(state.items) { state.items.withIndex().partition { !it.value.done } }
        LazyColumn(contentPadding = PaddingValues(bottom = 40.dp)) {
            if (state.error.isNotBlank()) item {
                SelectionContainer { Text(state.error, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error) }
            }
            if (state.revision.isNotEmpty() && !state.canAdd && !state.canEdit) item {
                Text("Read-only list", Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                    style = MaterialTheme.typography.labelMedium)
            }
            if (state.loaded && state.error.isBlank() && state.items.isEmpty()) item {
                Text("No to-dos in this project.", Modifier.padding(16.dp))
            }
            for ((group, rows) in listOf("Open" to ordered.first, "Completed" to ordered.second)) {
                if (rows.isEmpty()) continue
                item(key = group) { SectionLabel(group) }
                items(rows, key = { it.index }) { (index, todo) ->
                    WorkspaceTodoRow(todo, state.loaded, state.canEdit, state.revision,
                        toggle = { setDone(index, !todo.done, state.revision) },
                        delete = { delete(index, state.revision) })
                }
            }
        }
    }
}

@Composable private fun WorkspaceTodoRow(
    todo: WorkspaceTodo, loaded: Boolean, canEdit: Boolean, revision: String, toggle: () -> Unit, delete: () -> Unit,
) {
    val context = LocalContext.current
    var actions by remember(revision) { mutableStateOf(false) }
    ListItem(
        headlineContent = {
            Text(todo.title, textDecoration = if (todo.done) TextDecoration.LineThrough else TextDecoration.None)
        },
        leadingContent = { Checkbox(checked = todo.done, onCheckedChange = null, enabled = loaded && canEdit) },
        trailingContent = {
            Box {
                IconButton(onClick = { actions = true }) { Icon(Icons.Outlined.MoreVert, "Actions for ${todo.title}") }
                DropdownMenu(actions, onDismissRequest = { actions = false }) {
                    DropdownMenuItem(text = { Text("Copy") }, leadingIcon = { Icon(Icons.Outlined.ContentCopy, null) },
                        onClick = { actions = false; copyText(context, todo.title) })
                    if (canEdit) DropdownMenuItem(text = { Text("Delete to-do") }, enabled = loaded,
                        leadingIcon = { Icon(Icons.Outlined.Delete, null) }, onClick = { actions = false; delete() })
                }
            }
        },
        modifier = Modifier.toggleable(value = todo.done, enabled = loaded && canEdit, role = Role.Checkbox,
            onValueChange = { toggle() }),
    )
}
