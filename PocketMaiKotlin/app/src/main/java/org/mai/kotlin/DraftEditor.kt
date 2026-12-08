package org.mai.kotlin

import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.text.TextRange
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import org.mai.kotlin.generated.MaiKotlinBridge

/** The IME applies edits to the field immediately. The draft store supplies external edits and saved text. */
internal class DraftEditor(
    val field: TextFieldState,
    private val draftKey: String?,
    private val model: MaiViewModel,
) {
    private var synchronizedText = field.text.toString()

    fun insertNewLine() {
        field.edit {
            val start = selection.min
            replace(start, selection.max, "\n")
            selection = TextRange(start + 1)
        }
    }

    fun insertDictation(text: String) {
        if (draftKey == null || draftKey != model.state.value.draftKey || text.isBlank()) return
        reconcile()
        val current = field.text
        field.edit {
            val start = selection.min
            val end = selection.max
            val before = speechSeparator(current.getOrNull(start - 1), text.first())
            val after = speechSeparator(text.last(), current.getOrNull(end))
            replace(start, end, before + text + after)
            selection = TextRange(start + before.length + text.length + after.length)
        }
        saveEdits()
    }

    fun prependQuote(text: String) {
        reconcile()
        val prefix = MaiKotlinBridge.maiMarkdownQuote(text) + "\n\n"
        field.edit {
            val previousSelection = selection
            replace(0, 0, prefix)
            selection = TextRange(previousSelection.start + prefix.length, previousSelection.end + prefix.length)
        }
        saveEdits()
    }

    fun appendPrompt(text: String) {
        reconcile()
        val current = field.text
        val separator = when {
            current.isBlank() || current.endsWith("\n\n") -> ""
            current.endsWith("\n") -> "\n"
            else -> "\n\n"
        }
        val start = if (current.isBlank()) 0 else current.length
        field.edit {
            replace(start, length, separator + text)
            selection = TextRange(length)
        }
        saveEdits()
    }

    fun saveEdits() {
        val text = field.text.toString()
        if (text == synchronizedText) return
        synchronizedText = text
        if (text != model.drafts.value[draftKey]?.text.orEmpty()) model.draft(text, draftKey)
    }

    fun reconcile() {
        if (field.text.toString() != synchronizedText) {
            saveEdits()
        } else {
            val saved = model.drafts.value[draftKey]?.text.orEmpty()
            if (saved != synchronizedText) {
                synchronizedText = saved
                field.setTextAndPlaceCursorAtEnd(saved)
            }
        }
    }
}

private val scriptsWithoutWordSpaces = setOf(
    Character.UnicodeScript.HAN, Character.UnicodeScript.HIRAGANA, Character.UnicodeScript.KATAKANA,
    Character.UnicodeScript.THAI, Character.UnicodeScript.LAO, Character.UnicodeScript.KHMER, Character.UnicodeScript.MYANMAR,
)

private fun speechSeparator(left: Char?, right: Char?): String {
    if (left == null || right == null || left.isWhitespace() || right.isWhitespace() ||
        left in "([{«“‘¿¡（【「『" || right in ".,;:!?…)]}»”’、。！？：；）】」』") return ""
    if (Character.UnicodeScript.of(left.code) in scriptsWithoutWordSpaces ||
        Character.UnicodeScript.of(right.code) in scriptsWithoutWordSpaces) return ""
    return " "
}

@Composable internal fun rememberDraftEditor(draftKey: String?, model: MaiViewModel): DraftEditor {
    val text = model.drafts.value[draftKey]?.text.orEmpty()
    var selectionStart by rememberSaveable(draftKey) { mutableIntStateOf(text.length) }
    var selectionEnd by rememberSaveable(draftKey) { mutableIntStateOf(text.length) }
    val editor = remember(draftKey, model) {
        val selection = TextRange(selectionStart.coerceIn(0, text.length), selectionEnd.coerceIn(0, text.length))
        DraftEditor(TextFieldState(text, selection), draftKey, model)
    }
    LaunchedEffect(editor) {
        if (draftKey == null) return@LaunchedEffect
        val savedDraft = model.drafts.map { it[draftKey]?.text.orEmpty() }.distinctUntilChanged()
        val input = snapshotFlow { editor.field.text.toString() to editor.field.selection }
        combine(savedDraft, input) { _, _ -> Unit }.collect {
            editor.reconcile()
            selectionStart = editor.field.selection.start
            selectionEnd = editor.field.selection.end
        }
    }
    DisposableEffect(editor) {
        onDispose { editor.saveEdits() }
    }
    return editor
}
