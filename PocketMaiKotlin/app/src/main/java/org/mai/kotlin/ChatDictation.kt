package org.mai.kotlin

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import java.util.Locale

internal enum class DictationMode { OnDevice, SpeechService }
internal enum class DictationPhase { Idle, Listening, Transcribing }
internal enum class DictationOptions { ChangeMode, StartDictation }

internal class ChatDictation(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var onText: ((String) -> Unit)? = null
    private val listeningTimeout = Runnable { stop() }
    private val transcriptionTimeout = Runnable { finish(message = "Dictation timed out. Try again or type your message.") }
    var phase by mutableStateOf(DictationPhase.Idle)
        private set
    var partialText by mutableStateOf("")
        private set
    var error by mutableStateOf("")
        private set
    var missingModelLanguage by mutableStateOf<Locale?>(null)
        private set

    fun supports(mode: DictationMode): Boolean = when (mode) {
        DictationMode.OnDevice -> Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        DictationMode.SpeechService -> SpeechRecognizer.isRecognitionAvailable(context)
    }

    fun start(mode: DictationMode, onText: (String) -> Unit) {
        if (phase != DictationPhase.Idle) return
        clearError()
        if (!supports(mode)) {
            error = "This device has no speech recognizer for that option. You can still type."
            return
        }
        val locale = context.speechLocale()
        try {
            val service = if (mode == DictationMode.OnDevice && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            } else SpeechRecognizer.createSpeechRecognizer(context)
            recognizer = service
            this.onText = onText
            service.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) = Unit
                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit

                override fun onPartialResults(partialResults: Bundle?) {
                    if (recognizer === service) recognizedText(partialResults)?.let { partialText = it }
                }

                override fun onEndOfSpeech() {
                    if (recognizer === service) waitForText()
                }

                override fun onResults(results: Bundle?) {
                    if (recognizer !== service) return
                    finish(recognizedText(results), "No speech was recognized. Try again.")
                }

                override fun onError(code: Int) {
                    if (recognizer !== service) return
                    val message = when (code) {
                        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Allow microphone access to dictate a message."
                        SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "No speech was recognized. Try again."
                        SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> if (mode == DictationMode.OnDevice && canDownloadDictationModel) {
                            missingModelLanguage = locale
                            "Offline dictation needs the ${locale.displayName} speech model."
                        } else "Dictation is unavailable for this language. Check your Android speech settings or type your message."
                        SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED ->
                            "Dictation is unavailable for this language. Check your Android speech settings or type your message."
                        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT ->
                            "The speech service could not connect. Try again or type your message."
                        else -> "Dictation stopped. Try again or type your message."
                    }
                    finish(message = message)
                }
            })
            phase = DictationPhase.Listening
            handler.postDelayed(listeningTimeout, 60_000)
            service.startListening(dictationIntent(locale))
        } catch (_: RuntimeException) {
            cancel()
            error = "Could not start dictation. Check your microphone access or type your message."
        }
    }

    fun stop() {
        if (phase != DictationPhase.Listening) return
        waitForText()
        try {
            recognizer?.stopListening()
        } catch (_: RuntimeException) {
            finish(message = "Dictation stopped. Try again or type your message.")
        }
    }

    private fun waitForText() {
        if (phase != DictationPhase.Listening) return
        phase = DictationPhase.Transcribing
        handler.removeCallbacks(listeningTimeout)
        handler.postDelayed(transcriptionTimeout, 15_000)
    }

    private fun recognizedText(results: Bundle?): String? =
        results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
            ?.firstOrNull { it.isNotBlank() }?.trim()

    private fun finish(finalText: String? = null, message: String?) {
        val text = finalText ?: partialText
        val deliver = onText
        cancel()
        if (text.isNotEmpty()) deliver?.invoke(text)
        if (finalText == null && message != null) error = if (text.isNotEmpty()) "Partial dictation added to your draft." else message
    }

    fun interrupt(showNotice: Boolean = true) {
        if (phase != DictationPhase.Idle) finish(message = "Dictation was interrupted.".takeIf { showNotice })
    }

    fun cancel() {
        val service = recognizer
        recognizer = null
        onText = null
        partialText = ""
        handler.removeCallbacks(listeningTimeout)
        handler.removeCallbacks(transcriptionTimeout)
        phase = DictationPhase.Idle
        service?.cancel()
        service?.destroy()
    }

    fun microphoneDenied() { error = "Allow microphone access to dictate, or keep typing your message." }
    fun clearError() {
        missingModelLanguage = null
        error = ""
    }
}

@Composable internal fun rememberChatDictation(draftKey: String?): ChatDictation {
    val context = LocalContext.current.applicationContext
    val dictation = remember(context, draftKey) { ChatDictation(context) }
    DisposableEffect(dictation) { onDispose(dictation::cancel) }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { dictation.interrupt() }
    return dictation
}

