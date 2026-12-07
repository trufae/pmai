@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import java.util.UUID

private enum class ProviderPreset(val label: String, val baseURL: String) {
    OpenAI("OpenAI", "https://api.openai.com/v1"),
    OpenRouter("OpenRouter", "https://openrouter.ai/api/v1"),
    OllamaCloud("Ollama Cloud", "https://ollama.com/v1"),
    Custom("Custom endpoint", ""),
}

@Composable internal fun ProvidersScreen(state: AppState, model: MaiViewModel, startSetup: Boolean, onClose: () -> Unit) {
    val selected = state.providers.firstOrNull { it.id == state.selectedProviderID }
    var adding by rememberSaveable { mutableStateOf(startSetup && selected == null) }
    var editingID by rememberSaveable { mutableStateOf(if (startSetup) selected?.id else null) }
    val editing = state.providers.firstOrNull { it.id == editingID }
    var removing by remember { mutableStateOf<ProviderInfo?>(null) }
    val enabled = !state.generating && !state.loadingModels
    Scaffold(topBar = {
        TopAppBar(title = { Text("Providers & models") }, navigationIcon = {
            IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
        }, actions = {
            if (state.model.isNotBlank()) TextButton(onClick = onClose) { Text("Done") }
        })
    }) { padding ->
        Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
            LazyColumn(Modifier.widthIn(max = 600.dp).fillMaxHeight(),
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(state.providers, key = { it.id }) { provider ->
                    OutlinedCard(Modifier.fillMaxWidth()) {
                        ListItem(headlineContent = { Text(provider.name) }, supportingContent = { Text(provider.baseURL) },
                            leadingContent = { RadioButton(provider.id == state.selectedProviderID, onClick = null) },
                            modifier = Modifier.clickable(enabled = enabled) { model.command("selectProvider", "id" to provider.id) },
                            trailingContent = {
                                IconButton(onClick = { editingID = provider.id }, enabled = enabled) {
                                    Icon(Icons.Outlined.Edit, "Edit ${provider.name}")
                                }
                            })
                    }
                }
                item {
                    TextButton(onClick = { adding = true }, enabled = enabled) {
                        Icon(Icons.Outlined.Add, null)
                        Spacer(Modifier.width(8.dp))
                        Text("Add provider")
                    }
                }
                if (selected != null) {
                    item {
                        HorizontalDivider(Modifier.padding(vertical = 8.dp))
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                            Text("Model", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                            TextButton(onClick = { model.command("models") }, enabled = enabled) { Text("Find models") }
                        }
                        if (state.loadingModels) LinearProgressIndicator(Modifier.fillMaxWidth())
                        else if (state.model.isBlank() && state.models.isEmpty()) Text(
                            "Find models or enter a model ID in the provider settings.",
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    items((listOf(state.model) + state.models).filter { it.isNotBlank() }.distinct(), key = { it }) { id ->
                        ListItem(headlineContent = { Text(id) }, leadingContent = {
                            RadioButton(selected = state.model == id, onClick = null)
                        }, modifier = Modifier.clickable(enabled = enabled) { model.command("model", "id" to id) })
                    }
                }
            }
        }
    }
    if (adding || editing != null) {
        val id = remember(editing?.id) { editing?.id ?: UUID.randomUUID().toString() }
        var name by rememberSaveable(editing?.id) { mutableStateOf(editing?.name ?: ProviderPreset.OpenAI.label) }
        var url by rememberSaveable(editing?.id) { mutableStateOf(editing?.baseURL ?: ProviderPreset.OpenAI.baseURL) }
        var key by remember(id) { mutableStateOf(editing?.apiKey.orEmpty()) }
        val savedKey = editing?.apiKey.orEmpty()
        var selectedModel by rememberSaveable(editing?.id) { mutableStateOf(editing?.model.orEmpty()) }
        var reveal by remember { mutableStateOf(false) }
        var selectingPreset by remember { mutableStateOf(false) }
        val preset = ProviderPreset.entries.firstOrNull { it.baseURL == url.trim().trimEnd('/') } ?: ProviderPreset.Custom
        val endpoint = Uri.parse(url.trim())
        val validURL = endpoint.scheme?.lowercase() in listOf("http", "https") && !endpoint.host.isNullOrBlank() &&
            endpoint.encodedUserInfo == null && endpoint.encodedQuery == null && endpoint.encodedFragment == null
        val closeEditor = { adding = false; editingID = null }
        ModalBottomSheet(onDismissRequest = closeEditor,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text(if (adding) "Add provider" else "Edit provider", style = MaterialTheme.typography.headlineSmall)
                Box(Modifier.fillMaxWidth()) {
                    OutlinedButton(onClick = { selectingPreset = true }, modifier = Modifier.fillMaxWidth()) {
                        Text(preset.label, Modifier.weight(1f))
                        Icon(Icons.Outlined.ArrowDropDown, contentDescription = "Choose provider preset")
                    }
                    DropdownMenu(expanded = selectingPreset, onDismissRequest = { selectingPreset = false }) {
                        ProviderPreset.entries.forEach { option ->
                            DropdownMenuItem(text = { Text(option.label) }, onClick = {
                                selectingPreset = false
                                if (option != preset) {
                                    url = option.baseURL
                                    name = option.label.takeUnless { option == ProviderPreset.Custom }.orEmpty()
                                    key = ""
                                    selectedModel = ""
                                    reveal = false
                                }
                            })
                        }
                    }
                }
                OutlinedTextField(name, { name = it }, label = { Text("Name (optional)") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(url, { updated ->
                    val nextURL = Uri.parse(updated.trim())
                    val sameOrigin = nextURL.scheme.equals(endpoint.scheme, ignoreCase = true) &&
                        nextURL.encodedAuthority.equals(endpoint.encodedAuthority, ignoreCase = true)
                    if (key.isNotEmpty() && key == savedKey && !sameOrigin) {
                        key = ""
                        reveal = false
                    }
                    url = updated
                }, label = { Text("API base URL") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), modifier = Modifier.fillMaxWidth())
                OutlinedTextField(key, { key = it }, label = { Text("API key (if required)") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    visualTransformation = if (reveal) VisualTransformation.None else PasswordVisualTransformation(), trailingIcon = {
                        IconButton(onClick = { reveal = !reveal }) { Icon(if (reveal) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility, if (reveal) "Hide API key" else "Show API key") }
                    })
                OutlinedTextField(selectedModel, { selectedModel = it }, label = { Text("Default model ID") }, supportingText = { Text("Enter a model ID or use Find models after saving.") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                Button(onClick = {
                    model.command("provider", "id" to id, "name" to name.trim().ifEmpty { endpoint.host.orEmpty() },
                        "baseURL" to url.trim(), "apiKey" to key, "model" to selectedModel.trim())
                    closeEditor()
                }, enabled = validURL, modifier = Modifier.fillMaxWidth()) { Text("Save provider") }
                if (editing != null && state.providers.size > 1) {
                    TextButton(onClick = { removing = editing; closeEditor() }) { Text("Remove provider") }
                }
            }
        }
    }
    removing?.let { provider -> AlertDialog(onDismissRequest = { removing = null }, title = { Text("Remove ${provider.name}?") },
        text = { Text("Saved conversations are kept. You’ll need to choose another provider before using its old chats.") },
        confirmButton = { TextButton(onClick = { model.command("removeProvider", "id" to provider.id); removing = null }) { Text("Remove") } },
        dismissButton = { TextButton(onClick = { removing = null }) { Text("Cancel") } }) }
}
