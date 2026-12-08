@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.DriveFileMove
import androidx.compose.material.icons.outlined.Archive
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Unarchive
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

private enum class HistoryAction { Menu, Rename, Move, Delete }

internal fun ChatSummary.hasHistoryActions(state: AppState): Boolean =
    if (state.isRemote) canManageRemotely || canOrganizeRemotely else !state.isIncognito

@Composable internal fun ChatHistorySheet(state: AppState, chat: ChatSummary, model: MaiViewModel, draftOnly: Boolean,
    onDelete: (ChatTarget) -> Unit, onDismiss: () -> Unit) {
    var action by rememberSaveable(chat.id) { mutableStateOf(HistoryAction.Menu) }
    val remote = state.isRemote
    val canEdit = if (remote) !state.remote.busy && !state.remote.discovering else !state.generating || state.chatID != chat.id
    val canRename = !draftOnly && (!remote || chat.canManageRemotely)
    val canOrganize = !draftOnly && (!remote || chat.canOrganizeRemotely)
    val canDelete = !remote || chat.canManageRemotely
    val target = ChatTarget(chat.id, state.remote.hostID)
    val canDeleteNow = canEdit && model.importingAttachmentsFor != target.key &&
        (state.draftKey != target.key || !model.hasPendingSend)

    fun organizeRemote(action: String, title: String = "") {
        model.command("remoteOrganizeChat", "hostID" to state.remote.hostID, "id" to chat.id,
            "organizeAction" to action, "title" to title)
    }

    when (action) {
        HistoryAction.Menu -> ModalBottomSheet(onDismissRequest = onDismiss,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) {
                Text(chat.title, Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
                    style = MaterialTheme.typography.titleLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (canRename) {
                    ListItem(headlineContent = { Text("Rename") }, leadingContent = { Icon(Icons.Outlined.Edit, null) },
                        modifier = Modifier.clickable(enabled = canEdit) { action = HistoryAction.Rename })
                }
                if (canOrganize) {
                    ListItem(headlineContent = { Text(if (chat.isPinned) "Unpin" else "Pin to top") },
                        leadingContent = { Icon(Icons.Outlined.PushPin, null) },
                        modifier = Modifier.clickable(enabled = canEdit) {
                            if (remote) organizeRemote(if (chat.isPinned) "unpin" else "pin")
                            else model.command("pinChat", "id" to chat.id, "pinned" to (!chat.isPinned).toString())
                            onDismiss()
                        })
                }
                if (!remote && !draftOnly && !chat.isArchived) {
                    ListItem(headlineContent = { Text("Move to folder") }, leadingContent = { Icon(Icons.AutoMirrored.Outlined.DriveFileMove, null) },
                        modifier = Modifier.clickable { action = HistoryAction.Move })
                }
                if (canOrganize) {
                    ListItem(headlineContent = { Text(if (chat.isArchived) "Restore from archive" else "Archive") },
                        leadingContent = { Icon(if (chat.isArchived) Icons.Outlined.Unarchive else Icons.Outlined.Archive, null) },
                        modifier = Modifier.clickable(enabled = canEdit) {
                            if (remote) organizeRemote(if (chat.isArchived) "restore" else "archive")
                            else model.command("archiveChat", "id" to chat.id, "archived" to (!chat.isArchived).toString())
                            onDismiss()
                        })
                }
                if (canDelete) {
                    ListItem(headlineContent = { Text(if (draftOnly) "Delete draft" else "Delete chat",
                        color = MaterialTheme.colorScheme.error) },
                        leadingContent = { Icon(Icons.Outlined.DeleteOutline, null, tint = MaterialTheme.colorScheme.error) },
                        modifier = Modifier.clickable(enabled = canDeleteNow) { action = HistoryAction.Delete })
                }
            }
        }
        HistoryAction.Rename -> {
            var title by rememberSaveable(chat.id) { mutableStateOf(chat.title) }
            val newTitle = title.trim()
            val canSave = canEdit && canRename && newTitle.isNotEmpty() && newTitle != chat.title
            val save = {
                if (remote) organizeRemote("rename", newTitle)
                else model.command("renameChat", "id" to chat.id, "title" to newTitle)
                onDismiss()
            }
            AlertDialog(onDismissRequest = onDismiss, title = { Text("Rename chat") }, text = {
                OutlinedTextField(title, { title = it }, label = { Text("Chat title") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { if (canSave) save() }))
            }, confirmButton = { TextButton(onClick = save, enabled = canSave) { Text("Save") } },
                dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
        }
        HistoryAction.Move -> MoveChatSheet(state, chat, model, onDismiss)
        HistoryAction.Delete -> AlertDialog(
            onDismissRequest = onDismiss,
            title = { Text(if (draftOnly) "Delete draft?" else "Delete chat?") },
            text = { Text(if (remote) {
                val host = state.remote.hosts.firstOrNull { it.id == target.hostID }?.name ?: "the paired host"
                "Delete “${chat.title}” from $host? It will disappear from other clients too."
            } else if (draftOnly) {
                "This removes the draft and its attachments from this device."
            } else {
                "This removes “${chat.title}” and its draft from this device."
            }) },
            confirmButton = { TextButton(enabled = canDeleteNow, onClick = {
                onDismiss()
                onDelete(target)
            }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
        )
    }
}
