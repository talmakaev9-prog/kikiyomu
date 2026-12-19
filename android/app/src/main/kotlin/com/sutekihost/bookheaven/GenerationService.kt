package com.sutekihost.bookheaven

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat

/**
 * Foreground service that keeps the process (and the cached Flutter engine that runs
 * the generation scheduler) alive while audiobooks are generated or stories download.
 * On Android 15+ mediaProcessing/dataSync services get 6 hours per 24 h; onTimeout
 * tells Dart to checkpoint, and the job resumes the next time the app is opened.
 */
class GenerationService : Service() {

    companion object {
        private const val CHANNEL_ID = "bh_generation"
        private const val DONE_CHANNEL_ID = "bh_done"
        private const val NOTIF_ID = 4242
        private const val DONE_NOTIF_ID = 4243
        var onTimeoutCallback: (() -> Unit)? = null
        @Volatile private var running = false

        fun start(ctx: Context, title: String, text: String) {
            val i = Intent(ctx, GenerationService::class.java)
                .putExtra("title", title).putExtra("text", text)
            if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
        }

        fun update(ctx: Context, title: String, text: String, progress: Int, max: Int) {
            if (!running) return
            val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIF_ID, build(ctx, title, text, progress, max))
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, GenerationService::class.java))
        }

        fun notifyDone(ctx: Context, title: String, text: String) {
            ensureChannels(ctx)
            val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val n = NotificationCompat.Builder(ctx, DONE_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_book)
                .setContentTitle(title)
                .setContentText(text)
                .setAutoCancel(true)
                .setContentIntent(openAppIntent(ctx))
                .build()
            nm.notify(DONE_NOTIF_ID + (System.currentTimeMillis() % 1000).toInt(), n)
        }

        private fun ensureChannels(ctx: Context) {
            if (Build.VERSION.SDK_INT < 26) return
            val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "Generation and downloads", NotificationManager.IMPORTANCE_LOW)
                )
            }
            if (nm.getNotificationChannel(DONE_CHANNEL_ID) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(DONE_CHANNEL_ID, "Finished jobs", NotificationManager.IMPORTANCE_DEFAULT)
                )
            }
        }

        private fun openAppIntent(ctx: Context): PendingIntent {
            val i = Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            return PendingIntent.getActivity(ctx, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }

        private fun build(ctx: Context, title: String, text: String, progress: Int, max: Int): Notification {
            ensureChannels(ctx)
            return NotificationCompat.Builder(ctx, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_book)
                .setContentTitle(title)
                .setContentText(text)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .setProgress(max, progress, max <= 0)
                .setContentIntent(openAppIntent(ctx))
                .build()
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra("title") ?: "Kikiyomu"
        val text = intent?.getStringExtra("text") ?: ""
        val n = build(this, title, text, 0, 0)
        if (Build.VERSION.SDK_INT >= 35) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING)
        } else if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIF_ID, n)
        }
        running = true
        if (wakeLock == null) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Kikiyomu:generation").apply {
                setReferenceCounted(false)
                acquire(6L * 60 * 60 * 1000)
            }
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        onTimeoutCallback?.invoke()
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }
}
