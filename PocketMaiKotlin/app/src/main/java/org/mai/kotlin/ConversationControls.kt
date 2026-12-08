@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.Intent
import android.content.ActivityNotFoundException
import android.net.Uri
import android.view.KeyEvent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

internal enum class DraftAttachmentSource { Photos, Documents }

internal fun Modifier.handleHardwareEnter(onSend: () -> Unit, onNewLine: () -> Unit): Modifier = onPreviewKeyEvent {
    val event = it.nativeKeyEvent
    val enter = event.keyCode == KeyEvent.KEYCODE_ENTER || event.keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER
    val hardware = event.device?.isVirtual == false && event.flags and KeyEvent.FLAG_SOFT_KEYBOARD == 0
    if (!enter || !hardware) return@onPreviewKeyEvent false
    val action = when {
        event.hasNoModifiers() -> onSend
        event.hasModifiers(KeyEvent.META_SHIFT_ON) -> onNewLine
        else -> return@onPreviewKeyEvent false
    }
    if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) action()
    true
}

@Composable internal fun rememberDraftAttachmentPicker(state: AppState, model: MaiViewModel): (String, DraftAttachmentSource) -> Unit {
    var pickerTarget by rememberSaveable { mutableStateOf<String?>(null) }
    var pickerCanAttachImages by rememberSaveable { mutableStateOf(false) }
    fun receive(uris: List<Uri>, mimeHint: String? = null) {
        val target = pickerTarget ?: return
        pickerTarget = null
        model.importDraftAttachments(target, uris, pickerCanAttachImages, mimeHint)
    }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(8)) { receive(it, "image/*") }
    val documents = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { receive(it) }
    val error = model.attachmentError
    if (error != null) AlertDialog(
        onDismissRequest = model::dismissAttachmentError,
        title = { Text("Could not attach file") },
        text = { Text(error) },
        confirmButton = { TextButton(onClick = model::dismissAttachmentError) { Text("OK") } },
    )
    return { key, source ->
        if (pickerTarget == null) {
            pickerTarget = key
            pickerCanAttachImages = state.canAttachImagesTo(key)
            try {
                when (source) {
                    DraftAttachmentSource.Photos ->
                        photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                    DraftAttachmentSource.Documents -> documents.launch(arrayOf("*/*"))
                }
            } catch (_: ActivityNotFoundException) {
                pickerTarget = null
                model.attachmentPickerUnavailable()
            }
        }
    }
}

@Composable internal fun AttachmentButton(
    state: AppState, importing: Boolean, pick: (String, DraftAttachmentSource) -> Unit, onWorkspace: () -> Unit,
    onSavedPrompts: (() -> Unit)?,
) {
    var menu by remember { mutableStateOf(false) }
    val draftKey = state.draftKey
    Box {
        IconButton(onClick = { menu = true }, enabled = draftKey != null && !importing &&
            (!state.busy || state.activeReplyID.isNotEmpty()), modifier = Modifier.size(48.dp)) {
            if (importing) CircularProgressIndicator(Modifier.size(20.dp))
            else Icon(Icons.Outlined.Add, "Add to message")
        }
        DropdownMenu(menu, { menu = false }) {
            DropdownMenuItem(
                text = { Text(if (state.canAttachImagesTo(draftKey)) "Photos" else "Text from photos") },
                leadingIcon = { Icon(Icons.Outlined.Photo, null) },
                onClick = {
                    if (draftKey != null) pick(draftKey, DraftAttachmentSource.Photos)
                    menu = false
                })
            DropdownMenuItem(text = { Text(if (state.isRemote) "Attach document" else "Documents") },
                leadingIcon = { Icon(Icons.Outlined.Description, null) },
                onClick = {
                    if (draftKey != null) pick(draftKey, DraftAttachmentSource.Documents)
                    menu = false
                })
            DropdownMenuItem(text = { Text("Saved prompts") }, leadingIcon = { Icon(Icons.Outlined.BookmarkBorder, null) },
                enabled = onSavedPrompts != null, onClick = {
                    menu = false
                    onSavedPrompts?.invoke()
                })
            if (state.isRemote && state.remote.backend != "openCode" && state.remote.folder.isNotBlank()) {
                DropdownMenuItem(
                    text = { Text("Upload to workspace") },
                    leadingIcon = { Icon(Icons.Outlined.UploadFile, null) },
                    onClick = { menu = false; onWorkspace() },
                )
            }
        }
    }
}

