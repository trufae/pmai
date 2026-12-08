@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.util.UUID
import kotlin.coroutines.resume

private const val argumentsPlaceholder = "\$ARGUMENTS"

@Composable internal fun SavedPromptsSheet(prompts: List<Prompt>, remote: RemoteState?, model: MaiViewModel, canInsert: Boolean,
    onDismiss: () -> Unit, onInsert: (String) -> Unit) {
    val target = remote?.takeIf { it.backend == "acp" && it.conversationID.isNotEmpty() }
        ?.let { ChatTarget(it.conversationID, it.hostID) }
    val connected = remote?.connected == true
    val hostName = remote?.let { state -> state.hosts.firstOrNull { it.id == state.hostID }?.name } ?: "Host prompts"
    var hostPrompts by remember(target) { mutableStateOf(emptyList<Prompt>()) }
    var hostLoading by remember(target) { mutableStateOf(false) }
    var hostError by remember(target) { mutableStateOf("") }
    var retry by remember(target) { mutableIntStateOf(0) }
    LaunchedEffect(target, connected, retry) {
        if (target == null || !connected) return@LaunchedEffect
        hostLoading = true
        hostError = ""
        try {
            hostPrompts = loadHostPrompts(target)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            hostError = error.localizedMessage ?: "Could not load host prompts."
        } finally {
            hostLoading = false
        }
    }
    val visibleHostPrompts = remember(prompts, hostPrompts) {
        val local = prompts.mapTo(mutableSetOf()) { it.name.lowercase() to it.text }
        hostPrompts.filter { (it.name.lowercase() to it.text) !in local }
    }
    var editingID by rememberSaveable { mutableStateOf<String?>(null) }
    var fillingID by rememberSaveable { mutableStateOf<String?>(null) }
    var removingID by rememberSaveable { mutableStateOf<String?>(null) }
    val editing = prompts.firstOrNull { it.id == editingID }
    val filling = prompts.firstOrNull { it.id == fillingID } ?: hostPrompts.firstOrNull { it.id == fillingID }
    fun insert(prompt: Prompt, details: String = "") {
        if (canInsert) onInsert(MaiKotlinBridge.maiExpandSavedPrompt(prompt.text, details))
    }
    fun use(prompt: Prompt) {
        if (argumentsPlaceholder in prompt.text) fillingID = prompt.id else insert(prompt)
    }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        when {
            editingID == "" || editing != null -> EditSavedPrompt(editing,
                onCancel = { editingID = null }, onDelete = { removingID = editing?.id },
                onSave = { name, text ->
                    model.command("saveMessagePrompt", "id" to editing?.id.orEmpty(), "name" to name, "text" to text)
                    editingID = null
                })
            filling != null -> {
                var details by rememberSaveable(filling.id) { mutableStateOf("") }
                Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(filling.name, style = MaterialTheme.typography.titleLarge)
                    OutlinedTextField(details, { details = it }, label = { Text("Details") }, minLines = 2,
                        modifier = Modifier.fillMaxWidth())
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                        TextButton(onClick = { fillingID = null }) { Text("Back") }
                        Button(onClick = { insert(filling, details) }, enabled = canInsert && details.isNotBlank()) {
                            Text("Add to draft")
                        }
                    }
                }
            }
            else -> LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(bottom = 16.dp)) {
                item {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 24.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text("Saved prompts", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                        TextButton(onClick = { editingID = "" }) {
                            Icon(Icons.Outlined.Add, null)
                            Text("New")
                        }
                    }
                }
                if (prompts.isEmpty() && visibleHostPrompts.isEmpty() && !hostLoading) item {
                    Text("Save a message you often reuse.", Modifier.padding(horizontal = 24.dp, vertical = 12.dp))
                }
                if (prompts.isNotEmpty() && visibleHostPrompts.isNotEmpty()) item { SectionLabel("On this device") }
                items(prompts, key = { it.id }) { prompt ->
                    SavedPromptRow(prompt, canInsert, onUse = { use(prompt) }, onEdit = { editingID = prompt.id })
                }
                if (visibleHostPrompts.isNotEmpty() || hostLoading || (connected && hostError.isNotEmpty())) {
                    item { SectionLabel(hostName) }
                    if (hostLoading) item { LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 24.dp)) }
                    if (connected && hostError.isNotEmpty()) item {
                        ListItem(headlineContent = { Text("Couldn’t load host prompts") },
                            supportingContent = { Text(hostError, maxLines = 3, overflow = TextOverflow.Ellipsis) },
                            trailingContent = { TextButton(onClick = { retry++ }) { Text("Retry") } })
                    }
                    items(visibleHostPrompts, key = { it.id }) { prompt ->
                        SavedPromptRow(prompt, canInsert, onUse = { use(prompt) })
                    }
                }
            }
        }
    }
    removingID?.let { id ->
        AlertDialog(onDismissRequest = { removingID = null }, title = { Text("Delete this saved prompt?") },
            confirmButton = { TextButton(onClick = {
                model.command("deleteMessagePrompt", "id" to id)
                removingID = null
                editingID = null
            }) { Text("Delete") } },
            dismissButton = { TextButton(onClick = { removingID = null }) { Text("Cancel") } })
    }
}

