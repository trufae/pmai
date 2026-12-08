package org.mai.kotlin

import android.os.Bundle
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.*
import androidx.lifecycle.SavedStateHandle

private const val savedPositionsKey = "chatReadingPositions"
private const val maxReadingPositions = 32

internal sealed interface ChatReadingPosition {
    data object Latest : ChatReadingPosition
    data class Message(val id: String, val row: Int, val offset: Int) : ChatReadingPosition
}

internal class ChatReadingPositions(private val saved: SavedStateHandle) {
    private val entries get() = saved.get<ArrayList<Bundle>>(savedPositionsKey).orEmpty()

    fun previous(key: String?): ChatReadingPosition.Message? {
        if (key == null || key.isIncognitoDraft()) return null
        val entry = entries.firstOrNull { it.getString("chat") == key } ?: return null
        val messageID = entry.getString("message") ?: return null
        return ChatReadingPosition.Message(messageID, entry.getInt("row"), entry.getInt("offset"))
    }

    fun record(key: String?, position: ChatReadingPosition) {
        if (key == null || key.isIncognitoDraft()) return
        val anchor = position as? ChatReadingPosition.Message
        if (previous(key) == anchor) return
        val remaining = entries.filterNot { it.getString("chat") == key }
        val updated = if (anchor == null) remaining else remaining + Bundle().apply {
            putString("chat", key)
            putString("message", anchor.id)
            putInt("row", anchor.row)
            putInt("offset", anchor.offset)
        }
        saved[savedPositionsKey] = ArrayList(updated.takeLast(maxReadingPositions))
    }
}

@Composable internal fun rememberFollowLatest(
    chatKey: String?, positions: ChatReadingPositions, list: LazyListState, rows: List<List<Message>>,
    searching: Boolean, pinching: Boolean,
): MutableState<Boolean> {
    val initial = remember(chatKey) { positions.previous(chatKey) }
    val followLatest = remember(chatKey) { mutableStateOf(initial == null) }
    var pendingRestore by remember(chatKey) { mutableStateOf(initial != null) }
    val searchOpen by rememberUpdatedState(searching)
    val resizing by rememberUpdatedState(pinching)
    LaunchedEffect(list, pendingRestore, rows.isNotEmpty(), searching, followLatest.value) {
        if (!pendingRestore || initial == null) return@LaunchedEffect
        if (searching || followLatest.value) {
            pendingRestore = false
            return@LaunchedEffect
        }
        if (rows.isEmpty()) return@LaunchedEffect
        val matchedRow = rows.indexOfFirst { run -> run.any { it.id == initial.id } }
        val row = if (matchedRow >= 0) matchedRow else initial.row.coerceIn(0, rows.lastIndex)
        try {
            list.scrollToItem(row, scrollOffset = if (matchedRow >= 0 || initial.id == "stream") initial.offset else 0)
        } finally {
            pendingRestore = false
        }
    }

    fun currentPosition(): ChatReadingPosition? {
        if (pendingRestore || searchOpen || resizing) return null
        if (followLatest.value) return ChatReadingPosition.Latest
        val row = list.firstVisibleItemIndex
        val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == row } ?: return null
        return ChatReadingPosition.Message(item.key.toString(), row, list.firstVisibleItemScrollOffset)
    }
    LaunchedEffect(list, chatKey) {
        snapshotFlow { if (list.isScrollInProgress) null else currentPosition() }.collect { position ->
            if (position != null) positions.record(chatKey, position)
        }
    }
    DisposableEffect(list, chatKey) {
        onDispose { currentPosition()?.let { positions.record(chatKey, it) } }
    }
    return followLatest
}
