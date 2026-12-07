@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Chat
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.DocumentScanner
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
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
    extractImageText: () -> Unit, useOriginalFiles: () -> Unit,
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
    val actions by key(content) {
        produceState(SharedFileActions()) {
            value = withContext(Dispatchers.IO) {
                val markdown = content.uris.singleOrNull()?.takeIf { uri ->
                    runCatching { context.isMarkdownFile(uri) }.getOrDefault(false)
                }
                val images = content.uris.isNotEmpty() && content.uris.all { uri ->
                    val mime = runCatching { context.contentResolver.getType(uri) }.getOrNull() ?: content.mime
                    mime?.startsWith("image/") == true
                }
                SharedFileActions(markdown, images)
            }
        }
    }
    ModalBottomSheet(onDismissRequest = dismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true,
            confirmValueChange = { !share.busy || it != SheetValue.Hidden })) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) {
            Text("Shared content", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                style = MaterialTheme.typography.titleLarge)
            if (content.text.isNotBlank()) Text(content.text, Modifier.padding(horizontal = 24.dp, vertical = 4.dp),
                maxLines = 4, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium)
            if (content.uris.isNotEmpty()) Text(if (content.uris.size == 1) "1 shared file" else "${content.uris.size} shared files",
                Modifier.padding(horizontal = 24.dp, vertical = 4.dp), style = MaterialTheme.typography.bodyMedium)
            share.error?.let { Text(it, Modifier.padding(horizontal = 24.dp, vertical = 8.dp), color = MaterialTheme.colorScheme.error) }
            share.processingText?.let { Text(it, Modifier.padding(horizontal = 24.dp, vertical = 4.dp)) }
            if (share.busy) LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 8.dp))
            actions.markdown?.let { uri ->
                ListItem(headlineContent = { Text("Open Markdown") }, leadingContent = { Icon(Icons.Outlined.Description, null) },
                    modifier = Modifier.clickable(enabled = !share.busy) {
                        context.startActivity(Intent(context, MarkdownViewerActivity::class.java).setData(uri)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                    })
            }
            val extracted = share.extractedText
            if (extracted != null) {
                SelectionContainer(Modifier.padding(horizontal = 24.dp).heightIn(max = 220.dp)
                    .verticalScroll(rememberScrollState())) { Text(extracted) }
                Row(Modifier.padding(horizontal = 16.dp)) {
                    TextButton(onClick = { copyText(context, extracted) }) { Text("Copy text") }
                    TextButton(enabled = !share.busy, onClick = useOriginalFiles) { Text("Use original files") }
                }
            } else if (actions.images) {
                ListItem(headlineContent = { Text("Extract text from images") },
                    leadingContent = { Icon(Icons.Outlined.DocumentScanner, null) },
                    modifier = Modifier.clickable(enabled = !share.busy, onClick = extractImageText))
            }
            if (currentKey != null) ListItem(headlineContent = { Text(if (extracted == null) "Add to current chat" else "Add text to current chat") },
                supportingContent = { Text(currentTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                leadingContent = { Icon(Icons.AutoMirrored.Outlined.Chat, null) },
                modifier = Modifier.clickable(enabled = !share.busy) { addToDraft(currentKey) })
            ListItem(headlineContent = { Text(if (extracted == null) "New chat on this device" else "Add text to a new chat") },
                leadingContent = { Icon(Icons.Outlined.Add, null) },
                modifier = Modifier.clickable(enabled = !share.busy) { addToDraft(null) })
            TextButton(onClick = dismiss, enabled = !share.busy, modifier = Modifier.padding(horizontal = 16.dp)) {
                Text("Cancel")
            }
        }
    }
}

private data class SharedFileActions(val markdown: Uri? = null, val images: Boolean = false)
