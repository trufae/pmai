package org.mai.kotlin

import android.content.Context
import android.graphics.Typeface
import android.text.Layout
import android.text.SpannableString
import android.text.Spanned
import android.text.TextPaint
import android.text.style.BackgroundColorSpan
import android.text.style.ForegroundColorSpan
import android.widget.TextView
import android.view.Gravity
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.CollectionInfo
import androidx.compose.ui.semantics.CollectionItemInfo
import androidx.compose.ui.semantics.collectionInfo
import androidx.compose.ui.semantics.collectionItemInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.doOnLayout
import io.noties.markwon.AbstractMarkwonPlugin
import io.noties.markwon.Markwon
import io.noties.markwon.MarkwonVisitor
import io.noties.markwon.ext.tables.TablePlugin
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Node
import org.commonmark.node.Paragraph

internal val LocalMessageFontSize = compositionLocalOf { 16f }

internal fun transcriptMarkdown(context: Context, styledBlocks: Boolean = false): Markwon =
    Markwon.builder(context).usePlugin(TablePlugin.create(context)).apply {
        if (styledBlocks) usePlugin(TranscriptBlockPlugin())
    }.build()

internal sealed interface TranscriptBlock {
    val searchFragments: List<CharSequence>

    data class Prose(val text: Spanned) : TranscriptBlock {
        override val searchFragments get() = listOf(text)
    }
    data class Code(val text: String, val language: String) : TranscriptBlock {
        override val searchFragments get() = listOf(text)
    }
    data class Table(val rows: List<List<Cell>>) : TranscriptBlock {
        override val searchFragments get() = rows.flatten().map { it.text }
    }
    data class Cell(val text: Spanned, val header: Boolean, val alignment: TableCell.Alignment?)
}

private class TranscriptBlockSpan(val render: (Markwon) -> TranscriptBlock)

private class TranscriptBlockPlugin : AbstractMarkwonPlugin() {
    override fun configureVisitor(builder: MarkwonVisitor.Builder) {
        builder.on(FencedCodeBlock::class.java) { visitor, node ->
            val language = node.info.orEmpty().takeWhile { !it.isWhitespace() }
            visitor.composeBlock(node) { TranscriptBlock.Code(node.literal, language) }
        }
        builder.on(IndentedCodeBlock::class.java) { visitor, node ->
            visitor.composeBlock(node) { TranscriptBlock.Code(node.literal, "") }
        }
        builder.on(TableBlock::class.java) { visitor, node ->
            visitor.composeBlock(node) { markdown -> markdown.renderTable(node) }
        }
    }

    private fun MarkwonVisitor.composeBlock(node: Node, render: (Markwon) -> TranscriptBlock) {
        blockStart(node)
        val offset = length()
        builder().append('\uFFFC')
        setSpans(offset, TranscriptBlockSpan(render))
        blockEnd(node)
    }
}

private fun Node.children(): List<Node> = generateSequence(firstChild) { it.next }.toList()

private fun Markwon.renderTable(table: TableBlock): TranscriptBlock.Table = TranscriptBlock.Table(
    table.children().flatMap { section -> section.children().map { row ->
        row.children().filterIsInstance<TableCell>().map { cell ->
            val paragraph = Paragraph()
            cell.children().forEach(paragraph::appendChild)
            TranscriptBlock.Cell(render(paragraph), cell.isHeader, cell.alignment)
        }
    } },
)

internal fun Markwon.renderTranscript(text: String): List<TranscriptBlock> {
    val rendered = toMarkdown(text)
    val spans = rendered.getSpans(0, rendered.length, TranscriptBlockSpan::class.java).sortedBy(rendered::getSpanStart)
    if (spans.isEmpty()) return listOf(TranscriptBlock.Prose(rendered))
    return buildList {
        fun prose(start: Int, end: Int) {
            var first = start
            while (first < end && rendered[first] == '\n') first++
            var last = end
            while (last > first && rendered[last - 1] == '\n') last--
            if (first < last) add(TranscriptBlock.Prose(SpannableString(rendered.subSequence(first, last))))
        }
        var start = 0
        for (span in spans) {
            prose(start, rendered.getSpanStart(span))
            add(span.render(this@renderTranscript))
            start = rendered.getSpanEnd(span)
        }
        prose(start, rendered.length)
    }
}

