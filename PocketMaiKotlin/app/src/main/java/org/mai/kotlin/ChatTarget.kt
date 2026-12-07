package org.mai.kotlin

import java.util.Locale
import java.util.UUID

data class ChatTarget(val chatID: String, val hostID: String = "") {
    val key get() = if (hostID.isEmpty()) localDraftKey(chatID) else remoteDraftKey(hostID, chatID)

    companion object {
        fun fromKey(key: String): ChatTarget? {
            val parts = key.split(':')
            return when {
                parts.size == 2 && parts[0] == "local" -> parse(parts[1], "")
                parts.size == 3 && parts[0] == "remote" -> parse(parts[2], parts[1])
                else -> null
            }
        }

        internal fun parse(chatID: String, hostID: String): ChatTarget? {
            fun canonical(value: String): String? = try {
                UUID.fromString(value).toString().takeIf { it.equals(value, ignoreCase = true) }?.uppercase(Locale.ROOT)
            } catch (_: IllegalArgumentException) { null }
            val host = if (hostID.isEmpty()) "" else canonical(hostID) ?: return null
            return ChatTarget(canonical(chatID) ?: return null, host)
        }
    }
}
