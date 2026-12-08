package org.mai.kotlin

import android.app.Application
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.core.os.BundleCompat
import androidx.lifecycle.SavedStateHandle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.Locale
import java.util.UUID

internal data class SharedContent(val text: String, val uris: List<Uri>, val archive: Boolean, val mime: String? = null) {
    val webXdc get() = isWebXdcMime(mime)

    fun bundle() = Bundle().apply {
        putString("text", text)
        putParcelableArrayList("uris", ArrayList(uris))
        putBoolean("archive", archive)
        putString("mime", mime)
    }

    companion object {
        fun restore(saved: Bundle) = SharedContent(saved.getString("text").orEmpty(),
            BundleCompat.getParcelableArrayList(saved, "uris", Uri::class.java).orEmpty(), saved.getBoolean("archive"),
            saved.getString("mime"))
    }
}

internal data class SharedDraft(val key: String, val newChatID: String? = null)
internal data class SharedFileText(val files: List<Uri>, val text: String)

private enum class TextExtraction { Document, OnDeviceAudio, ProviderAudio }

internal data class IncomingShareState(
    val content: SharedContent? = null, val adding: Boolean = false, val error: String? = null, val added: SharedDraft? = null,
    val installedWebXdcID: String? = null,
    val processingText: String? = null, val documentText: SharedFileText? = null, val audioText: SharedFileText? = null,
    val skippedAudio: List<Uri> = emptyList(),
) {
    val busy get() = adding || processingText != null
    val extractedText get() = listOfNotNull(documentText?.text, audioText?.text).joinToString("\n\n").takeUnless(String::isEmpty)
    val remainingFiles get() = content?.uris.orEmpty().filter {
        it !in documentText?.files.orEmpty() && it !in audioText?.files.orEmpty() && it !in skippedAudio
    }
}

