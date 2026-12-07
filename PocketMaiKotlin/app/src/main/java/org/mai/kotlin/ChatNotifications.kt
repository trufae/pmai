package org.mai.kotlin

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings as AndroidSettings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.NotificationsNone
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import org.json.JSONObject
import java.util.Locale
import java.util.UUID

data class ChatAlertTarget(val chatID: String, val hostID: String = "") {
    val key get() = if (hostID.isEmpty()) localDraftKey(chatID) else remoteDraftKey(hostID, chatID)

    companion object {
        fun fromKey(key: String): ChatAlertTarget? {
            val parts = key.split(':')
            return when {
                parts.size == 2 && parts[0] == "local" -> parse(parts[1], "")
                parts.size == 3 && parts[0] == "remote" -> parse(parts[2], parts[1])
                else -> null
            }
        }

        internal fun parse(chatID: String, hostID: String): ChatAlertTarget? {
            fun canonical(value: String): String? = try {
                UUID.fromString(value).toString().takeIf { it.equals(value, ignoreCase = true) }?.uppercase(Locale.ROOT)
            } catch (_: IllegalArgumentException) { null }
            val host = if (hostID.isEmpty()) "" else canonical(hostID) ?: return null
            return ChatAlertTarget(canonical(chatID) ?: return null, host)
        }
    }
}

data class ChatReplyCompletion(val id: String, val target: ChatAlertTarget) {
    companion object {
        internal fun decode(json: JSONObject?): ChatReplyCompletion? {
            val target = json?.let { ChatAlertTarget.parse(it.optString("chatID"), it.optString("hostID")) } ?: return null
            val id = json.optString("id").takeIf(String::isNotEmpty) ?: return null
            return ChatReplyCompletion(id, target)
        }
    }
}

data class ChatAlertReceipt(val id: String, val opened: Boolean)

private const val notificationEntry = "org.mai.kotlin.ChatNotificationTarget"
private const val notificationAction = "org.mai.kotlin.OPEN_CHAT_NOTIFICATION"

internal fun Intent.chatAlertTarget(): ChatAlertTarget? {
    if (action != notificationAction || component?.className != notificationEntry) return null
    val route = data?.takeIf { it.scheme == "pocketmai-internal" && it.authority == "chat" } ?: return null
    return route.lastPathSegment?.let(ChatAlertTarget::fromKey)
}

internal enum class ChatAlertKind(val channel: String, val channelName: String, val id: Int, val title: String) {
    Reply("chat-replies", "Chat replies", 1, "Reply ready"),
}

internal class ChatNotifications(private val context: Context) {
    private val preferences = context.getSharedPreferences("chat-notifications", Context.MODE_PRIVATE)
    private val manager = context.getSystemService(NotificationManager::class.java)
    var appVisible = false

    fun enabled(kind: ChatAlertKind) = preferences.getBoolean(kind.channel, false)
    fun systemEnabled() = manager.areNotificationsEnabled()

    fun setEnabled(kind: ChatAlertKind, enabled: Boolean) {
        preferences.edit().putBoolean(kind.channel, enabled).apply()
        if (!enabled) manager.activeNotifications.filter { it.notification.channelId == kind.channel }
            .forEach { manager.cancel(it.tag, it.id) }
    }

    fun receive(previous: AppState, next: AppState) {
        listOfNotNull(next.completedReply?.takeIf { it != previous.completedReply },
            next.remote.completedReply?.takeIf { it != previous.remote.completedReply })
            .forEach { post(ChatAlertKind.Reply, it.target) }
    }

    private fun post(kind: ChatAlertKind, target: ChatAlertTarget) {
        if (appVisible || !enabled(kind) || !systemEnabled()) return
        manager.createNotificationChannel(NotificationChannel(kind.channel, kind.channelName, NotificationManager.IMPORTANCE_DEFAULT))
        val intent = Intent(notificationAction).setClassName(context, notificationEntry)
            .setData(Uri.Builder().scheme("pocketmai-internal").authority("chat").appendPath(target.key).build())
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val open = PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(context, kind.channel)
            .setSmallIcon(R.drawable.ic_stat_chat)
            .setContentTitle(kind.title)
            .setContentText("Open the conversation in PocketMai.")
            .setCategory(Notification.CATEGORY_STATUS)
            .setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .build()
        try { manager.notify(target.key, kind.id, notification) } catch (_: SecurityException) {
            // Android may revoke permission after the initial check.
        }
    }
}

@Composable internal fun ChatNotificationSettings(notifications: ChatNotifications) {
    val context = LocalContext.current
    var replies by remember { mutableStateOf(notifications.enabled(ChatAlertKind.Reply)) }
    var allowed by remember { mutableStateOf(notifications.systemEnabled()) }
    var showSystemSettings by rememberSaveable { mutableStateOf(false) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { allowed = notifications.systemEnabled() }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        allowed = granted && notifications.systemEnabled()
        showSystemSettings = !allowed
        replies = allowed
        notifications.setEnabled(ChatAlertKind.Reply, replies)
    }
    ListItem(headlineContent = { Text("Reply notifications") },
        supportingContent = { Text("When a reply is ready while PocketMai is in the background") },
        leadingContent = { Icon(Icons.Outlined.NotificationsNone, null) },
        trailingContent = { Switch(checked = replies && allowed, onCheckedChange = { enabled ->
            if (enabled && !allowed && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                permission.launch(Manifest.permission.POST_NOTIFICATIONS)
            } else if (enabled && !allowed) {
                showSystemSettings = true
            } else {
                replies = enabled
                notifications.setEnabled(ChatAlertKind.Reply, enabled)
            }
        }) })
    if (showSystemSettings && !allowed) ListItem(headlineContent = { Text("Open Android notification settings") },
        leadingContent = { Icon(Icons.Outlined.Settings, null) }, modifier = Modifier.clickable {
            context.startActivity(Intent(AndroidSettings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(AndroidSettings.EXTRA_APP_PACKAGE, context.packageName))
        })
}
