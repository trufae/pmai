package org.mai.kotlin

import android.content.Context
import android.content.Intent
import android.os.Build
import android.speech.ModelDownloadListener
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.annotation.RequiresApi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.Locale
import java.util.concurrent.Executor
import kotlin.coroutines.resume

internal val canDownloadDictationModel get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU

internal enum class DictationModelDownload { Ready, Requested, Failed }

internal fun dictationIntent(locale: Locale) = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
    .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
    .putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale.toLanguageTag())
    .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)

internal suspend fun Context.downloadDictationModel(locale: Locale): DictationModelDownload = withContext(Dispatchers.Main.immediate) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return@withContext DictationModelDownload.Failed
    try {
        if (!SpeechRecognizer.isOnDeviceRecognitionAvailable(applicationContext)) return@withContext DictationModelDownload.Failed
        val service = SpeechRecognizer.createOnDeviceSpeechRecognizer(applicationContext)
        try {
            val request = dictationIntent(locale)
            withTimeoutOrNull(120_000) {
                val result = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    service.downloadWithListener(request, mainExecutor)
                } else null
                result ?: service.requestAndCheck(request, locale.toLanguageTag(), mainExecutor)
            } ?: DictationModelDownload.Requested
        } finally { service.destroy() }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: RuntimeException) {
        DictationModelDownload.Failed
    }
}

@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
private suspend fun SpeechRecognizer.downloadWithListener(request: Intent, executor: Executor): DictationModelDownload? =
    suspendCancellableCoroutine { continuation ->
        triggerModelDownload(request, executor, object : ModelDownloadListener {
            override fun onProgress(completedPercent: Int) = Unit
            override fun onSuccess() = continuation.resume(DictationModelDownload.Ready)
            override fun onScheduled() = continuation.resume(DictationModelDownload.Requested)
            override fun onError(error: Int) {
                continuation.resume(if (error == SpeechRecognizer.ERROR_CANNOT_LISTEN_TO_DOWNLOAD_EVENTS) null else DictationModelDownload.Failed)
            }
        })
    }

@RequiresApi(Build.VERSION_CODES.TIRAMISU)
private suspend fun SpeechRecognizer.requestAndCheck(request: Intent, language: String, executor: Executor): DictationModelDownload =
    suspendCancellableCoroutine { continuation ->
        triggerModelDownload(request)
        checkRecognitionSupport(request, executor, object : RecognitionSupportCallback {
            override fun onSupportResult(support: RecognitionSupport) {
                continuation.resume(if (support.installedOnDeviceLanguages.any { it.equals(language, ignoreCase = true) }) {
                    DictationModelDownload.Ready
                } else DictationModelDownload.Requested)
            }
            override fun onError(error: Int) = continuation.resume(DictationModelDownload.Requested)
        })
    }
