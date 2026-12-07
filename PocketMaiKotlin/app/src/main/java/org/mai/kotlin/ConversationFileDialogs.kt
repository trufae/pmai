@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
package org.mai.kotlin

import android.app.Activity
import android.content.Intent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material.icons.outlined.Save
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.io.File

@Composable internal fun ConversationFileDialogs(
    app: AppState,
    files: ConversationFiles,
    showSettings: Boolean,
    closeSettings: () -> Unit,
    viewChats: () -> Unit,
) {
    val context = LocalContext.current
    val transfer by files.state.collectAsStateWithLifecycle()
    var launchError by remember { mutableStateOf<String?>(null) }
    var pendingFile by rememberSaveable { mutableStateOf<String?>(null) }
    val savePicker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val file = pendingFile?.let(::File)
        pendingFile = null
        val uri = result.data?.data?.takeIf { result.resultCode == Activity.RESULT_OK }
        if (file != null && uri != null) files.save(file, uri)
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            closeSettings()
            files.import(uri)
        }
    }
    if (showSettings) {
        ModalBottomSheet(onDismissRequest = closeSettings,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            Column(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
                Text("Conversation files", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                    style = MaterialTheme.typography.titleLarge)
                ListItem(headlineContent = { Text("Import conversations") },
                    supportingContent = { Text("Open a PocketMai conversation file") },
                    leadingContent = { Icon(Icons.Outlined.FolderOpen, null) },
                    modifier = Modifier.clickable { picker.launch(arrayOf("*/*")) })
                ListItem(headlineContent = { Text("Save conversation backup") },
                    supportingContent = { Text("Include messages and attachments") },
                    leadingContent = { Icon(Icons.Outlined.Save, null) },
                    modifier = Modifier.clickable(enabled = app.chats.isNotEmpty() && !app.generating) {
                        closeSettings()
                        files.export(saveToFiles = true)
                    })
            }
        }
    }
    when (val result = transfer) {
        ConversationTransfer.Idle -> Unit
        is ConversationTransfer.Working -> AlertDialog(onDismissRequest = {},
            title = { Text(result.description) },
            text = { LinearProgressIndicator(Modifier.fillMaxWidth()) }, confirmButton = {})
        is ConversationTransfer.Share -> LaunchedEffect(result) {
            files.dismiss()
            try {
                shareConversationFile(context, result.file, result.mime)
            } catch (failure: Exception) {
                launchError = failure.localizedMessage ?: "The share sheet could not open."
            }
        }
        is ConversationTransfer.PickDestination -> LaunchedEffect(result) {
            pendingFile = result.file.path
            files.dismiss()
            try {
                savePicker.launch(Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType(result.mime).putExtra(Intent.EXTRA_TITLE, result.file.name))
            } catch (failure: Exception) {
                pendingFile = null
                launchError = failure.localizedMessage ?: "The file picker could not open."
            }
        }
        is ConversationTransfer.Saved -> AlertDialog(onDismissRequest = files::dismiss,
            title = { Text("Saved to Files") }, text = { Text(result.filename) },
            confirmButton = { TextButton(onClick = files::dismiss) { Text("Done") } })
        is ConversationTransfer.Imported -> AlertDialog(onDismissRequest = files::dismiss,
            title = { Text(if (result.failed == 0) "Import complete" else "Import results") },
            text = {
                val imported = if (result.imported == 1) "Imported 1 conversation." else "Imported ${result.imported} conversations."
                val skipped = if (result.skipped == 0) "" else "\n${result.skipped} already on this device."
                val failed = if (result.failed == 0) "" else "\nCould not save ${result.failed}. ${result.error.orEmpty()}"
                Text(imported + skipped + failed)
            },
            confirmButton = {
                TextButton(onClick = { files.dismiss(); viewChats() }) { Text("View chats") }
            },
            dismissButton = { TextButton(onClick = files::dismiss) { Text("Done") } })
        is ConversationTransfer.Failed -> AlertDialog(onDismissRequest = files::dismiss,
            title = { Text("Could not transfer conversations") }, text = { Text(result.message) },
            confirmButton = { TextButton(onClick = files::dismiss) { Text("OK") } })
    }
    launchError?.let { message ->
        AlertDialog(onDismissRequest = { launchError = null }, title = { Text("Could not open conversation file") },
            text = { Text(message) }, confirmButton = { TextButton(onClick = { launchError = null }) { Text("OK") } })
    }
}

@Composable internal fun ConversationExportSheet(
    local: Boolean,
    archiveEnabled: Boolean,
    close: () -> Unit,
    export: (ConversationExportFormat, Boolean) -> Unit,
) {
    var selected by rememberSaveable { mutableStateOf(ConversationExportFormat.Markdown) }
    val canExport = selected != ConversationExportFormat.PocketMai || (local && archiveEnabled)
    ModalBottomSheet(onDismissRequest = close,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) {
            Text("Export conversation", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                style = MaterialTheme.typography.titleLarge)
            Column(Modifier.selectableGroup()) {
                for (format in ConversationExportFormat.entries) {
                    val archive = format == ConversationExportFormat.PocketMai
                    if (archive && !local) continue
                    val enabled = !archive || archiveEnabled
                    ListItem(headlineContent = { Text(format.title) },
                        supportingContent = if (archive) ({ Text("Continue this chat in PocketMai or pmai") }) else null,
                        leadingContent = { RadioButton(selected = selected == format, onClick = null, enabled = enabled) },
                        modifier = Modifier.selectable(selected = selected == format, enabled = enabled, role = Role.RadioButton,
                            onClick = { selected = format }))
                }
            }
            FlowRow(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                OutlinedButton(enabled = canExport, onClick = { close(); export(selected, false) }) { Text("Share") }
                Button(enabled = canExport, onClick = { close(); export(selected, true) }) { Text("Save to Files") }
            }
        }
    }
}
