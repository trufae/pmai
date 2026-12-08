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
import androidx.compose.foundation.selection.toggleable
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
import androidx.compose.ui.semantics.Role
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import org.json.JSONObject

data class ChatReplyCompletion(val id: String, val target: ChatTarget, val messageID: String? = null) {
    companion object {
        internal fun decode(json: JSONObject?): ChatReplyCompletion? {
            val target = json?.let { ChatTarget.parse(it.optString("chatID"), it.optString("hostID")) } ?: return null
            val id = json.optString("id").takeIf(String::isNotEmpty) ?: return null
            return ChatReplyCompletion(id, target, json.optString("messageID").takeIf(String::isNotEmpty))
        }
    }
}

data class ChatAlertReceipt(val id: String, val opened: Boolean)

private const val notificationEntry = "org.mai.kotlin.ChatNotificationTarget"
private const val notificationAction = "org.mai.kotlin.OPEN_CHAT_NOTIFICATION"

internal fun Intent.chatAlertTarget(): ChatTarget? {
    if (action != notificationAction || component?.className != notificationEntry) return null
    val route = data?.takeIf { it.scheme == "pocketmai-internal" && it.authority == "chat" } ?: return null
    return route.lastPathSegment?.let(ChatTarget::fromKey)
}

internal enum class ChatAlertKind(val channel: String, val nameInSettings: String, val id: Int,
    val title: String, val description: String) {
    Reply("chat-replies", "Reply notifications", 1, "Reply ready", "When a reply is ready while PocketMai is in the background"),
    Approval("chat-approvals", "Tool approval notifications", 2, "Tool approval needed", "When a tool is waiting for your decision"),
}

internal class ChatNotifications(private val context: Context) {
    private val preferences = context.getSharedPreferences("chat-notifications", Context.MODE_PRIVATE)
    private val manager = context.getSystemService(NotificationManager::class.java)
    private var appVisible = false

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
        val before = pendingApprovals(previous)
        val pending = pendingApprovals(next)
        (before.keys - pending.keys).forEach { manager.cancel(it.key, ChatAlertKind.Approval.id) }
        pending.forEach { (target, requests) ->
            if (requests.any { it !in before[target].orEmpty() }) post(ChatAlertKind.Approval, target)
        }
    }

    fun activityVisible(visible: Boolean, state: AppState) {
        appVisible = visible
        pendingApprovals(state).keys.forEach { target ->
            if (visible) manager.cancel(target.key, ChatAlertKind.Approval.id)
            else post(ChatAlertKind.Approval, target)
        }
    }

    private fun post(kind: ChatAlertKind, target: ChatTarget) {
        if (appVisible || !enabled(kind) || !systemEnabled()) return
        manager.createNotificationChannel(NotificationChannel(kind.channel, kind.nameInSettings, NotificationManager.IMPORTANCE_DEFAULT))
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
            .setOnlyAlertOnce(kind == ChatAlertKind.Approval)
            .setAutoCancel(true)
            .build()
        try { manager.notify(target.key, kind.id, notification) } catch (_: SecurityException) {
            // Android may revoke permission after the initial check.
        }
    }

    private fun pendingApprovals(state: AppState): Map<ChatTarget, Set<String>> = buildMap {
        if (!state.isIncognito && state.agent.approvals.isNotEmpty()) ChatTarget.parse(state.chatID, "")?.let { target ->
            put(target, state.agent.approvals.map { it.id }.toSet())
        }
        val remote = state.remote
        if (remote.permissionID.isNotEmpty() && remote.hostID.isNotEmpty()) {
            ChatTarget.parse(remote.conversationID, remote.hostID)?.let { target -> put(target, setOf(remote.permissionID)) }
        }
    }
}

@Composable internal fun ChatNotificationSettings(notifications: ChatNotifications) {
    val context = LocalContext.current
    var kinds by remember { mutableStateOf(ChatAlertKind.entries.associateWith(notifications::enabled)) }
    var allowed by remember { mutableStateOf(notifications.systemEnabled()) }
    var showSystemSettings by rememberSaveable { mutableStateOf(false) }
    var permissionRequest by rememberSaveable { mutableStateOf<ChatAlertKind?>(null) }
    fun change(kind: ChatAlertKind, enabled: Boolean) {
        notifications.setEnabled(kind, enabled)
        kinds = kinds + (kind to enabled)
    }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { allowed = notifications.systemEnabled() }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        allowed = granted && notifications.systemEnabled()
        showSystemSettings = !allowed
        permissionRequest?.let { change(it, allowed) }
        permissionRequest = null
    }
    ChatAlertKind.entries.forEach { kind ->
        val checked = kinds[kind] == true && allowed
        ListItem(headlineContent = { Text(kind.nameInSettings) }, supportingContent = { Text(kind.description) },
            leadingContent = { Icon(Icons.Outlined.NotificationsNone, null) },
            trailingContent = { Switch(checked = checked, onCheckedChange = null) },
            modifier = Modifier.toggleable(value = checked, enabled = permissionRequest == null, role = Role.Switch) { enabled ->
                if (enabled && !allowed && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    permissionRequest = kind
                    permission.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else if (enabled && !allowed) {
                    showSystemSettings = true
                } else change(kind, enabled)
            })
    }
    if (showSystemSettings && !allowed) ListItem(headlineContent = { Text("Open Android notification settings") },
        leadingContent = { Icon(Icons.Outlined.Settings, null) }, modifier = Modifier.clickable {
            context.startActivity(Intent(AndroidSettings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(AndroidSettings.EXTRA_APP_PACKAGE, context.packageName))
        })
}
