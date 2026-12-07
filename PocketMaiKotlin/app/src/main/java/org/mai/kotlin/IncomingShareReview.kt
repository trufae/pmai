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
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable internal fun IncomingShareReview(
    share: IncomingShareState, currentKey: String?, currentTitle: String,
    addToDraft: (String?) -> Unit, importArchive: (Uri) -> Unit, dismiss: () -> Unit,
    extractDocumentText: () -> Unit, useOriginalFiles: () -> Unit,
    transcriptionProviders: List<ProviderInfo>, selectedProviderID: String,
    transcribeAudio: (ProviderInfo, String) -> Unit, cancelTextExtraction: () -> Unit,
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
                val types = content.uris.map { uri -> runCatching { context.contentResolver.getType(uri) }.getOrNull() }
                val extractable = types.isNotEmpty() && types.zip(content.uris).all { (mime, uri) ->
                    val type = mime ?: content.mime
                    type?.startsWith("image/") == true || type == "application/pdf" ||
                        isPdf(type, runCatching { context.sharedFilename(uri) }.getOrNull())
                }
                val audio = types.isNotEmpty() && types.all { mime ->
                    mime.isAudioFileType() || ((mime == null || mime == "application/octet-stream") && content.mime.isAudioFileType())
                }
                SharedFileActions(markdown, extractable, audio, ready = true)
            }
        }
    }
    var chooseAudioProvider by rememberSaveable(content) { mutableStateOf(false) }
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
                    if (!actions.audio) TextButton(enabled = !share.busy, onClick = useOriginalFiles) { Text("Use original files") }
                }
            } else if (actions.extractable) {
                ListItem(headlineContent = { Text("Extract text") },
                    leadingContent = { Icon(Icons.Outlined.DocumentScanner, null) },
                    modifier = Modifier.clickable(enabled = !share.busy, onClick = extractDocumentText))
            } else if (actions.audio) {
                ListItem(headlineContent = { Text("Transcribe audio") }, leadingContent = { Icon(Icons.Outlined.GraphicEq, null) },
                    modifier = Modifier.clickable(enabled = !share.busy) { chooseAudioProvider = true })
            }
            if ((actions.ready || content.uris.isEmpty()) && (!actions.audio || extracted != null)) {
                if (currentKey != null) ListItem(headlineContent = { Text(if (extracted == null) "Add to current chat" else "Add text to current chat") },
                    supportingContent = { Text(currentTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    leadingContent = { Icon(Icons.AutoMirrored.Outlined.Chat, null) },
                    modifier = Modifier.clickable(enabled = !share.busy) { addToDraft(currentKey) })
                ListItem(headlineContent = { Text(if (extracted == null) "New chat on this device" else "Add text to a new chat") },
                    leadingContent = { Icon(Icons.Outlined.Add, null) },
                    modifier = Modifier.clickable(enabled = !share.busy) { addToDraft(null) })
            }
            TextButton(onClick = if (share.processingText == null) dismiss else cancelTextExtraction,
                enabled = !share.adding, modifier = Modifier.padding(horizontal = 16.dp)) {
                Text("Cancel")
            }
        }
    }
    if (chooseAudioProvider && actions.audio) AudioTranscriptionDialog(transcriptionProviders, selectedProviderID,
        onDismiss = { chooseAudioProvider = false }, onTranscribe = { provider, model ->
            chooseAudioProvider = false
            transcribeAudio(provider, model)
        })
}

private data class SharedFileActions(val markdown: Uri? = null, val extractable: Boolean = false, val audio: Boolean = false, val ready: Boolean = false)

@Composable private fun AudioTranscriptionDialog(providers: List<ProviderInfo>, selectedProviderID: String,
    onDismiss: () -> Unit, onTranscribe: (ProviderInfo, String) -> Unit) {
    var chosenID by rememberSaveable { mutableStateOf(selectedProviderID) }
    val provider = providers.firstOrNull { it.id == chosenID } ?: providers.firstOrNull()
    var choosing by rememberSaveable { mutableStateOf(false) }
    var model by rememberSaveable(provider?.id) { mutableStateOf("") }
    AlertDialog(onDismissRequest = onDismiss, title = { Text("Transcribe audio") }, text = {
        if (provider == null) Text("Set up an OpenAI-compatible provider that supports audio transcription in Settings.")
        else Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            val host = Uri.parse(provider.baseURL).host
            val destination = if (host.isNullOrBlank() || host == provider.name) provider.name else "${provider.name} ($host)"
            Text("Send the audio to $destination for transcription.")
            if (providers.size > 1) Box {
                OutlinedButton(onClick = { choosing = true }) { Text("Choose provider") }
                DropdownMenu(expanded = choosing, onDismissRequest = { choosing = false }) {
                    for (candidate in providers) DropdownMenuItem(text = { Text(candidate.name) }, onClick = {
                        chosenID = candidate.id
                        choosing = false
                    })
                }
            }
            OutlinedTextField(value = model, onValueChange = { model = it.take(128) },
                label = { Text("Transcription model (optional)") }, singleLine = true)
        }
    }, confirmButton = {
        if (provider == null) TextButton(onClick = onDismiss) { Text("Done") }
        else TextButton(onClick = { onTranscribe(provider, model.trim()) }) { Text("Transcribe") }
    }, dismissButton = {
        if (provider != null) TextButton(onClick = onDismiss) { Text("Cancel") }
    })
}
