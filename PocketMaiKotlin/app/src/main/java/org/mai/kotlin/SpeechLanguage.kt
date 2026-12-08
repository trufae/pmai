package org.mai.kotlin

import android.content.Context
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Translate
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import java.text.Collator
import java.util.Locale

internal const val speechLanguageKey = "languageTag"

internal fun Context.speechPreferences() = getSharedPreferences("speech", Context.MODE_PRIVATE)

internal fun Context.speechLanguageTag(): String? = speechPreferences().getString(speechLanguageKey, null)

internal fun Context.speechLocale(): Locale = speechLanguageTag()?.let(Locale::forLanguageTag)
    ?.takeIf { it.language.isNotEmpty() } ?: Locale.getDefault()

internal fun speechLanguageLabel(tag: String?): String = tag?.let { Locale.forLanguageTag(it).displayName } ?: "Device language"

@Composable internal fun SpeechLanguageSettings() {
    val context = LocalContext.current
    var language by remember(context) { mutableStateOf(context.speechLanguageTag()) }
    var choosing by rememberSaveable { mutableStateOf(false) }
    ListItem(headlineContent = { Text("Speech language") }, supportingContent = { Text(speechLanguageLabel(language)) },
        leadingContent = { Icon(Icons.Outlined.Translate, null) },
        trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) },
        modifier = Modifier.clickable { choosing = true })
    if (choosing) SpeechLanguageDialog(language, onClose = { choosing = false }) { tag ->
        context.speechPreferences().edit().putString(speechLanguageKey, tag).apply()
        language = tag
        choosing = false
    }
}

@Composable internal fun SpeechLanguageDialog(current: String?, onClose: () -> Unit, onSelect: (String?) -> Unit) {
    val system = Locale.getDefault()
    val languages = remember(system) {
        val collator = Collator.getInstance(system)
        Locale.getAvailableLocales().asSequence().filter { it.language.isNotEmpty() && it.variant.isEmpty() }
            .distinctBy(Locale::toLanguageTag).map { locale ->
                SpeechLanguage(locale.toLanguageTag(), locale.getDisplayName(system), locale.getDisplayName(locale))
            }.sortedWith { first, second -> collator.compare(first.label, second.label) }.toList()
    }
    var query by rememberSaveable { mutableStateOf("") }
    val matches = remember(languages, query) {
        val term = query.trim()
        languages.filter { it.label.contains(term, true) || it.nativeLabel.contains(term, true) || it.tag.contains(term, true) }
    }
    AlertDialog(onDismissRequest = onClose, title = { Text("Speech language") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(), placeholder = { Text("Find a language") }, singleLine = true)
            LazyColumn(Modifier.heightIn(max = 300.dp).selectableGroup()) {
                item {
                    LanguageRow("Device language", system.displayName, selected = current == null) { onSelect(null) }
                }
                items(matches, key = { it.tag }) { item ->
                    LanguageRow(item.label, item.nativeLabel.takeUnless { it.equals(item.label, ignoreCase = true) },
                        selected = current == item.tag) { onSelect(item.tag) }
                }
            }
        }
    }, confirmButton = { TextButton(onClick = onClose) { Text("Cancel") } })
}

private data class SpeechLanguage(val tag: String, val label: String, val nativeLabel: String)

@Composable private fun LanguageRow(label: String, detail: String?, selected: Boolean, select: () -> Unit) {
    ListItem(headlineContent = { Text(label) }, supportingContent = if (detail != null) ({ Text(detail) }) else null,
        leadingContent = { RadioButton(selected = selected, onClick = null) },
        modifier = Modifier.selectable(selected = selected, role = Role.RadioButton, onClick = select))
}