@Composable internal fun ComposerAttachments(items: List<Attachment>, onRemove: (Attachment) -> Unit) {
    if (items.isEmpty()) return
    var preview by remember { mutableStateOf<Attachment?>(null) }
    LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp), contentPadding = PaddingValues(bottom = 8.dp)) {
        items(items, key = { it.path }) { attachment ->
            Surface(shape = CircleShape, color = MaterialTheme.colorScheme.secondaryContainer) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Row(Modifier.clickable(onClickLabel = "Preview file") { preview = attachment }
                        .heightIn(min = 48.dp).padding(start = 12.dp, end = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(if (attachment.mime.startsWith("image/")) Icons.Outlined.Image else Icons.Outlined.Description,
                            null, Modifier.size(18.dp))
                        Text(attachment.name, Modifier.widthIn(max = 170.dp), maxLines = 1, overflow = TextOverflow.Ellipsis,
                            style = MaterialTheme.typography.labelLarge)
                    }
                    IconButton(onClick = { onRemove(attachment) }) {
                        Icon(Icons.Outlined.Close, "Remove ${attachment.name}", Modifier.size(18.dp))
                    }
                }
            }
        }
    }
    preview?.takeIf { it in items }?.let { AttachmentPreview(it) { preview = null } }
}

@Composable internal fun MessageAttachments(items: List<Attachment>) {
    var preview by remember { mutableStateOf<Attachment?>(null) }
    items.forEach { attachment ->
        if (attachment.mime.startsWith("image/") && attachment.path.isNotEmpty()) {
            val bitmap = rememberAttachmentThumbnail(attachment.path)
            if (bitmap != null) Image(bitmap, attachment.name, Modifier.fillMaxWidth().heightIn(max = 260.dp)
                .padding(bottom = 8.dp).clickable(onClickLabel = "Preview image") { preview = attachment },
                contentScale = ContentScale.Fit)
        } else Row(Modifier.padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(Icons.Outlined.Description, null, Modifier.size(18.dp))
            Text(attachment.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelLarge)
        }
    }
    preview?.takeIf { it in items }?.let { AttachmentPreview(it) { preview = null } }
}

