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
import org.mai.kotlin.generated.MaiKotlinBridge

private const val argumentsPlaceholder = "\$ARGUMENTS"

@Composable internal fun SavedPromptsSheet(prompts: List<Prompt>, model: MaiViewModel, canInsert: Boolean,
    onDismiss: () -> Unit, onInsert: (String) -> Unit) {
    var editingID by rememberSaveable { mutableStateOf<String?>(null) }
    var fillingID by rememberSaveable { mutableStateOf<String?>(null) }
    var removingID by rememberSaveable { mutableStateOf<String?>(null) }
    val editing = prompts.firstOrNull { it.id == editingID }
    val filling = prompts.firstOrNull { it.id == fillingID }
    fun insert(prompt: Prompt, details: String = "") {
        if (canInsert) onInsert(MaiKotlinBridge.maiExpandSavedPrompt(prompt.text, details))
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
                if (prompts.isEmpty()) item {
                    Text("Save a message you often reuse.", Modifier.padding(horizontal = 24.dp, vertical = 12.dp))
                }
                items(prompts, key = { it.id }) { prompt ->
                    ListItem(headlineContent = { Text(prompt.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        supportingContent = { Text(prompt.text, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                        trailingContent = { IconButton(onClick = { editingID = prompt.id }) {
                            Icon(Icons.Outlined.Edit, "Edit ${prompt.name}")
                        } },
                        modifier = Modifier.clickable(enabled = canInsert, role = Role.Button, onClickLabel = "Add to draft") {
                            if (argumentsPlaceholder in prompt.text) fillingID = prompt.id else insert(prompt)
                        })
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
