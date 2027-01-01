package org.mai.kotlin

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.os.Bundle
import android.os.Handler
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.graphics.Color
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle

class MainActivity : ComponentActivity() {
    private val model: MaiViewModel by viewModels()
    private val connectivity by lazy { getSystemService(ConnectivityManager::class.java) }
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var invitation by mutableStateOf("")

    override fun onStart() {
        super.onStart()
        val state = model.state.value
        model.chatNotifications.activityVisible(true, state)
        val manager = connectivity
        if (manager == null) {
            if (state.isRemote && state.remote.conversationID.isNotEmpty()) model.command("remoteForeground")
            return
        }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (networkCallback !== this) return
                val remote = model.state.value.remote
                if (remote.conversationID.isNotEmpty()) {
                    model.command("remoteNetworkAvailable",
                        "hostID" to remote.hostID, "chatID" to remote.conversationID)
                }
            }
        }
        networkCallback = callback
        manager.registerDefaultNetworkCallback(callback, Handler(mainLooper))
    }
    override fun onResume() {
        super.onResume()
        ReminderNotifications.refresh(applicationContext)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        model.initializeNavigation(restoreChat = savedInstanceState != null ||
            intent.action == Intent.ACTION_MAIN || intent.action == null)
        if (savedInstanceState == null) receiveIntent(intent)
        setContent {
            val prefs = remember { getSharedPreferences("appearance", MODE_PRIVATE) }
            var theme by remember { mutableStateOf(prefs.getString("theme", "system") ?: "system") }
            val dark = when (theme) { "dark" -> true; "light" -> false; else -> isSystemInDarkTheme() }
            val lightBarBackground = !dark && !model.terminals.visible
            SideEffect {
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = lightBarBackground
                    isAppearanceLightNavigationBars = lightBarBackground
                }
            }
            MaterialTheme(colorScheme = pocketMaiColors(this, dark)) {
                val state by model.state.collectAsStateWithLifecycle()
                DisposableEffect(state.isIncognito) {
                    if (android.os.Build.VERSION.SDK_INT >= 33) {
                        setRecentsScreenshotEnabled(!state.isIncognito)
                        onDispose { setRecentsScreenshotEnabled(true) }
                    } else {
                        val flag = WindowManager.LayoutParams.FLAG_SECURE
                        if (state.isIncognito) window.addFlags(flag)
                        onDispose { window.clearFlags(flag) }
                    }
                }
                val ready = state.ready
                DisposableEffect(ready) {
                    val receiver = object : android.content.BroadcastReceiver() {
                        override fun onReceive(context: android.content.Context, intent: android.content.Intent) {
                            val level = intent.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1)
                            val scale = intent.getIntExtra(android.os.BatteryManager.EXTRA_SCALE, 0)
                            val plugged = intent.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) != 0
                            val percent = if (scale > 0 && level >= 0) level * 100 / scale else -1
                            model.command("deviceBattery", "percent" to percent.toString(), "pluggedIn" to plugged.toString())
                        }
                    }
                    if (ready) registerReceiver(receiver, android.content.IntentFilter(android.content.Intent.ACTION_BATTERY_CHANGED))
                    onDispose { if (ready) unregisterReceiver(receiver) }
                }
                DisposableEffect(state.awake) {
                    val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                    if (state.awake) window.addFlags(flag) else window.clearFlags(flag)
                    onDispose { window.clearFlags(flag) }
                }
                val drafts by model.drafts.collectAsStateWithLifecycle()
                PocketMaiApp(state, drafts, model, theme, onTheme = {
                    theme = it; prefs.edit().putString("theme", it).apply()
                }, invitation = invitation, consumeInvitation = { invitation = "" })
            }
        }
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveIntent(intent)
    }

    private fun receiveIntent(intent: Intent) {
        intent.chatAlertTarget()?.let { target ->
            model.requestChatAlert(target)
            return
        }
        when (intent.action) {
            Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> model.incomingShares.receive(intent)
            Intent.ACTION_VIEW -> {
                if (intent.data?.scheme == ContentResolver.SCHEME_CONTENT &&
                    (intent.type == null || isWebXdcMime(intent.type))) {
                    model.incomingShares.receive(intent)
                } else invitation = intent.dataString?.takeIf { it.startsWith("pmai-acp://connect/") }.orEmpty()
            }
        }
    }
    override fun onStop() {
        val callback = networkCallback
        networkCallback = null
        if (callback != null) connectivity?.unregisterNetworkCallback(callback)
        if (!isChangingConfigurations) model.chatNotifications.activityVisible(false, model.state.value)
        (application as MaiApplication).repository.terminals.persist()
        super.onStop()
    }
}

internal fun pocketMaiColors(context: Context, dark: Boolean): ColorScheme = if (android.os.Build.VERSION.SDK_INT >= 31) {
    if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
} else if (dark) darkColorScheme(primary = Color(0xFFB6C4FF)) else lightColorScheme(primary = Color(0xFF455CA8))