@Composable internal fun Markdown(
    text: String, onLongPress: (() -> Unit)? = null, colorOverride: Color? = null,
    searchHit: ChatSearchHit? = null,
) {
    val context = LocalContext.current
    val markdown = remember(context) { transcriptMarkdown(context, styledBlocks = true) }
    val blocks = remember(markdown, text) { markdown.renderTranscript(text) }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        blocks.forEachIndexed { index, block -> key(index) {
            val hit = searchHit?.takeIf { it.block == index }
            when (block) {
                is TranscriptBlock.Prose -> MarkdownProse(markdown, block.text, onLongPress, colorOverride, hit)
                is TranscriptBlock.Code -> TranscriptCode(block, hit)
                is TranscriptBlock.Table -> TranscriptTable(markdown, block, onLongPress, hit)
            }
        } }
    }
}

@Composable private fun MarkdownProse(markdown: Markwon, text: Spanned, onLongPress: (() -> Unit)?,
    colorOverride: Color?, hit: ChatSearchHit?,
    gravity: Int = Gravity.START, bold: Boolean = false) {
    val color = (colorOverride ?: MaterialTheme.colorScheme.onSurface).toArgb()
    val link = MaterialTheme.colorScheme.primary.toArgb()
    val highlight = MaterialTheme.colorScheme.tertiaryContainer.toArgb()
    val highlightText = MaterialTheme.colorScheme.onTertiaryContainer.toArgb()
    val requester = remember { BringIntoViewRequester() }
    var target by remember(hit) { mutableStateOf<Rect?>(null) }
    val rendered = remember(text, hit, highlight, highlightText) {
        if (hit == null || hit.start !in text.indices || hit.end > text.length) text
        else SpannableString(text).apply {
            setSpan(BackgroundColorSpan(highlight), hit.start, hit.end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            setSpan(ForegroundColorSpan(highlightText), hit.start, hit.end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
    }
    LaunchedEffect(hit, target) { if (hit != null) target?.let { requester.bringIntoView(it) } }
    val fontSize = LocalMessageFontSize.current
    AndroidView(factory = { TextView(it).apply { setLineSpacing(6f, 1f) } },
        modifier = Modifier.fillMaxWidth().bringIntoViewRequester(requester), update = { view ->
            view.textSize = fontSize
            view.gravity = Gravity.TOP or gravity
            view.setTypeface(Typeface.DEFAULT, if (bold) Typeface.BOLD else Typeface.NORMAL)
            view.setTextColor(color)
            view.setLinkTextColor(link)
            view.setTextIsSelectable(onLongPress == null)
            view.setOnLongClickListener(if (onLongPress == null) null else android.view.View.OnLongClickListener { onLongPress(); true })
            if (view.tag !== rendered) {
                markdown.setParsedMarkdown(view, rendered)
                view.tag = rendered
            }
            if (hit != null) view.doOnLayout {
                view.layout?.let { layout ->
                    val line = layout.getLineForOffset(hit.start)
                    val padding = view.totalPaddingTop
                    target = Rect(0f, (layout.getLineTop(line) + padding).toFloat(),
                        view.width.toFloat(), (layout.getLineBottom(line) + padding).toFloat())
                }
            }
        })
}

@Composable private fun TranscriptTable(markdown: Markwon, block: TranscriptBlock.Table,
    onLongPress: (() -> Unit)?, hit: ChatSearchHit?) {
    val columns = block.rows.maxOfOrNull { it.size }?.takeIf { it > 0 } ?: return
    val density = LocalDensity.current
    val fontSize = LocalMessageFontSize.current.sp
    val widths = remember(block, columns, density, fontSize) {
        val paint = TextPaint().apply { textSize = with(density) { fontSize.toPx() } }
        MutableList(columns) { 88.dp }.apply {
            block.rows.forEach { row -> row.forEachIndexed { column, cell ->
                if (this[column] < 264.dp) {
                    paint.typeface = if (cell.header) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                    val width = with(density) { Layout.getDesiredWidth(cell.text, paint).toDp() } + 24.dp
                    this[column] = maxOf(this[column], width.coerceAtMost(264.dp))
                }
            } }
        }
    }
    val colors = MaterialTheme.colorScheme
    val width = widths.reduce { total, column -> total + column }
    Surface(Modifier.widthIn(max = width).fillMaxWidth(), shape = MaterialTheme.shapes.medium, color = colors.surfaceContainerLow) {
        Column(Modifier.horizontalScroll(rememberScrollState()).width(width)
            .semantics { collectionInfo = CollectionInfo(block.rows.size, columns) }) {
            var fragment = 0
            block.rows.forEachIndexed { rowIndex, row ->
                val heading = row.any { it.header }
                Surface(color = if (heading) colors.surfaceContainerHighest else colors.surfaceContainerLow) {
                    Row(Modifier.fillMaxWidth()) {
                        row.forEachIndexed { column, cell ->
                            val cellHit = hit?.takeIf { it.fragment == fragment }
                            fragment++
                            Box(Modifier.width(widths[column]).semantics {
                                collectionItemInfo = CollectionItemInfo(rowIndex, 1, column, 1)
                            }.padding(horizontal = 12.dp, vertical = 7.dp)) {
                                val gravity = when (cell.alignment) {
                                    TableCell.Alignment.CENTER -> Gravity.CENTER_HORIZONTAL
                                    TableCell.Alignment.RIGHT -> Gravity.RIGHT
                                    else -> Gravity.LEFT
                                }
                                MarkdownProse(markdown, cell.text, onLongPress, null, cellHit, gravity, bold = cell.header)
                            }
                        }
                    }
                }
                if (rowIndex < block.rows.lastIndex) HorizontalDivider(color = colors.outlineVariant)
            }
        }
    }
}

@Composable private fun TranscriptCode(block: TranscriptBlock.Code, hit: ChatSearchHit?) {
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val requester = remember { BringIntoViewRequester() }
    var target by remember(hit) { mutableStateOf<Rect?>(null) }
    val text = remember(block.text, hit, colors.tertiaryContainer, colors.onTertiaryContainer) {
        buildAnnotatedString {
            append(block.text.trimEnd('\n'))
            if (hit != null && hit.start in 0 until length) addStyle(
                SpanStyle(color = colors.onTertiaryContainer, background = colors.tertiaryContainer),
                hit.start, hit.end.coerceAtMost(length))
        }
    }
    LaunchedEffect(hit, target) { if (hit != null) target?.let { requester.bringIntoView(it) } }
    Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium, color = colors.surfaceContainerHigh) {
        Column {
            Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(block.language.ifBlank { "Code" }, Modifier.weight(1f), maxLines = 1,
                    overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium)
                IconButton(onClick = { copyText(context, block.text) }, enabled = block.text.isNotEmpty()) {
                    Icon(Icons.Outlined.ContentCopy, "Copy code", Modifier.size(20.dp))
                }
            }
            HorizontalDivider()
            SelectionContainer(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
                Text(text, Modifier.padding(12.dp).bringIntoViewRequester(requester),
                    fontFamily = FontFamily.Monospace, fontSize = LocalMessageFontSize.current.sp, softWrap = false,
                    onTextLayout = { layout ->
                        if (hit != null && hit.start in text.indices) target = layout.getBoundingBox(hit.start)
                    })
            }
        }
    }
}
