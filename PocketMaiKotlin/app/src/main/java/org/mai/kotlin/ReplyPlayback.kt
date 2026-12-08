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

internal enum class ReplyPlaybackPhase { Idle, Preparing, Reading, Paused }

internal class ReplyPlayback(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val audioAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private var focus: AudioFocusRequest? = null
    private var engine: TextToSpeech? = null
    private var generation = 0
    private var focusGeneration = 0
    private var utteranceCount = 0
    private var utteranceID: String? = null
    private var utteranceStart = 0
    private var chunks = emptyList<String>()
    private var chunkIndex = 0
    private var chunkOffset = 0
    var phase by mutableStateOf(ReplyPlaybackPhase.Idle)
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
        // A voice without timing callbacks can resume from the current chunk.
        chunks = replySpeechChunks(text.trim(), minOf(280, TextToSpeech.getMaxSpeechInputLength()))
            .filter(String::isNotBlank)
        phase = ReplyPlaybackPhase.Preparing
        engine = TextToSpeech(context) { status ->
            handler.post {
                val speaker = engine
                if (request != generation || speaker == null) return@post
                if (status == TextToSpeech.SUCCESS) prepare(speaker, locale)
                else fail("Android text-to-speech is unavailable. Check your device’s speech settings.")
            }
        }
    }

    fun stop() {
        generation++
        phase = ReplyPlaybackPhase.Idle
        utteranceID = null
        chunks = emptyList()
        chunkIndex = 0
        chunkOffset = 0
        engine?.stop()
        engine?.shutdown()
        engine = null
        releaseFocus()
    }

    fun pause() {
        if (phase != ReplyPlaybackPhase.Reading) return
        phase = ReplyPlaybackPhase.Paused
        utteranceID = null
        engine?.stop()
        releaseFocus()
    }

    fun resume() {
        if (phase == ReplyPlaybackPhase.Paused) play()
    }

    private fun releaseFocus() {
        focus?.let { audioManager.abandonAudioFocusRequest(it) }
        focus = null
    }

    private fun prepare(speaker: TextToSpeech, locale: Locale) {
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
        val listener = object : UtteranceProgressListener() {
            override fun onStart(id: String?) = Unit

            override fun onRangeStart(id: String?, start: Int, end: Int, frame: Int) {
                handler.post {
                    if (id == null || id != utteranceID) return@post
                    val chunk = chunks[chunkIndex]
                    if (start !in 0 until (chunk.length - utteranceStart)) return@post
                    val offset = utteranceStart + start
                    val boundary = if (offset > 0 && chunk[offset].isLowSurrogate() &&
                        chunk[offset - 1].isHighSurrogate()) offset - 1 else offset
                    chunkOffset = maxOf(chunkOffset, boundary)
                }
            }

            override fun onDone(id: String?) {
                handler.post {
                    if (id == null || id != utteranceID) return@post
                    chunkIndex++
                    chunkOffset = 0
                    if (chunkIndex == chunks.size) stop() else enqueue(speaker)
                }
            }

            @Suppress("OVERRIDE_DEPRECATION")
            override fun onError(id: String?) {
                handler.post {
                    if (id != null && id == utteranceID) fail("Android could not read this reply aloud.")
                }
            }

            override fun onStop(id: String?, interrupted: Boolean) {
                handler.post {
                    if (id != null && id == utteranceID) pause()
                }
            }
        }
        if (speaker.setOnUtteranceProgressListener(listener) == TextToSpeech.SUCCESS) play()
        else fail("Android could not read this reply aloud.")
    }

    private fun play() {
        val speaker = engine ?: return
        error = ""
        val request = ++focusGeneration
        val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(audioAttributes)
            .setOnAudioFocusChangeListener({ change ->
                if (change < 0 && focusGeneration == request) pause()
            }, handler)
            .build()
        if (audioManager.requestAudioFocus(focusRequest) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            val message = "Audio is unavailable. Try reading aloud again in a moment."
            if (phase == ReplyPlaybackPhase.Paused) error = message else fail(message)
            return
        }
        focus = focusRequest
        phase = ReplyPlaybackPhase.Reading
        enqueue(speaker)
    }

    private fun enqueue(speaker: TextToSpeech) {
        val id = (++utteranceCount).toString()
        utteranceID = id
        utteranceStart = chunkOffset
        val text = chunks[chunkIndex].substring(utteranceStart)
        if (speaker.speak(text, TextToSpeech.QUEUE_FLUSH, null, id) != TextToSpeech.SUCCESS) {
            fail("Android could not read this reply aloud.")
        }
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
