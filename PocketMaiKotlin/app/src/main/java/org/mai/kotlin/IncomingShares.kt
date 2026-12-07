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
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.Locale
import java.util.UUID

internal data class SharedContent(val text: String, val uris: List<Uri>, val archive: Boolean) {
    fun bundle() = Bundle().apply {
        putString("text", text)
        putParcelableArrayList("uris", ArrayList(uris))
        putBoolean("archive", archive)
    }

    companion object {
        fun restore(saved: Bundle) = SharedContent(saved.getString("text").orEmpty(),
            BundleCompat.getParcelableArrayList(saved, "uris", Uri::class.java).orEmpty(), saved.getBoolean("archive"))
    }
}

internal data class SharedDraft(val key: String, val newChatID: String? = null)

internal data class IncomingShareState(
    val content: SharedContent? = null, val adding: Boolean = false, val error: String? = null, val added: SharedDraft? = null,
)

internal class IncomingShares(
    private val context: Application,
    private val drafts: ChatDrafts,
    private val saved: SavedStateHandle,
    private val scope: CoroutineScope,
) {
    private val mutableState = MutableStateFlow(IncomingShareState(content = saved.get<Bundle>(pendingKey)?.let(SharedContent::restore)))
    val state = mutableState.asStateFlow()

    fun receive(intent: Intent) {
        val result = runCatching { read(intent) }
        val content = result.getOrNull()
        saved[pendingKey] = content?.bundle()
        mutableState.value = state.value.copy(content = content,
            error = result.exceptionOrNull()?.message ?: if (content == null) "Share text or a file to start a draft." else null)
    }

    fun dismiss() {
        if (state.value.adding) return
        saved.remove<Bundle>(pendingKey)
        mutableState.value = state.value.copy(content = null, error = null)
    }

    fun takeDraft() { mutableState.value = state.value.copy(added = null) }

    fun addToDraft(currentKey: String?, canAttachImages: Boolean) {
        val current = state.value
        val content = current.content ?: return
        if (current.adding || content.archive || currentKey?.isIncognitoDraft() == true) return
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
                    for (uri in content.uris) {
                        staged += AttachmentImporter.import(context, uri, canAttachImages)
                        require(staged.size <= maxDraftAttachments) { "Attach at most $maxDraftAttachments items per message." }
                    }
                }
                drafts.update(target.key) { draft ->
                    val text = if (content.text.isBlank()) draft.text
                        else if (draft.text.isEmpty()) content.text else draft.text + "\n\n" + content.text
                    draft.appendingAttachments(staged).copy(text = text)
                }
                applied = true
                val latest = state.value
                if (latest.content === content) {
                    saved.remove<Bundle>(pendingKey)
                    mutableState.value = latest.copy(content = null, adding = false, added = target)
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
            return if (text.isBlank() && uris.isEmpty()) null else SharedContent(text, uris, archive)
        }
    }
}
