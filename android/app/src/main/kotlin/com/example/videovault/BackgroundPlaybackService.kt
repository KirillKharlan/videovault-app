package com.example.videovault

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.core.app.NotificationCompat

/// Foreground-сервис + PowerManager wake lock + MediaSession. Сам он звук НЕ
/// проигрывает — реальное воспроизведение делают video_player/just_audio внутри
/// Flutter. Задачи сервиса:
///  1. Foreground-сервис не даёт системе убить сам ПРОЦЕСС приложения.
///  2. PARTIAL_WAKE_LOCK не даёт системе усыпить CPU после выключения экрана.
///  3. MediaSession: уведомление в стиле медиаплеера с обложкой и кнопками
///     «предыдущее / пауза / следующее / стоп», управление с экрана блокировки
///     и кнопками наушников/Bluetooth. Все нажатия уходят тем же путём, что и
///     раньше: broadcast -> MainActivity -> Flutter (PlaybackManager).
class BackgroundPlaybackService : Service() {

    companion object {
        const val CHANNEL_ID = "videovault_playback"
        const val NOTIF_ID = 501

        const val ACTION_START = "com.videovault.bg.START"
        const val ACTION_STOP = "com.videovault.bg.STOP"
        const val ACTION_UPDATE = "com.videovault.bg.UPDATE"

        const val EXTRA_TITLE = "title"
        const val EXTRA_IS_PLAYING = "isPlaying"
        const val EXTRA_ART_PATH = "artPath"
        // [подзаголовок, предыдущее, играть, пауза, следующее, стоп] на языке интерфейса
        const val EXTRA_LABELS = "labels"
        // Позиция/длительность/скорость — из них система рисует ползунок и время
        // в уведомлении (на Android 13+ — в блоке медиа-управления).
        const val EXTRA_POSITION_MS = "positionMs"
        const val EXTRA_DURATION_MS = "durationMs"
        const val EXTRA_SPEED = "speed"
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var session: MediaSessionCompat? = null

    private var positionMs = 0L
    private var durationMs = 0L
    private var speed = 1f

    private var labels: List<String> = listOf(
        "VideoVault — playing in the background", "Previous", "Play", "Pause", "Next", "Stop"
    )

    // Обложку декодируем один раз на файл (уведомление обновляется часто).
    private var artPath: String? = null
    private var artBitmap: Bitmap? = null

    private val sessionCallback = object : MediaSessionCompat.Callback() {
        // Явные «играть» и «пауза», а не переключатель: если значок в уведомлении
        // на мгновение отстал от плеера (например, при автопереходе к следующему
        // видео), нажатие не должно перевернуть состояние наоборот.
        override fun onPlay() = send(MainActivity.ACTION_PLAY_BROADCAST)
        override fun onPause() = send(MainActivity.ACTION_PAUSE_BROADCAST)
        override fun onSeekTo(pos: Long) {
            sendBroadcast(
                Intent(MainActivity.ACTION_SEEK_TO_BROADCAST)
                    .setPackage(packageName)
                    .putExtra(MainActivity.EXTRA_SEEK_POSITION_MS, pos)
            )
        }
        override fun onSkipToNext() = send(MainActivity.ACTION_SKIP_NEXT_BROADCAST)
        override fun onSkipToPrevious() = send(MainActivity.ACTION_SKIP_PREV_BROADCAST)
        override fun onStop() = send(MainActivity.ACTION_STOP_BROADCAST)
    }

    private fun send(action: String) {
        sendBroadcast(Intent(action).setPackage(packageName))
    }

    override fun onCreate() {
        super.onCreate()
        createChannel()
        session = MediaSessionCompat(this, "VideoVaultBackground").apply {
            setCallback(sessionCallback)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                releaseWakeLock()
                session?.isActive = false
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: "VideoVault"
                val isPlaying = intent?.getBooleanExtra(EXTRA_IS_PLAYING, true) ?: true
                val art = loadArt(intent?.getStringExtra(EXTRA_ART_PATH))
                intent?.getStringArrayListExtra(EXTRA_LABELS)?.let { if (it.size >= 6) labels = it }
                positionMs = intent?.getLongExtra(EXTRA_POSITION_MS, 0L) ?: 0L
                durationMs = intent?.getLongExtra(EXTRA_DURATION_MS, 0L) ?: 0L
                speed = intent?.getFloatExtra(EXTRA_SPEED, 1f) ?: 1f
                updateSession(title, isPlaying, art)
                startForeground(NOTIF_ID, buildNotification(title, isPlaying, art))
                acquireWakeLock()
            }
        }
        return START_STICKY
    }