@Composable internal fun rememberDictationStarter(dictation: ChatDictation, draftKey: String?,
    options: DictationOptions?, onOptions: (DictationOptions?) -> Unit, onStart: () -> Unit, onText: (String) -> Unit): (() -> Unit)? {
    val context = LocalContext.current
    val preferences = remember(context) { context.speechPreferences() }
    var mode by remember(preferences) {
        mutableStateOf(if (preferences.getBoolean("useSpeechService", false)) DictationMode.SpeechService else DictationMode.OnDevice)
    }
    val latestOnText by rememberUpdatedState(onText)
    // Drop a pending permission result when the composer changes or closes.
    return key(dictation) {
        var permissionMode by remember { mutableStateOf<DictationMode?>(null) }
        fun start(mode: DictationMode) {
            onStart()
            dictation.start(mode) { latestOnText(it) }
        }
        val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            val mode = permissionMode
            permissionMode = null
            if (mode != null) {
                if (granted) start(mode) else dictation.microphoneDenied()
            }
        }
        fun begin(mode: DictationMode) {
            dictation.clearError()
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                start(mode)
            } else {
                permissionMode = mode
                permission.launch(Manifest.permission.RECORD_AUDIO)
            }
        }
        if (options != null && draftKey != null) {
            DictationOptionsDialog(dictation, mode, startAfterSelection = options == DictationOptions.StartDictation,
                onDismiss = { onOptions(null) }, onConfirm = { chosen, language ->
                    mode = chosen
                    preferences.edit().putBoolean("useSpeechService", chosen == DictationMode.SpeechService)
                        .putString(speechLanguageKey, language).apply()
                    onOptions(null)
                    if (options == DictationOptions.StartDictation) begin(chosen)
                })
        }
        val request: () -> Unit = {
            if (!dictation.supports(mode)) onOptions(DictationOptions.StartDictation) else begin(mode)
        }
        request.takeIf { draftKey != null && permissionMode == null }
    }
}

@Composable internal fun DictationControl(dictation: ChatDictation, begin: (() -> Unit)?) {
    when (dictation.phase) {
        DictationPhase.Listening -> IconButton(onClick = dictation::stop) { Icon(Icons.Outlined.Stop, "Finish dictation") }
        DictationPhase.Transcribing -> IconButton(onClick = dictation::cancel) { Icon(Icons.Outlined.Close, "Cancel dictation") }
        DictationPhase.Idle -> IconButton(enabled = begin != null, onClick = { begin?.invoke() }) {
            Icon(Icons.Outlined.Mic, "Dictate message")
        }
    }
}

@Composable private fun DictationOptionsDialog(dictation: ChatDictation, current: DictationMode,
    startAfterSelection: Boolean, onDismiss: () -> Unit, onConfirm: (DictationMode, String?) -> Unit) {
    val context = LocalContext.current
    val available = DictationMode.entries.filter(dictation::supports)
    var selected by remember(current) { mutableStateOf(current.takeIf { it in available }) }
    var language by rememberSaveable { mutableStateOf(context.speechLanguageTag()) }
    var choosingLanguage by rememberSaveable { mutableStateOf(false) }
    AlertDialog(onDismissRequest = onDismiss, title = { Text("Dictation options") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
            for (mode in DictationMode.entries) {
                val enabled = mode in available
                Row(Modifier.fillMaxWidth().selectable(selected == mode, enabled = enabled, role = Role.RadioButton,
                    onClick = { selected = mode }).padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(selected = selected == mode, onClick = null, enabled = enabled)
                    Spacer(Modifier.width(12.dp))
                    Column {
                        Text(if (mode == DictationMode.OnDevice) "On device" else "Android speech service",
                            style = MaterialTheme.typography.bodyLarge)
                        Text(if (!enabled) "Unavailable on this device"
                            else if (mode == DictationMode.OnDevice) "Keeps audio on this device" else "May send audio online",
                            style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            TextButton(onClick = { choosingLanguage = true }) { Text("Speech language · ${speechLanguageLabel(language)}") }
        }
    }, confirmButton = {
        val choice = selected?.takeIf { it in available } ?: current.takeUnless { startAfterSelection }
        if (startAfterSelection && available.isEmpty()) TextButton(onClick = onDismiss) { Text("Done") }
        else TextButton(enabled = choice != null, onClick = { if (choice != null) onConfirm(choice, language) }) {
            Text(if (startAfterSelection) "Start dictation" else "Save")
        }
    }, dismissButton = {
        if (!startAfterSelection || available.isNotEmpty()) TextButton(onClick = onDismiss) { Text("Cancel") }
    })
    if (choosingLanguage) SpeechLanguageDialog(language, onClose = { choosingLanguage = false }) { tag ->
        language = tag
        choosingLanguage = false
    }
}
