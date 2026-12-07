package org.mai.kotlin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.provider.OpenableColumns
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

data class Attachment(val path: String, val name: String, val mime: String) {
    fun json() = JSONObject().put("path", path).put("name", name).put("mime", mime)
    companion object {
        fun decode(json: String) = JSONArray(json).objects().map { Attachment(it.getString("path"), it.getString("name"), it.getString("mime")) }
        fun encode(items: List<Attachment>) = JSONArray().also { array -> items.forEach { array.put(it.json()) } }.toString()
    }
}

internal object AttachmentImporter {
    suspend fun import(context: Context, uri: Uri, canAttachImages: Boolean): List<Attachment> {
        val root = context.filesDir.resolve("pocketmai/incoming").apply { mkdirs() }
        val name = context.sharedFilename(uri) ?: "document"
        val mime = context.contentResolver.getType(uri) ?: "application/octet-stream"
        if (mime.startsWith("image/")) {
            require(canAttachImages) { "This host does not accept photos. Choose another chat to attach the image." }
            val bitmap = context.decodeSharedImage(uri)
            val file = root.resolve("${UUID.randomUUID()}.jpg")
            try {
                file.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it)) }
            } catch (error: Exception) {
                file.delete()
                throw error
            } finally { bitmap.recycle() }
            return listOf(Attachment(file.path, "${name.substringBeforeLast('.', name)}.jpg", "image/jpeg"))
        }
        val file = root.resolve("${UUID.randomUUID()}.document")
        try {
            context.copySharedAttachment(uri, file)
            if (isPdf(mime, name)) {
                val pages = context.readPdfPages(file)
                val text = if (canAttachImages) pages.filter(String::isNotBlank).joinToString("\n\n") else extractPdfText(file, pages)
                if (canAttachImages && text.isBlank()) {
                    return pdfImageAttachments(file, root, name).also { file.delete() }
                }
                require(text.isNotBlank()) { "No text was found in the PDF." }
                require(text.toByteArray().size <= maxPdfTextBytes) { "The extracted document text exceeds 1.5 MB." }
                file.writeText(text)
                return listOf(Attachment(file.path, "$name.md", "text/markdown"))
            }
            return listOf(Attachment(file.path, name, mime))
        } catch (error: Exception) { file.delete(); throw error }
    }
}

internal suspend fun Context.copySharedAttachment(uri: Uri, destination: File) {
    val stream = contentResolver.openInputStream(uri) ?: error("Android could not open this file.")
    val coroutine = currentCoroutineContext()
    stream.use { input ->
        destination.outputStream().use { output ->
            val buffer = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                coroutine.ensureActive()
                val count = input.read(buffer)
                if (count < 0) break
                total += count
                require(total <= 25_000_000) { "Attachments are limited to 25 MB." }
                output.write(buffer, 0, count)
            }
        }
    }
}

internal fun Context.sharedFilename(uri: Uri): String? =
    contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    }?.substringAfterLast('/')?.substringAfterLast('\\')?.takeUnless(String::isBlank)

internal fun Context.decodeSharedImage(uri: Uri): Bitmap =
    ImageDecoder.decodeBitmap(ImageDecoder.createSource(contentResolver, uri)) { decoder, info, _ ->
        val scale = minOf(1.0, 2048.0 / maxOf(info.size.width, info.size.height))
        decoder.setTargetSize(maxOf(1, (info.size.width * scale).toInt()), maxOf(1, (info.size.height * scale).toInt()))
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
