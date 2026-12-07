@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
package org.mai.kotlin

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class MarkdownViewerActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val uri = intent.data
        val theme = getSharedPreferences("appearance", MODE_PRIVATE).getString("theme", "system")
        setContent {
            val dark = when (theme) { "dark" -> true; "light" -> false; else -> isSystemInDarkTheme() }
            SideEffect {
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !dark
                    isAppearanceLightNavigationBars = !dark
                }
            }
            MaterialTheme(colorScheme = pocketMaiColors(this, dark)) {
                val preview by produceState<MarkdownPreview>(MarkdownPreview.Loading, uri) {
                    value = withContext(Dispatchers.IO) { readMarkdown(uri) }
                }
                Scaffold(topBar = {
                    TopAppBar(title = {
                        Text((preview as? MarkdownPreview.File)?.name ?: "Markdown", maxLines = 1,
                            overflow = TextOverflow.Ellipsis)
                    }, navigationIcon = {
                        IconButton(onClick = ::finish) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Close document") }
                    })
                }) { padding ->
                    Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                        when (val item = preview) {
                            MarkdownPreview.Loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
                            is MarkdownPreview.Failure -> Text(item.message, Modifier.padding(24.dp))
                            is MarkdownPreview.File -> Column(Modifier.widthIn(max = 900.dp).fillMaxSize()
                                .verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 16.dp)) {
                                if (item.text.isBlank()) Text("This file is empty.") else Markdown(item.text)
                            }
                        }
                    }
                }
            }
        }
    }

    private fun readMarkdown(uri: Uri?): MarkdownPreview = try {
        require(uri?.scheme == ContentResolver.SCHEME_CONTENT) { "Open a text file from Android Files or another app." }
        val source = requireNotNull(uri)
        val name = sharedFilename(source) ?: "Markdown"
        val input = contentResolver.openInputStream(source) ?: error("Android could not open this file.")
        val text = input.bufferedReader(Charsets.UTF_8).use { reader ->
            val buffer = CharArray(4096)
            buildString {
                while (true) {
                    val count = reader.read(buffer)
                    if (count < 0) break
                    require(length + count <= 250_000) { "This file is too large to preview." }
                    append(buffer, 0, count)
                }
            }
        }.removePrefix("\uFEFF")
        require('\u0000' !in text) { "This file does not look like a text document." }
        MarkdownPreview.File(name, text)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (failure: Exception) {
        MarkdownPreview.Failure(failure.localizedMessage ?: "PocketMai could not open this Markdown file.")
    }
}

private sealed interface MarkdownPreview {
    data object Loading : MarkdownPreview
    data class File(val name: String, val text: String) : MarkdownPreview
    data class Failure(val message: String) : MarkdownPreview
}

internal fun Context.isMarkdownFile(uri: Uri): Boolean {
    val mime = contentResolver.getType(uri)
    if (mime == "text/markdown" || mime == "text/x-markdown") return true
    return sharedFilename(uri)?.substringAfterLast('.', "")?.lowercase() in setOf("md", "markdown")
}
