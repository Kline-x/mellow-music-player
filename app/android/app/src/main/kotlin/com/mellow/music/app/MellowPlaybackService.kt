package com.mellow.music.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.MediaPlayer
import android.media.browse.MediaBrowser
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.service.media.MediaBrowserService
import android.util.LruCache
import android.view.KeyEvent
import androidx.core.app.ServiceCompat
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.lang.ref.WeakReference
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Android 原生音频播放、32-bit 浮点实时 PCM DSP 与系统超级岛/原子岛前台服务
 *
 * 核心架构与合规准则：
 * 1. 彻底移除所有 android.media.audiofx.*（DynamicsProcessing/Equalizer/BassBoost/Virtualizer），
 *    确保任何 sessionId 上第三方 AudioEffect 数量恒为 0，100% 走系统 AudioFlinger MIXER 标准通路，
 *    天然服从系统媒体音量与静音按键，完整保护小米 MiSound 外放调教；
 * 2. 主引擎采用纯原生 SDK MellowAndroidPcmEngine（MediaExtractor + MediaCodec + 标准 MIXER AudioTrack）
 *    并内联 MellowBiquadDsp 双精度浮点实时声学处理链；
 * 3. 若特殊音频流在主引擎打开或未产出有效音频前出错，自动无缝退回至零 AudioEffect 的纯净 MediaPlayer；
 * 4. 严格管理切歌初态 0L 进度与每 1200ms / 时长变更 MediaSession 同步，根治系统通知栏/超级岛进度满格问题。
 */
class MellowPlaybackService : MediaBrowserService() {

    interface ServiceCallback {
        fun onPositionChanged(positionMs: Long)
        fun onDurationChanged(durationMs: Long)
        fun onPlayingChanged(isPlaying: Boolean)
        fun onPlayerComplete()
        fun onMediaButton(action: String)
        fun onSeekTo(positionMs: Long)
        fun onPlaybackError(code: String, message: String)
        fun onFloatingLyricPositionChanged(x: Double, y: Double)
        fun onFloatingLyricClickThroughChanged(clickThrough: Boolean)
        fun onFloatingLyricAction(action: String)
    }

    inner class LocalBinder : Binder() {
        fun getService(): MellowPlaybackService = this@MellowPlaybackService
    }

    companion object {
        const val CHANNEL_ID = "mellow_playback_channel"
        const val NOTIFICATION_ID = 0x4D4C57

        const val ACTION_PREV = "com.mellow.music.app.action.PREV"
        const val ACTION_PLAY_PAUSE = "com.mellow.music.app.action.PLAY_PAUSE"
        const val ACTION_NEXT = "com.mellow.music.app.action.NEXT"
        const val ACTION_STOP = "com.mellow.music.app.action.STOP"
        const val ACTION_UNLOCK_LYRIC = "com.mellow.music.app.action.UNLOCK_LYRIC"
        const val EXTRA_STARTED_FOREGROUND = "com.mellow.music.app.extra.STARTED_FOREGROUND"

        // 国产系统状态栏歌词兼容标志
        private const val FLAG_ALWAYS_SHOW_TICKER = 0x01000000
        private const val FLAG_ONLY_UPDATE_TICKER = 0x02000000

        private const val PROGRESS_INTERVAL_MS = 200L
        private const val MEDIA_SESSION_SYNC_INTERVAL_MS = 1200L
        private const val COVER_SIZE_PX = 512
        private const val COVER_CACHE_MAX_KB = 8 * 1024
        private const val WAKE_LOCK_TIMEOUT_MS = 30 * 60 * 1000L
        private const val WAKE_LOCK_RENEW_INTERVAL_MS = 60 * 1000L

        private const val DESKTOP_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"
        private const val NATIVE_ISLAND_PREFS = "mellow_native_island_prefs"
        private const val KEY_GLOBAL_ISLAND_ENABLED = "global_island_enabled"
        private const val ACTION_VIVO_MUSIC_WIDGET_SERVICE = "com.vivo.musicwidgetmix.support.service"

        @Volatile
        var activeInstance: MellowPlaybackService? = null
            private set
    }

    private val binder = LocalBinder()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val coverExecutor: ExecutorService = Executors.newFixedThreadPool(2)
    private val coverCache = object : LruCache<String, Bitmap>(COVER_CACHE_MAX_KB) {
        override fun sizeOf(key: String, value: Bitmap): Int {
            return max(1, value.allocationByteCount / 1024)
        }
    }

    private var callbackRef: WeakReference<ServiceCallback>? = null

    private lateinit var notificationManager: NotificationManager
    private lateinit var audioManager: AudioManager
    private lateinit var mediaSession: MediaSession
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var lastWakeLockRenewElapsedMs: Long = 0L
    private var audioDeviceCallback: AudioDeviceCallback? = null

    // 原生浮点 PCM 引擎（每实例隔离 DSP）与零 AudioEffect 回退 MediaPlayer
    private var activeDsp: MellowBiquadDsp? = null
    private var pcmEngine: MellowAndroidPcmEngine? = null
    private var fallbackMediaPlayer: MediaPlayer? = null
    private var usingFallbackPlayer: Boolean = false
    private var currentPlayUrl: String = ""
    private var currentPlayHeaders: Map<String, String>? = null

    private var isPrepared: Boolean = false
    private var isPreparing: Boolean = false
    private var wantToPlay: Boolean = false
    private var isForegroundActive: Boolean = false
    private var playSessionToken: Long = 0L
    private var pendingSeekMs: Long? = null
    private var hasSeekedInCurrentSession: Boolean = false
    private var currentVolume: Float = 0.85f
    private var isAudioDucked: Boolean = false

    // 音频焦点状态
    private var audioFocusRequest: AudioFocusRequest? = null
    private var hasAudioFocus: Boolean = false
    private var pausedByFocusLoss: Boolean = false
    private var isBecomingNoisyRegistered: Boolean = false

    // 实时 DSP 音效当前状态（由 MellowBiquadDsp 统一接管，零系统 AudioEffect）
    private var fxEnabled: Boolean = true
    private var fxBandGainsDb: FloatArray = FloatArray(10) { 0f }
    private var fxBassBoost: Float = 0f
    private var fxSpatializer: Float = 0f

    // 当前系统媒体元数据状态与 MediaSession 同步追踪
    private var currentTrackId: String = ""
    private var currentTitle: String = "润音 Mellow Music"
    private var currentArtist: String = "正在准备播放"
    private var currentAlbum: String = ""
    private var currentCoverUrl: String = ""
    private var currentCoverBitmap: Bitmap? = null
    private var defaultCoverBitmap: Bitmap? = null
    private var lastKnownBluetoothConnected: Boolean? = null
    private var currentDurationMs: Long = 0L
    private var currentPositionMs: Long = 0L
    private var currentIsPlaying: Boolean = false
    private var lastLyricLine: String = ""
    private var lastFloatingLyricLine: String = ""
    private var lastNextLyricLine: String = ""
    private var lockscreenLyricEnabled: Boolean = false
    private var hasActiveNowPlaying: Boolean = false
    private lateinit var floatingLyricOverlay: MellowFloatingLyricOverlay
    private lateinit var globalIslandOverlay: MellowGlobalIslandOverlay
    private var isGlobalIslandEnabled: Boolean = false
    private var isAppInForeground: Boolean = false
    private var lastSyncedVivoLyric: String? = null

    private var sessionPlayStartElapsedMs: Long = 0L
    private var lastMediaSessionSyncElapsedMs: Long = 0L
    private var lastSyncedSessionPositionMs: Long = -1L
    private var lastSyncedSessionDurationMs: Long = -1L

    private val pcmEngineListener = object : MellowAndroidPcmEngine.EngineListener {
        override fun onPrepared(sessionToken: Long, durationMs: Long) {
            mainHandler.post {
                if (sessionToken != playSessionToken || usingFallbackPlayer) return@post
                handlePcmEnginePrepared(durationMs)
            }
        }

        override fun onDurationChanged(sessionToken: Long, durationMs: Long) {
            mainHandler.post {
                if (sessionToken != playSessionToken || usingFallbackPlayer) return@post
                if (durationMs > 0L && durationMs != currentDurationMs) {
                    currentDurationMs = durationMs
                    callbackRef?.get()?.onDurationChanged(durationMs)
                    if (hasActiveNowPlaying) {
                        updateMetadata()
                        updatePlaybackState()
                    }
                    if (::globalIslandOverlay.isInitialized && globalIslandOverlay.isVisible) {
                        globalIslandOverlay.updateProgress(resolveCurrentPositionMs(), durationMs)
                    }
                }
            }
        }

        override fun onCompletion(sessionToken: Long) {
            mainHandler.post {
                if (sessionToken != playSessionToken || usingFallbackPlayer || isPreparing) return@post
                handleTrackPlaybackCompleted()
            }
        }

        override fun onFallbackRequired(sessionToken: Long, reason: String) {
            mainHandler.post {
                if (sessionToken != playSessionToken || usingFallbackPlayer) return@post
                val url = currentPlayUrl
                if (url.isBlank()) {
                    handleTerminalPlaybackFailure("EMPTY_URL", "音频播放地址为空")
                    return@post
                }
                startFallbackMediaPlayer(url, sessionToken)
            }
        }

        override fun onError(sessionToken: Long, code: String, message: String) {
            mainHandler.post {
                if (sessionToken != playSessionToken || usingFallbackPlayer) return@post
                handleTerminalPlaybackFailure(code, message)
            }
        }
    }

