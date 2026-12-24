package com.macmirroring.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock

internal class BackgroundSessionService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private var session: Int? = null
    private val expire = Runnable { session?.let(::disconnect) }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val token = intent?.getIntExtra(TOKEN, -1) ?: -1
        if (token < 0) { stopSelf(startId); return START_NOT_STICKY }
        if (intent?.action == DISCONNECT) {
            if (token == session) disconnect(token)
            else if (session == null) stopSelf(startId)
            return START_NOT_STICKY
        }
        session = token
        val deadline = intent?.getLongExtra(DEADLINE, 0L) ?: 0L
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "Background Mac sessions", NotificationManager.IMPORTANCE_LOW).apply {
            setSound(null, null)
            enableVibration(false)
        })
        val returnToApp = PendingIntent.getActivity(this, token,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val disconnect = PendingIntent.getService(this, token,
            Intent(this, BackgroundSessionService::class.java).setAction(DISCONNECT).putExtra(TOKEN, token),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        startForeground(110, Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle("Mac Mirroring")
            .setContentText(if (deadline == 0L) "Connected to your Mac" else "Video paused · Return within 5 minutes")
            .setContentIntent(returnToApp)
            .addAction(Notification.Action.Builder(null, "Return", returnToApp).build())
            .addAction(Notification.Action.Builder(null, "Disconnect", disconnect).build())
            .setOnlyAlertOnce(true).setOngoing(true).build())
        handler.removeCallbacks(expire)
        if (deadline != 0L) handler.postDelayed(expire, (deadline - SystemClock.elapsedRealtime()).coerceAtLeast(0))
        return START_NOT_STICKY
    }

    private fun disconnect(token: Int) {
        sendBroadcast(Intent(SESSION_ENDED).setPackage(packageName).putExtra(TOKEN, token))
        session = null
        stopSelf()
    }

    override fun onDestroy() {
        handler.removeCallbacks(expire)
        super.onDestroy()
    }

    companion object {
        const val SESSION_ENDED = "com.macmirroring.android.BACKGROUND_SESSION_ENDED"
        const val TOKEN = "sessionToken"
        const val DEADLINE = "deadline"
        const val GRACE_MILLIS = 300_000L
        private const val CHANNEL = "mac_background_session"
        private const val DISCONNECT = "disconnect"
    }
}
