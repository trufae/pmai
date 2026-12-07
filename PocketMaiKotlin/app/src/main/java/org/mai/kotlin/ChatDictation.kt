package org.mai.kotlin

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import java.util.Locale

internal enum class DictationMode { OnDevice, SpeechService }
internal enum class DictationPhase { Idle, Listening, Transcribing }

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

    fun supports(mode: DictationMode): Boolean = when (mode) {
        DictationMode.OnDevice -> Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        DictationMode.SpeechService -> SpeechRecognizer.isRecognitionAvailable(context)
    }

    fun start(mode: DictationMode, onText: (String) -> Unit) {
        if (phase != DictationPhase.Idle) return
        error = ""
        if (!supports(mode)) {
            error = "This device has no speech recognizer for that option. You can still type."
            return
        }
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
                        SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED, SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE ->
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
            service.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                .putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
                .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true))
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

    private fun finish(finalText: String? = null, message: String) {
        val text = finalText ?: partialText
        val deliver = onText
        cancel()
        if (text.isNotEmpty()) deliver?.invoke(text)
        if (finalText == null) error = if (text.isNotEmpty()) "Partial dictation added to your draft." else message
    }

    fun interrupt() {
        if (phase != DictationPhase.Idle) finish(message = "Dictation was interrupted.")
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
    fun clearError() { error = "" }
}

@Composable internal fun rememberChatDictation(draftKey: String?): ChatDictation {
    val context = LocalContext.current.applicationContext
    val dictation = remember(context, draftKey) { ChatDictation(context) }
    DisposableEffect(dictation) { onDispose(dictation::cancel) }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { dictation.interrupt() }
    return dictation
}

@Composable internal fun DictationControl(dictation: ChatDictation, draftKey: String?,
    optionsOpen: Boolean, onOptions: (Boolean) -> Unit, onStart: () -> Unit, onText: (String) -> Unit) {
    val context = LocalContext.current
    val preferences = remember(context) { context.getSharedPreferences("speech", Context.MODE_PRIVATE) }
    val latestOnText by rememberUpdatedState(onText)
    // Drop a pending permission result when the composer changes or closes.
    key(dictation) {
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
        when (dictation.phase) {
            DictationPhase.Listening -> IconButton(onClick = dictation::stop) { Icon(Icons.Outlined.Stop, "Finish dictation") }
            DictationPhase.Transcribing -> IconButton(onClick = dictation::cancel) { Icon(Icons.Outlined.Close, "Cancel dictation") }
            DictationPhase.Idle -> IconButton(enabled = draftKey != null && permissionMode == null, onClick = {
                val mode = if (preferences.getBoolean("useSpeechService", false)) DictationMode.SpeechService else DictationMode.OnDevice
                if (!dictation.supports(mode)) onOptions(true) else begin(mode)
            }) { Icon(Icons.Outlined.Mic, "Dictate message") }
        }
        if (optionsOpen && draftKey != null) {
            val onDevice = dictation.supports(DictationMode.OnDevice)
            val system = dictation.supports(DictationMode.SpeechService)
            fun choose(mode: DictationMode) {
                preferences.edit().putBoolean("useSpeechService", mode == DictationMode.SpeechService).apply()
                onOptions(false)
                begin(mode)
            }
            AlertDialog(onDismissRequest = { onOptions(false) }, title = { Text("Dictate message") }, text = {
                Text(if (onDevice || system) "On-device recognition keeps audio on this device. Your Android speech service may send audio online."
                    else "Android speech recognition is unavailable on this device. You can still type your message.")
            }, confirmButton = {
                if (system) TextButton(onClick = { choose(DictationMode.SpeechService) }) { Text("Use speech service") }
            }, dismissButton = {
                TextButton(onClick = { onOptions(false) }) { Text("Cancel") }
                if (onDevice) TextButton(onClick = { choose(DictationMode.OnDevice) }) { Text("On device") }
            })
        }
    }
}
