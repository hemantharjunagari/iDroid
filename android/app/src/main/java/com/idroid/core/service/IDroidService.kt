package com.idroid.core.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.BatteryManager
import android.os.Binder
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationCompat
import com.idroid.core.net.IDroidClient
import com.idroid.core.net.IncomingLink
import com.idroid.features.hotspot.BleHotspotServer
import com.idroid.features.hotspot.HotspotController
import com.idroid.ui.MainActivity
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONObject

class IDroidService : Service() {
    inner class LocalBinder : Binder() {
        val service: IDroidService get() = this@IDroidService
    }

    private val binder = LocalBinder()
    lateinit var client: IDroidClient
        private set
    private lateinit var bleServer: BleHotspotServer
    private val mainHandler = Handler(Looper.getMainLooper())

    private val _bleStatus = MutableStateFlow("BLE inactive")
    val bleStatus: StateFlow<String> = _bleStatus

    private var lastBatteryPercent = -1
    private var lastCharging = false
    private var lastPowerSave = false

    private val batteryReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val pct = readBatteryPercent(intent)
            val charging = isCharging(intent)
            val powerSave = (getSystemService(POWER_SERVICE) as PowerManager).isPowerSaveMode
            if (pct != lastBatteryPercent || charging != lastCharging || powerSave != lastPowerSave) {
                lastBatteryPercent = pct
                lastCharging = charging
                lastPowerSave = powerSave
                client.sendStatusIfConnected()
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        createChannels()
        startForeground(NOTIF_ID, buildStatusNotification("Ready — looking for paired Mac"))

        client = IDroidClient(
            context = this,
            statusProvider = { buildStatusJson() },
            onHotspotTrigger = { HotspotController.triggerHotspot(this, "enable") },
            onLinkReceived = { showLinkNotification(it) },
            onClipboardReceived = { copyToClipboard(it) }
        )
        client.start()

        bleServer = BleHotspotServer(
            context = this,
            peerStore = client.sharedPeerStore(),
            onStatusChanged = { msg -> _bleStatus.value = msg }
        )
        bleServer.start()

        registerReceiver(batteryReceiver, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    }

    fun startBleHotspotServer() {
        bleServer.start()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onDestroy() {
        runCatching { unregisterReceiver(batteryReceiver) }
        bleServer.stop()
        client.stop()
        super.onDestroy()
    }

    private fun buildStatusJson(): JSONObject {
        val sticky = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        return JSONObject()
            .put("batteryPercent", sticky?.let { readBatteryPercent(it) } ?: -1)
            .put("charging", sticky?.let { isCharging(it) } ?: false)
            .put("batterySaver", pm.isPowerSaveMode)
            .put("hotspotEnabled", false)
            .put("updatedAtMs", System.currentTimeMillis())
    }

    private fun readBatteryPercent(intent: Intent): Int {
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        return if (level >= 0 && scale > 0) (level * 100) / scale else -1
    }

    private fun isCharging(intent: Intent): Boolean {
        val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        return status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
    }

    private fun copyToClipboard(text: String) {
        // ClipboardManager must be called on the main thread.
        mainHandler.post {
            runCatching {
                val cm = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newPlainText("iDroid", text))
            }
        }
    }

    private fun showLinkNotification(link: IncomingLink) {
        val viewIntent = Intent(Intent.ACTION_VIEW, Uri.parse(link.url))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val pi = PendingIntent.getActivity(
            this, link.url.hashCode(), viewIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notif = NotificationCompat.Builder(this, CHANNEL_EVENTS)
            .setSmallIcon(android.R.drawable.stat_notify_more)
            .setContentTitle("Link from Mac")
            .setContentText(link.url)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build()
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).notify(102, notif)
    }

    private fun buildStatusNotification(text: String): Notification {
        val openPi = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_STATUS)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle("iDroid")
            .setContentText(text)
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(openPi)
            .build()
    }

    private fun createChannels() {
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_STATUS, "iDroid Connection", NotificationManager.IMPORTANCE_MIN)
        )
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_EVENTS, "iDroid Transfers & Links", NotificationManager.IMPORTANCE_DEFAULT)
        )
    }

    companion object {
        const val CHANNEL_STATUS = "idroid_status"
        const val CHANNEL_EVENTS = "idroid_events"
        const val NOTIF_ID = 1
        const val ACTION_STOP = "com.idroid.STOP"
    }
}
