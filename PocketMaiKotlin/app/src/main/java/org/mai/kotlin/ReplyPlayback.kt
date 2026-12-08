package org.mai.kotlin

import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import java.util.Locale

internal class ReplyPlayback(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val audioAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private var focus: AudioFocusRequest? = null
    private var engine: TextToSpeech? = null
    private var generation = 0
    var active by mutableStateOf(false)
        private set
    var error by mutableStateOf("")
        private set
    var installVoiceIntent by mutableStateOf<Intent?>(null)
        private set

    fun start(text: String) {
        stop()
        installVoiceIntent = null
        error = ""
        if (text.isBlank()) {
            error = "This reply has no text to read."
            return
        }
        val request = generation
        val locale = context.speechLocale()
        active = true
        engine = TextToSpeech(context) { status ->
            handler.post {
                val speaker = engine
                if (request != generation || speaker == null) return@post
                if (status == TextToSpeech.SUCCESS) read(speaker, request, text, locale)
                else fail("Android text-to-speech is unavailable. Check your device’s speech settings.")
            }
        }
    }

    fun stop() {
        generation++
        active = false
        engine?.stop()
        engine?.shutdown()
        engine = null
        focus?.let { audioManager.abandonAudioFocusRequest(it) }
        focus = null
    }

    private fun read(speaker: TextToSpeech, request: Int, text: String, locale: Locale) {
        val voice = speaker.voice?.takeIf { it.locale == locale && it.installedOffline }
            ?: speaker.voices.orEmpty().filter { it.locale.language == locale.language && it.installedOffline }
                .maxWithOrNull(compareBy<Voice>({ it.locale == locale },
                    { locale.script.isNotEmpty() && it.locale.script == locale.script },
                    { locale.country.isNotEmpty() && it.locale.country == locale.country }, { it.quality }))
        if (voice == null || speaker.setVoice(voice) != TextToSpeech.SUCCESS) {
            installVoiceIntent = Intent(TextToSpeech.Engine.ACTION_INSTALL_TTS_DATA).setPackage(speaker.defaultEngine)
            fail("Read aloud needs an offline voice for ${locale.displayLanguage}.")
            return
        }
        speaker.setAudioAttributes(audioAttributes)
        val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(audioAttributes)
            .setOnAudioFocusChangeListener({ change ->
                if (change < 0 && generation == request) fail("Read aloud was interrupted.")
            }, handler)
            .build()
        if (audioManager.requestAudioFocus(focusRequest) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            fail("Audio is unavailable. Try reading aloud again in a moment.")
            return
        }
        focus = focusRequest
        val chunks = replySpeechChunks(text.trim(), TextToSpeech.getMaxSpeechInputLength()).filter(String::isNotBlank)
        var index = 0
        fun enqueue() {
            val result = speaker.speak(chunks[index], TextToSpeech.QUEUE_FLUSH, null, "$request:$index")
            if (result != TextToSpeech.SUCCESS) fail("Android could not read this reply aloud.")
        }
        val listener = object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) = Unit

            override fun onDone(utteranceId: String?) {
                handler.post {
                    if (generation != request || utteranceId != "$request:$index") return@post
                    index++
                    if (index == chunks.size) stop() else enqueue()
                }
            }

            @Suppress("OVERRIDE_DEPRECATION")
            override fun onError(utteranceId: String?) {
                handler.post {
                    if (generation == request && utteranceId == "$request:$index") fail("Android could not read this reply aloud.")
                }
            }
        }
        if (speaker.setOnUtteranceProgressListener(listener) == TextToSpeech.SUCCESS) enqueue()
        else fail("Android could not read this reply aloud.")
    }

    private fun fail(message: String) {
        stop()
        error = message
    }

    private val Voice.installedOffline get() = !isNetworkConnectionRequired &&
        TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in features.orEmpty()
}

@Composable internal fun rememberReplyPlayback(draftKey: String?): ReplyPlayback {
    val context = LocalContext.current.applicationContext
    val playback = remember(context, draftKey) { ReplyPlayback(context) }
    DisposableEffect(playback) { onDispose(playback::stop) }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { playback.stop() }
    return playback
}

/** Keep each request within the engine limit and leave surrogate pairs intact. */
internal fun replySpeechChunks(text: String, limit: Int): List<String> {
    require(limit >= 2)
    val chunks = mutableListOf<String>()
    var start = 0
    while (start < text.length) {
        var end = start + minOf(limit, text.length - start)
        if (end < text.length) {
            val midpoint = start + limit / 2
            var boundary = end
            while (boundary > midpoint && !text[boundary - 1].isWhitespace()) boundary--
            if (boundary > midpoint) end = boundary
            else if (text[end - 1].isHighSurrogate() && text[end].isLowSurrogate()) end--
        }
        chunks.add(text.substring(start, end))
        start = end
    }
    return chunks
}
