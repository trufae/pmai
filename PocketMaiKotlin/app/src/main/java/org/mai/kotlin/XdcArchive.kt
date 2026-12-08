package org.mai.kotlin

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

/** Extract only regular files into a fresh private directory, with bounded IO. */
internal object XdcArchive {
    const val maxFileBytes = 4_000_000
    const val maxTotalBytes = 32_000_000
    const val maxFiles = 200

    fun extract(input: InputStream, destination: File) {
        require(!destination.exists()) { "App destination already exists" }
        check(destination.mkdirs()) { "Cannot create app directory" }
        try {
            val root = destination.canonicalFile
            var total = 0
            var count = 0
            val names = mutableSetOf<String>()
            ZipInputStream(input).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    require(++count <= maxFiles) { "WebXDC apps may contain at most $maxFiles entries" }
                    require(entry.name.isNotBlank() && !entry.name.startsWith('/') && !entry.name.contains('\\') && !entry.name.contains(':')) { "Invalid archive path" }
                    val target = File(root, entry.name).canonicalFile
                    require(target.path.startsWith(root.path + File.separator)) { "Archive path escapes the app" }
                    require(names.add(target.path)) { "Duplicate archive path" }
                    if (entry.isDirectory) { check(target.mkdirs() || target.isDirectory); continue }
                    target.parentFile?.let { check(it.mkdirs() || it.isDirectory) }
                    var size = 0
                    target.outputStream().use { output ->
                        val buffer = ByteArray(16 * 1024)
                        while (true) {
                            val n = zip.read(buffer)
                            if (n == -1) break
                            size += n; total += n
                            require(size <= maxFileBytes && total <= maxTotalBytes) { "WebXDC app exceeds its size limit" }
                            output.write(buffer, 0, n)
                        }
                    }
                }
            }
            require(File(root, "index.html").isFile) { "A WebXDC archive must contain index.html at its root" }
        } catch (error: Exception) {
            destination.deleteRecursively()
            throw error
        }
    }

    suspend fun pack(source: File, output: OutputStream) {
        require(source.isDirectory && !Files.isSymbolicLink(source.toPath())) { "This app revision is unavailable." }
        val files = source.walkTopDown()
            .onEnter { !Files.isSymbolicLink(it.toPath()) }
            .filter { it.isFile && !Files.isSymbolicLink(it.toPath()) }
            .take(maxFiles + 1)
            .map { it.relativeTo(source).invariantSeparatorsPath to it }
            .toList()
        require(files.any { (path, _) -> path == "index.html" }) { "This app has no index.html to share." }
        require(files.size <= maxFiles) { "WebXDC apps may contain at most $maxFiles entries." }
        val coroutine = currentCoroutineContext()
        val buffer = ByteArray(16 * 1024)
        var total = 0
        ZipOutputStream(output).use { zip ->
            for ((path, file) in files.sortedBy { it.first }) {
                coroutine.ensureActive()
                require(':' !in path && '\\' !in path) { "Invalid app file path." }
                zip.putNextEntry(ZipEntry(path))
                file.inputStream().use { input ->
                    var size = 0
                    while (true) {
                        coroutine.ensureActive()
                        val read = input.read(buffer)
                        if (read < 0) break
                        size += read
                        total += read
                        require(size <= maxFileBytes && total <= maxTotalBytes) { "WebXDC app exceeds its size limit." }
                        zip.write(buffer, 0, read)
                    }
                }
                zip.closeEntry()
            }
        }
    }
}
