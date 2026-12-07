package org.mai.kotlin

import android.content.Context
import android.net.Uri
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.util.UUID
import kotlin.coroutines.resume

internal fun String?.isAudioFileType(): Boolean = this?.startsWith("audio/") == true || this == "application/ogg"

internal suspend fun Context.transcribeSharedAudio(uri: Uri, shareType: String?, provider: ProviderInfo, model: String): String {
    val mime = contentResolver.getType(uri)?.takeIf { it.isAudioFileType() } ?: shareType?.takeIf { it.isAudioFileType() }
        ?: error("Android could not identify this file as audio.")
    val token = UUID.randomUUID().toString()
    val directory = filesDir.resolve("pocketmai/audio-inbox")
    require(directory.isDirectory || directory.mkdirs()) { "PocketMai could not prepare the audio file." }
    val staged = directory.resolve("$token.audio")
    try {
        val filename = sharedFilename(uri)?.filterNot { it.isISOControl() || it == '"' }?.take(160)?.takeIf(String::isNotBlank)
            ?: "recording.${when (mime) {
                "audio/mpeg" -> "mp3"
                "audio/mp4", "audio/x-m4a" -> "m4a"
                "audio/ogg", "application/ogg" -> "ogg"
                else -> mime.substringAfter('/').removePrefix("x-")
            }}"
        val stream = contentResolver.openInputStream(uri) ?: error("Android could not open this audio file.")
        val coroutine = currentCoroutineContext()
        stream.use { input ->
            staged.outputStream().use { output ->
                val buffer = ByteArray(64 * 1024)
                var total = 0
                while (true) {
                    coroutine.ensureActive()
                    val count = input.read(buffer)
                    if (count < 0) break
                    total += count
                    require(total <= 25_000_000) { "Audio files are limited to 25 MB each." }
                    output.write(buffer, 0, count)
                }
                require(total > 0) { "This audio file is empty." }
            }
        }
        coroutine.ensureActive()
        val command = JSONObject().put("token", token).put("provider", provider.id).put("endpoint", provider.baseURL)
            .put("model", model).put("filename", filename).put("mime", mime).toString()
        val response = suspendCancellableCoroutine<String> { continuation ->
            MaiKotlinBridge.maiTranscribeAudio(command) { continuation.resume(it) }
            continuation.invokeOnCancellation {
                MaiKotlinBridge.maiExecute(JSONObject().put("action", "cancelAudioTranscription").put("token", token).toString())
            }
        }
        val result = JSONObject(response)
        if (result.has("error")) error(result.getString("error"))
        return result.getString("text").trim()
    } finally {
        staged.delete()
    }
}
