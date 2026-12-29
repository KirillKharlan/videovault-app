package com.example.videovault

import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.util.Rational
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class MainActivity : FlutterActivity() {

    companion object {
        // Публичные строки действий — используются и здесь (для системного
        // PiP Actions), и в BackgroundPlaybackService (для кнопок в
        // уведомлении фонового воспроизведения). Один и тот же
        // BroadcastReceiver ниже обрабатывает оба источника одинаково.
        const val ACTION_PLAY_PAUSE_BROADCAST = "com.videovault.ACTION_PLAY_PAUSE"
        const val ACTION_SKIP_NEXT_BROADCAST = "com.videovault.ACTION_SKIP_NEXT"
        const val ACTION_SKIP_PREV_BROADCAST = "com.videovault.ACTION_SKIP_PREV"
        const val ACTION_FORWARD_10_BROADCAST = "com.videovault.ACTION_FORWARD_10"
        const val ACTION_STOP_BROADCAST = "com.videovault.ACTION_STOP"
        // Явные «играть» / «пауза» (уведомление и MediaSession) и перемотка с ползунка.
        const val ACTION_PLAY_BROADCAST = "com.videovault.ACTION_PLAY"
        const val ACTION_PAUSE_BROADCAST = "com.videovault.ACTION_PAUSE"
        const val ACTION_SEEK_TO_BROADCAST = "com.videovault.ACTION_SEEK_TO"
        const val EXTRA_SEEK_POSITION_MS = "positionMs"

        const val REQUEST_CODE_SAVE_FILE = 4201
        const val REQUEST_CODE_OPEN_FILE = 4202
        // Резервная копия — небольшой JSON; больше этого размера выбирать нечего (скорее
        // всего, выбрали видео по ошибке), и копировать такой файл в кэш не нужно.
        const val MAX_PICKED_FILE_BYTES = 50L * 1024 * 1024
    }

    private val CHANNEL = "com.videovault/pip"
    private var pipChannel: MethodChannel? = null

    // Ожидающее сохранение файла через системный SAF-диалог "Сохранить как".
    // ACTION_CREATE_DOCUMENT асинхронный (результат приходит в
    // onActivityResult), поэтому Result от MethodChannel держим здесь, пока
    // не придёт ответ от системы.
    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSaveSourcePath: String? = null

    // Ожидающий выбор файла через системный SAF-диалог (восстановление из резервной копии).
    private var pendingOpenResult: MethodChannel.Result? = null

    private var shouldAutoEnterPip = false
    private var pipAspectNumerator = 16
    private var pipAspectDenominator = 9

    private var currentIsPlaying = true
    private var currentHasNext = false
    private var currentTitle = "VideoVault"
    private var currentArtPath: String? = null // обложка для уведомления фонового звука
    private var currentLabels: ArrayList<String>? = null // подписи уведомления на языке интерфейса

    private var receiverRegistered = false
    private var linkChannel: MethodChannel? = null
    private var pendingLink: String? = null

    private fun keepLink(intent: Intent?): Boolean {
        val data = intent?.data ?: return false
        if (data.scheme != "videovault") return false
        pendingLink = data.toString()
        intent.data = null // чтобы не принять ту же ссылку повторно
        return true
    }

    override fun onNewIntent(intent: Intent) {
        val isLink = keepLink(intent)
        super.onNewIntent(intent)
        if (isLink) linkChannel?.invokeMethod("link", null)
    }
    private val actionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_PLAY_PAUSE_BROADCAST -> pipChannel?.invokeMethod("pipAction_playPause", null)
                ACTION_PLAY_BROADCAST -> pipChannel?.invokeMethod("pipAction_play", null)
                ACTION_PAUSE_BROADCAST -> pipChannel?.invokeMethod("pipAction_pause", null)
                ACTION_SEEK_TO_BROADCAST -> pipChannel?.invokeMethod(
                    "pipAction_seekTo", intent?.getLongExtra(EXTRA_SEEK_POSITION_MS, 0L) ?: 0L)
                ACTION_SKIP_NEXT_BROADCAST -> pipChannel?.invokeMethod("pipAction_skipNext", null)
                ACTION_SKIP_PREV_BROADCAST -> pipChannel?.invokeMethod("pipAction_skipPrev", null)
                ACTION_FORWARD_10_BROADCAST -> pipChannel?.invokeMethod("pipAction_forward10", null)
                ACTION_STOP_BROADCAST -> {
                    pipChannel?.invokeMethod("pipAction_stop", null)
                    val stopIntent = Intent(this@MainActivity, BackgroundPlaybackService::class.java)
                        .setAction(BackgroundPlaybackService.ACTION_STOP)
                    startService(stopIntent)
                }
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        keepLink(intent)
        linkChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.videovault/link")
        linkChannel?.setMethodCallHandler { call, result ->
            if (call.method == "take") {
                result.success(pendingLink)
                pendingLink = null
            } else result.notImplemented()
        }

        // yt-dlp на телефоне (экспериментально): отдельный канал, см. YtDlpBridge.kt
        val ytdlpChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.videovault/ytdlp")
        ytdlpChannel.setMethodCallHandler(YtDlpBridge(applicationContext, ytdlpChannel))

        // Foreground-сервис скачивания (прогресс и «Отменить» в уведомлении), см. DownloadServiceBridge.kt
        val dlChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.videovault/dlservice")
        dlChannel.setMethodCallHandler(DownloadServiceBridge(applicationContext, dlChannel))

        // Установка скачанного обновления приложения, см. AppUpdater.kt
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.videovault/updater")
            .setMethodCallHandler(AppUpdater(this))

        if (!receiverRegistered) {
            val filter = IntentFilter().apply {
                addAction(ACTION_PLAY_PAUSE_BROADCAST)
                addAction(ACTION_PLAY_BROADCAST)
                addAction(ACTION_PAUSE_BROADCAST)
                addAction(ACTION_SEEK_TO_BROADCAST)
                addAction(ACTION_SKIP_NEXT_BROADCAST)
                addAction(ACTION_SKIP_PREV_BROADCAST)
                addAction(ACTION_FORWARD_10_BROADCAST)
                addAction(ACTION_STOP_BROADCAST)
            }
            // До Android 13 обычный registerReceiver делает получатель доступным ДРУГИМ
            // приложениям (любое могло бы послать com.videovault.ACTION_STOP и т.п.).
            // ContextCompat закрывает его для чужих на всех версиях.
            androidx.core.content.ContextCompat.registerReceiver(
                this, actionReceiver, filter,
                androidx.core.content.ContextCompat.RECEIVER_NOT_EXPORTED
            )
            receiverRegistered = true
        }

        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        pipChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "isPipSupported" -> {
                    val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
                    result.success(supported)
                }
                "setAutoEnter" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val aspectNum = call.argument<Int>("aspectNumerator") ?: 16
                    val aspectDen = call.argument<Int>("aspectDenominator") ?: 9
                    shouldAutoEnterPip = enabled
                    pipAspectNumerator = aspectNum.coerceAtLeast(1)
                    pipAspectDenominator = aspectDen.coerceAtLeast(1)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        updatePipParams(autoEnter = enabled)
                    }
                    result.success(null)
                }
                "enterPip" -> {
                    val aspectNum = (call.argument<Int>("aspectNumerator") ?: pipAspectNumerator).coerceAtLeast(1)
                    val aspectDen = (call.argument<Int>("aspectDenominator") ?: pipAspectDenominator).coerceAtLeast(1)
                    enterPipNow(aspectNum, aspectDen)
                    result.success(null)
                }
                "updatePipState" -> {
                    currentIsPlaying = call.argument<Boolean>("isPlaying") ?: currentIsPlaying
                    currentHasNext = call.argument<Boolean>("hasNext") ?: currentHasNext
                    call.argument<String>("title")?.let { currentTitle = it }
                    val aspectNum = call.argument<Int>("aspectNumerator")
                    val aspectDen = call.argument<Int>("aspectDenominator")
                    if (aspectNum != null && aspectDen != null) {
                        pipAspectNumerator = aspectNum.coerceAtLeast(1)
                        pipAspectDenominator = aspectDen.coerceAtLeast(1)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode) {
                        try {
                            setPictureInPictureParams(
                                PictureInPictureParams.Builder()
                                    .setActions(buildPipActions())
                                    // Форма уже открытого PiP-окна должна следовать за
                                    // соотношением сторон ТЕКУЩЕГО видео — иначе при
                                    // автопереходе с вертикального видео на горизонтальное
                                    // (и наоборот) окно остаётся в старой форме.
                                    .setAspectRatio(Rational(pipAspectNumerator, pipAspectDenominator))
                                    .build()
                            )
                        } catch (e: Exception) { /* игнорируем */ }
                    }
                    result.success(null)
                }
                "startBackgroundService", "updateBackgroundNotification" -> {
                    val intent = backgroundServiceIntent(call)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(null)
                }
                "stopBackgroundService" -> {
                    val intent = Intent(this, BackgroundPlaybackService::class.java)
                        .setAction(BackgroundPlaybackService.ACTION_STOP)
                    startService(intent)
                    result.success(null)
                }
                "moveToBackground" -> {
                    // Как кнопка «Домой»: приложение уходит на рабочий стол, но не закрывается.
                    moveTaskToBack(true)
                    result.success(null)
                }
                "openFileWithPicker" -> {
                    if (pendingOpenResult != null) {
                        result.error("BUSY", "The file picker is already open", null)
                    } else {
                        pendingOpenResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }
                        try {
                            startActivityForResult(intent, REQUEST_CODE_OPEN_FILE)
                        } catch (e: Exception) {
                            pendingOpenResult = null
                            result.error("NO_PICKER", "Couldn't open the system dialog: ${e.message}", null)
                        }
                    }
                }
                "saveFileWithPicker" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val suggestedName = call.argument<String>("suggestedName") ?: "file"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    if (sourcePath == null || !File(sourcePath).exists()) {
                        result.error("NO_SOURCE", "Source file not found", null)
                    } else if (pendingSaveResult != null) {
                        // Уже есть незавершённое сохранение — не даём запустить второе.
                        result.error("BUSY", "The save dialog is already open", null)
                    } else {
                        pendingSaveResult = result
                        pendingSaveSourcePath = sourcePath
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = mimeType
                            putExtra(Intent.EXTRA_TITLE, suggestedName)
                        }
                        try {
                            startActivityForResult(intent, REQUEST_CODE_SAVE_FILE)
                        } catch (e: Exception) {
                            pendingSaveResult = null
                            pendingSaveSourcePath = null
                            result.error("NO_PICKER", "Couldn't open the system dialog: ${e.message}", null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /// Intent для BackgroundPlaybackService из аргументов вызова Flutter: название,
    /// обложка, играет ли, подписи кнопок и позиция/длительность/скорость (для
    /// ползунка прогресса в уведомлении).
    private fun backgroundServiceIntent(call: MethodCall): Intent {
        currentTitle = call.argument<String>("title") ?: currentTitle
        currentIsPlaying = call.argument<Boolean>("isPlaying") ?: currentIsPlaying
        currentArtPath = call.argument<String>("artPath")
        call.argument<List<String>>("labels")?.let { currentLabels = ArrayList(it) }
        val positionMs = call.argument<Number>("positionMs")?.toLong() ?: 0L
        val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 0L
        val speed = call.argument<Number>("speed")?.toFloat() ?: 1f
        return Intent(this, BackgroundPlaybackService::class.java).apply {
            putExtra(BackgroundPlaybackService.EXTRA_TITLE, currentTitle)
            putExtra(BackgroundPlaybackService.EXTRA_IS_PLAYING, currentIsPlaying)
            putExtra(BackgroundPlaybackService.EXTRA_ART_PATH, currentArtPath)
            putExtra(BackgroundPlaybackService.EXTRA_POSITION_MS, positionMs)
            putExtra(BackgroundPlaybackService.EXTRA_DURATION_MS, durationMs)
            putExtra(BackgroundPlaybackService.EXTRA_SPEED, speed)
            putStringArrayListExtra(BackgroundPlaybackService.EXTRA_LABELS, currentLabels)
        }
    }

    private fun buildPipActions(): ArrayList<RemoteAction> {
        val actions = ArrayList<RemoteAction>()

        val playPauseIcon = if (currentIsPlaying) R.drawable.ic_pip_pause else R.drawable.ic_pip_play
        val playPauseTitle = if (currentIsPlaying) "Pause" else "Play"
        actions.add(RemoteAction(
            Icon.createWithResource(this, playPauseIcon), playPauseTitle, playPauseTitle,
            PendingIntent.getBroadcast(
                this, 1, Intent(ACTION_PLAY_PAUSE_BROADCAST).setPackage(packageName),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
        ))

        if (currentHasNext) {
            actions.add(RemoteAction(
                Icon.createWithResource(this, R.drawable.ic_pip_skip_next), "Next", "Next video",
                PendingIntent.getBroadcast(
                    this, 3, Intent(ACTION_SKIP_NEXT_BROADCAST).setPackage(packageName),
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                )
            ))
        }

        return actions
    }

    private fun updatePipParams(autoEnter: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val builder = PictureInPictureParams.Builder()
                .setAspectRatio(Rational(pipAspectNumerator, pipAspectDenominator))
                .setActions(buildPipActions())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setAutoEnterEnabled(autoEnter)
            }
            setPictureInPictureParams(builder.build())
        } catch (e: Exception) { /* игнорируем */ }
    }

    private fun enterPipNow(aspectNum: Int, aspectDen: Int) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val params = PictureInPictureParams.Builder()
                .setAspectRatio(Rational(aspectNum, aspectDen))
                .setActions(buildPipActions())
                .build()
            enterPictureInPictureMode(params)
        } catch (e: Exception) { /* устройство не поддерживает PiP */ }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Самый ранний и точный сигнал «пользователь сам уходит из приложения»
        // (Домой / недавние). В отличие от жизненного цикла Flutter не срабатывает
        // от шторки уведомлений и диалогов. Нужен, чтобы звук в фоне передался
        // аудиоплееру ДО того, как плагин видео остановит воспроизведение.
        pipChannel?.invokeMethod("userLeaveHint", null)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            if (shouldAutoEnterPip) {
                enterPipNow(pipAspectNumerator, pipAspectDenominator)
            }
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipChannel?.invokeMethod("onPipModeChanged", isInPictureInPictureMode)
    }

    override fun onDestroy() {
        if (receiverRegistered) {
            try { unregisterReceiver(actionReceiver) } catch (e: Exception) { }
            receiverRegistered = false
        }
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_OPEN_FILE) {
            handleOpenFileResult(resultCode, data)
            return
        }
        if (requestCode != REQUEST_CODE_SAVE_FILE) return

        val pendingResult = pendingSaveResult
        val sourcePath = pendingSaveSourcePath
        pendingSaveResult = null
        pendingSaveSourcePath = null

        if (pendingResult == null) return // отменён/дубль — нечего завершать

        val destUri: Uri? = if (resultCode == RESULT_OK) data?.data else null
        if (destUri == null) {
            // Пользователь отменил диалог — это НЕ ошибка, просто отмена.
            pendingResult.success(false)
            return
        }
        if (sourcePath == null) {
            pendingResult.error("NO_SOURCE", "Source file was lost", null)
            return
        }

        try {
            // Потоковое копирование — файл не грузится в память целиком, что
            // важно для больших видео (в отличие от предыдущего подхода
            // через file_picker + bytes, который читал весь файл в RAM).
            // "wt": запись с обрезкой. С режимом по умолчанию часть провайдеров не усекает
            // существующий файл, и после более короткой копии в конце оставался бы мусор
            // от старой — JSON перестал бы читаться.
            contentResolver.openOutputStream(destUri, "wt")?.use { output ->
                FileInputStream(File(sourcePath)).use { input ->
                    input.copyTo(output, bufferSize = 1 shl 16) // 64KB буфер
                }
            } ?: throw Exception("Couldn't open the chosen location for writing")
            // Сверяем размер записанного с исходным (если провайдер его сообщает): облачные
            // и сетевые хранилища иногда «успешно» пишут обрезанный файл.
            val expected = File(sourcePath).length()
            val written = querySize(destUri)
            if (written != null && written > 0 && written != expected) {
                throw Exception("wrote $written bytes of $expected")
            }
            pendingResult.success(true)
        } catch (e: Exception) {
            pendingResult.error("WRITE_FAILED", "Couldn't save the file: ${e.message}", null)
        }
    }

    /// Выбранный пользователем файл копируем в кэш приложения и возвращаем путь
    /// (так Flutter читает его обычным File, без работы с content://).
    private fun handleOpenFileResult(resultCode: Int, data: Intent?) {
        val pending = pendingOpenResult ?: return
        pendingOpenResult = null
        val uri: Uri? = if (resultCode == RESULT_OK) data?.data else null
        if (uri == null) {
            pending.success(null) // отмена — не ошибка
            return
        }
        val dir = File(cacheDir, "imports").apply { mkdirs() }
        val target = File(dir, "picked-file")
        try {
            val tooBig = "The file is too large for a backup"
            // Размер известен заранее — отказываем до копирования, а не после того, как
            // случайно выбранное многогигабайтное видео целиком окажется в кэше.
            val declared = querySize(uri)
            if (declared != null && declared > MAX_PICKED_FILE_BYTES) throw Exception(tooBig)
            contentResolver.openInputStream(uri)?.use { input ->
                target.outputStream().use { output ->
                    // Размер мог быть неизвестен или неверен — считаем фактически скопированное.
                    val buffer = ByteArray(1 shl 16)
                    var total = 0L
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        total += n
                        if (total > MAX_PICKED_FILE_BYTES) throw Exception(tooBig)
                        output.write(buffer, 0, n)
                    }
                }
            } ?: throw Exception("Couldn't open the chosen file")
            pending.success(target.absolutePath)
        } catch (e: Exception) {
            target.delete()
            pending.error("READ_FAILED", e.message ?: e.toString(), null)
        }
    }

    /// Размер файла по content://-адресу или null, если провайдер его не сообщает.
    private fun querySize(uri: Uri): Long? = try {
        contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.SIZE), null, null, null)
            ?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getLong(0).takeIf { it >= 0 } else null }
    } catch (e: Exception) {
        null
    }
}
