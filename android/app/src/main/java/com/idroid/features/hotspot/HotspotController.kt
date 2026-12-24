package com.idroid.features.hotspot

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.Parcel
import android.provider.Settings
import androidx.core.app.NotificationCompat
import com.idroid.core.service.IDroidService
import rikka.shizuku.Shizuku
import rikka.shizuku.ShizukuBinderWrapper
import rikka.shizuku.SystemServiceHelper

data class HotspotResult(
    val ok: Boolean,
    val mode: String,          // "shizuku" | "prompt"
    val enabled: Boolean,
    val message: String,
    val ssid: String? = null,
    val password: String? = null
)

object HotspotController {
    const val SHIZUKU_REQUEST_CODE = 4782

    fun isShizukuAvailable(): Boolean =
        runCatching { Shizuku.pingBinder() }.getOrDefault(false)

    fun isShizukuGranted(): Boolean =
        isShizukuAvailable() &&
            runCatching { Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED }.getOrDefault(false)

    fun requestShizukuPermission() {
        runCatching {
            if (Shizuku.pingBinder() && Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                Shizuku.requestPermission(SHIZUKU_REQUEST_CODE)
            }
        }
    }

    /**
     * Checks whether the Wi-Fi hotspot (SoftAP) is currently enabled via WifiManager reflection.
     */
    fun isHotspotEnabled(context: Context): Boolean = runCatching {
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val method = wm.javaClass.getMethod("isWifiApEnabled")
        (method.invoke(wm) as? Boolean) == true
    }.getOrDefault(false)

    /**
     * Attempts silent hotspot toggling via Shizuku (no root) when granted;
     * otherwise posts a high-priority 1-tap notification opening Hotspot Settings.
     */
    fun triggerHotspot(context: Context, action: String = "enable"): HotspotResult {
        val wantEnable = action != "disable"
        val currentlyOn = isHotspotEnabled(context)

        if (action == "status") {
            return HotspotResult(
                ok = true,
                mode = if (isShizukuGranted()) "shizuku" else "prompt",
                enabled = currentlyOn,
                message = if (currentlyOn) "Hotspot is ON" else "Hotspot is OFF"
            )
        }

        if (wantEnable && currentlyOn) {
            return HotspotResult(
                ok = true,
                mode = if (isShizukuGranted()) "shizuku" else "prompt",
                enabled = true,
                message = "Hotspot is already ON"
            )
        }

        if (isShizukuGranted()) {
            val shizukuOk = toggleViaShizuku(context, enable = wantEnable)
            if (shizukuOk) {
                val (ssid, pwd) = readHotspotCredentialsViaShizuku()
                return HotspotResult(
                    ok = true,
                    mode = "shizuku",
                    enabled = wantEnable,
                    message = if (wantEnable) "Hotspot enabled via Shizuku" else "Hotspot disabled via Shizuku",
                    ssid = ssid,
                    password = pwd
                )
            }
        }

        // Stock Android 16 fallback: high-priority 1-tap notification directly to Hotspot Settings.
        showHotspotSettingsNotification(context)
        return HotspotResult(
            ok = true,
            mode = "prompt",
            enabled = currentlyOn,
            message = "Tap notification on phone to enable Mobile Hotspot"
        )
    }

    /**
     * Uses ShizukuBinderWrapper + system "tethering" / "wifi" service transaction (UID 2000 shell).
     * Gracefully returns false if OEM ROM blocks or changes transaction signatures.
     */
    private fun toggleViaShizuku(context: Context, enable: Boolean): Boolean = runCatching {
        val tetheringBinder: IBinder = SystemServiceHelper.getSystemService("tethering") ?: return false
        val wrapped = ShizukuBinderWrapper(tetheringBinder)
        // Use ConnectivityManager / TetheringManager reflection when available on Android 12–16.
        val tmClass = Class.forName("android.net.TetheringManager")
        val ctor = tmClass.getDeclaredConstructor(Context::class.java, java.util.function.Supplier::class.java)
            .apply { isAccessible = true }
        val tm = ctor.newInstance(context.applicationContext, java.util.function.Supplier<IBinder> { wrapped })

        if (enable) {
            val reqClass = Class.forName("android.net.TetheringManager\$TetheringRequest\$Builder")
            val reqBuilder = reqClass.getConstructor(Int::class.javaPrimitiveType).newInstance(0) // TETHERING_WIFI = 0
            runCatching {
                reqClass.getMethod("setShouldShowEntitlementUi", Boolean::class.javaPrimitiveType)
                    .invoke(reqBuilder, false)
            }
            val request = reqClass.getMethod("build").invoke(reqBuilder)
            val cbInterface = Class.forName("android.net.TetheringManager\$StartTetheringCallback")
            val proxyCb = java.lang.reflect.Proxy.newProxyInstance(
                cbInterface.classLoader,
                arrayOf(cbInterface)
            ) { _, _, _ -> null }
            val startMethod = tmClass.getMethod(
                "startTethering",
                Class.forName("android.net.TetheringManager\$TetheringRequest"),
                java.util.concurrent.Executor::class.java,
                cbInterface
            )
            startMethod.invoke(tm, request, context.mainExecutor, proxyCb)
        } else {
            val stopMethod = tmClass.getMethod("stopTethering", Int::class.javaPrimitiveType)
            stopMethod.invoke(tm, 0) // TETHERING_WIFI = 0
        }
        true
    }.getOrElse {
        // Secondary Shizuku attempt: send direct start/stop intent isn't silent, so fall back to notification.
        false
    }

    /**
     * Best-effort read of SoftAP SSID & passphrase via Shizuku WifiManager wrapper so Mac can auto-join.
     */
    private fun readHotspotCredentialsViaShizuku(): Pair<String?, String?> = runCatching {
        val wifiBinder: IBinder = SystemServiceHelper.getSystemService("wifi") ?: return null to null
        val wrapped = ShizukuBinderWrapper(wifiBinder)
        val stubClass = Class.forName("android.net.wifi.IWifiManager\$Stub")
        val service = stubClass.getMethod("asInterface", IBinder::class.java).invoke(null, wrapped)
        val getCfg = service.javaClass.getMethod("getSoftApConfiguration")
        val cfg = getCfg.invoke(service) ?: return null to null
        val ssid = runCatching { cfg.javaClass.getMethod("getSsid").invoke(cfg) as? String }.getOrNull()
        val pwd = runCatching { cfg.javaClass.getMethod("getPassphrase").invoke(cfg) as? String }.getOrNull()
        ssid to pwd
    }.getOrDefault(null to null)

    private fun showHotspotSettingsNotification(context: Context) {
        val hotspotIntent = Intent().apply {
            component = ComponentName("com.android.settings", "com.android.settings.TetherSettings")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val fallbackIntent = Intent(Settings.ACTION_WIRELESS_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val targetIntent = if (hotspotIntent.resolveActivity(context.packageManager) != null) {
            hotspotIntent
        } else {
            fallbackIntent
        }

        val pi = PendingIntent.getActivity(
            context, 10, targetIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notif = NotificationCompat.Builder(context, IDroidService.CHANNEL_EVENTS)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle("Enable Mobile Hotspot")
            .setContentText("Requested by your Mac over Bluetooth — tap to open Hotspot settings")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build()
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).notify(101, notif)
    }

    @Suppress("unused")
    private fun unusedAndroidVersionGuard() = Build.VERSION.SDK_INT >= 29 && Parcel.obtain() != null
}
