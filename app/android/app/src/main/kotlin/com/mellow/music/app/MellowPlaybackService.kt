package com.mellow.music.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.MediaPlayer
import android.media.audiofx.BassBoost
import android.media.audiofx.DynamicsProcessing
import android.media.audiofx.Equalizer
import android.media.audiofx.Virtualizer
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.Uri
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.LruCache
import android.view.KeyEvent
import androidx.core.app.ServiceCompat
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.lang.ref.WeakReference
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Android 原生音频播放、硬件 DSP 音效与系统超级岛/原子岛前台服务
 *
 * 架构职责：
 * 1. 托管 android.media.MediaPlayer（支持 HTTP/HTTPS 与本地文件路径异步解码起播）；
 * 2. 基于真实 audioSessionId 挂载硬件实时音效链：
 *    - API 28+ DynamicsProcessing（10 频段 PreEq + 防削顶 Limiter）
 *    - API 24~27 Equalizer 回退映射
 *    - BassBoost（0..1000）与 Virtualizer（0..1000）
 * 3. 维护规范 MediaSession + Notification.MediaStyle（512x512 专辑封面、全量动作掩码、
 *    小米澎湃超级岛 miui.focus.param.media 扩展、状态栏歌词静默 ticker）。
 */
class MellowPlaybackService : Service() {

    interface ServiceCallback {
        fun onPositionChanged(positionMs: Long)
        fun onDurationChanged(durationMs: Long)
        fun onPlayingChanged(isPlaying: Boolean)
        fun onPlayerComplete()
        fun onMediaButton(action: String)
        fun onSeekTo(positionMs: Long)
        fun onPlaybackError(code: String, message: String)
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

        // 国产系统状态栏歌词兼容标志
        private const val FLAG_ALWAYS_SHOW_TICKER = 0x01000000
        private const val FLAG_ONLY_UPDATE_TICKER = 0x02000000

        private const val PROGRESS_INTERVAL_MS = 200L
        private const val COVER_SIZE_PX = 512

        // 10 频段标准中心频率（Hz）：31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
        private val BAND_CENTER_FREQS = floatArrayOf(
            31f, 62f, 125f, 250f, 500f, 1000f, 2000f, 4000f, 8000f, 16000f
        )

        // DynamicsProcessing PreEq 各频段上限截止频率（按几何中点精确包裹 10 个倍频程频点）
        private val BAND_CUTOFF_FREQS = floatArrayOf(
            44f, 88f, 177f, 354f, 707f, 1414f, 2828f, 5657f, 11314f, 20000f
        )

        private const val DESKTOP_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

        @Volatile
        var activeInstance: MellowPlaybackService? = null
            private set
    }

    private val binder = LocalBinder()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val coverExecutor: ExecutorService = Executors.newFixedThreadPool(2)
    private val coverCache = object : LruCache<String, Bitmap>(20) {}

    private var callbackRef: WeakReference<ServiceCallback>? = null

    private lateinit var notificationManager: NotificationManager
    private lateinit var audioManager: AudioManager
    private lateinit var mediaSession: MediaSession

    private var mediaPlayer: MediaPlayer? = null
    private var attachedAudioSessionId: Int = 0
    private var isPrepared: Boolean = false
    private var isPreparing: Boolean = false
    private var isForegroundActive: Boolean = false
    private var playSessionToken: Long = 0L
    private var pendingSeekMs: Long? = null
    private var currentVolume: Float = 0.85f

    // 音频焦点状态
    private var audioFocusRequest: AudioFocusRequest? = null
    private var hasAudioFocus: Boolean = false
    private var pausedByFocusLoss: Boolean = false
    private var isBecomingNoisyRegistered: Boolean = false

    // 硬件 DSP 音效当前状态
    private var dynamicsProcessing: DynamicsProcessing? = null
    private var legacyEqualizer: Equalizer? = null
    private var bassBoostFx: BassBoost? = null
    private var virtualizerFx: Virtualizer? = null

    private var fxEnabled: Boolean = true
    private var fxBandGainsDb: FloatArray = FloatArray(10) { 0f }
    private var fxBassBoost: Float = 0f
    private var fxSpatializer: Float = 0f