@Composable private fun SavedPromptRow(prompt: Prompt, canInsert: Boolean, onUse: () -> Unit, onEdit: (() -> Unit)? = null) {
    ListItem(headlineContent = { Text(prompt.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        supportingContent = { Text(prompt.text, maxLines = 2, overflow = TextOverflow.Ellipsis) },
        trailingContent = if (onEdit != null) ({
            IconButton(onClick = onEdit) { Icon(Icons.Outlined.Edit, "Edit ${prompt.name}") }
        }) else null,
        modifier = Modifier.clickable(enabled = canInsert, role = Role.Button, onClickLabel = "Add to draft", onClick = onUse))
}

private suspend fun loadHostPrompts(target: ChatTarget): List<Prompt> {
    val token = UUID.randomUUID().toString()
    val request = JSONObject().put("token", token).put("hostID", target.hostID).put("chatID", target.chatID).toString()
    val response = suspendCancellableCoroutine<String> { continuation ->
        MaiKotlinBridge.maiHostSavedPrompts(request) { continuation.resume(it) }
        continuation.invokeOnCancellation {
            MaiKotlinBridge.maiExecute(JSONObject().put("action", "cancelRemoteRead").put("token", token).toString())
        }
    }
    return withContext(Dispatchers.Default) {
        val json = JSONObject(response)
        if (json.has("error")) error(json.getString("error"))
        json.optJSONArray("prompts").objects().map {
            Prompt("host:${it.getString("id")}", it.getString("name"), it.getString("text"))
        }
    }
}

@Composable private fun EditSavedPrompt(prompt: Prompt?, onCancel: () -> Unit, onDelete: () -> Unit,
    onSave: (String, String) -> Unit) {
    var name by rememberSaveable(prompt?.id) { mutableStateOf(prompt?.name.orEmpty()) }
    var text by rememberSaveable(prompt?.id) { mutableStateOf(prompt?.text.orEmpty()) }
    Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(if (prompt == null) "New prompt" else "Edit prompt", style = MaterialTheme.typography.titleLarge)
        OutlinedTextField(name, { name = it }, label = { Text("Name") }, singleLine = true,
            modifier = Modifier.fillMaxWidth())
        OutlinedTextField(text, { text = it }, label = { Text("Message") }, minLines = 3, maxLines = 8,
            supportingText = { Text("Use $argumentsPlaceholder for details you fill in each time.") },
            modifier = Modifier.fillMaxWidth())
        Button(onClick = { onSave(name, text) }, enabled = name.isNotBlank() && text.isNotBlank(),
            modifier = Modifier.fillMaxWidth()) { Text("Save prompt") }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            if (prompt != null) TextButton(onClick = onDelete) { Text("Delete") }
            TextButton(onClick = onCancel) { Text("Cancel") }
        }
    }
}
