@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Chat
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable internal fun IncomingShareReview(
    share: IncomingShareState, currentKey: String?, currentTitle: String,
    addToDraft: (String?) -> Unit, importArchive: (Uri) -> Unit, dismiss: () -> Unit,
) {
    val content = share.content
    if (content == null) {
        share.error?.let { message ->
            AlertDialog(onDismissRequest = dismiss, title = { Text("Could not open share") },
                text = { Text(message) }, confirmButton = { TextButton(onClick = dismiss) { Text("OK") } })
        }
        return
    }
    if (content.archive) {
        AlertDialog(onDismissRequest = dismiss, title = { Text("Import conversation file?") },
            text = { Text("Add its conversations and attachments to this device.") },
            confirmButton = {
                TextButton(onClick = { dismiss(); importArchive(content.uris.single()) }) { Text("Import") }
            },
            dismissButton = { TextButton(onClick = dismiss) { Text("Cancel") } })
        return
    }
    val context = LocalContext.current
    val singleFile = content.uris.singleOrNull()
    val markdownFile by produceState<Uri?>(null, singleFile) {
        value = withContext(Dispatchers.IO) {
            singleFile?.takeIf { uri -> runCatching { context.isMarkdownFile(uri) }.getOrDefault(false) }
        }
    }
    ModalBottomSheet(onDismissRequest = dismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true,
            confirmValueChange = { !share.adding || it != SheetValue.Hidden })) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) {
            Text("Shared content", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                style = MaterialTheme.typography.titleLarge)
            if (content.text.isNotBlank()) Text(content.text, Modifier.padding(horizontal = 24.dp, vertical = 4.dp),
                maxLines = 4, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium)
            if (content.uris.isNotEmpty()) Text(if (content.uris.size == 1) "1 shared file" else "${content.uris.size} shared files",
                Modifier.padding(horizontal = 24.dp, vertical = 4.dp), style = MaterialTheme.typography.bodyMedium)
            share.error?.let { Text(it, Modifier.padding(horizontal = 24.dp, vertical = 8.dp), color = MaterialTheme.colorScheme.error) }
            if (share.adding) LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 8.dp))
            markdownFile?.let { uri ->
                ListItem(headlineContent = { Text("Open Markdown") }, leadingContent = { Icon(Icons.Outlined.Description, null) },
                    modifier = Modifier.clickable(enabled = !share.adding) {
                        context.startActivity(Intent(context, MarkdownViewerActivity::class.java).setData(uri)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                    })
            }
            if (currentKey != null) ListItem(headlineContent = { Text("Current chat") },
                supportingContent = { Text(currentTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                leadingContent = { Icon(Icons.AutoMirrored.Outlined.Chat, null) },
                modifier = Modifier.clickable(enabled = !share.adding) { addToDraft(currentKey) })
            ListItem(headlineContent = { Text("New chat on this device") },
                leadingContent = { Icon(Icons.Outlined.Add, null) },
                modifier = Modifier.clickable(enabled = !share.adding) { addToDraft(null) })
            TextButton(onClick = dismiss, enabled = !share.adding, modifier = Modifier.padding(horizontal = 16.dp)) {
                Text("Cancel")
            }
        }
    }
}