    // 当前系统媒体元数据状态
    private var currentTrackId: String = ""
    private var currentTitle: String = "润音 Mellow Music"
    private var currentArtist: String = "正在准备播放"
    private var currentAlbum: String = ""
    private var currentCoverUrl: String = ""
    private var currentCoverBitmap: Bitmap? = null
    private var currentDurationMs: Long = 0L
    private var currentPositionMs: Long = 0L
    private var currentIsPlaying: Boolean = false
    private var lastLyricLine: String = ""
    private var hasActiveNowPlaying: Boolean = false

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
                if (isActuallyPlaying()) {
                    pause()
                    notifyMediaButton("pause")
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                if (isActuallyPlaying()) {
                    pausedByFocusLoss = true
                    pause()
                    notifyMediaButton("pause")
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                try {
                    val duckVol = (currentVolume * 0.25f).coerceIn(0.0f, 1.0f)
                    mediaPlayer?.setVolume(duckVol, duckVol)
                } catch (_: Throwable) {}
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                hasAudioFocus = true
                try {
                    mediaPlayer?.setVolume(currentVolume, currentVolume)
                } catch (_: Throwable) {}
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
            val mp = mediaPlayer
            if (mp != null && isPrepared) {
                try {
                    if (mp.isPlaying) {
                        val pos = mp.currentPosition.toLong().coerceAtLeast(0L)
                        val dur = mp.duration.toLong().coerceAtLeast(0L)
                        currentPositionMs = pos
                        if (dur > 0L && dur != currentDurationMs) {
                            currentDurationMs = dur
                            callbackRef?.get()?.onDurationChanged(dur)
                        }
                        callbackRef?.get()?.onPositionChanged(pos)
                        mainHandler.postDelayed(this, PROGRESS_INTERVAL_MS)
                        return
                    }
                } catch (_: Throwable) {}
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeInstance = this
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        ensureNotificationChannel()
        initMediaSession()
        registerBecomingNoisyReceiver()
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_PREV -> notifyMediaButton("previous")
            ACTION_PLAY_PAUSE -> {
                val action = if (isActuallyPlaying() || currentIsPlaying) "pause" else "play"
                notifyMediaButton(action)
            }
            ACTION_NEXT -> notifyMediaButton("next")
            ACTION_STOP -> {
                notifyMediaButton("stop")
                clearNowPlaying()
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
        unregisterBecomingNoisyReceiver()
        abandonAudioFocus()
        releaseAudioEffects()
        releaseMediaPlayer()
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

    fun handleMediaKeyEvent(keyEvent: KeyEvent): Boolean {
        if (keyEvent.action != KeyEvent.ACTION_DOWN) return false
        return when (keyEvent.keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY -> {
                notifyMediaButton("play")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                notifyMediaButton("pause")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_HEADSETHOOK -> {
                notifyMediaButton("togglePlay")
                true
            }
            KeyEvent.KEYCODE_MEDIA_NEXT -> {
                notifyMediaButton("next")
                true
            }
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                notifyMediaButton("previous")
                true
            }
            KeyEvent.KEYCODE_MEDIA_STOP -> {
                notifyMediaButton("stop")
                true
            }
            else -> false
        }
    }

    fun play(url: String) {
        val trimmed = url.trim()
        if (trimmed.isEmpty()) {
            callbackRef?.get()?.onPlaybackError("EMPTY_URL", "音频播放地址为空")
            return
        }

        val token = ++playSessionToken
        isPrepared = false
        isPreparing = true
        pendingSeekMs = null
        pausedByFocusLoss = false
        stopProgressUpdates()

        try {
            releaseAudioEffects()
            releaseMediaPlayer()

            val mp = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .build()
                )
                setWakeMode(applicationContext, PowerManager.PARTIAL_WAKE_LOCK)
                setVolume(currentVolume, currentVolume)

                setOnPreparedListener { player ->
                    if (token != playSessionToken) {
                        try {
                            player.release()
                        } catch (_: Throwable) {}
                        return@setOnPreparedListener
                    }

                    isPreparing = false
                    isPrepared = true

                    requestAudioFocus()
                    attachAudioEffectsToSession(player.audioSessionId)
                    applyCurrentAudioEffects()

                    val seekTarget = pendingSeekMs
                    pendingSeekMs = null
                    if (seekTarget != null && seekTarget > 0) {
                        try {
                            player.seekTo(seekTarget.toInt())
                        } catch (_: Throwable) {}
                    }

                    try {
                        player.setVolume(currentVolume, currentVolume)
                        player.start()
                    } catch (e: Throwable) {
                        isPrepared = false
                        callbackRef?.get()?.onPlayingChanged(false)
                        callbackRef?.get()?.onPlaybackError("START_ERROR", e.message ?: "起播失败")
                        return@setOnPreparedListener
                    }

                    val dur = player.duration.toLong().coerceAtLeast(0L)
                    if (dur > 0L) {
                        currentDurationMs = dur
                        callbackRef?.get()?.onDurationChanged(dur)
                    }
                    currentPositionMs = player.currentPosition.toLong().coerceAtLeast(0L)
                    currentIsPlaying = true
                    hasActiveNowPlaying = true

                    callbackRef?.get()?.onPlayingChanged(true)
                    startProgressUpdates()
                    syncMediaSessionAndNotification()
                }

                setOnCompletionListener {
                    if (token != playSessionToken || isPreparing) return@setOnCompletionListener
                    stopProgressUpdates()
                    currentIsPlaying = false
                    callbackRef?.get()?.onPlayingChanged(false)
                    callbackRef?.get()?.onPlayerComplete()
                }

                setOnErrorListener { _, what, extra ->
                    if (token != playSessionToken) return@setOnErrorListener true
                    isPreparing = false
                    isPrepared = false
                    stopProgressUpdates()
                    currentIsPlaying = false
                    callbackRef?.get()?.onPlayingChanged(false)
                    callbackRef?.get()?.onPlaybackError(
                        "MEDIA_ERROR_${what}_$extra",
                        "原生音频解码或网络加载失败 ($what/$extra)"
                    )
                    true
                }
            }

            mediaPlayer = mp
            configureMediaDataSource(mp, trimmed)
            mp.prepareAsync()
        } catch (e: Throwable) {
            isPreparing = false
            isPrepared = false
            stopProgressUpdates()
            currentIsPlaying = false
            callbackRef?.get()?.onPlayingChanged(false)
            callbackRef?.get()?.onPlaybackError("PREPARE_ERROR", e.message ?: "无法加载音频源")
        }
    }

    private fun configureMediaDataSource(mp: MediaPlayer, url: String) {
        when {
            url.startsWith("http://", ignoreCase = true) ||
                url.startsWith("https://", ignoreCase = true) -> {
                val headers = hashMapOf(
                    "User-Agent" to DESKTOP_USER_AGENT
                )
                if (url.contains("music.126.net") || url.contains("163.com")) {
                    headers["Referer"] = "https://music.163.com/"
                }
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
        stopProgressUpdates()
        val mp = mediaPlayer
        if (mp != null && isPrepared) {
            try {
                if (mp.isPlaying) {
                    mp.pause()
                }
                currentPositionMs = mp.currentPosition.toLong().coerceAtLeast(0L)
            } catch (_: Throwable) {}
        }
        currentIsPlaying = false
        callbackRef?.get()?.onPlayingChanged(false)
        if (hasActiveNowPlaying) {
            syncMediaSessionAndNotification()
        }
    }

    fun resume() {
        pausedByFocusLoss = false
        val mp = mediaPlayer
        if (mp != null && isPrepared) {
            try {
                requestAudioFocus()
                if (!mp.isPlaying) {
                    mp.setVolume(currentVolume, currentVolume)
                    mp.start()
                }
                currentIsPlaying = true
                hasActiveNowPlaying = true
                callbackRef?.get()?.onPlayingChanged(true)
                startProgressUpdates()
                syncMediaSessionAndNotification()
            } catch (e: Throwable) {
                callbackRef?.get()?.onPlaybackError("RESUME_ERROR", e.message ?: "恢复播放失败")
            }
        }
    }

    fun stop() {
        playSessionToken++
        isPreparing = false
        isPrepared = false
        pendingSeekMs = null
        pausedByFocusLoss = false
        stopProgressUpdates()
        abandonAudioFocus()

        releaseAudioEffects()
        releaseMediaPlayer()

        currentIsPlaying = false
        currentPositionMs = 0L
        callbackRef?.get()?.onPlayingChanged(false)
        clearNowPlaying()
    }

    fun seek(positionMs: Long) {
        val target = positionMs.coerceAtLeast(0L)
        currentPositionMs = target
        val mp = mediaPlayer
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
            } catch (_: Throwable) {}
        } else if (isPreparing) {
            pendingSeekMs = target
        }
    }

    fun setVolume(volume: Double) {
        val clamped = volume.toFloat().coerceIn(0f, 1f)
        currentVolume = clamped
        try {
            mediaPlayer?.setVolume(clamped, clamped)
        } catch (_: Throwable) {}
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
        val trackChanged = trackId != currentTrackId || coverUrl != currentCoverUrl
        currentTrackId = trackId
        if (title.isNotBlank()) currentTitle = title
        currentArtist = artist.ifBlank { "未知歌手" }
        currentAlbum = album
        if (durationMs > 0L) currentDurationMs = durationMs
        if (positionMs >= 0L) currentPositionMs = positionMs
        currentIsPlaying = isPlaying
        hasActiveNowPlaying = true

        if (trackChanged) {
            lastLyricLine = ""
            currentCoverUrl = coverUrl
            val cached = if (coverUrl.isNotBlank()) coverCache.get(coverUrl) else null
            currentCoverBitmap = cached
            if (coverUrl.isNotBlank() && cached == null) {
                fetchCoverAsync(coverUrl)
            }
        }

        syncMediaSessionAndNotification()
    }

    fun updateLyricLine(lyric: String) {
        val clean = lyric.trim()
        if (clean.isEmpty() || clean == lastLyricLine || !hasActiveNowPlaying) return
        lastLyricLine = clean

        try {
            val notification = buildMediaNotification(lyricTicker = clean)
            notificationManager.notify(NOTIFICATION_ID, notification)
        } catch (_: Throwable) {}
    }

    fun clearNowPlaying() {
        hasActiveNowPlaying = false
        currentIsPlaying = false
        lastLyricLine = ""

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

    private fun attachAudioEffectsToSession(sessionId: Int) {
        if (sessionId <= 0) return
        if (attachedAudioSessionId == sessionId &&
            (dynamicsProcessing != null || legacyEqualizer != null)
        ) {
            return
        }

        releaseAudioEffects()
        attachedAudioSessionId = sessionId

        // 1. 10 频段 EQ + 硬件限幅器
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                val cfgBuilder = DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                    2,
                    true,
                    10,
                    false,
                    0,
                    false,
                    0,
                    true
                )
                cfgBuilder.setPreferredFrameDuration(10.0f)

                val preEq = DynamicsProcessing.Eq(true, true, 10)
                for (i in 0 until 10) {
                    val band = preEq.getBand(i)
                    band.isEnabled = true
                    band.cutoffFrequency = BAND_CUTOFF_FREQS[i]
                    band.gain = fxBandGainsDb[i]
                }
                cfgBuilder.setPreEqAllChannelsTo(preEq)

                val limiter = DynamicsProcessing.Limiter(
                    true,
                    true,
                    0,
                    1.0f,
                    60.0f,
                    10.0f,
                    -1.0f,
                    0.0f
                )
                cfgBuilder.setLimiterAllChannelsTo(limiter)

                dynamicsProcessing = DynamicsProcessing(0, sessionId, cfgBuilder.build())
            } catch (_: Throwable) {
                dynamicsProcessing = null
                attachLegacyEqualizer(sessionId)
            }
        } else {
            attachLegacyEqualizer(sessionId)
        }

        // 2. BassBoost 硬件低音增强
        try {
            bassBoostFx = BassBoost(0, sessionId)
        } catch (_: Throwable) {
            bassBoostFx = null
        }

        // 3. Virtualizer 硬件 3D 环绕声场
        try {
            virtualizerFx = Virtualizer(0, sessionId)
        } catch (_: Throwable) {
            virtualizerFx = null
        }
    }

