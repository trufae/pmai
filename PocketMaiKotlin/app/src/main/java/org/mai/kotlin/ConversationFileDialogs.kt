@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material.icons.outlined.Save
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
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
    var pendingBackup by rememberSaveable { mutableStateOf<String?>(null) }
    val backupPicker = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { uri ->
        val file = pendingBackup?.let(::File)
        pendingBackup = null
        if (file != null && uri != null) files.saveBackup(file, uri)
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
        is ConversationTransfer.PickBackupDestination -> LaunchedEffect(result) {
            pendingBackup = result.file.path
            files.dismiss()
            try {
                backupPicker.launch(result.file.name)
            } catch (failure: Exception) {
                pendingBackup = null
                launchError = failure.localizedMessage ?: "The file picker could not open."
            }
        }
        ConversationTransfer.BackupSaved -> AlertDialog(onDismissRequest = files::dismiss,
            title = { Text("Conversation backup saved") },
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

@Composable internal fun ConversationShareSheet(
    local: Boolean,
    archiveEnabled: Boolean,
    close: () -> Unit,
    shareArchive: () -> Unit,
    shareDocument: (ConversationDocument) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = close,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
            Text("Share conversation", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                style = MaterialTheme.typography.titleLarge)
            if (local) ListItem(headlineContent = { Text("PocketMai file") },
                supportingContent = { Text("Continue this chat in PocketMai or pmai") },
                leadingContent = { Icon(Icons.Outlined.FolderOpen, null) },
                modifier = Modifier.clickable(enabled = archiveEnabled) { close(); shareArchive() })
            for (document in ConversationDocument.entries) {
                ListItem(headlineContent = { Text(document.title) }, leadingContent = { Icon(Icons.Outlined.Description, null) },
                    modifier = Modifier.clickable { close(); shareDocument(document) })
            }
        }
    }
}
