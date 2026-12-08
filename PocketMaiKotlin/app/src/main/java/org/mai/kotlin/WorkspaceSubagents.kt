package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.util.UUID
import kotlin.coroutines.resume

private data class WorkspaceSubagent(
    val id: String, val name: String, val detail: String, val state: String, val nesting: Int, val active: Boolean,
) {
    val status: String
        get() = when (state) {
            "waitingForApproval" -> "Waiting for approval"
            "waitingForInput" -> "Waiting for input"
            else -> state.replaceFirstChar { it.uppercase() }
        }
}

private data class SubagentMessage(val label: String, val text: String)
private data class SubagentResponse(val agents: List<WorkspaceSubagent>, val messages: List<SubagentMessage>)

private suspend fun requestSubagents(hostID: String, chatID: String, agentID: String?): SubagentResponse {
    val token = UUID.randomUUID().toString()
    val request = JSONObject().put("token", token).put("hostID", hostID).put("chatID", chatID)
    if (agentID != null) request.put("agentID", agentID)
    val response = suspendCancellableCoroutine<String> { continuation ->
        MaiKotlinBridge.maiWorkspaceAgents(request.toString()) { continuation.resume(it) }
        continuation.invokeOnCancellation {
            MaiKotlinBridge.maiExecute(JSONObject().put("action", "cancelWorkspaceAgentRequest").put("token", token).toString())
        }
    }
    return withContext(Dispatchers.Default) {
        val json = JSONObject(response)
        if (json.has("error")) error(json.getString("error"))
        SubagentResponse(
            agents = json.optJSONArray("agents").objects().map {
                WorkspaceSubagent(it.getString("id"), it.getString("name"), it.optString("detail"), it.optString("state"),
                    it.optInt("nesting"), it.optBoolean("active"))
            },
            messages = json.optJSONArray("messages").objects().map {
                SubagentMessage(it.getString("label"), it.getString("text"))
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun WorkspaceSubagentsPane(remote: RemoteState, chatID: String, agentID: String?, refresh: Int,
    onSelect: (String) -> Unit, onRetry: () -> Unit, reconnect: () -> Unit) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val parentReplyID = remote.activeReplyID.takeIf { agentID == null }.orEmpty()
    var result by remember(remote.hostID, chatID, agentID) { mutableStateOf<SubagentResponse?>(null) }
    var failure by remember(remote.hostID, chatID, agentID) { mutableStateOf("") }
    LaunchedEffect(lifecycle, remote.hostID, chatID, agentID, remote.connected, refresh, parentReplyID) {
        if (!remote.connected) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            failure = ""
            try {
                while (true) {
                    val response = requestSubagents(remote.hostID, chatID, agentID)
                    result = response
                    val active = if (agentID == null) response.agents.any { it.active }
                        else response.agents.any { it.id == agentID && it.active }
                    if (!active && parentReplyID.isBlank()) break
                    delay(5_000)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                failure = error.localizedMessage ?: "Could not load subagents."
            }
        }
    }
    val data = result
    when {
        !remote.connected -> SubagentPlaceholder(remote.status.ifBlank { "Disconnected" },
            action = "Reconnect", onAction = reconnect.takeUnless { remote.busy }, loading = remote.busy)
        failure.isNotBlank() -> SubagentPlaceholder(failure, action = "Retry", onAction = onRetry)
        data == null -> SubagentPlaceholder("Loading subagents…", loading = true)
        agentID == null && data.agents.isEmpty() -> SubagentPlaceholder("No subagents in this chat.")
        agentID == null -> LazyColumn(Modifier.fillMaxSize()) {
            items(data.agents, key = { it.id }) { agent ->
                ListItem(
                    modifier = Modifier.padding(start = (agent.nesting * 12).dp).clickable { onSelect(agent.id) },
                    headlineContent = { Text(agent.name.ifBlank { "Subagent" }, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                    supportingContent = {
                        Text(listOf(agent.status, agent.detail).filter(String::isNotBlank).joinToString(" · "),
                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                    },
                    trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, contentDescription = null) },
                )
            }
        }
        else -> {
            val agent = data.agents.firstOrNull { it.id == agentID }
            if (agent == null) SubagentPlaceholder("This subagent is no longer available.")
            else LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                item {
                    Text(agent.name.ifBlank { "Subagent" }, style = MaterialTheme.typography.titleLarge)
                    if (agent.status.isNotBlank()) Text(agent.status, style = MaterialTheme.typography.labelLarge)
                }
                if (data.messages.isEmpty()) item { Text("No messages yet.") }
                items(data.messages) { message ->
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(message.label, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                        Markdown(message.text)
                    }
                }
            }
        }
    }
}

@Composable private fun SubagentPlaceholder(text: String, action: String = "", onAction: (() -> Unit)? = null,
    loading: Boolean = false) {
    Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            if (loading) CircularProgressIndicator()
            Text(text)
            if (onAction != null) TextButton(onClick = onAction) { Text(action) }
        }
    }
}
