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

internal data class IncomingShareState(
    val content: SharedContent? = null, val adding: Boolean = false, val error: String? = null, val added: SharedDraft? = null,
    val processingText: String? = null, val extractedText: String? = null,
) {
    val busy get() = adding || processingText != null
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
        mutableState.value = state.value.copy(content = content, extractedText = null,
            error = result.exceptionOrNull()?.message ?: if (content == null) "Share text or a file to start a draft." else null)
    }

    fun dismiss() {
        if (state.value.busy) return
        saved.remove<Bundle>(pendingKey)
        mutableState.value = state.value.copy(content = null, error = null, extractedText = null)
    }

    fun takeDraft() { mutableState.value = state.value.copy(added = null) }

    fun useOriginalFiles() { mutableState.value = state.value.copy(extractedText = null, error = null) }

    fun extractDocumentText() {
        val shareType = state.value.content?.mime
        extractText("Extracting text…", "No text was found in the shared files.") { uris ->
            uris.map { uri ->
                val type = context.contentResolver.getType(uri) ?: shareType
                if (isPdf(type, context.sharedFilename(uri))) context.recognizeSharedPdf(uri)
                else context.recognizeSharedImage(uri)
            }.filter(String::isNotBlank).joinToString("\n\n")
        }
    }

    fun transcribeAudio(provider: ProviderInfo, model: String) {
        val mime = state.value.content?.mime
        extractText("Transcribing audio…", "The provider returned no transcript.") { uris ->
            uris.map { context.transcribeSharedAudio(it, mime, provider, model) }.filter(String::isNotBlank).joinToString("\n\n")
        }
    }

    fun cancelTextExtraction() { textOperation?.cancel() }

    private fun extractText(description: String, emptyMessage: String, extract: suspend (List<Uri>) -> String) {
        val current = state.value
        val content = current.content ?: return
        if (current.busy || content.archive || content.uris.isEmpty()) return
        mutableState.value = current.copy(processingText = description, error = null)
        textOperation = scope.launch {
            try {
                val text = withContext(Dispatchers.IO) { extract(content.uris) }
                require(text.isNotBlank()) { emptyMessage }
                require(text.length <= maximumSharedText) { "The result is too long to copy. Share fewer files or pages at a time." }
                val latest = state.value
                if (latest.content === content) mutableState.value = latest.copy(extractedText = text)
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
        if (current.busy || content.archive || currentKey?.isIncognitoDraft() == true) return
        val target = if (currentKey != null) SharedDraft(currentKey) else {
            val id = UUID.randomUUID().toString().uppercase(Locale.ROOT)
            SharedDraft(localDraftKey(id), newChatID = id)
        }
        mutableState.value = current.copy(adding = true, error = null)
        scope.launch {
            val staged = mutableListOf<Attachment>()
            var applied = false
            try {
                if (current.extractedText == null) withContext(Dispatchers.IO) {
                    for (uri in content.uris) {
                        staged += AttachmentImporter.import(context, uri, canAttachImages)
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
                    mutableState.value = latest.copy(content = null, adding = false, extractedText = null, added = target)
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
            val streams: List<Uri> = if (intent.action == Intent.ACTION_SEND_MULTIPLE)
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
                else listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            val clip = intent.clipData
            val uris = if (streams.isNotEmpty()) streams.distinct() else
                (0 until (clip?.itemCount ?: 0)).mapNotNull { clip?.getItemAt(it)?.uri }.distinct()
            require(uris.size <= maxDraftAttachments) { "Share at most $maxDraftAttachments files at a time." }
            require(uris.all { it.scheme == ContentResolver.SCHEME_CONTENT }) { "Share files from Android Files or another app." }
            val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
                ?: clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString().orEmpty()
            require(text.length <= maximumSharedText) { "This text is too long to share directly. Share it as a text file." }
            val archive = intent.type == "application/vnd.pocketmai+json"
            require(!archive || uris.size == 1) { "Choose one PocketMai file to import." }
            return if (text.isBlank() && uris.isEmpty()) null else SharedContent(text, uris, archive, intent.type)
        }
    }
}
