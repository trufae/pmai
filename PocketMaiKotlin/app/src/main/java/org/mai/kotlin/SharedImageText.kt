package org.mai.kotlin

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal suspend fun Context.recognizeSharedImage(uri: Uri): String = recognizeImage(decodeSharedImage(uri))

/** The recognition task owns the bitmap until its completion callback. */
internal suspend fun recognizeImage(bitmap: Bitmap): String = suspendCancellableCoroutine { continuation ->
    try {
        val recognizer = TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS)
        try {
            recognizer.process(InputImage.fromBitmap(bitmap, 0)).addOnCompleteListener { result ->
                // The recognizer can still be reading the bitmap after coroutine cancellation.
                recognizer.close()
                bitmap.recycle()
                if (result.isSuccessful) continuation.resume(result.result.text.trim())
                else continuation.resumeWithException(result.exception ?: IllegalStateException("Text extraction stopped."))
            }
        } catch (failure: Exception) {
            recognizer.close()
            throw failure
        }
    } catch (failure: Exception) {
        bitmap.recycle()
        continuation.resumeWithException(failure)
    }
}
