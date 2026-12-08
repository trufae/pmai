@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import org.json.JSONArray
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.util.Locale
import java.util.UUID
import kotlin.coroutines.resume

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
    val profileID = rememberSaveable(id) { id.ifEmpty { UUID.randomUUID().toString().uppercase(Locale.ROOT) } }
    var name by rememberSaveable(id) { mutableStateOf(profile?.name.orEmpty()) }
    var providerID by rememberSaveable(id) { mutableStateOf(profile?.providerID ?: state.selectedProviderID) }
    var modelID by rememberSaveable(id) { mutableStateOf(profile?.model ?: state.model) }
    var promptID by rememberSaveable(id) { mutableStateOf(profile?.promptID ?: state.selectedPromptID) }
    var choosingModel by rememberSaveable(id, providerID) { mutableStateOf(false) }
    var enabledTools by rememberSaveable(id) { mutableStateOf(ArrayList(profile?.tools.orEmpty())) }
    var enabledServers by rememberSaveable(id) { mutableStateOf(ArrayList(profile?.mcpServers.orEmpty())) }
    var showTools by rememberSaveable(id) { mutableStateOf(false) }
    var showSkills by rememberSaveable(id) { mutableStateOf(false) }
    var showServers by rememberSaveable(id) { mutableStateOf(false) }
    var saveRequestID by rememberSaveable(id) { mutableStateOf<String?>(null) }
    var saveError by rememberSaveable(id) { mutableStateOf("") }
    var saving by remember { mutableStateOf(false) }
    val provider = state.providers.firstOrNull { it.id == providerID }
    val prompt = state.prompts.firstOrNull { it.id == promptID }
    val canSave = !saving && name.isNotBlank() && provider != null && modelID.isNotBlank() && (promptID.isEmpty() || prompt != null)
    val receipt = state.agentSaveReceipt
    val created = profile == null && state.agentProfiles.any { it.id == profileID }
    LaunchedEffect(receipt, saveRequestID, created) {
        if (receipt != null && receipt.id == saveRequestID) {
            saving = false
            saveRequestID = null
            saveError = receipt.error
            if (receipt.error.isEmpty()) onClose()
        } else if (created) onClose()
    }
    ModalBottomSheet(onDismissRequest = { if (!saving) onClose() }, sheetState = rememberModalBottomSheetState(
        skipPartiallyExpanded = true, confirmValueChange = { !saving || it != SheetValue.Hidden },
    )) {
        LazyColumn(Modifier.fillMaxWidth().imePadding(), contentPadding = PaddingValues(24.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item {
                Text(if (id.isEmpty()) "New agent" else "Edit agent", style = MaterialTheme.typography.titleLarge)
                OutlinedTextField(name, { name = it }, label = { Text("Agent name") }, singleLine = true,
                    enabled = !saving, modifier = Modifier.fillMaxWidth())
            }
            item {
                AgentOption("Provider", provider?.name ?: "Choose a provider", state.providers.map { it.id to it.name },
                    enabled = !saving) { choice ->
                    if (choice != providerID) {
                        providerID = choice
                        modelID = state.providers.firstOrNull { it.id == choice }?.model.orEmpty()
                    }
                }
                OutlinedTextField(modelID, { modelID = it }, label = { Text("Model ID") }, singleLine = true,
                    enabled = !saving, modifier = Modifier.fillMaxWidth())
                TextButton(enabled = !saving && provider != null, onClick = { choosingModel = true }) { Text("Find models") }
                AgentOption("System prompt", prompt?.name ?: if (promptID.isEmpty()) "None" else "Choose a system prompt",
                    listOf("" to "None") + state.prompts.map { it.id to it.name }, enabled = !saving) { promptID = it }
            }
            item {
                if (!state.agent.enabled) Text("Enable tools in Settings to use these selections during a chat.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                AgentSection("Tools", state.agent.tools.count { it.name in enabledTools }, showTools) { showTools = !showTools }
            }
            if (showTools) items(state.agent.tools, key = { "tool:${it.name}" }) { tool ->
                val available = tool.enabled && state.agent.groups.none { !it.enabled && tool.name in it.tools }
                AgentCheck(tool.name, if (available) tool.description else "Disabled in device settings",
                    tool.name in enabledTools, enabled = !saving) { enabledTools = enabledTools.toggle(tool.name) }
            }
            item {
                AgentSection("Skills", state.agent.skills.count { it.toolName in enabledTools }, showSkills) { showSkills = !showSkills }
            }
            if (showSkills) items(state.agent.skills, key = { "skill:${it.name}" }) { skill ->
                AgentCheck(skill.name, if (skill.enabled) skill.description else "Disabled in device settings",
                    skill.toolName in enabledTools, enabled = !saving) { enabledTools = enabledTools.toggle(skill.toolName) }
            }
            if (state.agent.servers.isNotEmpty()) {
                item { AgentSection("MCP servers", enabledServers.size, showServers) { showServers = !showServers } }
                if (showServers) items(state.agent.servers, key = { "mcp:${it.id}" }) { server ->
                    AgentCheck(server.name, if (server.enabled) server.url else "Disabled in Settings",
                        server.id in enabledServers, enabled = !saving) { enabledServers = enabledServers.toggle(server.id) }
                }
            }
            item {
                if (saveError.isNotBlank()) Text(saveError, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    color = MaterialTheme.colorScheme.error)
                Button(enabled = canSave, modifier = Modifier.fillMaxWidth(), onClick = {
                    val requestID = UUID.randomUUID().toString().uppercase(Locale.ROOT)
                    saveRequestID = requestID
                    saveError = ""
                    saving = true
                    model.command("saveAgentProfile", "agentSaveID" to requestID,
                        "id" to profileID, "creating" to (profile == null).toString(), "name" to name, "providerID" to providerID,
                        "model" to modelID, "promptID" to promptID, "tools" to JSONArray(enabledTools).toString(),
                        "mcpServers" to JSONArray(enabledServers).toString())
                }) { Text(if (saving) "Saving…" else "Save agent") }
            }
        }
    }
    if (choosingModel && provider != null) AgentModelPicker(provider, modelID,
        cachedModels = state.models.takeIf { state.selectedProviderID == provider.id }.orEmpty(),
        onClose = { choosingModel = false }, onSelect = { modelID = it; choosingModel = false })
}

@Composable private fun AgentModelPicker(
    provider: ProviderInfo, current: String, cachedModels: List<String>, onClose: () -> Unit, onSelect: (String) -> Unit,
) {
    var query by rememberSaveable { mutableStateOf("") }
    var models by remember(provider) { mutableStateOf<List<String>?>(null) }
    var error by remember(provider) { mutableStateOf("") }
    var retry by remember { mutableIntStateOf(0) }
    LaunchedEffect(provider, retry) {
        error = ""
        try {
            models = requestProviderModels(provider.id)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            error = failure.localizedMessage ?: "PocketMai couldn’t load the models."
        }
    }
    val loading = models == null && error.isBlank()
    val choices = remember(current, provider.model, cachedModels, models) {
        (listOf(current, provider.model) + (models ?: cachedModels)).filter(String::isNotBlank).distinct()
    }
    val visible = remember(choices, query) { choices.filter { it.contains(query.trim(), ignoreCase = true) } }
    AlertDialog(onDismissRequest = onClose, title = { Text("Choose a model") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(provider.name)
            if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
            if (error.isNotBlank()) {
                Text(error, color = MaterialTheme.colorScheme.error)
                TextButton(onClick = { retry++ }) { Text("Retry") }
            }
            if (choices.isNotEmpty()) {
                OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(),
                    label = { Text("Search models") }, singleLine = true)
                LazyColumn(Modifier.heightIn(max = 300.dp).selectableGroup()) {
                    items(visible, key = { it }) { id ->
                        ListItem(headlineContent = { Text(id) },
                            leadingContent = { RadioButton(selected = id == current, onClick = null) },
                            modifier = Modifier.selectable(id == current, role = Role.RadioButton) { onSelect(id) })
                    }
                }
                if (visible.isEmpty()) Text("No matching models")
            } else if (!loading && error.isBlank()) Text("This provider returned no models. Enter a model ID in the agent editor.")
        }
    }, confirmButton = { TextButton(onClick = onClose) { Text("Cancel") } })
}

