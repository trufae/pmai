package org.mai.kotlin

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

@Composable internal fun AttachmentPreview(attachment: Attachment, close: () -> Unit) {
    val preview by produceState<Preview>(Preview.Loading, attachment) {
        value = withContext(Dispatchers.IO) { readPreview(attachment) }
    }
    AlertDialog(onDismissRequest = close, title = { Text(attachment.name) }, text = {
        when (val item = preview) {
            Preview.Loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
            Preview.Unavailable -> Text("Preview unavailable for this file.")
            is Preview.Picture -> Image(item.bitmap, attachment.name,
                Modifier.fillMaxWidth().heightIn(max = 400.dp), contentScale = ContentScale.Fit)
            is Preview.Readable -> Column(Modifier.heightIn(max = 400.dp).verticalScroll(rememberScrollState())) {
                SelectionContainer { Text(item.text, style = MaterialTheme.typography.bodyMedium) }
                if (item.truncated) Text("Showing the beginning of the file.",
                    Modifier.padding(top = 12.dp), style = MaterialTheme.typography.labelMedium)
            }
        }
    }, confirmButton = { TextButton(onClick = close) { Text("Done") } })
}

@Composable internal fun rememberAttachmentThumbnail(path: String): ImageBitmap? {
    val bitmap by produceState<ImageBitmap?>(null, path) {
        value = withContext(Dispatchers.IO) { decodeAttachmentImage(path, maxSize = 1000) }
    }
    return bitmap
}

private sealed interface Preview {
    data object Loading : Preview
    data object Unavailable : Preview
    data class Picture(val bitmap: ImageBitmap) : Preview
    data class Readable(val text: String, val truncated: Boolean) : Preview
}

private fun readPreview(attachment: Attachment): Preview {
    if (attachment.path.isEmpty()) return Preview.Unavailable
    if (attachment.mime.startsWith("image/")) {
        return decodeAttachmentImage(attachment.path, maxSize = 2048)?.let(Preview::Picture) ?: Preview.Unavailable
    }
    if (!attachment.mime.startsWith("text/") && attachment.mime != "application/json") return Preview.Unavailable
    val file = File(attachment.path)
    return try {
        val limit = 32 * 1024
        val bytes = file.inputStream().buffered().use { input ->
            val buffer = ByteArray(limit)
            var count = 0
            while (count < buffer.size) {
                val read = input.read(buffer, count, buffer.size - count)
                if (read < 0) break
                count += read
            }
            buffer.decodeToString(endIndex = count)
        }
        if (bytes.isBlank()) Preview.Unavailable else Preview.Readable(bytes, file.length() > limit)
    } catch (_: java.io.IOException) {
        Preview.Unavailable
    }
}

private fun decodeAttachmentImage(path: String, maxSize: Int): ImageBitmap? {
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(path, options)
    val largestDimension = maxOf(options.outWidth, options.outHeight)
    if (largestDimension <= 0) return null
    options.inJustDecodeBounds = false
    options.inSampleSize = 1
    while (largestDimension / options.inSampleSize > maxSize) options.inSampleSize *= 2
    return BitmapFactory.decodeFile(path, options)?.asImageBitmap()
}
