package org.mai.kotlin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

internal const val maxExtractedTextBytes = 1_500_000

data class Attachment(val path: String, val name: String, val mime: String) {
    fun json() = JSONObject().put("path", path).put("name", name).put("mime", mime)
    companion object {
        fun decode(json: String) = JSONArray(json).objects().map { Attachment(it.getString("path"), it.getString("name"), it.getString("mime")) }
        fun encode(items: List<Attachment>) = JSONArray().also { array -> items.forEach { array.put(it.json()) } }.toString()
    }
}

internal object AttachmentImporter {
    suspend fun import(context: Context, uri: Uri, canAttachImages: Boolean, mimeHint: String?): List<Attachment> {
        val root = context.filesDir.resolve("pocketmai/incoming").apply { mkdirs() }
        val name = context.sharedFilename(uri) ?: "document"
        val mime = context.contentResolver.getType(uri) ?: "application/octet-stream"
        if (isSharedImage(mime, name, mimeHint)) {
            if (!canAttachImages) {
                val text = context.recognizeSharedImage(uri)
                require(text.isNotBlank()) { "No text was found in $name. Choose an image with readable text." }
                val file = root.resolve("${UUID.randomUUID()}.document")
                try {
                    return listOf(extractedTextAttachment(file, name, text))
                } catch (error: Exception) { file.delete(); throw error }
            }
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
            if (isPdf(mime, name)) return importPdf(context, file, name, canAttachImages)
            return listOf(Attachment(file.path, name, mime))
        } catch (error: Exception) { file.delete(); throw error }
    }

    private suspend fun importPdf(context: Context, file: File, name: String, canAttachImages: Boolean): List<Attachment> {
        val pages = context.readPdfPages(file)
        if (!canAttachImages) return listOf(pdfTextAttachment(file, name, extractPdfText(file, pages)))
        val scannedPages = pages.indices.filter { pages[it].isBlank() }
        if (scannedPages.isEmpty()) return listOf(pdfTextAttachment(file, name, pages.joinToString("\n\n")))

        val text = pdfTextWithPageHeadings(pages)
        require(text.isBlank() || scannedPages.size < maxDraftAttachments) {
            "This PDF has too many scanned pages to attach with its text. Split it into smaller PDFs."
        }
        val images = pdfImageAttachments(file, name, scannedPages)
        try {
            if (text.isNotBlank()) return listOf(pdfTextAttachment(file, name, text)) + images
            file.delete()
            return images
        } catch (error: Exception) {
            images.forEach { File(it.path).delete() }
            throw error
        }
    }

    private fun pdfTextAttachment(file: File, name: String, text: String): Attachment {
        require(text.isNotBlank()) { "No text was found in the PDF." }
        return extractedTextAttachment(file, name, text)
    }

    private fun extractedTextAttachment(file: File, name: String, text: String): Attachment {
        require(text.toByteArray().size <= maxExtractedTextBytes) { "The extracted text exceeds 1.5 MB." }
        file.writeText(text)
        return Attachment(file.path, "$name.md", "text/markdown")
    }
}

internal fun isSharedImage(mime: String?, name: String?, mimeHint: String?): Boolean {
    if (mime != null && mime != "application/octet-stream" && mime != "*/*") return mime.startsWith("image/")
    val extension = name?.substringAfterLast('.', "")?.lowercase()
    return mimeHint?.startsWith("image/") == true || (extension != null &&
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)?.startsWith("image/") == true)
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
