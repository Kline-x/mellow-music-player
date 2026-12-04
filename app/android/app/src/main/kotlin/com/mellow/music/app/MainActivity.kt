package com.mellow.music.app

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity(), MellowPlaybackService.ServiceCallback {

    companion object {
        private const val INSTALLER_CHANNEL = "com.kline.mellow_music/app_installer"
        private const val AUDIO_CHANNEL = "com.kline.mellow_music/android_audio"
        private const val WINDOW_CHANNEL = "com.kline.mellow_music/window"

        private const val REQ_AUDIO_PERMISSION = 4001
        private const val REQ_NOTIFICATION_PERMISSION = 4002
    }

    private var androidAudioChannel: MethodChannel? = null
    private var lxJsSandbox: MellowLxJsSandbox? = null
    private var playbackService: MellowPlaybackService? = null
    private var isServiceBound: Boolean = false

    private val pendingServiceActions = mutableListOf<(MellowPlaybackService) -> Unit>()

    private var pendingAudioPermResult: MethodChannel.Result? = null
    private var pendingNotificationPermResult: MethodChannel.Result? = null

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val localBinder = binder as? MellowPlaybackService.LocalBinder ?: return
            val service = localBinder.getService()
            isServiceBound = true
            playbackService = service
            service.setCallback(this@MainActivity)

            val actions = pendingServiceActions.toList()
            pendingServiceActions.clear()
            for (action in actions) {
                action(service)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            playbackService?.setCallback(null)
            playbackService = null
            isServiceBound = false
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Android 15 (API 35) 沉浸式透明系统栏与导航栏边缘融合
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
        }
        bindPlaybackServiceIfNeeded()
    }

    override fun onDestroy() {
        pendingAudioPermResult = null
        pendingNotificationPermResult = null
        pendingServiceActions.clear()
        lxJsSandbox?.disposeAll()
        lxJsSandbox = null
        playbackService?.setCallback(null)
        if (isServiceBound) {
            try {
                unbindService(serviceConnection)
            } catch (_: Throwable) {}
            isServiceBound = false
        }
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        setupInstallerChannel(messenger)
        setupWindowChannel(messenger)
        setupAndroidAudioChannel(messenger)
        lxJsSandbox?.disposeAll()
        lxJsSandbox = MellowLxJsSandbox(applicationContext, messenger)
    }

    private fun setupInstallerChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, INSTALLER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppVersion" -> {
                    try {
                        val pInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getPackageInfo(packageName, 0)
                        }

                        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            pInfo.longVersionCode
                        } else {
                            @Suppress("DEPRECATION")
                            pInfo.versionCode.toLong()
                        }

                        val data = mapOf(
                            "versionName" to (pInfo.versionName ?: "1.0.0"),
                            "versionCode" to versionCode
                        )
                        result.success(data)
                    } catch (e: Exception) {
                        result.error("VERSION_ERROR", e.message, null)
                    }
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath.isNullOrBlank()) {
                        result.error("INVALID_PATH", "APK file path cannot be empty", null)
                        return@setMethodCallHandler
                    }

                    val apkFile = File(filePath)
                    if (!apkFile.exists()) {
                        result.error("FILE_NOT_FOUND", "APK file does not exist at $filePath", null)
                        return@setMethodCallHandler
                    }

                    // 前置校验未知来源安装权限（Android 8.0+）
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !packageManager.canRequestPackageInstalls()
                    ) {
                        try {
                            val permIntent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            ).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(permIntent)
                        } catch (_: Throwable) {}
                        result.error(
                            "INSTALL_PERMISSION_REQUIRED",
                            "请先在系统设置中开启“允许安装未知应用”权限后重试安装",
                            null
                        )
                        return@setMethodCallHandler
                    }

                    try {
                        val apkUri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            apkFile
                        )

                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(apkUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }

                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_ERROR", "Failed to launch installer: ${e.message}", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun setupWindowChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, WINDOW_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "moveTaskToBack" -> {
                    result.success(moveTaskToBack(true))
                }
                "firstFrameReady", "setTheme" -> {
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun setupAndroidAudioChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        androidAudioChannel = MethodChannel(messenger, AUDIO_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> {
                        result.success(true)
                    }
                    "play" -> {
                        val url = call.argument<String>("url") ?: ""
                        if (url.isBlank()) {
                            result.error("INVALID_ARGS", "url cannot be empty", null)
                            return@setMethodCallHandler
                        }
                        val rawHeaders = call.argument<Map<*, *>>("headers")
                        val headers = rawHeaders?.entries?.mapNotNull { (k, v) ->
                            val key = k?.toString()?.trim()
                            val value = v?.toString()
                            if (!key.isNullOrEmpty() && value != null) key to value else null
                        }?.toMap()
                        ensureServiceStartedForPlayback()
                        withPlaybackService { it.play(url, headers) }
                        result.success(true)
                    }
                    "pause" -> {
                        withPlaybackService { it.pause() }
                        result.success(true)
                    }
                    "resume" -> {
                        ensureServiceStartedForPlayback()
                        withPlaybackService { it.resume() }
                        result.success(true)
                    }
                    "stop" -> {
                        withPlaybackService { it.stop() }
                        result.success(true)
                    }
                    "seek" -> {
                        val posMs = (call.argument<Number>("positionMs")?.toLong()) ?: 0L
                        withPlaybackService { it.seek(posMs) }
                        result.success(true)
                    }
                    "setVolume" -> {
                        val vol = call.argument<Number>("volume")?.toDouble() ?: 1.0
                        withPlaybackService { it.setVolume(vol) }
                        result.success(true)
                    }
                    "applyAudioEffects" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        val rawBands = call.argument<List<*>>("bandGainsDb")
                        val bands = rawBands?.mapNotNull { (it as? Number)?.toDouble() }
                            ?: List(10) { 0.0 }
                        val bassBoost = call.argument<Number>("bassBoost")?.toDouble() ?: 0.0
                        val spatializer = call.argument<Number>("spatializer")?.toDouble() ?: 0.0
                        withPlaybackService {
                            it.applyAudioEffects(enabled, bands, bassBoost, spatializer)
                        }
                        result.success(true)
                    }
                    "updateNowPlaying" -> {
                        val trackId = call.argument<String>("trackId") ?: ""
                        val title = call.argument<String>("title") ?: ""
                        val artist = call.argument<String>("artist") ?: ""
                        val album = call.argument<String>("album") ?: ""
                        val coverUrl = call.argument<String>("coverUrl") ?: ""
                        val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 0L
                        val positionMs = call.argument<Number>("positionMs")?.toLong() ?: 0L
                        val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                        if (isPlaying) {
                            ensureServiceStartedForPlayback()
                        }
                        withPlaybackService {
                            it.updateNowPlaying(
                                trackId = trackId,
                                title = title,
                                artist = artist,
                                album = album,
                                coverUrl = coverUrl,
                                durationMs = durationMs,
                                positionMs = positionMs,
                                isPlaying = isPlaying
                            )
                        }
                        result.success(true)
                    }
                    "updateLyricLine" -> {
                        val lyric = call.argument<String>("lyric") ?: ""
                        withPlaybackService { it.updateLyricLine(lyric) }
                        result.success(true)
                    }
                    "clearNowPlaying" -> {
                        withPlaybackService { it.clearNowPlaying() }
                        result.success(true)
                    }
                    "moveTaskToBack" -> {
                        result.success(moveTaskToBack(true))
                    }
                    "hasAudioPermission" -> {
                        result.success(checkAudioPermissionGranted())
                    }
                    "requestAudioPermission" -> {
                        handleRequestAudioPermission(result)
                    }
                    "hasNotificationPermission" -> {
                        result.success(checkNotificationPermissionGranted())
                    }
                    "requestNotificationPermission" -> {
                        handleRequestNotificationPermission(result)
                    }
                    "openNotificationSettings" -> {
                        result.success(openAppNotificationSettings())
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun bindPlaybackServiceIfNeeded() {
        if (isServiceBound) return
        val intent = Intent(this, MellowPlaybackService::class.java)
        isServiceBound = bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
    }

    private fun ensureServiceStartedForPlayback() {
        val intent = Intent(this, MellowPlaybackService::class.java)
        try {
            startService(intent)
        } catch (_: Throwable) {}
        bindPlaybackServiceIfNeeded()
    }

    private fun withPlaybackService(block: (MellowPlaybackService) -> Unit) {
        val svc = playbackService ?: MellowPlaybackService.activeInstance
        if (svc != null) {
            playbackService = svc
            svc.setCallback(this)
            block(svc)
        } else {
            pendingServiceActions.add(block)
            bindPlaybackServiceIfNeeded()
        }
    }

    private fun audioPermissionName(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
    }

    private fun checkAudioPermissionGranted(): Boolean {
        return ContextCompat.checkSelfPermission(
            this,
            audioPermissionName()
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun handleRequestAudioPermission(result: MethodChannel.Result) {
        if (checkAudioPermissionGranted()) {
            result.success(true)
            return
        }
        pendingAudioPermResult?.success(false)
        pendingAudioPermResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(audioPermissionName()),
            REQ_AUDIO_PERMISSION
        )
    }

    private fun checkNotificationPermissionGranted(): Boolean {
        val systemEnabled = NotificationManagerCompat.from(this).areNotificationsEnabled()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val permGranted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            return permGranted && systemEnabled
        }
        return systemEnabled
    }

    private fun handleRequestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(checkNotificationPermissionGranted())
            return
        }
        if (ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(checkNotificationPermissionGranted())
            return
        }
        pendingNotificationPermResult?.success(false)
        pendingNotificationPermResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_NOTIFICATION_PERMISSION
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        when (requestCode) {
            REQ_AUDIO_PERMISSION -> {
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                val res = pendingAudioPermResult
                pendingAudioPermResult = null
                res?.success(granted)
            }
            REQ_NOTIFICATION_PERMISSION -> {
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED &&
                    NotificationManagerCompat.from(this).areNotificationsEnabled()
                val res = pendingNotificationPermResult
                pendingNotificationPermResult = null
                res?.success(granted)
            }
        }
    }

    private fun openAppNotificationSettings(): Boolean {
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                }
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                }
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    // =========================================================================
    // MellowPlaybackService.ServiceCallback -> Dart MethodChannel 回调
    // =========================================================================

    override fun onPositionChanged(positionMs: Long) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onPositionChanged",
                mapOf("positionMs" to positionMs)
            )
        }
    }

    override fun onDurationChanged(durationMs: Long) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onDurationChanged",
                mapOf("durationMs" to durationMs)
            )
        }
    }

    override fun onPlayingChanged(isPlaying: Boolean) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onPlayingChanged",
                mapOf("isPlaying" to isPlaying)
            )
        }
    }

    override fun onPlayerComplete() {
        runOnUiThread {
            androidAudioChannel?.invokeMethod("onPlayerComplete", null)
        }
    }

    override fun onMediaButton(action: String) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onMediaButton",
                mapOf("action" to action)
            )
        }
    }

    override fun onSeekTo(positionMs: Long) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onSeekTo",
                mapOf("positionMs" to positionMs)
            )
        }
    }

    override fun onPlaybackError(code: String, message: String) {
        runOnUiThread {
            androidAudioChannel?.invokeMethod(
                "onPlaybackError",
                mapOf("code" to code, "message" to message)
            )
        }
    }
}
