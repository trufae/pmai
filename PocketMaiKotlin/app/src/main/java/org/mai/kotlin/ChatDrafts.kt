package org.mai.kotlin

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONException
import org.json.JSONObject

internal const val maxDraftAttachments = 12

internal data class ChatDraft(
    val text: String = "", val attachments: List<Attachment> = emptyList(), val submittedID: String? = null,
) {
    val isEmpty get() = text.isEmpty() && attachments.isEmpty()
    val preview get() = text.trim().take(100).ifBlank { attachments.firstOrNull()?.name.orEmpty() }

    fun appendingAttachments(items: List<Attachment>): ChatDraft {
        require(attachments.size + items.size <= maxDraftAttachments) { "Attach at most $maxDraftAttachments items per message." }
        return copy(attachments = attachments + items, submittedID = null)
    }
}

internal fun localDraftKey(chatID: String) = "local:$chatID"
internal fun remoteDraftKey(hostID: String, chatID: String) = "remote:$hostID:$chatID"
internal fun String.isIncognitoDraft() = startsWith("incognito:")

internal val AppState.draftKey: String?
    get() = if (isRemote) remote.conversationID.takeIf(String::isNotEmpty)?.let { remoteDraftKey(remote.hostID, it) }
        else chatID.takeIf(String::isNotEmpty)?.let { if (isIncognito) "incognito:$it" else localDraftKey(it) }

internal fun AppState.canAttachImagesTo(key: String?): Boolean =
    key?.startsWith("remote:") != true || (key == draftKey && remote.canAttachImages)

/** Unsent text and app-private files belong to their conversation across process restarts. */
internal class ChatDrafts(context: Context) {
    private val preferences = context.getSharedPreferences("chat-drafts", Context.MODE_PRIVATE)
    private val mutableState = MutableStateFlow(preferences.all.mapNotNull { (key, value) ->
        try {
            val saved = JSONObject(value as? String ?: return@mapNotNull null)
            key to ChatDraft(saved.getString("text"), Attachment.decode(saved.getString("attachments")),
                saved.optString("submittedID").takeIf(String::isNotEmpty))
        } catch (_: JSONException) {
            null
        }
    }.toMap())
    val state = mutableState.asStateFlow()

    fun update(key: String, change: (ChatDraft) -> ChatDraft) {
        val drafts = state.value
        val previous = drafts[key] ?: ChatDraft()
        val draft = change(previous)
        if (draft == previous) return
        if (key.isIncognitoDraft()) {
            mutableState.value = if (draft.isEmpty) drafts - key else drafts + (key to draft)
            return
        }
        val edit = preferences.edit()
        if (draft.isEmpty) {
            edit.remove(key)
            mutableState.value = drafts - key
        } else {
            edit.putString(key, JSONObject().put("text", draft.text)
                .put("attachments", Attachment.encode(draft.attachments))
                .put("submittedID", draft.submittedID).toString())
            mutableState.value = drafts + (key to draft)
        }
        edit.apply()
    }

    fun leaveIncognito(key: String) {
        mutableState.value = state.value - key
    }
}
