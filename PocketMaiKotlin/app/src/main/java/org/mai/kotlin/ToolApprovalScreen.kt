package org.mai.kotlin

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import org.json.JSONArray
import org.json.JSONObject

private data class ApprovalChoice(val id: String, val label: String, val kind: String) {
    val persistent get() = kind == "allow_always" || kind == "reject_always"
}

@Composable internal fun PendingToolApproval(state: AppState, model: MaiViewModel) {
    state.agent.question?.let { question ->
        key(question.getString("id")) { DecisionDialog(question, model) }
        return
    }
    val remote = state.remote
    val permission = remote.permission
    if (permission != null) {
        val source = remote.hosts.firstOrNull { it.id == remote.hostID }?.name ?: "Remote host"
        key(remote.permissionID) {
            RemoteApprovalDialog(permission, source) { choice ->
                model.command("permission", "id" to remote.permissionID, "option" to choice.orEmpty())
            }
        }
    } else state.agent.approvals.firstOrNull()?.let { approval ->
        key(approval.id) {
            val details = listOf("Tool input" to approval.arguments)
            ApprovalDialog(title = "Allow ${approval.name}?", source = "On this device", summary = approval.description,
                details = details, choices = listOf(
                    ApprovalChoice("approve", "Allow once", "allow_once"),
                    ApprovalChoice("deny", "Deny", "reject_once"),
                )) { choice -> model.command("toolApproval", "id" to approval.id, "choice" to (choice ?: "deny")) }
        }
    }
}

@Composable private fun RemoteApprovalDialog(permission: JSONObject, source: String, answer: (String?) -> Unit) {
    val tool = permission.optJSONObject("toolCall")
    val limit = permission.optJSONObject("_meta")?.optJSONObject("pmai")?.optString("runLimit").orEmpty()
    val toolTitle = tool?.optString("title").orEmpty()
    val details = remember(tool) {
        listOf("rawInput" to "Tool input", "resources" to "Resources", "locations" to "Locations",
            "content" to "Content", "metadata" to "Details").mapNotNull { (field, label) ->
            val value = when (val input = tool?.opt(field)) {
                null, JSONObject.NULL -> ""
                is JSONArray -> if (input.length() == 0) "" else input.toString(2)
                is JSONObject -> if (input.length() == 0) "" else input.toString(2)
                else -> input.toString()
            }
            value.takeIf(String::isNotBlank)?.let { label to it }
        }
    }
    val choices = remember(permission) {
        permission.optJSONArray("options").objects().mapNotNull { option ->
            option.optString("optionId").takeIf(String::isNotBlank)?.let { id ->
                ApprovalChoice(id, option.optString("name", id), option.optString("kind"))
            }
        }
    }
    ApprovalDialog(title = if (limit.isNotBlank()) "Run limit reached" else toolTitle.ifBlank { "Tool approval" },
        source = source, summary = limit, details = details, choices = choices,
        showAllChoices = limit.isNotBlank(), answer = answer)
}

@Composable private fun ApprovalDialog(title: String, source: String, summary: String, details: List<Pair<String, String>>,
    choices: List<ApprovalChoice>, showAllChoices: Boolean = false, answer: (String?) -> Unit) {
    val primary = choices.firstOrNull { it.kind == "allow_once" && !showAllChoices }
    val reject = choices.firstOrNull { it.kind == "reject_once" }
    val alternatives = choices.filter { it != primary && it != reject }
    var menuOpen by remember { mutableStateOf(false) }
    var confirming by remember { mutableStateOf<ApprovalChoice?>(null) }
    val selection = confirming
    if (selection != null) {
        AlertDialog(onDismissRequest = { confirming = null }, title = { Text("${selection.label}?") },
            text = { Text("$source may apply this decision to later requests.") },
            confirmButton = { Button(onClick = { answer(selection.id) }) { Text(selection.label) } },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text("Go back") } })
        return
    }
    fun choose(choice: ApprovalChoice) {
        if (choice.persistent) confirming = choice else answer(choice.id)
    }
    AlertDialog(onDismissRequest = { answer(null) }, title = { Text(title) },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(source, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (summary.isNotBlank()) Text(summary)
            for ((label, value) in details) Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(label, style = MaterialTheme.typography.labelMedium)
                Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.surfaceContainerHighest) {
                    SelectionContainer(Modifier.padding(12.dp)) {
                        Text(value, style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace))
                    }
                }
            }
            if (primary == null) alternatives.forEach { choice ->
                OutlinedButton(onClick = { choose(choice) }, modifier = Modifier.fillMaxWidth()) { Text(choice.label) }
            }
        } },
        confirmButton = { if (primary != null) Button(onClick = { choose(primary) }) { Text(primary.label) } },
        dismissButton = {
            Row {
                if (primary != null && alternatives.isNotEmpty()) Box {
                    TextButton(onClick = { menuOpen = true }) { Text("More options") }
                    DropdownMenu(menuOpen, { menuOpen = false }) {
                        alternatives.forEach { choice -> DropdownMenuItem(text = { Text(choice.label) }, onClick = {
                            menuOpen = false
                            choose(choice)
                        }) }
                    }
                }
                TextButton(onClick = { answer(reject?.id) }) { Text(reject?.label ?: "Cancel") }
            }
        })
}

@Composable private fun DecisionDialog(question: JSONObject, model: MaiViewModel) {
    val type = question.getString("type")
    val options = question.getJSONArray("options")
    val multi = type == "multi"
    var selected by remember { mutableStateOf(emptySet<Int>()) }
    var text by remember { mutableStateOf("") }
    fun reply(choice: String, value: String = "") {
        model.command("questionAnswer", "id" to question.getString("id"), "choice" to choice, "text" to value)
    }
    AlertDialog(
        onDismissRequest = {},
        title = { Text(question.optString("title").ifBlank { "Question" }) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(question.getString("question"))
                for (i in 0 until options.length()) {
                    val option = options.getJSONObject(i)
                    fun choose() {
                        text = ""
                        selected = if (!multi) setOf(i) else if (i in selected) selected - i else selected + i
                    }
                    Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        if (multi) Checkbox(i in selected, { choose() })
                        else RadioButton(i in selected, { choose() })
                        TextButton(onClick = { choose() }) {
                            Column {
                                Text(option.getString("label") + if (question.optInt("recommended") == i) " (recommended)" else "")
                                val detail = option.optString("description")
                                if (detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
                if (type != "confirm") OutlinedTextField(text, { text = it; selected = emptySet() },
                    label = { Text(if (type == "text") "Answer" else "Other") })
            }
        },
        confirmButton = {
            Button(enabled = selected.isNotEmpty() || text.isNotBlank(), onClick = {
                if (selected.isEmpty()) reply("text", text)
                else reply("selected", selected.sorted().joinToString(",") { (it + 1).toString() })
            }) { Text("Submit") }
        },
        dismissButton = { TextButton(onClick = { reply("skip") }) { Text("Skip") } }
    )
}
