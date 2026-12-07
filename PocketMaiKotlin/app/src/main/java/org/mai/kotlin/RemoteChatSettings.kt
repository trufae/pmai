@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import org.json.JSONObject

data class RemoteOptionChoice(val id: String, val name: String, val group: String)

data class RemoteChatOption(
    val id: String, val name: String, val category: String, val description: String,
    val current: String, val checked: Boolean?, val choices: List<RemoteOptionChoice>,
) {
    val isTool get() = id.startsWith("tools.") || category == "tools" || category.startsWith("tools/")
    val displayValue get() = choices.firstOrNull { it.id == current }?.name ?: current.ifEmpty { "Host default" }

    internal companion object {
        fun decode(json: JSONObject): RemoteChatOption {
            val choices = json.optJSONArray("options").objects().flatMap { item ->
                val group = item.optJSONArray("options")
                if (group == null) listOf(RemoteOptionChoice(item.getString("value"), item.getString("name"), ""))
                else group.objects().map { choice ->
                    RemoteOptionChoice(choice.getString("value"), choice.getString("name"), item.optString("name"))
                }
            }
            return RemoteChatOption(
                json.getString("id"), json.getString("name"), json.optString("category"), json.optString("description"),
                json.optString("currentValue"), json.opt("currentValue") as? Boolean, choices,
            )
        }
    }
}

@Composable internal fun RemoteChatSettings(
    remote: RemoteState, tools: Boolean, model: MaiViewModel, modifier: Modifier,
) {
    val options = remote.options.filter { it.isTool == tools }
    val host = remote.hosts.firstOrNull { it.id == remote.hostID }?.name ?: "Remote host"
    val toolsEnabled = remote.options.firstOrNull { it.id == "tools.enabled" }?.checked
    val editable = remote.connected && remote.conversationID.isNotEmpty() && !remote.busy
    var pickerID by rememberSaveable { mutableStateOf<String?>(null) }
    val picker = options.firstOrNull { it.id == pickerID }
    fun change(option: RemoteChatOption, value: String) {
        model.command("remoteOption", "id" to option.id, "value" to value,
            "hostID" to remote.hostID, "conversationID" to remote.conversationID)
    }

    LazyColumn(modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = 12.dp)) {
        item {
            Text(host, Modifier.padding(horizontal = 24.dp, vertical = 12.dp),
                style = MaterialTheme.typography.titleLarge)
        }
        when {
            remote.busy && options.isEmpty() -> item { LinearProgressIndicator(Modifier.fillMaxWidth()) }
            !remote.connected -> item {
                if (remote.conversationID.isNotEmpty()) {
                    Button(onClick = {
                        model.command("remoteOpen", "id" to remote.conversationID, "cwd" to remote.folder)
                    }, enabled = !remote.busy, modifier = Modifier.padding(horizontal = 24.dp)) { Text("Reconnect") }
                } else EmptyState(Icons.Outlined.Tune, "Open a remote chat", "Host settings belong to an open conversation.")
            }
            options.isEmpty() -> item {
                EmptyState(Icons.Outlined.Tune, if (tools) "Tools are managed by the host" else "No chat settings available",
                    if (tools) "This host controls its tool selection." else "This host does not expose provider or model settings.")
            }
        }
        if (remote.connected) {
            options.groupBy { it.category.substringAfter('/', "") }.forEach { (group, settings) ->
                if (group.isNotEmpty()) item(key = "group-$group") { SectionLabel(group) }
                items(settings, key = { it.id }) { option ->
                    val enabled = editable && (!option.id.startsWith("tools.tool.") || toolsEnabled != false)
                    if (option.checked != null) {
                        ListItem(
                            headlineContent = { Text(option.name) },
                            supportingContent = option.description.takeIf(String::isNotEmpty)?.let { { Text(it) } },
                            trailingContent = { Switch(option.checked, { change(option, it.toString()) }, enabled = enabled) },
                        )
                    } else ListItem(
                        headlineContent = { Text(option.name) },
                        supportingContent = { Text(option.displayValue) },
                        modifier = Modifier.clickable(enabled = enabled && option.choices.isNotEmpty()) { pickerID = option.id },
                    )
                }
            }
        }
    }
    if (picker != null && editable) RemoteOptionPicker(picker, onDismiss = { pickerID = null }, onSelect = { choice ->
        pickerID = null
        change(picker, JSONObject.quote(choice.id))
    })
}

@Composable private fun RemoteOptionPicker(
    option: RemoteChatOption, onDismiss: () -> Unit, onSelect: (RemoteOptionChoice) -> Unit,
) {
    var query by rememberSaveable(option.id) { mutableStateOf("") }
    val filtered = remember(query, option.choices) {
        val search = query.trim()
        option.choices.filter { it.name.contains(search, true) || it.id.contains(search, true) || it.group.contains(search, true) }
    }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).imePadding()) {
            Text(option.name, Modifier.padding(horizontal = 8.dp, vertical = 8.dp), style = MaterialTheme.typography.titleLarge)
            if (option.choices.size > 6) OutlinedTextField(
                query, { query = it }, Modifier.fillMaxWidth(), placeholder = { Text("Search choices") },
                leadingIcon = { Icon(Icons.Outlined.Search, null) }, singleLine = true,
            )
            LazyColumn(Modifier.heightIn(min = 192.dp, max = 420.dp),
                contentPadding = PaddingValues(top = 8.dp, bottom = 24.dp)) {
                if (filtered.isEmpty()) item { Text("No matching choices", Modifier.padding(16.dp)) }
                filtered.groupBy { it.group }.forEach { (group, choices) ->
                    if (group.isNotEmpty()) item(key = "group-$group") { SectionLabel(group) }
                    items(choices, key = { it.id }) { choice ->
                        ListItem(
                            headlineContent = { Text(choice.name) },
                            leadingContent = { RadioButton(selected = choice.id == option.current, onClick = null) },
                            modifier = Modifier.clickable { onSelect(choice) },
                        )
                    }
                }
            }
        }
    }
}
