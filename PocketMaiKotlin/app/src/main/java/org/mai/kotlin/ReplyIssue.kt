package org.mai.kotlin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import java.text.NumberFormat

@OptIn(ExperimentalLayoutApi::class)
@Composable internal fun ReplyIssue(retry: ReplyRetry?, error: String,
    onRetry: (() -> Unit)? = null, onChangeModel: (() -> Unit)? = null) {
    val colors = MaterialTheme.colorScheme
    val title = if (retry == null) "Couldn’t finish the reply" else {
        val delay = NumberFormat.getNumberInstance().apply { maximumFractionDigits = 1 }.format(retry.delaySeconds)
        "Retry ${retry.attempt} of ${retry.limit} · ${delay}s delay"
    }
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.medium,
        color = if (retry == null) colors.errorContainer else colors.surfaceContainerHigh,
        contentColor = if (retry == null) colors.onErrorContainer else colors.onSurface,
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (retry == null) Icon(Icons.Outlined.ErrorOutline, null, Modifier.size(20.dp))
                else CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                Text(title, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = MaterialTheme.typography.titleSmall)
            }
            SelectionContainer {
                Text(retry?.error ?: error, style = MaterialTheme.typography.bodyMedium)
            }
            if (retry == null && (onRetry != null || onChangeModel != null)) {
                val buttons = ButtonDefaults.textButtonColors(contentColor = colors.onErrorContainer)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (onRetry != null) TextButton(onClick = onRetry, colors = buttons) { Text("Try again") }
                    if (onChangeModel != null) TextButton(onClick = onChangeModel, colors = buttons) { Text("Change model") }
                }
            }
        }
    }
}
