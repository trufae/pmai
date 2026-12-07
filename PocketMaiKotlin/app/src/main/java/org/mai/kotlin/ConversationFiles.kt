package org.mai.kotlin

import android.app.Application
import android.content.ClipData
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.content.FileProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.mai.kotlin.generated.MaiKotlinBridge
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

internal sealed interface ConversationTransfer {
    data object Idle : ConversationTransfer
    data class Working(val description: String) : ConversationTransfer
    data class Share(val file: File, val mime: String) : ConversationTransfer
    data class PickBackupDestination(val file: File) : ConversationTransfer
    data object BackupSaved : ConversationTransfer
    data class Imported(val imported: Int, val skipped: Int, val failed: Int, val error: String?) : ConversationTransfer
    data class Failed(val message: String) : ConversationTransfer
}

internal enum class ConversationDocument(val title: String, val extension: String, val mime: String) {
    Markdown("Markdown", "md", "text/markdown"),
    Word("Word (.docx)", "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
    Epub("EPUB", "epub", "application/epub+zip"),
}

internal class ConversationFiles(private val application: Application, private val scope: CoroutineScope) {
    private val directory = application.filesDir.resolve("pocketmai/conversation-files")
    private val mutableState = MutableStateFlow<ConversationTransfer>(ConversationTransfer.Idle)
    val state = mutableState.asStateFlow()

    fun import(uri: Uri) = transfer("Importing conversations…") {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT) { "Choose a conversation file from Files." }
        val token = UUID.randomUUID().toString()
        val incoming = directory.resolve("incoming")
        val staged = incoming.resolve("$token.json")
        try {
            withContext(Dispatchers.IO) {
                prune(incoming)
                require(incoming.isDirectory || incoming.mkdirs()) { "PocketMai could not create an import folder." }
                val stream = application.contentResolver.openInputStream(uri)
                    ?: error("Files could not open this conversation.")
                stream.use { input ->
                    staged.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        var total = 0L
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            total += count
                            require(total <= maximumBytes) { "This conversation file exceeds 64 MB." }
                            output.write(buffer, 0, count)
                        }
                    }
                }
            }
            val result = request(JSONObject().put("action", "import").put("token", token))
            ConversationTransfer.Imported(result.getInt("imported"), result.getInt("skipped"), result.getInt("failed"),
                result.optString("saveError").takeIf(String::isNotEmpty))
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { staged.delete() }
        }
    }

    fun export(chatID: String? = null, saveToFiles: Boolean = false) = transfer("Preparing conversation file…") {
        val token = UUID.randomUUID().toString()
        val exports = directory.resolve("exports")
        withContext(Dispatchers.IO) { prune(exports) }
        val result = request(JSONObject().put("action", "export").put("token", token).put("chatID", chatID))
        val filename = result.getString("filename")
        require(filename == File(filename).name && filename.endsWith(".pocketmai.json"))
        val file = exports.resolve(token).resolve(filename)
        if (saveToFiles) ConversationTransfer.PickBackupDestination(file)
        else ConversationTransfer.Share(file, "application/vnd.pocketmai+json")
    }

    fun saveBackup(file: File, destination: Uri) = transfer("Saving backup…") {
        require(destination.scheme == ContentResolver.SCHEME_CONTENT) { "Choose a destination from Files." }
        withContext(Dispatchers.IO) {
            val output = application.contentResolver.openOutputStream(destination, "w")
                ?: error("Files could not open the backup destination.")
            output.use { stream -> file.inputStream().use { it.copyTo(stream) } }
        }
        ConversationTransfer.BackupSaved
    }

    fun exportDocument(target: ChatTarget, document: ConversationDocument) = transfer("Preparing ${document.title}…") {
        val token = UUID.randomUUID().toString()
        val exports = directory.resolve("exports")
        withContext(Dispatchers.IO) { prune(exports) }
        val result = request(JSONObject().put("action", "document").put("token", token)
            .put("chatID", target.chatID).put("hostID", target.hostID).put("format", document.extension))
        val filename = result.getString("filename")
        require(filename == File(filename).name && filename.endsWith(".${document.extension}"))
        ConversationTransfer.Share(exports.resolve(token).resolve(filename), document.mime)
    }

    fun dismiss() {
        if (state.value !is ConversationTransfer.Working) mutableState.value = ConversationTransfer.Idle
    }

    private fun transfer(description: String, operation: suspend () -> ConversationTransfer) {
        if (state.value is ConversationTransfer.Working) return
        mutableState.value = ConversationTransfer.Working(description)
        scope.launch {
            try {
                mutableState.value = operation()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                mutableState.value = ConversationTransfer.Failed(failure.localizedMessage ?: "The conversation file could not be transferred.")
            }
        }
    }

    private suspend fun request(command: JSONObject): JSONObject = suspendCancellableCoroutine<String> { continuation ->
        MaiKotlinBridge.maiConversationArchive(command.toString()) { answer ->
            continuation.resume(answer)
        }
    }.let { answer ->
        JSONObject(answer).also { result -> if (result.has("error")) error(result.getString("error")) }
    }

    private fun prune(folder: File) {
        val cutoff = System.currentTimeMillis() - TimeUnit.DAYS.toMillis(1)
        folder.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
    }

    private companion object {
        // Match MobileConversationArchive.maximumBytes before copying from a document provider.
        const val maximumBytes = 64L * 1024 * 1024
    }
}

internal fun shareConversationFile(context: Context, file: File, mime: String) {
    val uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
        type = mime
        putExtra(Intent.EXTRA_STREAM, uri)
        clipData = ClipData.newRawUri("Conversation", uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }, "Share conversation"))
}