@Composable internal fun MessageActions(message: Message, retryPrompt: Message?, state: AppState, model: MaiViewModel,
    onReadAloud: () -> Unit, onQuote: (() -> Unit)?, onDismiss: () -> Unit) {
    val context = LocalContext.current
    var editing by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var resubmitting by remember { mutableStateOf(false) }
    var restarting by remember { mutableStateOf(false) }
    var editedText by remember { mutableStateOf(message.text) }
    val remoteReady = state.remote.canRewind && message.remoteID.isNotEmpty()
    val canEdit = !state.busy && message.role in listOf("user", "assistant") && (!state.isRemote || (remoteReady && message.role == "user"))
    val canDelete = !state.busy && (!state.isRemote || remoteReady)
    val retryReply = message.role == "assistant"
    val canRetry = !state.busy && if (state.isRemote) {
        state.remote.connected && message.remoteID.isNotEmpty() && when (message.role) {
            "user" -> state.remote.canReplayPrompt || state.remote.canRewind
            "assistant" -> state.remote.canReplayPrompt
            else -> false
        }
    } else retryPrompt != null && state.model.isNotEmpty()
    if (!editing && !deleting && !resubmitting) ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) {
            Text("Message actions", Modifier.padding(horizontal = 24.dp, vertical = 12.dp), style = MaterialTheme.typography.titleLarge)
            if (!state.isIncognito && message.role == "assistant" && message.text.isNotBlank()) {
                MessageActionRow("Read aloud", Icons.AutoMirrored.Outlined.VolumeUp) {
                    onDismiss()
                    onReadAloud()
                }
            }
            MessageActionRow("Copy", Icons.Outlined.ContentCopy) {
                copyText(context, message.text)
                onDismiss()
            }
            if (onQuote != null) MessageActionRow("Quote in draft", Icons.Outlined.FormatQuote) {
                onDismiss()
                onQuote()
            }
            if (!state.isIncognito) MessageActionRow("Share", Icons.Outlined.Share) {
                val share = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, message.text)
                }
                context.startActivity(Intent.createChooser(share, "Share message"))
                onDismiss()
            }
            if (state.canPin(message)) MessageActionRow(if (message.isPinned) "Unpin message" else "Pin message", Icons.Outlined.PushPin) {
                state.togglePin(message, model)
                onDismiss()
            }
            if (canEdit) MessageActionRow(if (state.isRemote) "Edit and resend" else "Edit", Icons.Outlined.Edit) {
                editing = true
            }
            if (canRetry) {
                MessageActionRow(if (retryReply) "Retry response" else "Retry from here", Icons.Outlined.Refresh) {
                    restarting = false
                    resubmitting = true
                }
                if (!retryReply) MessageActionRow("Restart from here", Icons.Outlined.RestartAlt) {
                    restarting = true
                    resubmitting = true
                }
            }
            if (canDelete) {
                MessageActionRow(if (state.isRemote) "Delete from here" else "Delete", Icons.Outlined.DeleteOutline) {
                    deleting = true
                }
            }
        }
    }
    val retryLabel = when {
        restarting -> "Restart from here"
        retryReply -> "Retry response"
        else -> "Retry from here"
    }
    if (resubmitting) AlertDialog(onDismissRequest = onDismiss, title = { Text("$retryLabel?") },
        text = { Text(when {
            restarting -> "All current messages will be removed before starting again from this message."
            retryReply -> "The preceding prompt will be resent. Its response and any later messages will be removed."
            else -> "Messages after this point will be removed before the response is regenerated."
        }) },
        confirmButton = { TextButton(onClick = {
            val action = if (state.isRemote) { if (restarting) "remoteRestart" else "remoteRetry" }
                else { if (restarting) "restartMessage" else "retryMessage" }
            val target = if (state.isRemote) message else retryPrompt
            target?.let { model.command(action, "id" to it.id) }
            onDismiss()
        }, enabled = canRetry) { Text(retryLabel) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
    if (editing) AlertDialog(onDismissRequest = onDismiss, title = { Text(if (state.isRemote) "Edit and resend" else "Edit message") },
        text = { OutlinedTextField(editedText, { editedText = it }, minLines = 4, maxLines = 12, modifier = Modifier.fillMaxWidth()) },
        confirmButton = { TextButton(onClick = { model.command(if (state.isRemote) "remoteEdit" else "editMessage", "id" to message.id, "text" to editedText); onDismiss() },
            enabled = canEdit && (editedText.isNotBlank() || message.attachments.isNotEmpty())) { Text(if (state.isRemote) "Resend" else "Save") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
    if (deleting) AlertDialog(onDismissRequest = onDismiss, title = { Text(if (state.isRemote) "Delete this message and later messages?" else "Delete message?") },
        text = { Text(if (state.isRemote) "The remote host will rewind this conversation to before this message." else "This removes the message from the conversation.") },
        confirmButton = { TextButton(enabled = canDelete,
            onClick = { model.command(if (state.isRemote) "remoteDelete" else "deleteMessage", "id" to message.id); onDismiss() }) { Text("Delete") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
}

@Composable private fun MessageActionRow(label: String, icon: ImageVector, onClick: () -> Unit) {
    ListItem(
        headlineContent = { Text(label) },
        leadingContent = { Icon(icon, null) },
        colors = ListItemDefaults.colors(containerColor = androidx.compose.ui.graphics.Color.Transparent),
        modifier = Modifier.clickable(onClick = onClick),
    )
}

internal const val archivedFolderID = "archived"

@Composable internal fun FolderSelector(state: AppState, model: MaiViewModel) {
    var menu by remember { mutableStateOf(false) }
    var managing by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        Box(Modifier.weight(1f)) {
            TextButton(onClick = { menu = true }) {
                Icon(Icons.Outlined.Folder, null); Spacer(Modifier.width(8.dp))
                Text(when (state.folderID) {
                    "all" -> "All chats"
                    "unfiled" -> "Unfiled"
                    archivedFolderID -> "Archived"
                    else -> state.folders.firstOrNull { it.id == state.folderID }?.name ?: "All chats"
                })
                Icon(Icons.Outlined.ArrowDropDown, null)
            }
            DropdownMenu(menu, { menu = false }) {
                (listOf(ChatFolder("all", "All chats"), ChatFolder("unfiled", "Unfiled")) + state.folders).forEach { folder ->
                    DropdownMenuItem(text = { Text(folder.name) }, onClick = { menu = false; model.command("selectFolder", "id" to folder.id) })
                }
                DropdownMenuItem(text = { Text("Archived") }, leadingIcon = { Icon(Icons.Outlined.Archive, null) },
                    onClick = { menu = false; model.command("selectFolder", "id" to archivedFolderID) })
            }
        }
        IconButton(onClick = { managing = true }) { Icon(Icons.Outlined.CreateNewFolder, "Manage conversation folders") }
    }
    if (managing) FolderManager(state, model, onDismiss = { managing = false })
}

@Composable internal fun MoveChatSheet(state: AppState, chat: ChatSummary, model: MaiViewModel, onDismiss: () -> Unit) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.padding(20.dp)) {
            Text("Move ${chat.title}", style = MaterialTheme.typography.titleLarge)
            (listOf(ChatFolder("unfiled", "Unfiled")) + state.folders).forEach { folder ->
                TextButton(onClick = { model.command("moveChat", "id" to chat.id, "folderID" to folder.id); onDismiss() }, modifier = Modifier.fillMaxWidth()) { Icon(Icons.Outlined.Folder, null); Spacer(Modifier.width(12.dp)); Text(folder.name) }
            }
        }
    }
}

@Composable private fun FolderManager(state: AppState, model: MaiViewModel, onDismiss: () -> Unit) {
    var editing by remember { mutableStateOf<ChatFolder?>(null) }
    var creating by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<ChatFolder?>(null) }
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.padding(20.dp)) {
            Text("Conversation folders", style = MaterialTheme.typography.headlineSmall)
            TextButton(onClick = { creating = true }) { Icon(Icons.Outlined.Add, null); Spacer(Modifier.width(8.dp)); Text("New folder") }
            state.folders.forEach { folder ->
                ListItem(headlineContent = { Text(folder.name) }, leadingContent = { Icon(Icons.Outlined.Folder, null) }, trailingContent = { Row {
                    IconButton(onClick = { editing = folder }) { Icon(Icons.Outlined.Edit, "Rename ${folder.name}") }
                    IconButton(onClick = { removing = folder }) { Icon(Icons.Outlined.DeleteOutline, "Delete ${folder.name}") }
                } })
            }
        }
    }
    if (creating || editing != null) {
        var name by remember(editing?.id) { mutableStateOf(editing?.name.orEmpty()) }
        AlertDialog(onDismissRequest = { creating = false; editing = null }, title = { Text(if (creating) "New folder" else "Rename folder") },
            text = { OutlinedTextField(name, { name = it }, label = { Text("Folder name") }, singleLine = true) },
            confirmButton = { TextButton(onClick = { model.command("saveFolder", "id" to editing?.id.orEmpty(), "name" to name); creating = false; editing = null }, enabled = name.isNotBlank()) { Text("Save") } },
            dismissButton = { TextButton(onClick = { creating = false; editing = null }) { Text("Cancel") } })
    }
    removing?.let { folder -> AlertDialog(onDismissRequest = { removing = null }, title = { Text("Delete ${folder.name}?") }, text = { Text("Its conversations will move to Unfiled.") },
        confirmButton = { TextButton(onClick = { model.command("removeFolder", "id" to folder.id); removing = null }) { Text("Delete folder") } }, dismissButton = { TextButton(onClick = { removing = null }) { Text("Cancel") } }) }
}
