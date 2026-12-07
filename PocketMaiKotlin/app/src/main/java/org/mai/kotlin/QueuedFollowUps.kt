@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.ScheduleSend
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

@Composable internal fun QueuedFollowUpsBar(count: Int, advancing: Boolean, onOpen: () -> Unit) {
    TextButton(onClick = onOpen) {
        Icon(Icons.Outlined.ScheduleSend, null, Modifier.size(18.dp))
        Spacer(Modifier.width(8.dp))
        Text("$count queued" + if (advancing) "" else " · Paused")
    }
}

@Composable internal fun QueuedFollowUpsSheet(
    items: List<QueuedFollowUp>, inFlightID: String?, canResume: Boolean, canEdit: (QueuedFollowUp) -> Boolean,
    onDismiss: () -> Unit, onResume: () -> Unit, onEdit: (QueuedFollowUp) -> Unit, onRemove: (QueuedFollowUp) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Text("Queued follow-ups", Modifier.padding(horizontal = 24.dp, vertical = 12.dp),
            style = MaterialTheme.typography.titleLarge)
        if (canResume && items.firstOrNull()?.submitted == false) {
            FilledTonalButton(onClick = onResume, modifier = Modifier.padding(horizontal = 24.dp)) {
                Text("Send queued")
            }
        }
        LazyColumn(Modifier.heightIn(min = 180.dp, max = 420.dp), contentPadding = PaddingValues(bottom = 16.dp)) {
            itemsIndexed(items, key = { _, item -> item.id }) { index, item ->
                val sending = item.id == inFlightID
                val files = item.attachments.joinToString(", ") { it.name }
                val caption = when {
                    sending -> "Sending…"
                    item.submitted -> "Check delivery before resending"
                    item.text.isNotBlank() -> files
                    else -> ""
                }
                ListItem(
                    headlineContent = {
                        Text(item.text.trim().ifEmpty { files }, maxLines = 3, overflow = TextOverflow.Ellipsis)
                    },
                    supportingContent = caption.takeIf(String::isNotEmpty)?.let { { Text(it, maxLines = 2, overflow = TextOverflow.Ellipsis) } },
                    trailingContent = {
                        Row {
                            IconButton(enabled = !sending && canEdit(item), onClick = { onEdit(item) }) {
                                Icon(Icons.Outlined.Edit, "Edit queued follow-up ${index + 1}")
                            }
                            IconButton(enabled = !sending, onClick = { onRemove(item) }) {
                                Icon(Icons.Outlined.Close, "Remove queued follow-up ${index + 1}")
                            }
                        }
                    },
                )
            }
        }
    }
}
