@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import java.util.Locale
import java.util.UUID

private enum class ProviderPreset(val label: String, val baseURL: String) {
    OpenAI("OpenAI", "https://api.openai.com/v1"),
    OpenRouter("OpenRouter", "https://openrouter.ai/api/v1"),
    OllamaCloud("Ollama Cloud", "https://ollama.com/v1"),
    Custom("Custom endpoint", ""),
}

@Composable internal fun ProvidersScreen(state: AppState, model: MaiViewModel, startSetup: Boolean, onClose: () -> Unit) {
    val selected = state.providers.firstOrNull { !state.hasUnavailableProvider && it.id == state.selectedProviderID }
    var adding by rememberSaveable { mutableStateOf(startSetup && selected == null && !state.hasUnavailableProvider) }
    var editingID by rememberSaveable { mutableStateOf(if (startSetup) selected?.id else null) }
    var pendingUpdateID by remember { mutableStateOf<String?>(null) }
    var updateError by rememberSaveable { mutableStateOf("") }
    var enterModel by rememberSaveable(state.selectedProviderID) { mutableStateOf(false) }
    var modelQuery by rememberSaveable(state.selectedProviderID) { mutableStateOf("") }
    val editing = state.providers.firstOrNull { it.id == editingID }
    var removing by remember { mutableStateOf<ProviderInfo?>(null) }
    val canChooseModel = !state.generating && pendingUpdateID == null
    val enabled = canChooseModel && !state.loadingModels
    val models = remember(state.model, state.models) { (listOf(state.model) + state.models).filter(String::isNotBlank).distinct() }
    val filteredModels = remember(models, modelQuery) { models.filter { it.contains(modelQuery.trim(), ignoreCase = true) } }
    fun update(action: String, vararg fields: Pair<String, String>) {
        if (pendingUpdateID != null) return
        val id = UUID.randomUUID().toString().uppercase(Locale.ROOT)
        updateError = ""
        pendingUpdateID = id
        model.command(action, "providerUpdateID" to id, *fields)
    }
    fun chooseModel(id: String) {
        if (canChooseModel && selected != null) update("model", "id" to id, "providerID" to selected.id)
    }
    val receipt = state.providerUpdateReceipt
    LaunchedEffect(receipt, pendingUpdateID) {
        if (receipt == null || receipt.id != pendingUpdateID) return@LaunchedEffect
        pendingUpdateID = null
        updateError = receipt.error
        if (receipt.error.isEmpty()) {
            adding = false
            editingID = null
            enterModel = false
            if (startSetup && state.model.isNotBlank()) onClose()
        }
    }
    Scaffold(topBar = {
        TopAppBar(title = { Text("Providers & models") }, navigationIcon = {
            IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
        }, actions = {
            if (state.model.isNotBlank()) TextButton(onClick = onClose, enabled = pendingUpdateID == null) { Text("Done") }
        })
    }) { padding ->
        Box(Modifier.fillMaxSize().padding(padding).imePadding(), contentAlignment = Alignment.TopCenter) {
            LazyColumn(Modifier.widthIn(max = 600.dp).fillMaxHeight(),
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (state.hasUnavailableProvider) item {
                    Text("This chat’s provider was removed. Select a provider below to continue.",
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (!adding && editing == null && !enterModel && updateError.isNotBlank()) item {
                    Text(updateError, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium)
                }
                items(state.providers, key = { it.id }) { provider ->
                    OutlinedCard(Modifier.fillMaxWidth()) {
                        ListItem(headlineContent = { Text(provider.name) }, supportingContent = { Text(provider.baseURL) },
                            leadingContent = { RadioButton(provider.id == selected?.id, onClick = null) },
                            modifier = Modifier.clickable(enabled = enabled) {
                                update("selectProvider", "id" to provider.id)
                            },
                            trailingContent = {
                                IconButton(onClick = { updateError = ""; editingID = provider.id }, enabled = enabled) {
                                    Icon(Icons.Outlined.Edit, "Edit ${provider.name}")
                                }
                            })
                    }
                }
                item {
                    TextButton(onClick = { updateError = ""; adding = true }, enabled = enabled) {
                        Icon(Icons.Outlined.Add, null)
                        Spacer(Modifier.width(8.dp))
                        Text("Add provider")
                    }
                }
                if (selected != null) {
                    if (state.reasoningLevels.isNotEmpty()) item {
                        ChatReasoning(state, enabled) { effort, budget ->
                            update("reasoning", "providerID" to selected.id, "chatID" to state.chatID,
                                "effort" to effort, "budget" to budget)
                        }
                    }
                    item {
                        HorizontalDivider(Modifier.padding(vertical = 8.dp))
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                            Text("Model", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                            TextButton(onClick = { model.command("models") }, enabled = enabled) {
                                Text(when {
                                    state.loadingModels -> "Finding models…"
                                    state.modelDiscoveryError.isNotEmpty() -> "Try again"
                                    else -> "Find models"
                                })
                            }
                        }
                        if (state.loadingModels) LinearProgressIndicator(Modifier.fillMaxWidth())
                        else if (state.modelDiscoveryError.isNotEmpty()) Surface(
                            shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.errorContainer,
                            contentColor = MaterialTheme.colorScheme.onErrorContainer,
                        ) {
                            Column(Modifier.fillMaxWidth().padding(16.dp)) {
                                Text("Couldn’t load models", style = MaterialTheme.typography.titleSmall)
                                Text(state.modelDiscoveryError, style = MaterialTheme.typography.bodyMedium)
                                TextButton(onClick = { updateError = ""; editingID = selected.id }, enabled = enabled) {
                                    Text("Edit provider")
                                }
                            }
                        } else if (state.models.isEmpty() && (state.hasDiscoveredModels || state.model.isBlank())) {
                            Text(if (state.hasDiscoveredModels) "This provider returned no models."
                                else "Find models or enter a model ID for ${selected.name}.",
                                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        TextButton(onClick = { updateError = ""; enterModel = true }, enabled = canChooseModel) {
                            Text("Enter model ID")
                        }
                        if (models.size > 6) OutlinedTextField(
                            modelQuery, { modelQuery = it }, Modifier.fillMaxWidth().padding(top = 8.dp),
                            label = { Text("Search models") }, singleLine = true,
                            leadingIcon = { Icon(Icons.Outlined.Search, contentDescription = null) },
                            trailingIcon = if (modelQuery.isNotEmpty()) ({
                                IconButton(onClick = { modelQuery = "" }) { Icon(Icons.Outlined.Close, "Clear model search") }
                            }) else null,
                        )
                        if (modelQuery.isNotBlank() && filteredModels.isEmpty()) Text("No matching models")
                    }
                    items(filteredModels, key = { it }) { id ->
                        ListItem(headlineContent = { Text(id) }, leadingContent = {
                            RadioButton(selected = state.model == id, onClick = null)
                        }, modifier = Modifier.clickable(enabled = canChooseModel) { chooseModel(id) })
                    }
                }
            }
        }
    }
    if (adding || editing != null) {
        val id = rememberSaveable(editing?.id) { editing?.id ?: UUID.randomUUID().toString() }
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
        val closeEditor = {
            if (pendingUpdateID == null) {
                adding = false
                editingID = null
                updateError = ""
            }
        }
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
                OutlinedTextField(selectedModel, { selectedModel = it }, label = { Text("Model ID (optional)") },
                    supportingText = { Text("Leave blank to find models from this provider.") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                if (updateError.isNotBlank()) Text(updateError, color = MaterialTheme.colorScheme.error)
                Button(onClick = {
                    val modelID = selectedModel.trim()
                    update("provider", "id" to id, "name" to name.trim().ifEmpty { endpoint.host.orEmpty() },
                        "baseURL" to url.trim(), "apiKey" to key, "model" to modelID, "discover" to modelID.isEmpty().toString())
                }, enabled = validURL && enabled, modifier = Modifier.fillMaxWidth()) {
                    Text(if (selectedModel.isBlank()) "Save & find models" else "Save provider")
                }
                if (editing != null && state.providers.size > 1) {
                    TextButton(onClick = { removing = editing; closeEditor() }, enabled = enabled) { Text("Remove provider") }
                }
            }
        }
    }
    if (enterModel && selected != null) {
        var id by rememberSaveable(selected.id) { mutableStateOf(state.model) }
        val canSave = canChooseModel && id.isNotBlank()
        val close = {
            if (pendingUpdateID == null) {
                enterModel = false
                updateError = ""
            }
        }
        AlertDialog(onDismissRequest = close, title = { Text("Enter model ID") }, text = {
            val focus = remember { FocusRequester() }
            LaunchedEffect(selected.id) { focus.requestFocus() }
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(selected.name)
                OutlinedTextField(id, { id = it }, label = { Text("Model ID") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done, autoCorrectEnabled = false),
                    keyboardActions = KeyboardActions(onDone = { if (canSave) chooseModel(id.trim()) }),
                    modifier = Modifier.fillMaxWidth().focusRequester(focus))
                if (updateError.isNotBlank()) Text(updateError, color = MaterialTheme.colorScheme.error)
            }
        }, confirmButton = {
            TextButton(onClick = { chooseModel(id.trim()) }, enabled = canSave) { Text("Use model") }
        }, dismissButton = { TextButton(onClick = close, enabled = pendingUpdateID == null) { Text("Cancel") } })
    }
    removing?.let { provider -> AlertDialog(onDismissRequest = { removing = null }, title = { Text("Remove ${provider.name}?") },
        text = { Text("Saved conversations are kept. You’ll need to choose another provider before using its old chats.") },
        confirmButton = { TextButton(onClick = { model.command("removeProvider", "id" to provider.id); removing = null }) { Text("Remove") } },
        dismissButton = { TextButton(onClick = { removing = null }) { Text("Cancel") } }) }
}

@Composable
private fun ChatReasoning(state: AppState, enabled: Boolean, save: (String, String) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    var budget by rememberSaveable(state.chatID, state.selectedProviderID, state.thinkingBudget) {
        mutableStateOf(state.thinkingBudget)
    }
    val valid = budget.isEmpty() || budget.toIntOrNull()?.let { it >= 0 } == true
    val level = state.reasoningLevels.firstOrNull { it.first == state.reasoningEffort }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        HorizontalDivider(Modifier.padding(vertical = 8.dp))
        Text("Reasoning for this chat", style = MaterialTheme.typography.titleMedium)
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Effort", Modifier.weight(1f))
            Box {
                OutlinedButton(onClick = { menu = true }, enabled = enabled) {
                    Text(level?.second ?: state.reasoningEffort)
                    Icon(Icons.Outlined.ArrowDropDown, null)
                }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    state.reasoningLevels.forEach { (id, name) ->
                        DropdownMenuItem(text = { Text(name) }, onClick = {
                            menu = false
                            save(id, state.thinkingBudget)
                        })
                    }
                }
            }
        }
        if (state.supportsBudget || state.thinkingBudget.isNotEmpty()) {
            OutlinedTextField(budget, { budget = it }, Modifier.fillMaxWidth(), enabled = enabled,
                label = { Text("Thinking budget (tokens)") }, placeholder = { Text("No limit set") },
                singleLine = true, isError = !valid, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                supportingText = { Text(if (valid) "Leave blank for default. Zero requests thinking off."
                    else "Enter a whole number from 0 to 2147483647.") })
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = { budget = ""; save(state.reasoningEffort, "") },
                    enabled = enabled && (budget.isNotEmpty() || state.thinkingBudget.isNotEmpty())) { Text("Reset budget") }
                Button(onClick = { save(state.reasoningEffort, budget) },
                    enabled = enabled && valid && budget != state.thinkingBudget) { Text("Apply budget") }
            }
            Text(when {
                state.thinkingBudget == "0" -> "Reset the budget to use the selected effort."
                state.reasoningEffort == "disabled" -> "Turn on effort to use the budget."
                else -> state.budgetHint
            }, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}