    private fun attachLegacyEqualizer(sessionId: Int) {
        try {
            legacyEqualizer = Equalizer(0, sessionId)
        } catch (_: Throwable) {
            legacyEqualizer = null
        }
    }

    private fun applyCurrentAudioEffects() {
        val enabled = fxEnabled

        // 1. DynamicsProcessing (API 28+)
        val dp = dynamicsProcessing
        if (dp != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                dp.enabled = enabled
                if (enabled) {
                    // 计算动态防破音输入衰减补偿，避免多频段 +12dB 叠加触发失真
                    var positivePeak = 0f
                    for (g in fxBandGainsDb) {
                        if (g > positivePeak) positivePeak = g
                    }
                    val preampCompDb = if (positivePeak > 5f) {
                        -((positivePeak - 5f) * 0.45f).coerceIn(0f, 4.5f)
                    } else {
                        0f
                    }
                    dp.setInputGainAllChannelsTo(preampCompDb)

                    for (i in 0 until 10) {
                        val band = DynamicsProcessing.EqBand(
                            true,
                            BAND_CUTOFF_FREQS[i],
                            fxBandGainsDb[i]
                        )
                        dp.setPreEqBandAllChannelsTo(i, band)
                    }
                }
            } catch (_: Throwable) {}
        }

