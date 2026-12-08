package org.mai.kotlin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.ParcelFileDescriptor
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.PDPage
import com.tom_roush.pdfbox.text.PDFTextStripper
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.io.File
import java.io.StringWriter
import java.util.UUID

private const val maxScanPages = 12
internal const val maxPdfTextBytes = 1_500_000

internal fun isPdf(mime: String?, name: String?): Boolean = mime == "application/pdf" || name?.endsWith(".pdf", true) == true

internal suspend fun Context.readPdfPages(file: File): List<String> {
    PDFBoxResourceLoader.init(applicationContext)
    val coroutine = currentCoroutineContext()
    return PDDocument.load(file).use { document ->
        require(!document.isEncrypted) { "Unlock this PDF first." }
        require(document.numberOfPages <= 200) { "PDFs are limited to 200 pages." }
        val pages = MutableList(document.numberOfPages) { "" }
        val pageText = StringWriter()
        var totalBytes = 0
        val stripper = object : PDFTextStripper() {
            override fun startPage(page: PDPage) {
                coroutine.ensureActive()
                super.startPage(page)
            }

            override fun endPage(page: PDPage) {
                super.endPage(page)
                val text = pageText.toString().trim()
                totalBytes += text.toByteArray().size
                require(totalBytes <= maxPdfTextBytes) { "The extracted document text exceeds 1.5 MB." }
                pages[currentPageNo - 1] = text
                pageText.buffer.setLength(0)
            }
        }
        stripper.writeText(document, pageText)
        pages
    }
}

internal suspend fun extractPdfText(file: File, pages: List<String>): String {
    val missing = pages.indices.filter { pages[it].isBlank() }
    if (missing.isEmpty()) return pages.joinToString("\n\n")
    require(missing.size <= maxScanPages) { "Text recognition supports up to $maxScanPages scanned pages per PDF." }
    val extracted = pages.toMutableList()
    openPdf(file) { renderer ->
        for (index in missing) {
            currentCoroutineContext().ensureActive()
            extracted[index] = recognizeImage(renderer.renderBitmap(index, maxSize = 2048))
        }
    }
    return pdfTextWithPageHeadings(extracted)
}

internal fun pdfTextWithPageHeadings(pages: List<String>): String =
    pages.mapIndexedNotNull { index, text ->
        text.takeIf(String::isNotBlank)?.let { "## Page ${index + 1}\n\n$it" }
    }.joinToString("\n\n")

internal suspend fun Context.recognizeSharedPdf(uri: Uri): String {
    val file = File.createTempFile("shared-", ".pdf", cacheDir)
    try {
        copySharedAttachment(uri, file)
        return extractPdfText(file, readPdfPages(file))
    } finally { file.delete() }
}

internal suspend fun pdfImageAttachments(file: File, name: String, pages: List<Int>): List<Attachment> {
    require(pages.size <= maxScanPages) { "PDFs can contain up to $maxScanPages scanned pages." }
    val images = mutableListOf<Attachment>()
    try {
        openPdf(file) { renderer ->
            for (index in pages) {
                currentCoroutineContext().ensureActive()
                val bitmap = renderer.renderBitmap(index, maxSize = 1600)
                val image = file.resolveSibling("${UUID.randomUUID()}.jpg")
                images += Attachment(image.path, "$name · page ${index + 1}", "image/jpeg")
                try {
                    image.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.JPEG, 85, it)) }
                } finally { bitmap.recycle() }
            }
        }
    } catch (failure: Exception) {
        images.forEach { File(it.path).delete() }
        throw failure
    }
    return images
}

private inline fun <T> openPdf(file: File, read: (PdfRenderer) -> T): T =
    ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { descriptor -> PdfRenderer(descriptor).use(read) }

private fun PdfRenderer.renderBitmap(index: Int, maxSize: Int): Bitmap = openPage(index).use { page ->
    val scale = maxSize.toDouble() / maxOf(page.width, page.height)
    val bitmap = Bitmap.createBitmap(maxOf(1, (page.width * scale).toInt()), maxOf(1, (page.height * scale).toInt()),
        Bitmap.Config.ARGB_8888)
    try {
        bitmap.eraseColor(Color.WHITE)
        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
        bitmap
    } catch (failure: Exception) {
        bitmap.recycle()
        throw failure
    }
}
