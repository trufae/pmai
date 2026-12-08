@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import org.json.JSONArray
import org.json.JSONObject

data class AgentProfile(val id: String, val name: String, val providerID: String, val model: String, val promptID: String,
    val tools: List<String>, val mcpServers: List<String>) {
    companion object {
        fun decode(json: JSONObject): AgentProfile {
            fun names(key: String) = json.getJSONArray(key).let { list -> List(list.length(), list::getString) }
            return AgentProfile(json.getString("id"), json.getString("name"), json.getString("providerID"),
                json.getString("model"), json.optString("promptID"), names("tools"), names("mcpServers"))
        }
    }

    fun summary(state: AppState): String {
        val provider = state.providers.firstOrNull { it.id == providerID } ?: return "Provider unavailable"
        if (promptID.isNotEmpty() && state.prompts.none { it.id == promptID }) return "System prompt unavailable"
        return "${provider.name} · $model"
    }

    fun available(state: AppState) = state.providers.any { it.id == providerID } &&
        (promptID.isEmpty() || state.prompts.any { it.id == promptID })
}

@Composable internal fun AgentProfilesSettings(state: AppState, model: MaiViewModel, modifier: Modifier) {
    var editingID by rememberSaveable { mutableStateOf<String?>(null) }
    var removingID by rememberSaveable { mutableStateOf<String?>(null) }
    LazyColumn(modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 16.dp)) {
        item {
            Text("Save a provider, model, system prompt, tools and skills together.",
                Modifier.padding(horizontal = 24.dp, vertical = 12.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        items(state.agentProfiles, key = { it.id }) { profile ->
            ListItem(headlineContent = { Text(profile.name) }, supportingContent = { Text(profile.summary(state)) },
                leadingContent = { Icon(Icons.Outlined.PersonOutline, null) },
                trailingContent = { IconButton(onClick = { removingID = profile.id }) {
                    Icon(Icons.Outlined.DeleteOutline, "Delete ${profile.name}")
                } },
                modifier = Modifier.clickable(role = Role.Button, onClickLabel = "Edit agent") { editingID = profile.id })
        }
        item {
            TextButton(onClick = { editingID = "" }, modifier = Modifier.padding(horizontal = 12.dp)) {
                Icon(Icons.Outlined.Add, null)
                Spacer(Modifier.width(8.dp))
                Text("New agent")
            }
        }
    }
    editingID?.let { id ->
        val existing = state.agentProfiles.firstOrNull { it.id == id }
        if (id.isEmpty() || existing != null) EditAgentProfile(state, existing, model, onClose = { editingID = null })
    }
    state.agentProfiles.firstOrNull { it.id == removingID }?.let { profile ->
        AlertDialog(onDismissRequest = { removingID = null }, title = { Text("Delete agent?") },
            text = { Text("Remove “${profile.name}” from the New chat menu? Its existing conversations keep their settings.") },
            confirmButton = { TextButton(onClick = {
                model.command("removeAgentProfile", "id" to profile.id)
                removingID = null
            }) { Text("Delete") } },
            dismissButton = { TextButton(onClick = { removingID = null }) { Text("Cancel") } })
    }
}

@Composable private fun EditAgentProfile(state: AppState, profile: AgentProfile?, model: MaiViewModel, onClose: () -> Unit) {
    val id = profile?.id.orEmpty()
    var name by rememberSaveable(id) { mutableStateOf(profile?.name.orEmpty()) }
    var providerID by rememberSaveable(id) { mutableStateOf(profile?.providerID ?: state.selectedProviderID) }
    var modelID by rememberSaveable(id) { mutableStateOf(profile?.model ?: state.model) }
    var promptID by rememberSaveable(id) { mutableStateOf(profile?.promptID ?: state.selectedPromptID) }
    var enabledTools by rememberSaveable(id) { mutableStateOf(ArrayList(profile?.tools.orEmpty())) }
    var enabledServers by rememberSaveable(id) { mutableStateOf(ArrayList(profile?.mcpServers.orEmpty())) }
    var showTools by rememberSaveable(id) { mutableStateOf(false) }
    var showSkills by rememberSaveable(id) { mutableStateOf(false) }
    var showServers by rememberSaveable(id) { mutableStateOf(false) }
    val provider = state.providers.firstOrNull { it.id == providerID }
    val prompt = state.prompts.firstOrNull { it.id == promptID }
    val canSave = name.isNotBlank() && provider != null && modelID.isNotBlank() && (promptID.isEmpty() || prompt != null)
    ModalBottomSheet(onDismissRequest = onClose, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LazyColumn(Modifier.fillMaxWidth().imePadding(), contentPadding = PaddingValues(24.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item {
                Text(if (id.isEmpty()) "New agent" else "Edit agent", style = MaterialTheme.typography.titleLarge)
                OutlinedTextField(name, { name = it }, label = { Text("Agent name") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth())
            }
            item {
                AgentOption("Provider", provider?.name ?: "Choose a provider", state.providers.map { it.id to it.name }) { choice ->
                    if (choice != providerID) {
                        providerID = choice
                        modelID = state.providers.firstOrNull { it.id == choice }?.model.orEmpty()
                    }
                }
                OutlinedTextField(modelID, { modelID = it }, label = { Text("Model ID") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth())
                if (providerID == state.selectedProviderID && state.models.isNotEmpty()) {
                    AgentOption("Choose a model", "", state.models.map { it to it }) { modelID = it }
                }
                AgentOption("System prompt", prompt?.name ?: if (promptID.isEmpty()) "None" else "Choose a system prompt",
                    listOf("" to "None") + state.prompts.map { it.id to it.name }) { promptID = it }
            }
            item {
                if (!state.agent.enabled) Text("Enable tools in Settings to use these selections during a chat.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                AgentSection("Tools", state.agent.tools.count { it.name in enabledTools }, showTools) { showTools = !showTools }
            }
            if (showTools) items(state.agent.tools, key = { "tool:${it.name}" }) { tool ->
                val available = tool.enabled && state.agent.groups.none { !it.enabled && tool.name in it.tools }
                AgentCheck(tool.name, if (available) tool.description else "Disabled in device settings",
                    tool.name in enabledTools) { enabledTools = enabledTools.toggle(tool.name) }
            }
            item {
                AgentSection("Skills", state.agent.skills.count { it.toolName in enabledTools }, showSkills) { showSkills = !showSkills }
            }
            if (showSkills) items(state.agent.skills, key = { "skill:${it.name}" }) { skill ->
                AgentCheck(skill.name, if (skill.enabled) skill.description else "Disabled in device settings",
                    skill.toolName in enabledTools) { enabledTools = enabledTools.toggle(skill.toolName) }
            }
            if (state.agent.servers.isNotEmpty()) {
                item { AgentSection("MCP servers", enabledServers.size, showServers) { showServers = !showServers } }
                if (showServers) items(state.agent.servers, key = { "mcp:${it.id}" }) { server ->
                    AgentCheck(server.name, if (server.enabled) server.url else "Disabled in Settings",
                        server.id in enabledServers) { enabledServers = enabledServers.toggle(server.id) }
                }
            }
            item {
                Button(enabled = canSave, modifier = Modifier.fillMaxWidth(), onClick = {
                    model.command("saveAgentProfile", "id" to id, "name" to name, "providerID" to providerID,
                        "model" to modelID, "promptID" to promptID, "tools" to JSONArray(enabledTools).toString(),
                        "mcpServers" to JSONArray(enabledServers).toString())
                    onClose()
                }) { Text("Save agent") }
            }
        }
    }
}

@Composable private fun AgentOption(label: String, current: String, options: List<Pair<String, String>>, select: (String) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        ListItem(headlineContent = { Text(label) }, supportingContent = {
            if (current.isNotBlank()) Text(current, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }, trailingContent = { Icon(Icons.Outlined.ArrowDropDown, null) },
            modifier = Modifier.clickable(enabled = options.isNotEmpty(), role = Role.Button) { expanded = true })
        DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
            options.forEach { (id, name) ->
                DropdownMenuItem(text = { Text(name) }, onClick = { expanded = false; select(id) })
            }
        }
    }
}

@Composable private fun AgentSection(label: String, count: Int, expanded: Boolean, toggle: () -> Unit) {
    ListItem(headlineContent = { Text(label) }, supportingContent = { Text("$count selected") },
        trailingContent = { Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null) },
        modifier = Modifier.clickable(role = Role.Button, onClick = toggle))
}

@Composable private fun AgentCheck(name: String, description: String, checked: Boolean, toggle: () -> Unit) {
    ListItem(headlineContent = { Text(name) }, supportingContent = { Text(description, maxLines = 2, overflow = TextOverflow.Ellipsis) },
        leadingContent = { Checkbox(checked, onCheckedChange = null) },
        modifier = Modifier.toggleable(value = checked, role = Role.Checkbox) { toggle() })
}

private fun List<String>.toggle(value: String) = ArrayList(if (value in this) this - value else this + value)
