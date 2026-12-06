package com.mellow.music.app

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.MediaStore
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
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : FlutterActivity(), MellowPlaybackService.ServiceCallback {

    companion object {
        private const val INSTALLER_CHANNEL = "com.kline.mellow_music/app_installer"
        private const val AUDIO_CHANNEL = "com.kline.mellow_music/android_audio"
        private const val WINDOW_CHANNEL = "com.kline.mellow_music/window"
        private const val FLOATING_LYRIC_CHANNEL = "com.kline.mellow_music/floating_lyric"

        private const val REQ_AUDIO_PERMISSION = 4001
        private const val REQ_NOTIFICATION_PERMISSION = 4002
        private const val REQ_OVERLAY_PERMISSION = 4003
        private const val REQ_PICK_MUSIC_DIRECTORY = 4004

        private const val NATIVE_ISLAND_PREFS = "mellow_native_island_prefs"
        private const val KEY_GLOBAL_ISLAND_ENABLED = "global_island_enabled"
    }

    private var androidAudioChannel: MethodChannel? = null
    private var floatingLyricChannel: MethodChannel? = null
    private var lxJsSandbox: MellowLxJsSandbox? = null
    private var playbackService: MellowPlaybackService? = null
    private var isServiceBound: Boolean = false
    private var isActivityForeground: Boolean = false

    private val mainHandler = Handler(Looper.getMainLooper())
    private val mediaStoreExecutor = Executors.newSingleThreadExecutor()
    private val pendingServiceActions = mutableListOf<(MellowPlaybackService) -> Unit>()

    private var pendingAudioPermResult: MethodChannel.Result? = null
    private var pendingNotificationPermResult: MethodChannel.Result? = null
    private var pendingOverlayPermResult: MethodChannel.Result? = null
    private var pendingPickDirResult: MethodChannel.Result? = null

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val localBinder = binder as? MellowPlaybackService.LocalBinder ?: return
            val service = localBinder.getService()
            isServiceBound = true
            playbackService = service
            service.setCallback(this@MainActivity)
            service.setAppInForeground(isActivityForeground)

            val actions = pendingServiceActions.toList()
            pendingServiceActions.clear()
            for (action in actions) {
                action(service)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            playbackService?.clearCallback(this@MainActivity)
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

    override fun onStart() {
        super.onStart()
        isActivityForeground = true
        (playbackService ?: MellowPlaybackService.activeInstance)?.setAppInForeground(true)
    }

    override fun onResume() {
        super.onResume()
        isActivityForeground = true
        (playbackService ?: MellowPlaybackService.activeInstance)?.setAppInForeground(true)
    }

    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) {
            isActivityForeground = false
            (playbackService ?: MellowPlaybackService.activeInstance)?.setAppInForeground(false)
        }
    }

    override fun onDestroy() {
        if (!isChangingConfigurations) {
            isActivityForeground = false
            playbackService?.setAppInForeground(false)
        }
        pendingAudioPermResult = null
        pendingNotificationPermResult = null
        pendingOverlayPermResult = null
        pendingPickDirResult = null
        pendingServiceActions.clear()
        mediaStoreExecutor.shutdownNow()
        lxJsSandbox?.disposeAll()
        lxJsSandbox = null
        playbackService?.clearCallback(this@MainActivity)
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
        setupFloatingLyricChannel(messenger)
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
                "queryMediaStoreAudio" -> {
                    mediaStoreExecutor.execute {
                        val tracks = queryMediaStoreAudioList()
                        mainHandler.post {
                            result.success(tracks)
                        }
                    }
                }
                "pickMusicDirectory" -> {
                    handlePickMusicDirectory(result)
                }
                "openUrl" -> {
                    val rawUrl = call.argument<String>("url")?.trim() ?: ""
                    if (rawUrl.isEmpty()) {
                        result.error("INVALID_URL", "URL cannot be empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(rawUrl)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun setupFloatingLyricChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        floatingLyricChannel = MethodChannel(messenger, FLOATING_LYRIC_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "canDrawOverlays" -> {
                        result.success(checkOverlayPermission())
                    }
                    "requestOverlayPermission" -> {
                        handleRequestOverlayPermission(result)
                    }
                    "setVisible" -> {
                        val visible = call.argument<Boolean>("visible") ?: false
                        if (visible && !checkOverlayPermission()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        withPlaybackService { it.setFloatingLyricVisible(visible) }
                        result.success(true)
                    }
                    "show" -> {
                        if (!checkOverlayPermission()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        withPlaybackService { it.setFloatingLyricVisible(true) }
                        result.success(true)
                    }
                    "hide" -> {
                        withPlaybackService { it.setFloatingLyricVisible(false) }
                        result.success(true)
                    }
                    "setClickThrough" -> {
                        val clickThrough = call.argument<Boolean>("clickThrough") ?: false
                        withPlaybackService { it.setFloatingLyricClickThrough(clickThrough) }
                        result.success(true)
                    }
                    "isClickThrough" -> {
                        val svc = playbackService ?: MellowPlaybackService.activeInstance
                        result.success(svc?.isFloatingLyricClickThrough() ?: false)
                    }
                    "setAlwaysOnTop" -> {
                        result.success(false)
                    }
                    "isAlwaysOnTop" -> {
                        result.success(false)
                    }
                    "setFontSize" -> {
                        val fontSize = call.argument<Number>("fontSize")?.toFloat()
                        val level = call.argument<String>("level")
                        withPlaybackService { it.setFloatingLyricFontSize(fontSize, level) }
                        result.success(true)
                    }
                    "setPosition" -> {
                        val x = call.argument<Number>("x")?.toDouble()
                        val y = call.argument<Number>("y")?.toDouble()
                        if (x != null && y != null) {
                            withPlaybackService { it.setFloatingLyricPosition(x, y) }
                        }
                        result.success(true)
                    }
                    "updateLyric" -> {
                        val currentLine = call.argument<String>("currentLine")
                            ?: call.argument<String>("lyric")
                            ?: ""
                        val nextLine = call.argument<String>("nextLine") ?: ""
                        val lockscreenEnabled = call.argument<Boolean>("lockscreenEnabled")
                            ?: call.argument<Boolean>("enabled")
                        val title = call.argument<String>("title")
                        val artist = call.argument<String>("artist")
                        withPlaybackService {
                            it.updateFloatingLyric(
                                currentLine = currentLine,
                                nextLine = nextLine,
                                titleOverride = title,
                                artistOverride = artist
                            )
                            if (lockscreenEnabled != null) {
                                it.setLockscreenLyricEnabled(lockscreenEnabled)
                            }
                        }
                        result.success(true)
                    }
                    "setLockscreenLyricEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        withPlaybackService { it.setLockscreenLyricEnabled(enabled) }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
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
                        val nextLyric = if (call.hasArgument("nextLyric")) {
                            call.argument<String>("nextLyric")
                        } else {
                            null
                        }
                        val lockscreenEnabled = call.argument<Boolean>("lockscreenEnabled")
                            ?: call.argument<Boolean>("enabled")
                        withPlaybackService {
                            it.updateLyricLine(
                                lyric = lyric,
                                nextLyric = nextLyric,
                                lockscreenEnabled = lockscreenEnabled
                            )
                        }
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
                    "getGlobalIslandInfo" -> {
                        val svc = playbackService ?: MellowPlaybackService.activeInstance
                        val prefs = getSharedPreferences(NATIVE_ISLAND_PREFS, Context.MODE_PRIVATE)
                        val enabled = svc?.isGlobalIslandEnabled()
                            ?: prefs.getBoolean(KEY_GLOBAL_ISLAND_ENABLED, false)
                        val visible = svc?.isGlobalIslandVisible() ?: false
                        result.success(
                            mapOf(
                                "manufacturer" to (Build.MANUFACTURER ?: ""),
                                "brand" to (Build.BRAND ?: ""),
                                "isVivoFamily" to isVivoOrIqooDevice(),
                                "canDrawOverlays" to checkOverlayPermission(),
                                "enabled" to enabled,
                                "visible" to visible
                            )
                        )
                    }
                    "canDrawOverlays" -> {
                        result.success(checkOverlayPermission())
                    }
                    "requestOverlayPermission" -> {
                        handleRequestOverlayPermission(result)
                    }
                    "setGlobalIslandEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        if (enabled && !checkOverlayPermission()) {
                            result.success(false)
                        } else {
                            getSharedPreferences(NATIVE_ISLAND_PREFS, Context.MODE_PRIVATE)
                                .edit()
                                .putBoolean(KEY_GLOBAL_ISLAND_ENABLED, enabled)
                                .apply()
                            withPlaybackService { it.setGlobalIslandEnabled(enabled) }
                            result.success(true)
                        }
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

    private fun checkOverlayPermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Settings.canDrawOverlays(this)
        } else {
            true
        }
    }

    @Suppress("DEPRECATION")
    private fun handleRequestOverlayPermission(result: MethodChannel.Result) {
        if (checkOverlayPermission()) {
            result.success(true)
            return
        }
        pendingOverlayPermResult?.success(false)
        pendingOverlayPermResult = result
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                Uri.parse("package:$packageName")
            )
            startActivityForResult(intent, REQ_OVERLAY_PERMISSION)
        } catch (_: Throwable) {
            pendingOverlayPermResult = null
            result.success(false)
        }
    }

    @Suppress("DEPRECATION")
    private fun handlePickMusicDirectory(result: MethodChannel.Result) {
        pendingPickDirResult?.success(null)
        pendingPickDirResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                )
            }
            startActivityForResult(intent, REQ_PICK_MUSIC_DIRECTORY)
        } catch (e: Throwable) {
            pendingPickDirResult = null
            result.error("PICK_DIR_ERROR", e.message ?: "无法调起目录选择器", null)
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQ_OVERLAY_PERMISSION -> {
                val res = pendingOverlayPermResult
                pendingOverlayPermResult = null
                val granted = checkOverlayPermission()
                (playbackService ?: MellowPlaybackService.activeInstance)?.syncGlobalIslandVisibility()
                res?.success(granted)
            }
            REQ_PICK_MUSIC_DIRECTORY -> {
                val res = pendingPickDirResult
                pendingPickDirResult = null
                val treeUri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (treeUri == null) {
                    res?.success(null)
                    return
                }
                try {
                    contentResolver.takePersistableUriPermission(
                        treeUri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                } catch (_: Throwable) {}
                res?.success(resolveTreeUriToRealPath(treeUri))
            }
        }
    }

    private fun resolveTreeUriToRealPath(treeUri: Uri): String? {
        try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri) ?: return null
            if (docId.startsWith("raw:")) {
                return docId.removePrefix("raw:")
            }
            val split = docId.split(":", limit = 2)
            val volume = split[0]
            val relPath = if (split.size > 1) split[1].trimStart('/') else ""
            if (volume.equals("primary", ignoreCase = true)) {
                val root = Environment.getExternalStorageDirectory().absolutePath
                return if (relPath.isEmpty()) root else "$root/$relPath"
            }
            if (volume.equals("home", ignoreCase = true)) {
                val docs = Environment.getExternalStoragePublicDirectory(
                    Environment.DIRECTORY_DOCUMENTS
                ).absolutePath
                return if (relPath.isEmpty()) docs else "$docs/$relPath"
            }
            val directCandidate = if (relPath.isEmpty()) "/storage/$volume" else "/storage/$volume/$relPath"
            if (File(directCandidate).exists()) {
                return directCandidate
            }
            for (dir in getExternalFilesDirs(null)) {
                val path = dir?.absolutePath ?: continue
                if (path.startsWith("/storage/$volume")) {
                    return directCandidate
                }
            }
        } catch (_: Throwable) {}
        return null
    }

    private fun queryMediaStoreAudioList(): List<Map<String, Any>> {
        if (!checkAudioPermissionGranted()) {
            return emptyList()
        }
        val items = mutableListOf<Map<String, Any>>()
        val projectionList = mutableListOf(
            MediaStore.Audio.Media.DATA,
            MediaStore.Audio.Media.TITLE,
            MediaStore.Audio.Media.ARTIST,
            MediaStore.Audio.Media.ALBUM,
            MediaStore.Audio.Media.DURATION,
            MediaStore.Audio.Media.SIZE
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            projectionList.add(MediaStore.Audio.Media.RELATIVE_PATH)
            projectionList.add(MediaStore.Audio.Media.DISPLAY_NAME)
        }

        try {
            contentResolver.query(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                projectionList.toTypedArray(),
                null,
                null,
                "${MediaStore.Audio.Media.DATE_ADDED} DESC"
            )?.use { cursor ->
                val dataCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATA)
                val titleCol = cursor.getColumnIndex(MediaStore.Audio.Media.TITLE)
                val artistCol = cursor.getColumnIndex(MediaStore.Audio.Media.ARTIST)
                val albumCol = cursor.getColumnIndex(MediaStore.Audio.Media.ALBUM)
                val durationCol = cursor.getColumnIndex(MediaStore.Audio.Media.DURATION)
                val sizeCol = cursor.getColumnIndex(MediaStore.Audio.Media.SIZE)
                val relPathCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    cursor.getColumnIndex(MediaStore.Audio.Media.RELATIVE_PATH)
                } else {
                    -1
                }
                val displayNameCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    cursor.getColumnIndex(MediaStore.Audio.Media.DISPLAY_NAME)
                } else {
                    -1
                }

                while (cursor.moveToNext()) {
                    var path = if (dataCol >= 0) cursor.getString(dataCol) ?: "" else ""
                    if (path.isBlank() && relPathCol >= 0 && displayNameCol >= 0) {
                        val rel = cursor.getString(relPathCol) ?: ""
                        val name = cursor.getString(displayNameCol) ?: ""
                        if (name.isNotBlank()) {
                            val base = Environment.getExternalStorageDirectory().absolutePath
                            val cleanRel = rel.trimStart('/')
                            path = if (cleanRel.isEmpty()) "$base/$name" else "$base/$cleanRel$name"
                        }
                    }
                    if (path.isBlank()) continue

                    val rawTitle = if (titleCol >= 0) cursor.getString(titleCol) ?: "" else ""
                    val rawArtist = if (artistCol >= 0) cursor.getString(artistCol) ?: "" else ""
                    val rawAlbum = if (albumCol >= 0) cursor.getString(albumCol) ?: "" else ""
                    val durationMs = if (durationCol >= 0) cursor.getLong(durationCol).coerceAtLeast(0L) else 0L
                    val sizeBytes = if (sizeCol >= 0) cursor.getLong(sizeCol).coerceAtLeast(0L) else 0L

                    val artist = if (rawArtist == "<unknown>") "" else rawArtist.trim()
                    val album = if (rawAlbum == "<unknown>") "" else rawAlbum.trim()
                    val title = rawTitle.trim().ifEmpty { File(path).nameWithoutExtension }

                    items.add(
                        mapOf(
                            "path" to path,
                            "title" to title,
                            "artist" to artist,
                            "album" to album,
                            "durationMs" to durationMs,
                            "sizeBytes" to sizeBytes
                        )
                    )
                }
            }
        } catch (_: Throwable) {
            return emptyList()
        }
        return items
    }

    private fun isVivoOrIqooDevice(): Boolean {
        val manufacturer = Build.MANUFACTURER?.lowercase(Locale.ROOT) ?: ""
        val brand = Build.BRAND?.lowercase(Locale.ROOT) ?: ""
        if (manufacturer.contains("vivo") || manufacturer.contains("iqoo") ||
            brand.contains("vivo") || brand.contains("iqoo")
        ) {
            return true
        }
        return !readSystemProperty("ro.vivo.os.version").isNullOrBlank()
    }

    @Suppress("PrivateApi")
    private fun readSystemProperty(key: String): String? {
        return try {
            val spClass = Class.forName("android.os.SystemProperties")
            val getMethod = spClass.getMethod("get", String::class.java, String::class.java)
            (getMethod.invoke(null, key, "") as? String)?.trim()?.takeIf { it.isNotEmpty() }
        } catch (_: Throwable) {
            null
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

    override fun onFloatingLyricPositionChanged(x: Double, y: Double) {
        runOnUiThread {
            floatingLyricChannel?.invokeMethod(
                "onPositionChanged",
                mapOf("x" to x, "y" to y)
            )
        }
    }

    override fun onFloatingLyricClickThroughChanged(clickThrough: Boolean) {
        runOnUiThread {
            floatingLyricChannel?.invokeMethod(
                "onClickThroughChanged",
                mapOf("clickThrough" to clickThrough)
            )
        }
    }

    override fun onFloatingLyricAction(action: String) {
        runOnUiThread {
            floatingLyricChannel?.invokeMethod(
                "onOverlayAction",
                mapOf("action" to action)
            )
        }
    }
}