    private val becomingNoisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                if (isActuallyPlaying()) {
                    pause()
                    notifyMediaButton("pause")
                }
            }
        }
    }

    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        when (focusChange) {
            AudioManager.AUDIOFOCUS_LOSS -> {
                hasAudioFocus = false
                pausedByFocusLoss = false
                isAudioDucked = false
                if (isActuallyPlaying() || wantToPlay) {
                    pause()
                    notifyMediaButton("pause")
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                if (isActuallyPlaying() || wantToPlay) {
                    pausedByFocusLoss = true
                    pause()
                    notifyMediaButton("pause")
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                isAudioDucked = true
                setActiveOutputVolume(effectiveOutputVolume())
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                hasAudioFocus = true
                isAudioDucked = false
                setActiveOutputVolume(effectiveOutputVolume())
                if (pausedByFocusLoss) {
                    pausedByFocusLoss = false
                    resume()
                    notifyMediaButton("play")
                }
            }
        }
    }

    private val progressRunnable = object : Runnable {
        override fun run() {
            if (!isPrepared || !currentIsPlaying) return

            val now = SystemClock.elapsedRealtime()
            if (now - lastWakeLockRenewElapsedMs >= WAKE_LOCK_RENEW_INTERVAL_MS) {
                acquireWakeLock()
            }
            var pos = 0L
            var dur = currentDurationMs

            if (!usingFallbackPlayer) {
                val engine = pcmEngine ?: return
                pos = engine.getPositionMs().coerceAtLeast(0L)
                val engineDur = engine.getDurationMs()
                if (engineDur > 0L) {
                    dur = engineDur
                }
            } else {
                val mp = fallbackMediaPlayer ?: return
                try {
                    if (!mp.isPlaying) return
                    val rawPos = mp.currentPosition.toLong().coerceAtLeast(0L)
                    val rawDur = mp.duration.toLong().coerceAtLeast(0L)
                    if (rawDur > 0L) {
                        dur = rawDur
                    }
                    // 防御 NuPlayer 起播首帧无 Seek 时错报满格进度
                    val sinceStartMs = now - sessionPlayStartElapsedMs
                    pos = if (!hasSeekedInCurrentSession &&
                        sinceStartMs < 1500L &&
                        dur > 2000L &&
                        rawPos >= dur - 1000L
                    ) {
                        0L
                    } else {
                        rawPos
                    }
                } catch (_: Throwable) {
                    return
                }
            }

            if (dur > 0L && pos > dur) {
                pos = dur
            }

            val durationChanged = (dur > 0L && dur != currentDurationMs)
            if (durationChanged) {
                currentDurationMs = dur
                callbackRef?.get()?.onDurationChanged(dur)
            }

            currentPositionMs = pos
            callbackRef?.get()?.onPositionChanged(pos)

            if (hasActiveNowPlaying) {
                val elapsedSinceSync = now - lastMediaSessionSyncElapsedMs
                val expectedPos = if (lastSyncedSessionPositionMs >= 0L) {
                    lastSyncedSessionPositionMs + elapsedSinceSync
                } else {
                    -1L
                }
                val driftMs = if (expectedPos >= 0L) abs(pos - expectedPos) else Long.MAX_VALUE
                val needSyncDuration = (dur > 0L && dur != lastSyncedSessionDurationMs)

                if (durationChanged ||
                    needSyncDuration ||
                    lastMediaSessionSyncElapsedMs == 0L ||
                    elapsedSinceSync >= MEDIA_SESSION_SYNC_INTERVAL_MS ||
                    driftMs >= MEDIA_SESSION_SYNC_INTERVAL_MS
                ) {
                    if (durationChanged || needSyncDuration) {
                        updateMetadata()
                    }
                    updatePlaybackState()
                }
            }

            if (::globalIslandOverlay.isInitialized && globalIslandOverlay.isVisible) {
                globalIslandOverlay.updateProgress(pos, dur)
            }

            mainHandler.postDelayed(this, PROGRESS_INTERVAL_MS)
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeInstance = this
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MellowMusic:PlaybackWakeLock")
            ?.apply { setReferenceCounted(false) }

        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        val wifiMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            @Suppress("DEPRECATION")
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wm?.createWifiLock(wifiMode, "MellowMusic:PlaybackWifiLock")
            ?.apply { setReferenceCounted(false) }

        ensureNotificationChannel()
        initMediaSession()
        initFloatingLyricOverlay()
        initGlobalIslandOverlay()
        registerBecomingNoisyReceiver()
        registerAudioDeviceMonitor()
        refreshOutputDeviceProfile()
    }

    private fun initFloatingLyricOverlay() {
        floatingLyricOverlay = MellowFloatingLyricOverlay(this).apply {
            onPositionChanged = { x, y ->
                mainHandler.post {
                    callbackRef?.get()?.onFloatingLyricPositionChanged(x, y)
                }
            }
            onOverlayAction = { action ->
                handleFloatingOverlayAction(action)
            }
        }
    }

    private fun handleFloatingOverlayAction(action: String) {
        when (action) {
            MellowFloatingLyricOverlay.ACTION_LOCK -> {
                setFloatingLyricClickThrough(true)
                mainHandler.post {
                    callbackRef?.get()?.onFloatingLyricClickThroughChanged(true)
                    callbackRef?.get()?.onFloatingLyricAction(action)
                }
            }
            MellowFloatingLyricOverlay.ACTION_CLOSE -> {
                setFloatingLyricVisible(false)
                mainHandler.post {
                    callbackRef?.get()?.onFloatingLyricAction(action)
                }
            }
            MellowFloatingLyricOverlay.ACTION_PREV,
            MellowFloatingLyricOverlay.ACTION_TOGGLE_PLAY,
            MellowFloatingLyricOverlay.ACTION_NEXT -> {
                val cb = callbackRef?.get()
                if (cb != null) {
                    mainHandler.post { cb.onFloatingLyricAction(action) }
                } else {
                    val mapped = when (action) {
                        MellowFloatingLyricOverlay.ACTION_PREV -> "previous"
                        MellowFloatingLyricOverlay.ACTION_TOGGLE_PLAY -> "togglePlay"
                        MellowFloatingLyricOverlay.ACTION_NEXT -> "next"
                        else -> action
                    }
                    dispatchMediaAction(mapped)
                }
            }
            MellowFloatingLyricOverlay.ACTION_CYCLE_FONT -> {
                val cb = callbackRef?.get()
                if (cb != null) {
                    mainHandler.post { cb.onFloatingLyricAction(action) }
                } else {
                    floatingLyricOverlay.cycleFontLevel()
                }
            }
            else -> {
                mainHandler.post {
                    callbackRef?.get()?.onFloatingLyricAction(action)
                }
            }
        }
    }

    private fun initGlobalIslandOverlay() {
        isGlobalIslandEnabled = try {
            getSharedPreferences(NATIVE_ISLAND_PREFS, Context.MODE_PRIVATE)
                .getBoolean(KEY_GLOBAL_ISLAND_ENABLED, false)
        } catch (_: Throwable) {
            false
        }
        globalIslandOverlay = MellowGlobalIslandOverlay(this).apply {
            onAction = { action ->
                handleGlobalIslandAction(action)
            }
            onSeekTo = { posMs ->
                seek(posMs)
                callbackRef?.get()?.onSeekTo(posMs)
            }
        }
    }

    private fun handleGlobalIslandAction(action: String) {
        when (action) {
            MellowGlobalIslandOverlay.ACTION_PREV -> dispatchMediaAction("previous")
            MellowGlobalIslandOverlay.ACTION_TOGGLE_PLAY -> dispatchMediaAction("togglePlay")
            MellowGlobalIslandOverlay.ACTION_NEXT -> dispatchMediaAction("next")
            MellowGlobalIslandOverlay.ACTION_OPEN_APP -> launchMainActivityFromOverlay()
        }
    }

    private fun launchMainActivityFromOverlay() {
        try {
            val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP
                )
            } ?: Intent(this, MainActivity::class.java).apply {
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            startActivity(launchIntent)
        } catch (_: Throwable) {}
    }

    override fun onBind(intent: Intent?): IBinder? {
        val action = intent?.action
        return if (MediaBrowserService.SERVICE_INTERFACE == action ||
            ACTION_VIVO_MUSIC_WIDGET_SERVICE == action
        ) {
            super.onBind(intent)
        } else {
            binder
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.onConfigurationChanged()
        }
    }

    override fun onGetRoot(
        clientPackageName: String,
        clientUid: Int,
        rootHints: Bundle?
    ): BrowserRoot {
        return BrowserRoot("mellow_root", null)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowser.MediaItem>>
    ) {
        result.sendResult(mutableListOf())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val startedForForeground = intent?.getBooleanExtra(EXTRA_STARTED_FOREGROUND, false) == true ||
            intent?.action == Intent.ACTION_MEDIA_BUTTON
        if (startedForForeground && !isForegroundActive) {
            // 确保由 startForegroundService() 后台冷拉起时 5 秒内必定进入前台，防止 Crash
            promoteToForeground(buildMediaNotification())
        }

        when (intent?.action) {
            ACTION_PREV -> dispatchMediaAction("previous")
            ACTION_PLAY_PAUSE -> {
                val action = if (isActuallyPlaying() || currentIsPlaying) "pause" else "play"
                dispatchMediaAction(action)
            }
            ACTION_NEXT -> dispatchMediaAction("next")
            ACTION_STOP -> {
                stop()
                notifyMediaButton("dismiss")
            }
            ACTION_UNLOCK_LYRIC -> {
                setFloatingLyricClickThrough(false)
                mainHandler.post {
                    callbackRef?.get()?.onFloatingLyricClickThroughChanged(false)
                }
            }
            Intent.ACTION_MEDIA_BUTTON -> {
                val keyEvent: KeyEvent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                }
                if (keyEvent != null) {
                    handleMediaKeyEvent(keyEvent)
                }
            }
        }

        if (startedForForeground &&
            isForegroundActive &&
            !currentIsPlaying &&
            !isPreparing &&
            !wantToPlay &&
            !hasActiveNowPlaying
        ) {
            try {
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            } catch (_: Throwable) {}
            isForegroundActive = false
        }
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 仅在未播放且非活跃状态时收起服务，正在播放则保留前台服务持续放歌
        if (!isActuallyPlaying() && !currentIsPlaying) {
            clearNowPlaying()
            stopSelf()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        activeInstance = null
        stopProgressUpdates()
        unregisterAudioDeviceMonitor()
        unregisterBecomingNoisyReceiver()
        abandonAudioFocus()
        releaseActivePlayers()
        releaseWakeLock()
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.destroy()
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.destroy()
        }
        try {
            if (isForegroundActive) {
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                isForegroundActive = false
            }
            notificationManager.cancel(NOTIFICATION_ID)
        } catch (_: Throwable) {}
        defaultCoverBitmap = null
        try {
            mediaSession.isActive = false
            mediaSession.release()
        } catch (_: Throwable) {}
        coverExecutor.shutdownNow()
        super.onDestroy()
    }

    fun setCallback(callback: ServiceCallback?) {
        callbackRef = if (callback != null) WeakReference(callback) else null
    }

    fun clearCallback(callback: ServiceCallback) {
        if (callbackRef?.get() === callback) {
            callbackRef = null
        }
    }

    fun handleMediaKeyEvent(keyEvent: KeyEvent): Boolean {
        if (keyEvent.action != KeyEvent.ACTION_DOWN) return false
        return when (keyEvent.keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY -> {
                dispatchMediaAction("play")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                dispatchMediaAction("pause")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_HEADSETHOOK -> {
                dispatchMediaAction("togglePlay")
                true
            }
            KeyEvent.KEYCODE_MEDIA_NEXT -> {
                dispatchMediaAction("next")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                dispatchMediaAction("previous")
                true
            }
            KeyEvent.KEYCODE_MEDIA_STOP -> {
                dispatchMediaAction("stop")
                true
            }
            else -> false
        }
    }

    private fun dispatchMediaAction(action: String) {
        val cb = callbackRef?.get()
        if (cb != null) {
            if (action == "stop") {
                stop()
            }
            notifyMediaButton(action)
            return
        }
        // 当 Activity 已销毁或解绑时，后台服务独立响应媒体播停/停止控制
        when (action) {
            "play" -> resume()
            "pause" -> pause()
            "togglePlay" -> {
                if (isActuallyPlaying() || currentIsPlaying) {
                    pause()
                } else {
                    resume()
                }
            }
            "stop" -> stop()
            else -> notifyMediaButton(action)
        }
    }

    private fun handleTrackPlaybackCompleted() {
        isPreparing = false
        wantToPlay = false
        stopProgressUpdates()
        releaseWakeLock()
        currentIsPlaying = false
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(false)
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.setPlaying(false)
        }
        if (currentDurationMs > 0L) {
            currentPositionMs = currentDurationMs
        }
        if (hasActiveNowPlaying) {
            syncMediaSessionAndNotification()
        } else {
            updatePlaybackState()
        }
        callbackRef?.get()?.onPlayingChanged(false)
        callbackRef?.get()?.onPlayerComplete()
    }

    private fun handleTerminalPlaybackFailure(code: String, message: String) {
        isPreparing = false
        isPrepared = false
        wantToPlay = false
        stopProgressUpdates()
        releaseWakeLock()
        currentIsPlaying = false
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(false)
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.setPlaying(false)
        }
        if (hasActiveNowPlaying) {
            syncMediaSessionAndNotification()
        } else {
            updatePlaybackState()
        }
        callbackRef?.get()?.onPlayingChanged(false)
        callbackRef?.get()?.onPlaybackError(code, message)
    }

    fun play(url: String, headers: Map<String, String>? = null) {
        val trimmed = url.trim()
        if (trimmed.isEmpty()) {
            handleTerminalPlaybackFailure("EMPTY_URL", "音频播放地址为空")
            return
        }

        val token = ++playSessionToken
        currentPlayUrl = trimmed
        currentPlayHeaders = headers?.takeIf { it.isNotEmpty() }?.let { LinkedHashMap(it) }
        usingFallbackPlayer = false
        isPrepared = false
        isPreparing = true
        wantToPlay = true
        pendingSeekMs = null
        hasSeekedInCurrentSession = false
        pausedByFocusLoss = false

        // 切歌初期彻底重置进度与时长，杜绝上一首残留时长/进度导致超级岛跳满
        currentPositionMs = 0L
        currentDurationMs = 0L
        lastMediaSessionSyncElapsedMs = 0L
        lastSyncedSessionPositionMs = -1L
        lastSyncedSessionDurationMs = -1L
        sessionPlayStartElapsedMs = SystemClock.elapsedRealtime()

        stopProgressUpdates()
        releaseActivePlayers()

        // 起播连网前即提前申请音频焦点、WakeLock 与 WifiLock，防熄屏首帧加载断流与失焦
        requestAudioFocus()
        acquireWakeLock()

        // 为本次播放引擎创建独立隔离的 MellowBiquadDsp 实例，杜绝切歌跨采样率/状态竞态
        val engineDsp = MellowBiquadDsp()
        activeDsp = engineDsp
        applyCurrentAudioEffects()

        if (hasActiveNowPlaying) {
            syncMediaSessionAndNotification()
        }

        val engine = MellowAndroidPcmEngine(
            context = applicationContext,
            sessionToken = token,
            url = trimmed,
            customHeaders = currentPlayHeaders,
            dsp = engineDsp,
            listener = pcmEngineListener,
            initialPaused = false,
            initialVolume = effectiveOutputVolume(),
            initialSeekMs = null
        )
        pcmEngine = engine
        engine.start()
    }

    private fun handlePcmEnginePrepared(durationMs: Long) {
        isPreparing = false
        isPrepared = true

        val seekTarget = pendingSeekMs
        pendingSeekMs = null
        if (seekTarget != null && seekTarget > 0L) {
            hasSeekedInCurrentSession = true
            pcmEngine?.seekTo(seekTarget)
            currentPositionMs = seekTarget
        } else {
            // 无 pendingSeekMs 时，起播同步至 MediaSession 的初始 positionMs 必须强制为 0L
            currentPositionMs = 0L
        }

        if (durationMs > 0L) {
            currentDurationMs = durationMs
            callbackRef?.get()?.onDurationChanged(durationMs)
        }

        sessionPlayStartElapsedMs = SystemClock.elapsedRealtime()

        if (wantToPlay) {
            requestAudioFocus()
            acquireWakeLock()
            pcmEngine?.setVolume(effectiveOutputVolume())
            pcmEngine?.resume()
            currentIsPlaying = true
            hasActiveNowPlaying = true
            callbackRef?.get()?.onPlayingChanged(true)
            startProgressUpdates()
            syncMediaSessionAndNotification()
        } else {
            pcmEngine?.pause()
            releaseWakeLock()
            currentIsPlaying = false
            callbackRef?.get()?.onPlayingChanged(false)
            if (hasActiveNowPlaying) {
                syncMediaSessionAndNotification()
            }
        }
    }

    /**
     * 安全回退：当特殊容器/重定向流无法由 MediaExtractor+MediaCodec 产出音频时，
     * 无缝退回至零 AudioEffect 的纯净 MediaPlayer，100% 走系统 MIXER 服从系统媒体音量
     */
    private fun startFallbackMediaPlayer(url: String, token: Long) {
        if (token != playSessionToken) return

        releasePcmEngine()
        releaseFallbackMediaPlayer()

        usingFallbackPlayer = true
        isPrepared = false
        isPreparing = true
        stopProgressUpdates()
        acquireWakeLock()

        try {
            val initVol = effectiveOutputVolume()
            val mp = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .build()
                )
                setWakeMode(applicationContext, PowerManager.PARTIAL_WAKE_LOCK)
                setVolume(initVol, initVol)

                setOnPreparedListener { player ->
                    if (token != playSessionToken || !usingFallbackPlayer) {
                        try {
                            player.release()
                        } catch (_: Throwable) {}
                        return@setOnPreparedListener
                    }

                    isPreparing = false
                    isPrepared = true

                    val seekTarget = pendingSeekMs
                    pendingSeekMs = null
                    if (seekTarget != null && seekTarget > 0L) {
                        hasSeekedInCurrentSession = true
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                player.seekTo(seekTarget, MediaPlayer.SEEK_CLOSEST)
                            } else {
                                player.seekTo(seekTarget.toInt())
                            }
                        } catch (_: Throwable) {}
                        currentPositionMs = seekTarget
                    } else {
                        // 无 pendingSeekMs 时，禁止信任 NuPlayer 首帧可能错报的进度，强制以 0L 起步
                        currentPositionMs = 0L
                    }

                    val dur = player.duration.toLong().coerceAtLeast(0L)
                    if (dur > 0L) {
                        currentDurationMs = dur
                        callbackRef?.get()?.onDurationChanged(dur)
                    }

                    sessionPlayStartElapsedMs = SystemClock.elapsedRealtime()

                    if (wantToPlay) {
                        requestAudioFocus()
                        acquireWakeLock()
                        try {
                            val activeVol = effectiveOutputVolume()
                            player.setVolume(activeVol, activeVol)
                            player.start()
                        } catch (e: Throwable) {
                            handleTerminalPlaybackFailure(
                                "START_ERROR",
                                e.message ?: "回退播放器起播失败"
                            )
                            return@setOnPreparedListener
                        }
                        currentIsPlaying = true
                        hasActiveNowPlaying = true
                        callbackRef?.get()?.onPlayingChanged(true)
                        startProgressUpdates()
                        syncMediaSessionAndNotification()
                    } else {
                        releaseWakeLock()
                        currentIsPlaying = false
                        callbackRef?.get()?.onPlayingChanged(false)
                        if (hasActiveNowPlaying) {
                            syncMediaSessionAndNotification()
                        }
                    }
                }

                setOnCompletionListener {
                    if (token != playSessionToken || !usingFallbackPlayer || isPreparing) {
                        return@setOnCompletionListener
                    }
                    handleTrackPlaybackCompleted()
                }

                setOnErrorListener { _, what, extra ->
                    if (token != playSessionToken || !usingFallbackPlayer) return@setOnErrorListener true
                    handleTerminalPlaybackFailure(
                        "MEDIA_ERROR_${what}_$extra",
                        "原生音频解码或网络加载失败 ($what/$extra)"
                    )
                    true
                }
            }

            fallbackMediaPlayer = mp
            configureMediaDataSource(mp, url, currentPlayHeaders)
            mp.prepareAsync()
        } catch (e: Throwable) {
            handleTerminalPlaybackFailure("PREPARE_ERROR", e.message ?: "无法加载音频源")
        }
    }

    private fun configureMediaDataSource(
        mp: MediaPlayer,
        url: String,
        customHeaders: Map<String, String>?
    ) {
        when {
            url.startsWith("http://", ignoreCase = true) ||
                url.startsWith("https://", ignoreCase = true) -> {
                val headers = MellowAndroidPcmEngine.buildMergedHttpHeaders(url, customHeaders)
                mp.setDataSource(applicationContext, Uri.parse(url), headers)
            }
            url.startsWith("content://", ignoreCase = true) -> {
                mp.setDataSource(applicationContext, Uri.parse(url))
            }
            url.startsWith("file://", ignoreCase = true) -> {
                val path = Uri.parse(url).path
                    ?: throw IllegalArgumentException("无效本地文件 URI: $url")
                val file = File(path)
                if (!file.exists() || !file.canRead()) {
                    throw IllegalStateException("本地音频文件不存在或不可读: $path")
                }
                mp.setDataSource(path)
            }
            else -> {
                val file = File(url)
                if (!file.exists() || !file.canRead()) {
                    throw IllegalStateException("本地音频文件不存在或不可读: $url")
                }
                mp.setDataSource(file.absolutePath)
            }
        }
    }

    fun pause() {
        pausedByFocusLoss = false
        wantToPlay = false
        stopProgressUpdates()
        releaseWakeLock()

        if (!usingFallbackPlayer) {
            val engine = pcmEngine
            if (engine != null) {
                engine.pause()
                if (isPrepared) {
                    currentPositionMs = engine.getPositionMs().coerceAtLeast(0L)
                }
            }
        } else {
            val mp = fallbackMediaPlayer
            if (mp != null && isPrepared) {
                try {
                    if (mp.isPlaying) {
                        mp.pause()
                    }
                    currentPositionMs = mp.currentPosition.toLong().coerceAtLeast(0L)
                } catch (_: Throwable) {}
            }
        }

        currentIsPlaying = false
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(false)
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.setPlaying(false)
        }
        callbackRef?.get()?.onPlayingChanged(false)
        if (hasActiveNowPlaying) {
            syncMediaSessionAndNotification()
        }
    }

    fun resume() {
        pausedByFocusLoss = false
        wantToPlay = true

        if (!usingFallbackPlayer) {
            val engine = pcmEngine
            if (engine != null) {
                requestAudioFocus()
                acquireWakeLock()
                engine.setVolume(effectiveOutputVolume())
                engine.resume()
                if (isPrepared) {
                    currentIsPlaying = true
                    hasActiveNowPlaying = true
                    callbackRef?.get()?.onPlayingChanged(true)
                    startProgressUpdates()
                    syncMediaSessionAndNotification()
                } else if (hasActiveNowPlaying) {
                    syncMediaSessionAndNotification()
                }
            }
        } else {
            val mp = fallbackMediaPlayer
            if (mp != null && isPrepared) {
                try {
                    requestAudioFocus()
                    acquireWakeLock()
                    val vol = effectiveOutputVolume()
                    if (!mp.isPlaying) {
                        mp.setVolume(vol, vol)
                        mp.start()
                    }
                    currentIsPlaying = true
                    hasActiveNowPlaying = true
                    callbackRef?.get()?.onPlayingChanged(true)
                    startProgressUpdates()
                    syncMediaSessionAndNotification()
                } catch (e: Throwable) {
                    wantToPlay = false
                    releaseWakeLock()
                    currentIsPlaying = false
                    if (::floatingLyricOverlay.isInitialized) {
                        floatingLyricOverlay.setPlaying(false)
                    }
                    if (hasActiveNowPlaying) {
                        syncMediaSessionAndNotification()
                    } else {
                        updatePlaybackState()
                    }
                    callbackRef?.get()?.onPlayingChanged(false)
                    callbackRef?.get()?.onPlaybackError("RESUME_ERROR", e.message ?: "恢复播放失败")
                }
            } else if (mp != null && hasActiveNowPlaying) {
                syncMediaSessionAndNotification()
            }
        }
    }

    fun stop() {
        playSessionToken++
        currentPlayHeaders = null
        isPreparing = false
        isPrepared = false
        wantToPlay = false
        usingFallbackPlayer = false
        pendingSeekMs = null
        hasSeekedInCurrentSession = false
        pausedByFocusLoss = false
        stopProgressUpdates()
        abandonAudioFocus()
        releaseActivePlayers()
        releaseWakeLock()

        currentIsPlaying = false
        currentPositionMs = 0L
        currentDurationMs = 0L
        callbackRef?.get()?.onPlayingChanged(false)
        clearNowPlaying()
    }

    fun seek(positionMs: Long) {
        val rawTarget = positionMs.coerceAtLeast(0L)
        val target = if (currentDurationMs > 0L) min(rawTarget, currentDurationMs) else rawTarget
        hasSeekedInCurrentSession = true
        currentPositionMs = target

        if (!usingFallbackPlayer) {
            val engine = pcmEngine
            if (engine != null) {
                engine.seekTo(target)
                if (isPreparing) {
                    pendingSeekMs = target
                }
                if (isPrepared) {
                    callbackRef?.get()?.onPositionChanged(target)
                    if (hasActiveNowPlaying) {
                        updatePlaybackState()
                    }
                    if (::globalIslandOverlay.isInitialized && globalIslandOverlay.isVisible) {
                        globalIslandOverlay.updateProgress(target, currentDurationMs)
                    }
                }
            } else if (isPreparing) {
                pendingSeekMs = target
            }
        } else {
            val mp = fallbackMediaPlayer
            if (mp != null && isPrepared) {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        mp.seekTo(target, MediaPlayer.SEEK_CLOSEST)
                    } else {
                        mp.seekTo(target.toInt())
                    }
                    callbackRef?.get()?.onPositionChanged(target)
                    if (hasActiveNowPlaying) {
                        updatePlaybackState()
                    }
                    if (::globalIslandOverlay.isInitialized && globalIslandOverlay.isVisible) {
                        globalIslandOverlay.updateProgress(target, currentDurationMs)
                    }
                } catch (_: Throwable) {}
            } else if (isPreparing) {
                pendingSeekMs = target
            }
        }
    }

    private fun effectiveOutputVolume(): Float {
        val base = currentVolume.coerceIn(0f, 1f)
        return if (isAudioDucked) (base * 0.25f).coerceIn(0f, 1f) else base
    }

    fun setVolume(volume: Double) {
        val clamped = volume.toFloat().coerceIn(0f, 1f)
        currentVolume = clamped
        setActiveOutputVolume(effectiveOutputVolume())
    }

    private fun setActiveOutputVolume(volume: Float) {
        pcmEngine?.setVolume(volume)
        try {
            fallbackMediaPlayer?.setVolume(volume, volume)
        } catch (_: Throwable) {}
    }

    private fun applyCurrentAudioEffects() {
        val dspInstance = activeDsp ?: return
        dspInstance.setHeadphoneOutput(isHeadphoneOrBluetoothConnected())
        dspInstance.updateEffects(fxEnabled, fxBandGainsDb, fxBassBoost, fxSpatializer)
    }

    fun applyAudioEffects(
        enabled: Boolean,
        bandGainsDb: List<Double>,
        bassBoost: Double,
        spatializer: Double
    ) {
        fxEnabled = enabled
        for (i in 0 until 10) {
            val g = if (i < bandGainsDb.size) bandGainsDb[i].toFloat() else 0f
            fxBandGainsDb[i] = g.coerceIn(-12f, 12f)
        }
        fxBassBoost = bassBoost.toFloat().coerceIn(0f, 1f)
        fxSpatializer = spatializer.toFloat().coerceIn(0f, 1f)

        applyCurrentAudioEffects()
    }

    fun updateNowPlaying(
        trackId: String,
        title: String,
        artist: String,
        album: String,
        coverUrl: String,
        durationMs: Long,
        positionMs: Long,
        isPlaying: Boolean
    ) {
        val trimmedTitle = title.trim()
        val nextTitle = if (trimmedTitle.isNotEmpty()) trimmedTitle else currentTitle
        val nextArtist = artist.trim().ifBlank { "未知歌手" }
        val trackIdentityChanged =
            trackId != currentTrackId ||
                (trimmedTitle.isNotEmpty() && trimmedTitle != currentTitle) ||
                nextArtist != currentArtist
        val coverChanged = coverUrl != currentCoverUrl
        currentTrackId = trackId
        currentTitle = nextTitle
        currentArtist = nextArtist
        currentAlbum = album

        if (trackIdentityChanged) {
            // 切换曲目立即归零旧歌时长与进度，严防通知栏/超级岛残留上首满格进度
            currentDurationMs = if (durationMs > 0L) durationMs else 0L
            currentPositionMs = if (hasSeekedInCurrentSession && positionMs > 0L) positionMs else 0L
            lastMediaSessionSyncElapsedMs = 0L
            lastSyncedSessionPositionMs = -1L
            lastSyncedSessionDurationMs = -1L
        } else {
            if (durationMs > 0L) {
                currentDurationMs = durationMs
            }
            if (isPreparing && pendingSeekMs == null) {
                currentPositionMs = 0L
            } else if (!isPrepared || !currentIsPlaying) {
                if (positionMs >= 0L) {
                    currentPositionMs = positionMs
                }
            } else if (!usingFallbackPlayer) {
                pcmEngine?.let { engine ->
                    currentPositionMs = engine.getPositionMs().coerceAtLeast(0L)
                }
            }
        }

        currentIsPlaying = isPlaying
        hasActiveNowPlaying = true

        if (trackIdentityChanged) {
            lastLyricLine = ""
            lastFloatingLyricLine = ""
            lastNextLyricLine = ""
            lastSyncedVivoLyric = null
            if (::globalIslandOverlay.isInitialized) {
                globalIslandOverlay.updateLyric("")
            }
        }
        if (trackIdentityChanged || coverChanged) {
            currentCoverUrl = coverUrl
            val cached = if (coverUrl.isNotBlank()) coverCache.get(coverUrl) else null
            currentCoverBitmap = cached
            if (coverUrl.isNotBlank() && cached == null) {
                fetchCoverAsync(coverUrl)
            }
        }

        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(currentIsPlaying)
            if (trackIdentityChanged) {
                floatingLyricOverlay.updateLyric("", "", currentTitle, currentArtist)
            }
        }

        syncMediaSessionAndNotification()
    }

    fun updateFloatingLyric(
        currentLine: String,
        nextLine: String = "",
        titleOverride: String? = null,
        artistOverride: String? = null
    ) {
        val clean = currentLine.trim()
        val cleanNext = nextLine.trim()
        val effectiveTitle = titleOverride?.trim()?.takeIf { it.isNotEmpty() } ?: currentTitle
        val effectiveArtist = artistOverride?.trim()?.takeIf { it.isNotEmpty() } ?: currentArtist

        lastFloatingLyricLine = clean
        lastNextLyricLine = cleanNext
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.updateLyric(
                currentLine = clean,
                nextLine = cleanNext,
                title = effectiveTitle,
                artist = effectiveArtist
            )
        }
        if (hasActiveNowPlaying) {
            updateVivoMediaSessionLyricsExtra()
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.updateLyric(clean)
        }
    }

    @JvmOverloads
    fun updateLyricLine(
        lyric: String,
        nextLyric: String? = null,
        lockscreenEnabled: Boolean? = null,
        titleOverride: String? = null,
        artistOverride: String? = null
    ) {
        val clean = lyric.trim()
        val prevLockscreen = lockscreenLyricEnabled
        if (lockscreenEnabled != null) {
            lockscreenLyricEnabled = lockscreenEnabled
        }

        val effectiveTitle = titleOverride?.trim()?.takeIf { it.isNotEmpty() } ?: currentTitle
        val effectiveArtist = artistOverride?.trim()?.takeIf { it.isNotEmpty() } ?: currentArtist

        val contentChanged =
            clean != lastLyricLine ||
                (nextLyric != null && nextLyric.trim() != lastNextLyricLine) ||
                prevLockscreen != lockscreenLyricEnabled
        lastLyricLine = clean

        if (nextLyric != null) {
            val cleanNext = nextLyric.trim()
            lastFloatingLyricLine = clean
            lastNextLyricLine = cleanNext
            if (::floatingLyricOverlay.isInitialized) {
                floatingLyricOverlay.updateLyric(
                    currentLine = clean,
                    nextLine = cleanNext,
                    title = effectiveTitle,
                    artist = effectiveArtist
                )
            }
        }

        if (!hasActiveNowPlaying || !contentChanged) return

        val effectiveLyric = lastFloatingLyricLine.ifEmpty { lastLyricLine }
        updateVivoMediaSessionLyricsExtra()
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.updateLyric(effectiveLyric)
        }

        val btConnected = isBluetoothAudioConnected()
        val supportsTicker = isXiaomiFamily() || isMeizuFamily()
        if (!btConnected && !supportsTicker) return

        try {
            if (btConnected) {
                updateMetadata()
            }
            val notification = buildMediaNotification(lyricTicker = clean.ifBlank { null })
            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Throwable) {}
    }

    fun setLockscreenLyricEnabled(enabled: Boolean) {
        if (lockscreenLyricEnabled == enabled) return
        lockscreenLyricEnabled = enabled
        if (!hasActiveNowPlaying) return
        val btConnected = isBluetoothAudioConnected()
        val supportsTicker = isXiaomiFamily() || isMeizuFamily()
        if (!btConnected && !supportsTicker) return
        try {
            if (btConnected) {
                updateMetadata()
            }
            val notification = buildMediaNotification(lyricTicker = lastLyricLine.ifBlank { null })
            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Throwable) {}
    }

    fun canDrawOverlays(): Boolean {
        return ::floatingLyricOverlay.isInitialized && floatingLyricOverlay.canDrawOverlays()
    }

    fun setFloatingLyricVisible(visible: Boolean): Boolean {
        if (!::floatingLyricOverlay.isInitialized) return false
        val ok = if (visible) {
            val shown = floatingLyricOverlay.show()
            if (shown) {
                floatingLyricOverlay.setPlaying(currentIsPlaying)
                floatingLyricOverlay.updateLyric(
                    currentLine = lastFloatingLyricLine.ifEmpty { lastLyricLine },
                    nextLine = lastNextLyricLine,
                    title = currentTitle,
                    artist = currentArtist
                )
            }
            shown
        } else {
            floatingLyricOverlay.hide()
            true
        }
        refreshNotificationIfActive()
        return ok
    }

    fun setFloatingLyricClickThrough(clickThrough: Boolean) {
        if (!::floatingLyricOverlay.isInitialized) return
        floatingLyricOverlay.setClickThrough(clickThrough)
        refreshNotificationIfActive()
    }

    fun isFloatingLyricClickThrough(): Boolean {
        return ::floatingLyricOverlay.isInitialized && floatingLyricOverlay.isClickThrough
    }

    fun isFloatingLyricVisible(): Boolean {
        return ::floatingLyricOverlay.isInitialized && floatingLyricOverlay.isVisible
    }

    fun setFloatingLyricFontSize(fontSize: Float?, level: String?) {
        if (!::floatingLyricOverlay.isInitialized) return
        floatingLyricOverlay.setFontSize(fontSize, level)
    }

    fun setFloatingLyricPosition(x: Double, y: Double) {
        if (!::floatingLyricOverlay.isInitialized) return
        floatingLyricOverlay.setPosition(x, y)
    }

    fun setAppInForeground(inForeground: Boolean) {
        isAppInForeground = inForeground
        syncGlobalIslandVisibility()
    }

    fun setGlobalIslandEnabled(enabled: Boolean) {
        isGlobalIslandEnabled = enabled
        try {
            getSharedPreferences(NATIVE_ISLAND_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_GLOBAL_ISLAND_ENABLED, enabled)
                .apply()
        } catch (_: Throwable) {}
        syncGlobalIslandVisibility()
    }

    fun isGlobalIslandEnabled(): Boolean = isGlobalIslandEnabled

    fun isGlobalIslandVisible(): Boolean {
        return ::globalIslandOverlay.isInitialized && globalIslandOverlay.isVisible
    }

    fun syncGlobalIslandVisibility() {
        if (!::globalIslandOverlay.isInitialized) return
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { syncGlobalIslandVisibility() }
            return
        }
        val shouldShow = isGlobalIslandEnabled &&
            !isAppInForeground &&
            hasActiveNowPlaying &&
            globalIslandOverlay.canDrawOverlays()
        if (shouldShow) {
            if (!globalIslandOverlay.isVisible) {
                if (globalIslandOverlay.show()) {
                    syncGlobalIslandData()
                }
            }
        } else if (globalIslandOverlay.isVisible) {
            globalIslandOverlay.hide()
        }
    }

    private fun syncGlobalIslandData() {
        if (!::globalIslandOverlay.isInitialized) return
        val effectiveLyric = lastFloatingLyricLine.ifEmpty { lastLyricLine }.trim()
        globalIslandOverlay.updateMetadata(
            title = currentTitle,
            artist = currentArtist,
            album = currentAlbum,
            lyric = effectiveLyric,
            coverBitmap = resolveEffectiveCoverBitmap(),
            durationMs = currentDurationMs,
            positionMs = resolveCurrentPositionMs(),
            isPlaying = currentIsPlaying
        )
    }

    private fun resolveCurrentPositionMs(): Long {
        var pos = if (isPreparing && pendingSeekMs == null) {
            0L
        } else if (isPrepared && currentIsPlaying) {
            if (!usingFallbackPlayer) {
                pcmEngine?.getPositionMs()?.coerceAtLeast(0L) ?: currentPositionMs
            } else {
                try {
                    fallbackMediaPlayer?.takeIf { it.isPlaying }?.currentPosition?.toLong()?.coerceAtLeast(0L)
                        ?: currentPositionMs
                } catch (_: Throwable) {
                    currentPositionMs
                }
            }
        } else {
            currentPositionMs
        }
        pos = pos.coerceAtLeast(0L)
        if (currentDurationMs > 0L && pos > currentDurationMs) {
            pos = currentDurationMs
        }
        return pos
    }

    private fun refreshNotificationIfActive() {
        if (!hasActiveNowPlaying) return
        try {
            val notification = buildMediaNotification(lyricTicker = lastLyricLine.ifBlank { null })
            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Throwable) {}
    }

    fun clearNowPlaying() {
        hasActiveNowPlaying = false
        currentIsPlaying = false
        lastLyricLine = ""
        lastFloatingLyricLine = ""
        lastNextLyricLine = ""
        lastSyncedVivoLyric = null
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(false)
        }
        if (::globalIslandOverlay.isInitialized) {
            globalIslandOverlay.setPlaying(false)
            globalIslandOverlay.hide()
        }
        updateVivoMediaSessionLyricsExtra()
        lastMediaSessionSyncElapsedMs = 0L
        lastSyncedSessionPositionMs = -1L
        lastSyncedSessionDurationMs = -1L

        try {
            mediaSession.isActive = false
            mediaSession.setPlaybackState(
                PlaybackState.Builder()
                    .setState(PlaybackState.STATE_STOPPED, 0L, 0f)
                    .build()
            )
        } catch (_: Throwable) {}

        try {
            if (isForegroundActive) {
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                isForegroundActive = false
            }
            notificationManager.cancel(NOTIFICATION_ID)
        } catch (_: Throwable) {}
    }

    private fun releaseActivePlayers() {
        releasePcmEngine()
        releaseFallbackMediaPlayer()
    }

    private fun releasePcmEngine() {
        val engine = pcmEngine
        pcmEngine = null
        activeDsp = null
        engine?.release()
    }

    private fun releaseFallbackMediaPlayer() {
        val mp = fallbackMediaPlayer
        fallbackMediaPlayer = null
        if (mp != null) {
            try {
                mp.setOnPreparedListener(null)
                mp.setOnCompletionListener(null)
                mp.setOnErrorListener(null)
                if (mp.isPlaying) {
                    mp.stop()
                }
            } catch (_: Throwable) {}
            try {
                mp.reset()
            } catch (_: Throwable) {}
            try {
                mp.release()
            } catch (_: Throwable) {}
        }
    }

    private fun createLaunchPendingIntent(): PendingIntent {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            this,
            100,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun promoteToForeground(notification: Notification): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            isForegroundActive = true
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun initMediaSession() {
        val mediaButtonReceiverComponent = ComponentName(this, MellowMediaButtonReceiver::class.java)
        val mediaButtonIntent = Intent(Intent.ACTION_MEDIA_BUTTON).apply {
            component = mediaButtonReceiverComponent
        }
        val mediaButtonPendingIntent = PendingIntent.getBroadcast(
            this,
            0,
            mediaButtonIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        mediaSession = MediaSession(this, "MellowPlaybackSession").apply {
            setSessionActivity(createLaunchPendingIntent())
            setMediaButtonReceiver(mediaButtonPendingIntent)
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() {
                    dispatchMediaAction("play")
                }

                override fun onPause() {
                    dispatchMediaAction("pause")
                }

                override fun onSkipToNext() {
                    dispatchMediaAction("next")
                }

                override fun onSkipToPrevious() {
                    dispatchMediaAction("previous")
                }

                override fun onStop() {
                    dispatchMediaAction("stop")
                }

                override fun onSeekTo(pos: Long) {
                    seek(pos)
                    callbackRef?.get()?.onSeekTo(pos)
                }

                override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean {
                    val event: KeyEvent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                    }
                    if (event != null && handleMediaKeyEvent(event)) {
                        return true
                    }
                    return super.onMediaButtonEvent(mediaButtonIntent)
                }
            })
        }
        if (sessionToken == null) {
            sessionToken = mediaSession.sessionToken
        }
    }

    private fun syncMediaSessionAndNotification() {
        if (::floatingLyricOverlay.isInitialized) {
            floatingLyricOverlay.setPlaying(currentIsPlaying)
        }
        if (!hasActiveNowPlaying) {
            syncGlobalIslandVisibility()
            return
        }

        try {
            if (!mediaSession.isActive) {
                mediaSession.isActive = true
            }
            updateMetadata()
            updatePlaybackState()
            updateVivoMediaSessionLyricsExtra()
            syncGlobalIslandData()
            syncGlobalIslandVisibility()

            val notification = buildMediaNotification(lyricTicker = lastLyricLine.ifBlank { null })
            if (currentIsPlaying || (isPreparing && wantToPlay)) {
                if (!promoteToForeground(notification)) {
                    notificationManager.notify(NOTIFICATION_ID, notification)
                }
            } else {
                // 暂停且 hasActiveNowPlaying == true 时保活前台服务（仅在 clearNowPlaying / ACTION_STOP / onDestroy 摘除）
                notificationManager.notify(NOTIFICATION_ID, notification)
            }
        } catch (_: Throwable) {}
    }

    private fun getDefaultCoverBitmap(): Bitmap? {
        val cached = defaultCoverBitmap
        if (cached != null && !cached.isRecycled) {
            return cached
        }
        return try {
            val drawable = applicationInfo.loadIcon(packageManager) ?: return null
            val bmp = Bitmap.createBitmap(
                COVER_SIZE_PX,
                COVER_SIZE_PX,
                Bitmap.Config.ARGB_8888
            )
            val canvas = Canvas(bmp)
            drawable.setBounds(0, 0, COVER_SIZE_PX, COVER_SIZE_PX)
            drawable.draw(canvas)
            defaultCoverBitmap = bmp
            bmp
        } catch (_: Throwable) {
            null
        }
    }

    private fun resolveEffectiveCoverBitmap(): Bitmap? {
        val bmp = currentCoverBitmap
        if (bmp != null && !bmp.isRecycled) {
            return bmp
        }
        return getDefaultCoverBitmap()
    }

    private fun isXiaomiFamily(): Boolean {
        val manufacturer = Build.MANUFACTURER?.lowercase(Locale.ROOT) ?: ""
        val brand = Build.BRAND?.lowercase(Locale.ROOT) ?: ""
        return listOf(manufacturer, brand).any {
            it.contains("xiaomi") ||
                it.contains("redmi") ||
                it.contains("poco") ||
                it.contains("blackshark")
        }
    }

    private fun isMeizuFamily(): Boolean {
        val manufacturer = Build.MANUFACTURER?.lowercase(Locale.ROOT) ?: ""
        val brand = Build.BRAND?.lowercase(Locale.ROOT) ?: ""
        return listOf(manufacturer, brand).any { it.contains("meizu") }
    }

    private fun isVivoFamily(): Boolean {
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

    private fun updateVivoMediaSessionLyricsExtra() {
        if (!isVivoFamily() || !::mediaSession.isInitialized) return
        val effectiveLyric = lastFloatingLyricLine.ifEmpty { lastLyricLine }.trim()
        if (effectiveLyric == lastSyncedVivoLyric) return
        lastSyncedVivoLyric = effectiveLyric
        try {
            val extras = Bundle().apply {
                putString("LYRICS_WHOLE", effectiveLyric)
            }
            mediaSession.setExtras(extras)
        } catch (_: Throwable) {}
    }

    private fun isBluetoothAudioConnected(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return try {
                val devices = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                devices.any { dev ->
                    when (dev.type) {
                        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> true
                        else -> Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            (dev.type == AudioDeviceInfo.TYPE_BLE_HEADSET ||
                                dev.type == AudioDeviceInfo.TYPE_BLE_SPEAKER)
                    }
                }
            } catch (_: Throwable) {
                false
            }
        }
        @Suppress("DEPRECATION")
        return audioManager.isBluetoothA2dpOn || audioManager.isBluetoothScoOn
    }

    private fun updateMetadata() {
        val durMs = currentDurationMs.coerceAtLeast(0L)
        val showLyric =
            lockscreenLyricEnabled && lastLyricLine.isNotEmpty() && isBluetoothAudioConnected()
        val metaTitle: String
        val metaArtist: String
        if (showLyric) {
            metaTitle = lastLyricLine
            metaArtist = when {
                currentTitle.isNotBlank() && currentArtist.isNotBlank() ->
                    "$currentTitle - $currentArtist"
                currentTitle.isNotBlank() -> currentTitle
                else -> currentArtist
            }
        } else {
            metaTitle = currentTitle
            metaArtist = currentArtist
        }

        val builder = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, metaTitle)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, metaArtist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, currentAlbum)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, durMs)

        val bmp = resolveEffectiveCoverBitmap()
        if (bmp != null && !bmp.isRecycled) {
            builder.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, bmp)
            builder.putBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON, bmp)
        }
        mediaSession.setMetadata(builder.build())
        lastSyncedSessionDurationMs = durMs
    }

    private fun updatePlaybackState() {
        val actions = PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_SKIP_TO_NEXT or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_SEEK_TO or
            PlaybackState.ACTION_STOP

        val state = when {
            currentIsPlaying -> PlaybackState.STATE_PLAYING
            isPreparing && wantToPlay -> PlaybackState.STATE_BUFFERING
            else -> PlaybackState.STATE_PAUSED
        }
        val speed = if (currentIsPlaying && isPrepared) 1.0f else 0.0f

        var safePos = if (isPreparing && pendingSeekMs == null) {
            0L
        } else {
            currentPositionMs.coerceAtLeast(0L)
        }
        if (currentDurationMs > 0L && safePos > currentDurationMs) {
            safePos = currentDurationMs
        }

        val now = SystemClock.elapsedRealtime()
        val playbackState = PlaybackState.Builder()
            .setActions(actions)
            .setState(state, safePos, speed, now)
            .build()
        mediaSession.setPlaybackState(playbackState)

        lastMediaSessionSyncElapsedMs = now
        lastSyncedSessionPositionMs = safePos
    }

    private fun buildMediaNotification(
        lyricTicker: String? = lastLyricLine.ifBlank { null }
    ): Notification {
        val contentPendingIntent = createLaunchPendingIntent()
        val effectiveTicker = lyricTicker?.trim()?.takeIf { it.isNotEmpty() }

        val prevAction = Notification.Action.Builder(
            Icon.createWithResource(this, android.R.drawable.ic_media_previous),
            "上一首",
            createActionPendingIntent(ACTION_PREV, 101)
        ).build()

        val playPauseIcon = if (currentIsPlaying) {
            android.R.drawable.ic_media_pause
        } else {
            android.R.drawable.ic_media_play
        }
        val playPauseAction = Notification.Action.Builder(
            Icon.createWithResource(this, playPauseIcon),
            if (currentIsPlaying) "暂停" else "播放",
            createActionPendingIntent(ACTION_PLAY_PAUSE, 102)
        ).build()

        val nextAction = Notification.Action.Builder(
            Icon.createWithResource(this, android.R.drawable.ic_media_next),
            "下一首",
            createActionPendingIntent(ACTION_NEXT, 103)
        ).build()

        val stopAction = Notification.Action.Builder(
            Icon.createWithResource(this, android.R.drawable.ic_menu_close_clear_cancel),
            "关闭",
            createActionPendingIntent(ACTION_STOP, 104)
        ).build()

        val mediaStyle = Notification.MediaStyle()
            .setMediaSession(mediaSession.sessionToken)
            .setShowActionsInCompactView(0, 1, 2)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val lyricForTitle = if (lockscreenLyricEnabled && isBluetoothAudioConnected()) {
            effectiveTicker
        } else {
            null
        }
        val showLyricInNotification = lyricForTitle != null
        val notifTitle = lyricForTitle ?: currentTitle
        val notifText = if (showLyricInNotification) {
            when {
                currentTitle.isNotBlank() && currentArtist.isNotBlank() ->
                    "$currentTitle - $currentArtist"
                currentTitle.isNotBlank() -> currentTitle
                else -> currentArtist
            }
        } else {
            currentArtist
        }

        builder
            .setSmallIcon(R.drawable.ic_stat_music)
            .setContentTitle(notifTitle)
            .setContentText(notifText)
            .setSubText(currentAlbum.ifBlank { null })
            .setContentIntent(contentPendingIntent)
            .setDeleteIntent(createActionPendingIntent(ACTION_STOP, 105))
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setOngoing(currentIsPlaying || (isPreparing && wantToPlay))
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setStyle(mediaStyle)
            .addAction(prevAction)
            .addAction(playPauseAction)
            .addAction(nextAction)
            .addAction(stopAction)

        if (::floatingLyricOverlay.isInitialized &&
            floatingLyricOverlay.isVisible &&
            floatingLyricOverlay.isClickThrough
        ) {
            val unlockAction = Notification.Action.Builder(
                Icon.createWithResource(this, android.R.drawable.ic_lock_lock),
                "解锁歌词",
                createActionPendingIntent(ACTION_UNLOCK_LYRIC, 106)
            ).build()
            builder.addAction(unlockAction)
        }

        val cover = resolveEffectiveCoverBitmap()
        if (cover != null && !cover.isRecycled) {
            builder.setLargeIcon(cover)
        }

        val isXiaomi = isXiaomiFamily()
        val isMeizu = isMeizuFamily()
        val statusBarTicker = if (lockscreenLyricEnabled) effectiveTicker else null

        if (isXiaomi) {
            // 仅小米系写入小米澎湃 HyperOS 超级岛 / 焦距通知媒体扩展 + 分享信息
            val extras = Bundle().apply {
                val mediaJson = JSONObject().apply {
                    put("title", currentTitle)
                    put("artist", currentArtist)
                    put("album", currentAlbum)
                    put("shareText", "正在用润音收听：$currentTitle - $currentArtist")
                    put("packageName", packageName)
                    put("isPlaying", currentIsPlaying)
                }.toString()
                putString("miui.focus.param.media", mediaJson)
                putBoolean("miui.statusBar.lyric", statusBarTicker != null)
            }
            builder.addExtras(extras)
        }

        if ((isXiaomi || isMeizu) && statusBarTicker != null) {
            builder.setTicker(statusBarTicker)
        }

        val notification = builder.build()
        if (isXiaomi || isMeizu) {
            if (statusBarTicker != null) {
                notification.flags =
                    notification.flags or FLAG_ALWAYS_SHOW_TICKER or FLAG_ONLY_UPDATE_TICKER
            } else {
                notification.flags =
                    notification.flags and (FLAG_ALWAYS_SHOW_TICKER or FLAG_ONLY_UPDATE_TICKER).inv()
            }
        }
        return notification
    }

    private fun createActionPendingIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(this, MellowPlaybackService::class.java).apply {
            this.action = action
        }
        return PendingIntent.getService(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "润音后台播放与灵动控制",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "提供后台熄屏播放保活、锁屏媒体控制及系统超级岛/原子岛状态显示"
                setShowBadge(false)
                setSound(null, null)
                enableVibration(false)
                enableLights(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun fetchCoverAsync(coverUrl: String) {
        coverExecutor.execute {
            val bitmap = decodeSquareCoverBitmap(coverUrl) ?: return@execute
            coverCache.put(coverUrl, bitmap)
            mainHandler.post {
                if (coverUrl == currentCoverUrl && hasActiveNowPlaying) {
                    currentCoverBitmap = bitmap
                    syncMediaSessionAndNotification()
                }
            }
        }
    }

    private fun decodeSquareCoverBitmap(coverUrl: String): Bitmap? {
        return try {
            val rawBytes: ByteArray? = when {
                coverUrl.startsWith("http://", ignoreCase = true) ||
                    coverUrl.startsWith("https://", ignoreCase = true) -> {
                    downloadBytes(coverUrl)
                }
                coverUrl.startsWith("content://", ignoreCase = true) -> {
                    contentResolver.openInputStream(Uri.parse(coverUrl))?.use { input ->
                        readStreamLimited(input)
                    }
                }
                coverUrl.startsWith("file://", ignoreCase = true) -> {
                    val path = Uri.parse(coverUrl).path
                    val file = if (path != null) File(path) else null
                    if (file != null && file.exists() && file.isFile) {
                        file.inputStream().use { readStreamLimited(it) }
                    } else {
                        null
                    }
                }
                else -> {
                    val f = File(coverUrl)
                    if (f.exists() && f.isFile) {
                        f.inputStream().use { readStreamLimited(it) }
                    } else {
                        null
                    }
                }
            }

            if (rawBytes == null || rawBytes.isEmpty()) return null

            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

            var sampleSize = 1
            val minDim = min(bounds.outWidth, bounds.outHeight)
            while (minDim / (sampleSize * 2) >= COVER_SIZE_PX) {
                sampleSize *= 2
            }

            val decodeOpts = BitmapFactory.Options().apply {
                inSampleSize = sampleSize
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decoded = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOpts)
                ?: return null

            val side = min(decoded.width, decoded.height)
            val x = max(0, (decoded.width - side) / 2)
            val y = max(0, (decoded.height - side) / 2)
            val cropped = if (decoded.width != decoded.height) {
                Bitmap.createBitmap(decoded, x, y, side, side).also {
                    if (it !== decoded) decoded.recycle()
                }
            } else {
                decoded
            }

            if (cropped.width == COVER_SIZE_PX && cropped.height == COVER_SIZE_PX) {
                cropped
            } else {
                Bitmap.createScaledBitmap(cropped, COVER_SIZE_PX, COVER_SIZE_PX, true).also {
                    if (it !== cropped) cropped.recycle()
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun downloadBytes(urlStr: String, depth: Int = 0): ByteArray? {
        if (depth > 3) return null
        var conn: HttpURLConnection? = null
        return try {
            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                connectTimeout = 8000
                readTimeout = 8000
                instanceFollowRedirects = true
                setRequestProperty("User-Agent", DESKTOP_USER_AGENT)
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val location = conn.getHeaderField("Location")
                if (!location.isNullOrBlank()) {
                    return downloadBytes(location, depth + 1)
                }
            }
            if (code !in 200..299) return null

            conn.inputStream.use { input ->
                readStreamLimited(input)
            }
        } catch (_: Throwable) {
            null
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Throwable) {}
        }
    }

    private fun readStreamLimited(
        input: InputStream,
        maxBytes: Int = 8 * 1024 * 1024
    ): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        while (true) {
            val read = input.read(buf)
            if (read == -1) break
            total += read
            if (total > maxBytes) return null
            out.write(buf, 0, read)
        }
        return out.toByteArray()
    }

    private fun registerAudioDeviceMonitor() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val cb = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                    refreshOutputDeviceProfile()
                }

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                    refreshOutputDeviceProfile()
                }
            }
            audioDeviceCallback = cb
            try {
                audioManager.registerAudioDeviceCallback(cb, mainHandler)
            } catch (_: Throwable) {}
        }
    }

    private fun unregisterAudioDeviceMonitor() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            audioDeviceCallback?.let { cb ->
                try {
                    audioManager.unregisterAudioDeviceCallback(cb)
                } catch (_: Throwable) {}
            }
            audioDeviceCallback = null
        }
    }

    private fun refreshOutputDeviceProfile() {
        val btNow = isBluetoothAudioConnected()
        val btChanged = (lastKnownBluetoothConnected != null && lastKnownBluetoothConnected != btNow)
        lastKnownBluetoothConnected = btNow
        activeDsp?.setHeadphoneOutput(isHeadphoneOrBluetoothConnected())
        if (btChanged && hasActiveNowPlaying) {
            try {
                updateMetadata()
                val notification = buildMediaNotification(lyricTicker = lastLyricLine.ifBlank { null })
                notificationManager.notify(NOTIFICATION_ID, notification)
            } catch (_: Throwable) {}
        }
    }

    private fun isHeadphoneOrBluetoothConnected(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return try {
                val devices = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                devices.any { dev ->
                    when (dev.type) {
                        AudioDeviceInfo.TYPE_WIRED_HEADSET,
                        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                        AudioDeviceInfo.TYPE_USB_HEADSET,
                        AudioDeviceInfo.TYPE_USB_DEVICE,
                        AudioDeviceInfo.TYPE_USB_ACCESSORY -> true
                        else -> (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
                            dev.type == AudioDeviceInfo.TYPE_HEARING_AID) ||
                            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                                dev.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
                    }
                }
            } catch (_: Throwable) {
                false
            }
        }
        @Suppress("DEPRECATION")
        return audioManager.isWiredHeadsetOn || audioManager.isBluetoothA2dpOn
    }

    private fun requestAudioFocus() {
        if (hasAudioFocus) return
        val res = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = audioFocusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                .setWillPauseWhenDucked(false)
                .setOnAudioFocusChangeListener(audioFocusListener, mainHandler)
                .build().also { audioFocusRequest = it }
            audioManager.requestAudioFocus(req)
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                audioFocusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN
            )
        }
        hasAudioFocus = (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
    }

    private fun abandonAudioFocus() {
        isAudioDucked = false
        if (!hasAudioFocus) return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            } else {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(audioFocusListener)
            }
        } catch (_: Throwable) {}
        hasAudioFocus = false
    }

    private fun acquireWakeLock() {
        try {
            wakeLock?.let { wl ->
                // 即使已持有也重新 acquire 刷新 30 分钟超时租约
                wl.acquire(WAKE_LOCK_TIMEOUT_MS)
            }
        } catch (_: Throwable) {}
        try {
            wifiLock?.let { wfl ->
                if (!wfl.isHeld) {
                    wfl.acquire()
                }
            }
        } catch (_: Throwable) {}
        lastWakeLockRenewElapsedMs = SystemClock.elapsedRealtime()
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.let { wl ->
                if (wl.isHeld) {
                    wl.release()
                }
            }
        } catch (_: Throwable) {}
        try {
            wifiLock?.let { wfl ->
                if (wfl.isHeld) {
                    wfl.release()
                }
            }
        } catch (_: Throwable) {}
    }

    private fun registerBecomingNoisyReceiver() {
        if (isBecomingNoisyRegistered) return
        try {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(becomingNoisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(becomingNoisyReceiver, filter)
            }
            isBecomingNoisyRegistered = true
        } catch (_: Throwable) {}
    }

    private fun unregisterBecomingNoisyReceiver() {
        if (!isBecomingNoisyRegistered) return
        try {
            unregisterReceiver(becomingNoisyReceiver)
        } catch (_: Throwable) {}
        isBecomingNoisyRegistered = false
    }

    private fun isActuallyPlaying(): Boolean {
        return try {
            if (!usingFallbackPlayer) {
                isPrepared && (pcmEngine?.isPlaying() == true)
            } else {
                fallbackMediaPlayer != null && isPrepared && fallbackMediaPlayer!!.isPlaying
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun startProgressUpdates() {
        mainHandler.removeCallbacks(progressRunnable)
        mainHandler.post(progressRunnable)
    }

    private fun stopProgressUpdates() {
        mainHandler.removeCallbacks(progressRunnable)
    }

    private fun notifyMediaButton(action: String) {
        mainHandler.post {
            callbackRef?.get()?.onMediaButton(action)
        }
    }
}
