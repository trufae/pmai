package org.mai.kotlin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp

@Composable internal fun RemoteConnectionBanner(
    remote: RemoteState, model: MaiViewModel, modifier: Modifier = Modifier,
) {
    val recovering = remote.connectingConversation || remote.reconnectScheduled
    val scope = arrayOf("hostID" to remote.hostID, "chatID" to remote.conversationID)
    Row(modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        if (recovering) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
        Text(remote.status.ifBlank { "Disconnected" },
            Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.labelLarge)
        if (recovering) TextButton(onClick = { model.command("remoteCancelConnection", *scope) }) {
            Text("Cancel")
        }
        if (!remote.connectingConversation) TextButton(enabled = !remote.busy && !remote.discovering,
            onClick = { model.command("remoteReconnect", *scope) }) {
            Text(if (remote.reconnectScheduled) "Retry now" else "Reconnect")
        }
    }
}