    private fun updateSession(title: String, isPlaying: Boolean, art: Bitmap?) {
        val s = session ?: return
        val meta = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, "VideoVault")
            .apply {
                if (art != null) putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, art)
                // Без длительности система показывает «00:00 / 00:00» и пустой ползунок.
                if (durationMs > 0) putLong(MediaMetadataCompat.METADATA_KEY_DURATION, durationMs)
            }
            .build()
        s.setMetadata(meta)
        val actions = PlaybackStateCompat.ACTION_PLAY or PlaybackStateCompat.ACTION_PAUSE or
            PlaybackStateCompat.ACTION_PLAY_PAUSE or PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
            PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or PlaybackStateCompat.ACTION_STOP or
            PlaybackStateCompat.ACTION_SEEK_TO
        s.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(actions)
                .setState(
                    if (isPlaying) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED,
                    positionMs.coerceAtLeast(0L),
                    if (isPlaying) speed else 0f
                )
                .build()
        )
        s.isActive = true
    }

    /** Обложка из файла, уменьшенная до ~600 px (не тащим в уведомление огромные картинки). */
    private fun loadArt(path: String?): Bitmap? {
        if (path.isNullOrEmpty()) return null
        if (path == artPath && artBitmap != null) return artBitmap
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(path, bounds)
            var sample = 1
            while (bounds.outWidth / sample > 600 || bounds.outHeight / sample > 600) sample *= 2
            val bitmap = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
            artPath = path
            artBitmap = bitmap
            bitmap
        } catch (e: Throwable) {
            null
        }
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        val wl = pm.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK, "VideoVault:BackgroundPlaybackWakeLock"
        )
        wl.setReferenceCounted(false)
        // Предохранитель на 12 часов — если по какой-то причине release() не
        // вызовется (например, процесс убит системой напрямую), лок не
        // держится вечно и не сажает батарею навсегда.
        wl.acquire(12 * 60 * 60 * 1000L)
        wakeLock = wl
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    // Приложение смахнули из «недавних»: уведомление с управлением и сам сервис не должны
    // оставаться висеть (android:stopWithTask="true" в манифесте — то же самое, но часть
    // оболочек, например MIUI, его игнорирует, поэтому дублируем здесь).
    override fun onTaskRemoved(rootIntent: Intent?) {
        shutDown()
        super.onTaskRemoved(rootIntent)
    }

    private fun shutDown() {
        releaseWakeLock()
        session?.isActive = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        (getSystemService(NOTIFICATION_SERVICE) as? android.app.NotificationManager)
            ?.cancel(NOTIF_ID)
        stopSelf()
    }

    override fun onDestroy() {
        releaseWakeLock()
        session?.isActive = false
        session?.release()
        session = null
        (getSystemService(NOTIFICATION_SERVICE) as? android.app.NotificationManager)
            ?.cancel(NOTIF_ID)
        super.onDestroy()
    }

    private fun action(requestCode: Int, broadcast: String): PendingIntent =
        PendingIntent.getBroadcast(
            this, requestCode, Intent(broadcast).setPackage(packageName),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

    private fun buildNotification(title: String, isPlaying: Boolean, art: Bitmap?): Notification {
        val openAppIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentPendingIntent = PendingIntent.getActivity(
            this, 0, openAppIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val playPauseIcon = if (isPlaying) R.drawable.ic_pip_pause else R.drawable.ic_pip_play
        val playPauseLabel = if (isPlaying) labels[3] else labels[2]

        val style = androidx.media.app.NotificationCompat.MediaStyle()
            .setShowActionsInCompactView(0, 1, 2)
        session?.let { style.setMediaSession(it.sessionToken) }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(labels[0])
            .setSmallIcon(R.drawable.ic_pip_play)
            .setLargeIcon(art)
            .setContentIntent(contentPendingIntent)
            .setOngoing(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .addAction(R.drawable.ic_pip_skip_previous, labels[1],
                action(13, MainActivity.ACTION_SKIP_PREV_BROADCAST))
            // Кнопка шлёт «пауза», пока играет, и «играть», пока стоит, — не переключатель.
            .addAction(playPauseIcon, playPauseLabel,
                action(10, if (isPlaying) MainActivity.ACTION_PAUSE_BROADCAST
                           else MainActivity.ACTION_PLAY_BROADCAST))
            .addAction(R.drawable.ic_pip_skip_next, labels[4],
                action(11, MainActivity.ACTION_SKIP_NEXT_BROADCAST))
            // Кнопка Stop шлёт broadcast, который слушает MainActivity — она и
            // сообщит Flutter остановить воспроизведение, и остановит сам сервис
            // (см. ACTION_STOP_BROADCAST в MainActivity).
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, labels[5],
                action(12, MainActivity.ACTION_STOP_BROADCAST))
            .setStyle(style)
            .build()
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID, getString(R.string.playback_channel_name),
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = getString(R.string.playback_channel_description)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(channel)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