private suspend fun requestProviderModels(providerID: String): List<String> {
    val token = UUID.randomUUID().toString()
    val request = JSONObject().put("providerID", providerID).put("token", token).toString()
    val response = suspendCancellableCoroutine<String> { continuation ->
        MaiKotlinBridge.maiProviderModels(request) { continuation.resume(it) }
        continuation.invokeOnCancellation {
            MaiKotlinBridge.maiExecute(JSONObject().put("action", "cancelProviderModels").put("token", token).toString())
        }
    }
    val result = JSONObject(response)
    val error = result.optString("error")
    check(error.isEmpty()) { error }
    val models = result.getJSONArray("models")
    return List(models.length(), models::getString)
}

@Composable private fun AgentOption(
    label: String, current: String, options: List<Pair<String, String>>, enabled: Boolean, select: (String) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        ListItem(headlineContent = { Text(label) }, supportingContent = {
            if (current.isNotBlank()) Text(current, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }, trailingContent = { Icon(Icons.Outlined.ArrowDropDown, null) },
            modifier = Modifier.clickable(enabled = enabled && options.isNotEmpty(), role = Role.Button) { expanded = true })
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

@Composable private fun AgentCheck(name: String, description: String, checked: Boolean, enabled: Boolean, toggle: () -> Unit) {
    ListItem(headlineContent = { Text(name) }, supportingContent = { Text(description, maxLines = 2, overflow = TextOverflow.Ellipsis) },
        leadingContent = { Checkbox(checked, onCheckedChange = null, enabled = enabled) },
        modifier = Modifier.toggleable(value = checked, enabled = enabled, role = Role.Checkbox) { toggle() })
}

private fun List<String>.toggle(value: String) = ArrayList(if (value in this) this - value else this + value)