internal class IncomingShares(
    private val context: Application,
    private val drafts: ChatDrafts,
    private val saved: SavedStateHandle,
    private val scope: CoroutineScope,
) {
    private val mutableState = MutableStateFlow(IncomingShareState(content = saved.get<Bundle>(pendingKey)?.let(SharedContent::restore)))
    val state = mutableState.asStateFlow()
    private var textOperation: Job? = null

    fun receive(intent: Intent) {
        cancelTextExtraction()
        val result = runCatching { read(intent) }
        val content = result.getOrNull()
        saved[pendingKey] = content?.bundle()
        mutableState.value = state.value.copy(content = content, documentText = null, audioText = null, skippedAudio = emptyList(),
            error = result.exceptionOrNull()?.message ?: if (content == null) "Share text or a file to start a draft." else null)
    }

    fun dismiss() {
        if (state.value.busy) return
        saved.remove<Bundle>(pendingKey)
        mutableState.value = state.value.copy(content = null, error = null, documentText = null, audioText = null, skippedAudio = emptyList())
    }

    fun takeDraft() { mutableState.value = state.value.copy(added = null) }

    fun takeInstalledWebXdc() { mutableState.value = state.value.copy(installedWebXdcID = null) }

    fun importWebXdc() {
        val current = state.value
        val content = current.content ?: return
        if (current.busy || !content.webXdc) return
        val uri = content.uris.singleOrNull() ?: return
        mutableState.value = current.copy(adding = true, error = null)
        scope.launch {
            try {
                val app = withContext(Dispatchers.IO) { XdcLibrary(context).import(uri) }
                val latest = state.value
                if (latest.content === content) {
                    saved.remove<Bundle>(pendingKey)
                    mutableState.value = IncomingShareState(installedWebXdcID = app.id)
                } else mutableState.value = latest.copy(adding = false)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                val latest = state.value
                mutableState.value = latest.copy(adding = false, error = if (latest.content === content)
                    failure.localizedMessage ?: "PocketMai could not import this app." else latest.error)
            }
        }
    }

    fun useOriginalDocuments() { mutableState.value = state.value.copy(documentText = null, error = null) }

    fun skipAudio(uris: List<Uri>) {
        val current = state.value
        if (!current.busy && current.remainingFiles.containsAll(uris)) {
            mutableState.value = current.copy(skippedAudio = uris, error = null)
        }
    }

    fun extractDocumentText(uris: List<Uri>) {
        val shareType = state.value.content?.mime
        extractText(uris, TextExtraction.Document) { uri ->
            val type = runCatching { context.contentResolver.getType(uri) }.getOrNull() ?: shareType
            val name = runCatching { context.sharedFilename(uri) }.getOrNull()
            if (isPdf(type, name)) context.recognizeSharedPdf(uri)
            else context.recognizeSharedImage(uri)
        }
    }

    fun transcribeAudio(uris: List<Uri>, provider: ProviderInfo, model: String) {
        val mime = state.value.content?.mime
        extractText(uris, TextExtraction.ProviderAudio) { uri ->
            context.transcribeSharedAudio(uri, mime, provider, model)
        }
    }

    fun transcribeOnDevice(uris: List<Uri>, locale: Locale, allowDownload: Boolean) {
        val content = state.value.content
        extractText(uris, TextExtraction.OnDeviceAudio) { uri ->
            context.transcribeAudioOnDevice(uri, locale, allowDownload) { progress ->
                withContext(Dispatchers.Main.immediate) {
                    val latest = state.value
                    if (latest.content === content) mutableState.value = latest.copy(processingText = progress)
                }
            }
        }
    }

    fun cancelTextExtraction() { textOperation?.cancel() }

    private fun extractText(uris: List<Uri>, kind: TextExtraction, extract: suspend (Uri) -> String) {
        val current = state.value
        val content = current.content ?: return
        if (current.busy || content.archive || content.webXdc || uris.isEmpty() || !current.remainingFiles.containsAll(uris)) return
        val description = if (kind == TextExtraction.Document) "Extracting text…" else "Transcribing audio…"
        mutableState.value = current.copy(processingText = description, error = null)
        textOperation = scope.launch {
            try {
                val extracted = withContext(Dispatchers.IO) {
                    uris.mapNotNull { uri -> extract(uri).takeIf(String::isNotBlank)?.let { uri to it } }
                }
                require(extracted.isNotEmpty()) {
                    if (kind == TextExtraction.Document) "No text was found in the shared files." else "No speech was found in the recordings."
                }
                val latest = state.value
                if (latest.content === content) {
                    val previous = if (kind == TextExtraction.Document) latest.documentText else latest.audioText
                    val result = SharedFileText(previous?.files.orEmpty() + extracted.map { it.first },
                        (listOfNotNull(previous?.text) + extracted.map { it.second }).joinToString("\n\n"))
                    val updated = if (kind == TextExtraction.Document) latest.copy(documentText = result) else latest.copy(audioText = result)
                    require(updated.extractedText.orEmpty().length <= maximumSharedText) {
                        "The result is too long to copy. Share fewer files or pages at a time."
                    }
                    mutableState.value = updated
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                val latest = state.value
                if (latest.content === content) mutableState.value = latest.copy(error = failure.localizedMessage
                    ?: "PocketMai could not extract text from the shared files.")
            } finally {
                mutableState.value = state.value.copy(processingText = null)
                textOperation = null
            }
        }
    }

    fun addToDraft(currentKey: String?, canAttachImages: Boolean) {
        val current = state.value
        val content = current.content ?: return
        if (current.busy || content.archive || content.webXdc || currentKey?.isIncognitoDraft() == true) return
        val target = if (currentKey != null) SharedDraft(currentKey) else {
            val id = UUID.randomUUID().toString().uppercase(Locale.ROOT)
            SharedDraft(localDraftKey(id), newChatID = id)
        }
        mutableState.value = current.copy(adding = true, error = null)
        scope.launch {
            val staged = mutableListOf<Attachment>()
            var applied = false
            try {
                withContext(Dispatchers.IO) {
                    for (uri in current.remainingFiles) {
                        staged += AttachmentImporter.import(context, uri, canAttachImages, content.mime)
                        require(staged.size <= maxDraftAttachments) { "Attach at most $maxDraftAttachments items per message." }
                    }
                }
                drafts.update(target.key) { draft ->
                    val text = listOf(draft.text, content.text, current.extractedText.orEmpty())
                        .filter(String::isNotBlank).joinToString("\n\n")
                    draft.appendingAttachments(staged).copy(text = text)
                }
                applied = true
                val latest = state.value
                if (latest.content === content) {
                    saved.remove<Bundle>(pendingKey)
                    mutableState.value = latest.copy(content = null, adding = false, documentText = null, audioText = null,
                        skippedAudio = emptyList(), added = target)
                } else {
                    mutableState.value = latest.copy(adding = false, added = target)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                val latest = state.value
                mutableState.value = latest.copy(adding = false, error = if (latest.content === content)
                    failure.localizedMessage ?: "PocketMai could not attach the shared files." else latest.error)
            } finally {
                if (!applied) withContext(NonCancellable + Dispatchers.IO) {
                    staged.forEach { File(it.path).delete() }
                }
            }
        }
    }

    private companion object {
        const val pendingKey = "incomingShare"
        // Keep reviewed text small enough for Android to save with the activity.
        const val maximumSharedText = 200_000

        fun read(intent: Intent): SharedContent? {
            // Some Sharesheet sources provide ClipData in addition to EXTRA_STREAM.
            @Suppress("DEPRECATION")
            val streams: List<Uri> = when (intent.action) {
                Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
                Intent.ACTION_VIEW -> listOfNotNull(intent.data)
                else -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            }
            val clip = intent.clipData
            val uris = if (streams.isNotEmpty()) streams.distinct() else
                (0 until (clip?.itemCount ?: 0)).mapNotNull { clip?.getItemAt(it)?.uri }.distinct()
            require(uris.size <= maxDraftAttachments) { "Share at most $maxDraftAttachments files at a time." }
            require(uris.all { it.scheme == ContentResolver.SCHEME_CONTENT }) { "Share files from Android Files or another app." }
            val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
                ?: clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString().orEmpty()
            require(text.length <= maximumSharedText) { "This text is too long to share directly. Share it as a text file." }
            val mime = intent.type ?: webXdcMime.takeIf { intent.action == Intent.ACTION_VIEW }
            val archive = mime == "application/vnd.pocketmai+json"
            require(!archive || uris.size == 1) { "Choose one PocketMai file to import." }
            require(!isWebXdcMime(mime) || uris.size == 1) { "Choose one WebXDC app to import." }
            return if (text.isBlank() && uris.isEmpty()) null else SharedContent(text, uris, archive, mime)
        }
    }
}