        // 2. API 24~27 Equalizer 回退插值
        val eq = legacyEqualizer
        if (eq != null) {
            try {
                eq.enabled = enabled
                if (enabled) {
                    val numBands = eq.numberOfBands.toInt()
                    val range = eq.bandLevelRange
                    val minMb = range[0].toFloat()
                    val maxMb = range[1].toFloat()
                    for (b in 0 until numBands) {
                        val centerHz = eq.getCenterFreq(b.toShort()) / 1000f
                        val gainDb = interpolateGainForFrequency(centerHz)
                        val targetMb = (gainDb * 100f).coerceIn(minMb, maxMb).roundToInt().toShort()
                        eq.setBandLevel(b.toShort(), targetMb)
                    }
                }
            } catch (_: Throwable) {}
        }

        // 3. BassBoost (0..1000)
        val bass = bassBoostFx
        if (bass != null) {
            try {
                val strength = (fxBassBoost * 1000f).roundToInt().coerceIn(0, 1000).toShort()
                if (enabled && strength > 0) {
                    bass.enabled = true
                    if (bass.strengthSupported) {
                        bass.setStrength(strength)
                    }
                } else {
                    bass.enabled = false
                }
            } catch (_: Throwable) {}
        }

        // 4. Virtualizer (0..1000)
        val virt = virtualizerFx
        if (virt != null) {
            try {
                val strength = (fxSpatializer * 1000f).roundToInt().coerceIn(0, 1000).toShort()
                if (enabled && strength > 0) {
                    virt.enabled = true
                    if (virt.strengthSupported) {
                        virt.setStrength(strength)
                    }
                } else {
                    virt.enabled = false
                }
            } catch (_: Throwable) {}
        }
    }

    private fun interpolateGainForFrequency(freqHz: Float): Float {
        if (freqHz <= BAND_CENTER_FREQS.first()) return fxBandGainsDb.first()
        if (freqHz >= BAND_CENTER_FREQS.last()) return fxBandGainsDb.last()
        for (i in 0 until BAND_CENTER_FREQS.size - 1) {
            val f0 = BAND_CENTER_FREQS[i]
            val f1 = BAND_CENTER_FREQS[i + 1]
            if (freqHz in f0..f1) {
                val ratio = (freqHz - f0) / (f1 - f0)
                return fxBandGainsDb[i] + (fxBandGainsDb[i + 1] - fxBandGainsDb[i]) * ratio
            }
        }
        return 0f
    }

    private fun releaseAudioEffects() {
        attachedAudioSessionId = 0
        try {
            dynamicsProcessing?.enabled = false
            dynamicsProcessing?.release()
        } catch (_: Throwable) {}
        dynamicsProcessing = null

        try {
            legacyEqualizer?.enabled = false
            legacyEqualizer?.release()
        } catch (_: Throwable) {}
        legacyEqualizer = null

        try {
            bassBoostFx?.enabled = false
            bassBoostFx?.release()
        } catch (_: Throwable) {}
        bassBoostFx = null

        try {
            virtualizerFx?.enabled = false
            virtualizerFx?.release()
        } catch (_: Throwable) {}
        virtualizerFx = null
    }

    private fun releaseMediaPlayer() {
        val mp = mediaPlayer
        mediaPlayer = null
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
            setMediaButtonReceiver(mediaButtonPendingIntent)
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() {
                    notifyMediaButton("play")
                }

                override fun onPause() {
                    notifyMediaButton("pause")
                }

                override fun onSkipToNext() {
                    notifyMediaButton("next")
                }

                override fun onSkipToPrevious() {
                    notifyMediaButton("previous")
                }

                override fun onStop() {
                    notifyMediaButton("stop")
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
    }

    private fun syncMediaSessionAndNotification() {
        if (!hasActiveNowPlaying) return

        try {
            if (!mediaSession.isActive) {
                mediaSession.isActive = true
            }
            updateMetadata()
            updatePlaybackState()

            val notification = buildMediaNotification()
            if (currentIsPlaying) {
                try {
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
                } catch (_: Throwable) {
                    notificationManager.notify(NOTIFICATION_ID, notification)
                }
            } else {
                if (isForegroundActive) {
                    ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_DETACH)
                    isForegroundActive = false
                }
                notificationManager.notify(NOTIFICATION_ID, notification)
            }
        } catch (_: Throwable) {}
    }

    private fun updateMetadata() {
        val builder = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, currentTitle)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, currentArtist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, currentAlbum)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, currentDurationMs.coerceAtLeast(0L))

        val bmp = currentCoverBitmap
        if (bmp != null && !bmp.isRecycled) {
            builder.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, bmp)
            builder.putBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON, bmp)
        }
        mediaSession.setMetadata(builder.build())
    }

    private fun updatePlaybackState() {
        val actions = PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_SKIP_TO_NEXT or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_SEEK_TO or
            PlaybackState.ACTION_STOP

        val state = if (currentIsPlaying) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        val speed = if (currentIsPlaying) 1.0f else 0.0f

        val playbackState = PlaybackState.Builder()
            .setActions(actions)
            .setState(state, currentPositionMs.coerceAtLeast(0L), speed, SystemClock.elapsedRealtime())
            .build()
        mediaSession.setPlaybackState(playbackState)
    }

    private fun buildMediaNotification(lyricTicker: String? = null): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPendingIntent = PendingIntent.getActivity(
            this,
            100,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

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

        builder
            .setSmallIcon(R.drawable.ic_stat_music)
            .setContentTitle(currentTitle)
            .setContentText(currentArtist)
            .setSubText(currentAlbum.ifBlank { null })
            .setContentIntent(contentPendingIntent)
            .setDeleteIntent(createActionPendingIntent(ACTION_STOP, 105))
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setOngoing(currentIsPlaying)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setStyle(mediaStyle)
            .addAction(prevAction)
            .addAction(playPauseAction)
            .addAction(nextAction)
            .addAction(stopAction)

        val cover = currentCoverBitmap
        if (cover != null && !cover.isRecycled) {
            builder.setLargeIcon(cover)
        }

        // 小米澎湃 HyperOS 超级岛 / 焦距通知媒体扩展 + 分享信息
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
            if (!lyricTicker.isNullOrBlank()) {
                putBoolean("miui.statusBar.lyric", true)
            }
        }
        builder.addExtras(extras)

        if (!lyricTicker.isNullOrBlank()) {
            builder.setTicker(lyricTicker)
        }

        val notification = builder.build()
        if (!lyricTicker.isNullOrBlank()) {
            notification.flags = notification.flags or FLAG_ALWAYS_SHOW_TICKER or FLAG_ONLY_UPDATE_TICKER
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
                coverUrl.startsWith("file://", ignoreCase = true) -> {
                    val path = Uri.parse(coverUrl).path
                    if (path != null && File(path).exists()) File(path).readBytes() else null
                }
                else -> {
                    val f = File(coverUrl)
                    if (f.exists() && f.isFile) f.readBytes() else null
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
                val out = ByteArrayOutputStream()
                val buf = ByteArray(8192)
                var total = 0
                val maxBytes = 8 * 1024 * 1024 // 限制最大 8MB 防止异常图片 OOM
                while (true) {
                    val read = input.read(buf)
                    if (read == -1) break
                    total += read
                    if (total > maxBytes) return null
                    out.write(buf, 0, read)
                }
                out.toByteArray()
            }
        } catch (_: Throwable) {
            null
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Throwable) {}
        }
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
            mediaPlayer != null && isPrepared && mediaPlayer!!.isPlaying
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
