package org.mai.kotlin

import android.content.Context
import android.net.Uri
import android.os.Build
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.audio.AudioSource
import com.google.mlkit.genai.speechrecognition.SpeechRecognition
import com.google.mlkit.genai.speechrecognition.SpeechRecognizer
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerResponse
import com.google.mlkit.genai.speechrecognition.speechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.speechRecognizerRequest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.withTimeoutOrNull
import java.util.Locale

internal val onDeviceAudioSupported get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S

internal val onDeviceAudioLanguages = listOf("en-US", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR", "pl-PL",
    "ru-RU", "tr-TR", "hi-IN", "ja-JP", "ko-KR", "cmn-Hans-CN", "cmn-Hant-TW", "vi-VN").map(Locale::forLanguageTag)

internal fun defaultAudioLanguage(preferred: Locale): Locale {
    val language = if (preferred.language == "zh") "cmn" else preferred.language
    val matches = onDeviceAudioLanguages.filter { it.language == language }
    return matches.firstOrNull { it.country == preferred.country }
        ?: matches.firstOrNull { preferred.script.isNotEmpty() && it.script == preferred.script }
        ?: matches.firstOrNull()
        ?: onDeviceAudioLanguages.first()
}

internal enum class AudioModelStatus { Checking, Ready, Downloadable, Downloading, Unavailable }

internal suspend fun checkAudioModel(locale: Locale): AudioModelStatus {
    if (!onDeviceAudioSupported) return AudioModelStatus.Unavailable
    return try {
        withTimeoutOrNull(10_000) { audioRecognizer(locale).use { it.audioModelStatus() } } ?: AudioModelStatus.Unavailable
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        AudioModelStatus.Unavailable
    } catch (_: LinkageError) {
        AudioModelStatus.Unavailable
    }
}

internal suspend fun Context.transcribeAudioOnDevice(uri: Uri, locale: Locale, allowDownload: Boolean,
    onStatus: suspend (String) -> Unit): String {
    check(onDeviceAudioSupported) { "On-device audio transcription needs Android 12 or later." }
    try {
        audioRecognizer(locale).use { recognizer ->
            when (recognizer.audioModelStatus()) {
                AudioModelStatus.Ready -> Unit
                AudioModelStatus.Downloadable -> {
                    check(allowDownload) { "Download the language model to transcribe this audio on device." }
                    onStatus("Downloading speech model…")
                    val download = recognizer.download().firstOrNull {
                        it is DownloadStatus.DownloadCompleted || it is DownloadStatus.DownloadFailed
                    }
                    if (download is DownloadStatus.DownloadFailed) throw download.e
                    check(download is DownloadStatus.DownloadCompleted) { "The speech model download did not complete." }
                }
                AudioModelStatus.Downloading -> error("The speech model is downloading. Try again when it’s ready.")
                else -> error("On-device transcription is unavailable for this language on this device.")
            }
            onStatus("Transcribing on device…")
            AudioSource.fromUri(this, uri).use { source ->
                val segments = mutableListOf<String>()
                val request = speechRecognizerRequest { audioSource = source }
                val result = recognizer.startRecognition(request).firstOrNull { response ->
                    if (response is SpeechRecognizerResponse.FinalTextResponse && response.text.isNotBlank()) {
                        segments.add(response.text.trim())
                    }
                    response is SpeechRecognizerResponse.CompletedResponse || response is SpeechRecognizerResponse.ErrorResponse
                }
                if (result is SpeechRecognizerResponse.ErrorResponse) throw result.e
                check(result is SpeechRecognizerResponse.CompletedResponse) { "On-device transcription stopped before finishing." }
                return segments.joinToString(" ")
            }
        }
    } catch (failure: LinkageError) {
        throw IllegalStateException("The device’s speech service could not start.", failure)
    }
}

private fun audioRecognizer(locale: Locale): SpeechRecognizer = SpeechRecognition.getClient(speechRecognizerOptions {
    this.locale = locale
    preferredMode = SpeechRecognizerOptions.Mode.MODE_BASIC
})

private suspend fun SpeechRecognizer.audioModelStatus(): AudioModelStatus = when (checkStatus()) {
    FeatureStatus.AVAILABLE -> AudioModelStatus.Ready
    FeatureStatus.DOWNLOADABLE -> AudioModelStatus.Downloadable
    FeatureStatus.DOWNLOADING -> AudioModelStatus.Downloading
    else -> AudioModelStatus.Unavailable
}
