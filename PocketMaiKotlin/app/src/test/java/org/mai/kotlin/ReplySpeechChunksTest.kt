package org.mai.kotlin

import org.junit.Assert.assertEquals
import org.junit.Test

class ReplySpeechChunksTest {
    @Test fun splitsLongRepliesAtWordBoundariesAndPreservesUnicode() {
        val text = "Read this 🚀 rocket 🚀too"
        val chunks = replySpeechChunks(text, 8)
        assertEquals(listOf("Read ", "this 🚀 ", "rocket ", "🚀too"), chunks)
        assertEquals(listOf("abc", "🚀de", "f"), replySpeechChunks("abc🚀def", 4))
    }
}
