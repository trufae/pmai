@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

internal fun AppState.canPin(message: Message): Boolean =
    !busy && (message.role == "user" || message.role == "assistant") &&
        (!isRemote || (remote.connected && remote.canPinMessages && message.remoteID.isNotEmpty()))

internal fun AppState.togglePin(message: Message, model: MaiViewModel) {
    val pinned = (!message.isPinned).toString()
    if (isRemote) model.command("remotePinMessage", "id" to message.id, "hostID" to remote.hostID,
        "conversationID" to remote.conversationID, "pinned" to pinned)
    else model.command("pinMessage", "id" to message.id, "conversationID" to chatID, "pinned" to pinned)
}

@Composable internal fun PinnedMessagesBar(count: Int, onClick: () -> Unit) {
    Surface(color = MaterialTheme.colorScheme.surfaceContainerLow) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button, onClick = onClick)
                .padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(Icons.Outlined.PushPin, null, Modifier.size(20.dp))
            Text(if (count == 1) "Pinned message" else "Pinned messages ($count)", Modifier.weight(1f),
                style = MaterialTheme.typography.labelLarge)
            Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null, Modifier.size(20.dp))
        }
    }
}

@Composable internal fun PinnedMessagesSheet(state: AppState, messages: List<Message>, model: MaiViewModel,
    onDismiss: () -> Unit, onSelect: (Message) -> Unit) {
    val context = LocalContext.current
    ModalBottomSheet(onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Text("Pinned messages", Modifier.padding(horizontal = 24.dp, vertical = 8.dp),
            style = MaterialTheme.typography.titleLarge)
        LazyColumn(contentPadding = PaddingValues(bottom = 16.dp)) {
            items(messages, key = { it.id }) { message ->
                val preview = remember(message, context) {
                    transcriptMarkdown(context).toMarkdown(message.text.trimStart().take(500)).toString().trim()
                        .ifEmpty { message.attachments.firstOrNull()?.name ?: "Message" }
                }
                ListItem(
                    headlineContent = { Text(preview, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                    trailingContent = {
                        IconButton(onClick = { state.togglePin(message, model) }, enabled = state.canPin(message)) {
                            Icon(Icons.Outlined.PushPin, "Unpin message")
                        }
                    },
                    modifier = Modifier.clickable(role = Role.Button, onClickLabel = "Jump to message") { onSelect(message) },
                )
            }
        }
    }
}
