@file:OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
package org.mai.kotlin

import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale

@Composable internal fun AudioTranscriptionDialog(providers: List<ProviderInfo>, selectedProviderID: String,
    onDismiss: () -> Unit, onProvider: (ProviderInfo, String) -> Unit, onDevice: (Locale, Boolean) -> Unit) {
    val context = LocalContext.current
    var useDevice by rememberSaveable { mutableStateOf(onDeviceAudioSupported) }
    var languageTag by rememberSaveable { mutableStateOf(defaultAudioLanguage(context.speechLocale()).toLanguageTag()) }
    val locale = remember(languageTag) { Locale.forLanguageTag(languageTag) }
    val status by key(useDevice, locale) {
        produceState(AudioModelStatus.Checking) {
            if (useDevice) value = withContext(Dispatchers.IO) { checkAudioModel(locale) }
        }
    }
    var chosenID by rememberSaveable { mutableStateOf(selectedProviderID) }
    val provider = providers.firstOrNull { it.id == chosenID } ?: providers.firstOrNull()
    var model by rememberSaveable(provider?.id) { mutableStateOf("") }
    val download = status == AudioModelStatus.Downloadable
    AlertDialog(onDismissRequest = onDismiss, title = { Text("Transcribe audio") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            if (onDeviceAudioSupported) FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = useDevice, onClick = { useDevice = true }, label = { Text("On device") })
                FilterChip(selected = !useDevice, onClick = { useDevice = false }, label = { Text("Use provider") })
            }
            if (useDevice) {
                SpeechLanguagePicker(locale) { languageTag = it.toLanguageTag() }
                Text(when (status) {
                    AudioModelStatus.Checking -> "Checking the device’s speech model…"
                    AudioModelStatus.Ready -> "The recording stays on this device."
                    AudioModelStatus.Downloadable -> "The speech model needs a one-time download. The recording stays on this device."
                    AudioModelStatus.Downloading -> "The speech model is downloading. Try again when it’s ready."
                    AudioModelStatus.Unavailable -> "On-device transcription is unavailable for this language on this device."
                })
            } else if (provider == null) {
                Text("Set up an OpenAI-compatible provider that supports audio transcription in Settings.")
            } else {
                val host = Uri.parse(provider.baseURL).host
                val destination = if (host.isNullOrBlank() || host == provider.name) provider.name else "${provider.name} ($host)"
                Text("Send the audio to $destination for transcription.")
                if (providers.size > 1) {
                    var choosing by remember { mutableStateOf(false) }
                    Box {
                        OutlinedButton(onClick = { choosing = true }) { Text("Choose provider") }
                        DropdownMenu(expanded = choosing, onDismissRequest = { choosing = false }) {
                            for (candidate in providers) DropdownMenuItem(text = { Text(candidate.name) }, onClick = {
                                chosenID = candidate.id
                                choosing = false
                            })
                        }
                    }
                }
                OutlinedTextField(value = model, onValueChange = { model = it.take(128) },
                    label = { Text("Transcription model (optional)") }, singleLine = true)
            }
        }
    }, confirmButton = {
        if (useDevice) TextButton(enabled = status == AudioModelStatus.Ready || download,
            onClick = { onDevice(locale, download) }) { Text(if (download) "Download and transcribe" else "Transcribe") }
        else if (provider != null) TextButton(onClick = { onProvider(provider, model.trim()) }) { Text("Transcribe") }
    }, dismissButton = {
        TextButton(onClick = onDismiss) { Text("Cancel") }
    })
}

@Composable private fun SpeechLanguagePicker(locale: Locale, select: (Locale) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        OutlinedButton(onClick = { expanded = true }) { Text(locale.displayName) }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }, modifier = Modifier.heightIn(max = 300.dp)) {
            for (language in onDeviceAudioLanguages) DropdownMenuItem(text = { Text(language.displayName) },
                onClick = { expanded = false; select(language) })
        }
    }
}
