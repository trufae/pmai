@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal data class ChatSearchHit(val row: Int, val messageID: String, val block: Int, val fragment: Int, val start: Int, val end: Int)
internal data class ChatSearchResults(val query: String, val hits: List<ChatSearchHit>)

@Composable internal fun rememberChatSearch(
    runs: List<List<Message>>, active: Boolean, query: String,
): ChatSearchResults? {
    val context = LocalContext.current
    val markdown = remember(context) { transcriptMarkdown(context, styledBlocks = true) }
    val corpus by produceState<List<Pair<Message, List<List<String>>>?>?>(null, runs, active, markdown) {
        value = if (active) withContext(Dispatchers.Default) {
            runs.map { run ->
                ensureActive()
                run.first().takeUnless { it.isActivity || it.text.isBlank() }?.let { message ->
                    message to markdown.renderTranscript(message.text).map { block ->
                        block.searchFragments.map(CharSequence::toString)
                    }
                }
            }
        } else null
    }
    val results by produceState<ChatSearchResults?>(null, corpus, query) {
        value = if (query.isBlank()) null else corpus?.let { rows ->
            withContext(Dispatchers.Default) {
                ChatSearchResults(query, buildList {
                    rows.forEachIndexed { index, row ->
                        if (row == null) return@forEachIndexed
                        val (message, blocks) = row
                        blocks.forEachIndexed { block, fragments ->
                            fragments.forEachIndexed { fragment, text ->
                                var start = 0
                                while (start < text.length) {
                                    ensureActive()
                                    val match = text.indexOf(query, start, ignoreCase = true)
                                    if (match < 0) break
                                    start = match + query.length
                                    add(ChatSearchHit(index, message.id, block, fragment, match, start))
                                }
                            }
                        }
                    }
                })
            }
        }
    }
    return results?.takeIf { active && it.query == query }
}

@Composable internal fun ChatSearchBar(
    query: String, onQueryChange: (String) -> Unit, selected: Int, resultCount: Int?,
    onPrevious: () -> Unit, onNext: () -> Unit, onClose: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(Unit) { focus.requestFocus(); keyboard?.show() }
    val count = resultCount ?: 0
    Column {
        TopAppBar(navigationIcon = {
            IconButton(onClick = onClose) { Icon(Icons.Outlined.Close, "Close chat search") }
        }, title = {
            OutlinedTextField(query, onQueryChange, Modifier.fillMaxWidth().focusRequester(focus),
                placeholder = { Text("Find in chat") }, singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search, autoCorrectEnabled = false),
                keyboardActions = KeyboardActions(onSearch = {
                    keyboard?.hide()
                    if (count > 1) onNext()
                }))
        }, actions = {
            IconButton(enabled = count > 1, onClick = onPrevious) {
                Icon(Icons.Outlined.KeyboardArrowUp, "Previous match")
            }
            IconButton(enabled = count > 1, onClick = onNext) {
                Icon(Icons.Outlined.KeyboardArrowDown, "Next match")
            }
        })
        if (query.isNotBlank()) Text(
            when {
                resultCount == null -> "Searching…"
                count == 0 -> "No matches"
                else -> "${selected + 1} of $count matches"
            },
            Modifier.padding(start = 16.dp, bottom = 8.dp).semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
