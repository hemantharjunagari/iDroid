package com.idroid.ui

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.widget.Toast
import androidx.activity.ComponentActivity
import com.idroid.core.service.IDroidService

/**
 * Lightweight Share Sheet target ("Share to Mac via iDroid").
 */
class ShareActivity : ComponentActivity() {
    private var bound = false

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val svc = (binder as IDroidService.LocalBinder).service
            handleShareIntent(svc)
            finish()
        }

        override fun onServiceDisconnected(name: ComponentName?) = Unit
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val svcIntent = Intent(this, IDroidService::class.java)
        startForegroundService(svcIntent)
        bound = bindService(svcIntent, connection, Context.BIND_AUTO_CREATE)
    }

    @Suppress("DEPRECATION")
    private fun handleShareIntent(svc: IDroidService) {
        if (!svc.client.state.value.connected) {
            Toast.makeText(this, "iDroid: Connect to your Mac first", Toast.LENGTH_SHORT).show()
            return
        }
        when (intent?.action) {
            Intent.ACTION_SEND -> {
                val stream = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (stream != null) {
                    svc.client.sendFiles(listOf(stream))
                    Toast.makeText(this, "Sending file to Mac…", Toast.LENGTH_SHORT).show()
                } else if (!text.isNullOrBlank()) {
                    if (text.startsWith("http://") || text.startsWith("https://")) {
                        svc.client.sendLink(text.trim())
                    } else {
                        svc.client.sendClipboard(text)
                    }
                    Toast.makeText(this, "Sent to Mac", Toast.LENGTH_SHORT).show()
                }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val streams = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                if (!streams.isNullOrEmpty()) {
                    svc.client.sendFiles(streams)
                    Toast.makeText(this, "Sending ${streams.size} file(s) to Mac…", Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    override fun onDestroy() {
        if (bound) runCatching { unbindService(connection) }
        super.onDestroy()
    }
}
