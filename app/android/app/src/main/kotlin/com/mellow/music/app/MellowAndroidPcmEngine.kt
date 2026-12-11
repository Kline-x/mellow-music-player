package com.mellow.music.app

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * 纯原生 SDK（MediaExtractor + MediaCodec + 标准 MIXER AudioTrack）32-bit 浮点 PCM 播放引擎
 *
 * 架构特性：
 * 1. 严禁挂载任何 android.media.audiofx.* 效果器，零第三方 .so 依赖；
 * 2. AudioTrack 仅配置 USAGE_MEDIA + CONTENT_TYPE_MUSIC + ENCODING_PCM_FLOAT + MODE_STREAM，
 *    严禁传入 FLAG_LOW_LATENCY / PERFORMANCE_MODE_LOW_LATENCY / DIRECT 标志，确保 100% 走系统
 *    AudioFlinger MIXER 标准混音通路，天然服从系统物理媒体音量与静音开关，不冲崩小米 MiSound；
 * 3. 内联高保真 MellowBiquadDsp，支持 10 频段双精度 EQ / Low-Shelf / 设备感知声场 / 软限幅；
 * 4. 若打开数据源或首帧解码失败（未产出有效音频即出错），立即回调 onFallbackRequired 无缝退回
 *    零 AudioEffect 的纯净 MediaPlayer，确保全曲库播放稳定率 100%。
 */
class MellowAndroidPcmEngine(
    private val context: Context,
    private val sessionToken: Long,
    private val url: String,
    private val customHeaders: Map<String, String>? = null,
    private val dsp: MellowBiquadDsp,
    private val listener: EngineListener,
    initialPaused: Boolean = false,
    initialVolume: Float = 0.85f,
    initialSeekMs: Long? = null
) {

    interface EngineListener {
        fun onPrepared(sessionToken: Long, durationMs: Long)
        fun onDurationChanged(sessionToken: Long, durationMs: Long)
        fun onCompletion(sessionToken: Long)
        fun onFallbackRequired(sessionToken: Long, reason: String)
        fun onError(sessionToken: Long, code: String, message: String)
    }

    companion object {
        private const val DESKTOP_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"
        private const val DEQUEUE_TIMEOUT_US = 10_000L
        private const val PREPARE_TIMEOUT_MS = 8_000L
        private const val SEEK_FADE_IN_MS = 5L
        private const val TAIL_DRAIN_MAX_WAIT_MS = 1_500L
        private const val PEAK_GUARD_CEILING = 0.89125
        private const val PEAK_GUARD_RELEASE_TAU_SEC = 0.065

        // API 31+ PCM 24/32bit 常量值兼容低 compileSdk/运行判断
        private const val ENCODING_PCM_24BIT_PACKED_COMPAT = 21
        private const val ENCODING_PCM_32BIT_COMPAT = 22

        /**
         * 构造合并后的 HTTP 请求头（自定义请求头优先，自动补齐默认 User-Agent 与网易云 Referer）
         */
        fun buildMergedHttpHeaders(
            urlStr: String,
            customHeaders: Map<String, String>?
        ): HashMap<String, String> {
            val merged = HashMap<String, String>()
            var hasUserAgent = false
            var hasReferer = false

            if (customHeaders != null) {
                for ((rawKey, rawVal) in customHeaders) {
                    val key = rawKey.trim()
                    if (key.isEmpty()) continue
                    if (key.equals("User-Agent", ignoreCase = true)) hasUserAgent = true
                    if (key.equals("Referer", ignoreCase = true)) hasReferer = true
                    merged[key] = rawVal
                }
            }

            if (!hasUserAgent) {
                merged["User-Agent"] = DESKTOP_USER_AGENT
            }
            if (!hasReferer && (urlStr.contains("music.126.net") || urlStr.contains("163.com"))) {
                merged["Referer"] = "https://music.163.com/"
            }
            return merged
        }
    }

    private val lock = ReentrantLock()
    private val cond = lock.newCondition()
    private val trackLock = Any()
    private val timeoutHandler = Handler(Looper.getMainLooper())
    private val prepareCompleted = AtomicBoolean(false)
    @Volatile
    private var prepareTimeoutRunnable: Runnable? = null

    private var paused: Boolean = initialPaused
    private var released: Boolean = false
    private var pendingSeekUs: Long = if (initialSeekMs != null && initialSeekMs > 0L) {
        initialSeekMs * 1000L
    } else {
        -1L
    }

    @Volatile
    private var pendingSeekUsVolatile: Long = pendingSeekUs

    @Volatile
    private var currentVolume: Float = initialVolume.coerceIn(0f, 1f)

    @Volatile
    private var reportedPositionMs: Long = if (initialSeekMs != null && initialSeekMs > 0L) {
        initialSeekMs
    } else {
        0L
    }

    @Volatile
    private var reportedDurationMs: Long = 0L

    @Volatile
    private var hasDeliveredAudio: Boolean = false

    @Volatile
    private var audioTrack: AudioTrack? = null

    private var workerThread: Thread? = null
    private var fallbackTrackSampleRate: Int = 44100
    private var fallbackTrackChannels: Int = 2
    private var activeInputSampleRate: Int = 44100
    private var activeOutputSampleRate: Int = 44100
    private var activeOutChannels: Int = 2
    private var activeSrcChannels: Int = 2
    private var activeChannelMask: Int = 0
    private var activePcmEncoding: Int = AudioFormat.ENCODING_PCM_16BIT
    private var activeDeclaredBitWidth: Int = 0
    private var resolved24BitContainerMode: Int = 0 // 0=未确定, 1=紧凑3字节, 2=4字节左对齐Q31, 3=4字节右对齐24-in-32
    private var hasConfirmedOutputFormat: Boolean = false
    private var hasPassedFirstNonSilentSanity: Boolean = false
    private var leadingSilentFrames: Int = 0
    private var targetTrackBufFrames: Int = 4410

    // 高采样率 (>48kHz 母带) 抗混叠低通滤波与跨帧连续 Hermite 重采样状态（仅由解码线程访问）
    private var resampleEnabled: Boolean = false
    private var resampleStep: Double = 1.0
    private var resampleFracPos: Double = 0.0
    private val resampleHistory = FloatArray(3 * 2)
    private var resampleScratch = FloatArray(8192)
    private val aaB0 = DoubleArray(2)
    private val aaB1 = DoubleArray(2)
    private val aaB2 = DoubleArray(2)
    private val aaA1 = DoubleArray(2)
    private val aaA2 = DoubleArray(2)
    private val aaZ1 = DoubleArray(4)
    private val aaZ2 = DoubleArray(4)

    // 精确帧累计与进度基准（仅由解码线程写入）
    private var seekBaseUs: Long = if (initialSeekMs != null && initialSeekMs > 0L) {
        initialSeekMs * 1000L
    } else {
        0L
    }
    private var writtenFramesSinceSeek: Long = 0L
    private var totalTrackFramesWritten: Long = 0L
    private var trackHeadBaseFrames: Long = 0L
    private var framesWrittenSinceTrackReset: Long = 0L
    private var awaitingSeekPtsCalibration: Boolean = false
    private var fadeInTotalFrames: Int = 0
    private var fadeInFramesRemaining: Int = 0

    // 复用浮点转换缓冲区，避免高频 GC
    private var floatScratch = FloatArray(8192)
    private var downmixScratch = FloatArray(8192)
    private var transparentLimiterGain: Double = 1.0

    fun start() {
        val t = Thread({ runDecodeLoop() }, "MellowPcmDecoder-$sessionToken")
        t.priority = Thread.NORM_PRIORITY + 1
        workerThread = t
        t.start()
    }

    fun pause() {
        lock.withLock {
            if (released) return
            paused = true
            cond.signalAll()
        }
        synchronized(trackLock) {
            val track = audioTrack ?: return
            try {
                if (track.state == AudioTrack.STATE_INITIALIZED &&
                    track.playState == AudioTrack.PLAYSTATE_PLAYING
                ) {
                    track.pause()
                }
            } catch (_: Throwable) {}
        }
    }

    fun resume() {
        lock.withLock {
            if (released) return
            paused = false
            cond.signalAll()
        }
        synchronized(trackLock) {
            val track = audioTrack ?: return
            try {
                if (track.state == AudioTrack.STATE_INITIALIZED &&
                    track.playState != AudioTrack.PLAYSTATE_PLAYING
                ) {
                    track.setVolume(currentVolume)
                    track.play()
                }
            } catch (_: Throwable) {}
        }
    }

    fun seekTo(positionMs: Long) {
        val clampedMs = positionMs.coerceAtLeast(0L)
        val dur = reportedDurationMs
        val targetMs = if (dur > 0L) min(clampedMs, dur) else clampedMs
        val targetUs = targetMs * 1000L
        lock.withLock {
            if (released) return
            pendingSeekUs = targetUs
            pendingSeekUsVolatile = targetUs
            reportedPositionMs = targetMs
            cond.signalAll()
        }
    }

    fun setVolume(volume: Float) {
        val clamped = volume.coerceIn(0f, 1f)
        currentVolume = clamped
        synchronized(trackLock) {
            val track = audioTrack ?: return
            try {
                if (track.state == AudioTrack.STATE_INITIALIZED) {
                    track.setVolume(clamped)
                }
            } catch (_: Throwable) {}
        }
    }

    fun getPositionMs(): Long {
        val pending = pendingSeekUsVolatile
        if (pending >= 0L) {
            return pending / 1000L
        }
        return reportedPositionMs.coerceAtLeast(0L)
    }

    fun getDurationMs(): Long = reportedDurationMs.coerceAtLeast(0L)

    fun isPlaying(): Boolean {
        if (isReleasedOrPaused()) return false
        return synchronized(trackLock) {
            val track = audioTrack
            track != null &&
                track.state == AudioTrack.STATE_INITIALIZED &&
                track.playState == AudioTrack.PLAYSTATE_PLAYING
        }
    }

    /**
     * 非阻塞快速释放引擎：立即中断播放与唤醒休眠线程，底层硬件句柄由解码线程安全销毁
     */
    fun release() {
        prepareCompleted.set(true)
        prepareTimeoutRunnable?.let { timeoutHandler.removeCallbacks(it) }
        prepareTimeoutRunnable = null

        lock.withLock {
            if (released) return
            released = true
            cond.signalAll()
        }
        synchronized(trackLock) {
            val track = audioTrack
            if (track != null) {
                try {
                    if (track.state == AudioTrack.STATE_INITIALIZED) {
                        track.pause()
                        track.flush()
                    }
                } catch (_: Throwable) {}
            }
        }
        try {
            workerThread?.interrupt()
        } catch (_: Throwable) {}
    }

    private fun isReleased(): Boolean = lock.withLock { released }

    private fun isReleasedOrPaused(): Boolean = lock.withLock { released || paused }

    private fun runDecodeLoop() {
        // 明确无法由 MediaExtractor 稳定打开的 HLS 播放列表等流直接回退纯净 MediaPlayer
        if (url.contains(".m3u8", ignoreCase = true) || url.contains(".pls", ignoreCase = true)) {
            if (!isReleased()) {
                listener.onFallbackRequired(sessionToken, "流媒体播放列表走纯净 MediaPlayer 回退")
            }
            return
        }

        var extractor: MediaExtractor? = null
        var codec: MediaCodec? = null

        try {
            val ext = MediaExtractor()
            extractor = ext

            // 8s 连接准备超时守卫：超时未完成立即置 released = true 并触发回退或报错，杜绝僵尸线程泄露
            prepareCompleted.set(false)
            val timeoutTask = Runnable {
                if (prepareCompleted.compareAndSet(false, true) && !isReleased()) {
                    release()
                    if (!hasDeliveredAudio) {
                        listener.onFallbackRequired(sessionToken, "音频源连接准备超时 (>8s)")
                    } else {
                        listener.onError(sessionToken, "PCM_PREPARE_TIMEOUT", "音频源连接准备超时 (>8s)")
                    }
                }
            }
            prepareTimeoutRunnable = timeoutTask
            timeoutHandler.postDelayed(timeoutTask, PREPARE_TIMEOUT_MS)
            try {
                configureExtractorDataSource(ext, url)
            } finally {
                prepareCompleted.compareAndSet(false, true)
                timeoutHandler.removeCallbacks(timeoutTask)
                if (prepareTimeoutRunnable === timeoutTask) {
                    prepareTimeoutRunnable = null
                }
            }

            if (isReleased()) return

            var audioTrackIndex = -1
            var trackFormat: MediaFormat? = null
            var audioMime: String? = null
            val trackCount = ext.trackCount
            for (i in 0 until trackCount) {
                val fmt = ext.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME)
                if (mime != null && mime.startsWith("audio/", ignoreCase = true)) {
                    audioTrackIndex = i
                    trackFormat = fmt
                    audioMime = mime
                    break
                }
            }

            if (audioTrackIndex < 0 || trackFormat == null || audioMime == null) {
                if (!isReleased()) {
                    listener.onFallbackRequired(sessionToken, "未识别到原生音频音轨")
                }
                return
            }

            ext.selectTrack(audioTrackIndex)

            if (trackFormat.containsKey(MediaFormat.KEY_DURATION)) {
                val durUs = trackFormat.getLong(MediaFormat.KEY_DURATION)
                if (durUs > 0L) {
                    reportedDurationMs = durUs / 1000L
                }
            }
            fallbackTrackSampleRate = readIntAttribute(trackFormat, MediaFormat.KEY_SAMPLE_RATE)
                ?.coerceIn(8000, 384000) ?: 44100
            fallbackTrackChannels = readIntAttribute(trackFormat, MediaFormat.KEY_CHANNEL_COUNT)
                ?.coerceAtLeast(1) ?: 2
            activeChannelMask = readChannelMask(trackFormat, null)
            activeInputSampleRate = fallbackTrackSampleRate
            activeOutputSampleRate = computeTargetOutputSampleRate(fallbackTrackSampleRate)
            activeSrcChannels = fallbackTrackChannels
            activeOutChannels = fallbackTrackChannels.coerceIn(1, 2)

            // 废除强制注入 ENCODING_PCM_FLOAT：统一使用源文件原生 MediaFormat 配置解码器，
            // 并严禁在收到真实 outputFormat 前采信输入 trackFormat 的 pcm-encoding
            val dec = MediaCodec.createDecoderByType(audioMime)
            codec = dec
            val nativeTrackFormat = ext.getTrackFormat(audioTrackIndex)
            dec.configure(nativeTrackFormat, null, null, 0)
            dec.start()

            if (isReleased()) return

            hasConfirmedOutputFormat = false
            hasPassedFirstNonSilentSanity = false
            leadingSilentFrames = 0
            resolved24BitContainerMode = 0
            resetResamplerState()

            // 如果起播前已附带了 seek 目标，第一时间执行初始 seek
            consumeInitialSeekIfNeeded(ext, dec)

            val bufferInfo = MediaCodec.BufferInfo()
            var sawInputEOS = false
            var sawOutputEOS = false

            decodeOuter@ while (!isReleased()) {
                // 处理等待暂停或待执行 Seek
                val seekTargetUs = waitPauseAndConsumeSeek()
                if (isReleased()) break@decodeOuter

                if (seekTargetUs >= 0L) {
                    applySeekLockedResult(ext, dec, seekTargetUs)
                    sawInputEOS = false
                    sawOutputEOS = false
                }

                if (sawOutputEOS) {
                    // 正常播放到曲尾，等待 AudioTrack 将最后缓冲区排空播放完毕
                    val completedCleanly = drainAudioTrackTail(ext, dec)
                    if (isReleased()) break@decodeOuter
                    if (!completedCleanly) {
                        // 等待排空期间收到了用户 Seek，重置 EOS 继续循环解码
                        sawInputEOS = false
                        sawOutputEOS = false
                        continue@decodeOuter
                    }

                    if (!hasDeliveredAudio) {
                        listener.onFallbackRequired(sessionToken, "解码未产出有效音频帧")
                    } else {
                        val finalDur = reportedDurationMs
                        if (finalDur > 0L) {
                            reportedPositionMs = finalDur
                        }
                        listener.onCompletion(sessionToken)
                    }
                    break@decodeOuter
                }

                // 1. 送入压缩数据包
                if (!sawInputEOS) {
                    val inputIndex = dec.dequeueInputBuffer(DEQUEUE_TIMEOUT_US)
                    if (inputIndex >= 0) {
                        val inputBuf = dec.getInputBuffer(inputIndex)
                        if (inputBuf != null) {
                            inputBuf.clear()
                            val sampleSize = ext.readSampleData(inputBuf, 0)
                            if (sampleSize < 0) {
                                dec.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    0,
                                    0L,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                )
                                sawInputEOS = true
                            } else {
                                val ptsUs = ext.sampleTime.coerceAtLeast(0L)
                                dec.queueInputBuffer(inputIndex, 0, sampleSize, ptsUs, 0)
                                ext.advance()
                            }
                        }
                    }
                }

                if (isReleased()) break@decodeOuter

                // 2. 取出解码后原始 PCM 并过实时浮点 DSP 链写入 AudioTrack
                val outputIndex = dec.dequeueOutputBuffer(bufferInfo, DEQUEUE_TIMEOUT_US)
                when {
                    outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        // 无输出就绪，继续轮转
                    }
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        hasConfirmedOutputFormat = true
                        handleOutputFormatChanged(dec.outputFormat)
                    }
                    outputIndex >= 0 -> {
                        val isCodecConfig =
                            (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val outBuf = if (!isCodecConfig && bufferInfo.size > 0) {
                            dec.getOutputBuffer(outputIndex)
                        } else {
                            null
                        }

                        var interruptedBySeek = false
                        var triggeredFormatMismatch = false
                        if (outBuf != null) {
                            // Seek 后捕获首帧真实解码 PTS 校准 seekBaseUs，消除关键帧对齐漂移
                            if (awaitingSeekPtsCalibration) {
                                awaitingSeekPtsCalibration = false
                                if (bufferInfo.presentationTimeUs >= 0L) {
                                    seekBaseUs = bufferInfo.presentationTimeUs
                                    writtenFramesSinceSeek = 0L
                                    val calibratedMs = (seekBaseUs / 1000L).coerceAtLeast(0L)
                                    val dur = reportedDurationMs
                                    reportedPositionMs = if (dur > 0L) min(calibratedMs, dur) else calibratedMs
                                }
                            }

                            if (!hasConfirmedOutputFormat || audioTrack == null) {
                                hasConfirmedOutputFormat = true
                                handleOutputFormatChanged(dec.outputFormat)
                            }

                            val rawSamples = decodeRawPcmToScratch(
                                buf = outBuf,
                                offset = bufferInfo.offset,
                                sizeBytes = bufferInfo.size
                            )
                            if (rawSamples > 0) {
                                var skipSilentLead = false
                                if (!hasPassedFirstNonSilentSanity) {
                                    when (inspectPcmSanity(floatScratch, rawSamples)) {
                                        SanityResult.MISMATCH -> {
                                            triggeredFormatMismatch = true
                                        }
                                        SanityResult.SILENT -> {
                                            leadingSilentFrames++
                                            if (leadingSilentFrames <= 8 && !hasDeliveredAudio) {
                                                skipSilentLead = true
                                            } else {
                                                hasPassedFirstNonSilentSanity = true
                                            }
                                        }
                                        SanityResult.OK -> {
                                            hasPassedFirstNonSilentSanity = true
                                        }
                                    }
                                }

                                if (!triggeredFormatMismatch && !skipSilentLead) {
                                    val downmixedSamples = downmixScratchToOutChannels(rawSamples)
                                    val outputSamples = resampleInterleavedFloat(
                                        downmixedSamples,
                                        activeOutChannels
                                    )
                                    if (outputSamples > 0) {
                                        val dspApplied = dsp.process(
                                            floatScratch,
                                            outputSamples,
                                            activeOutChannels
                                        )
                                        if (!dspApplied) {
                                            // Bypass 直通态使用轻量透明包络护栏，<=0.89125 零染色直通，过冲平滑下潜
                                            applyTransparentPeakGuard(
                                                floatScratch,
                                                outputSamples,
                                                activeOutChannels,
                                                activeOutputSampleRate
                                            )
                                        } else {
                                            transparentLimiterGain = 1.0
                                        }
                                        if (fadeInFramesRemaining > 0) {
                                            applyLinearFadeIn(
                                                floatScratch,
                                                outputSamples,
                                                activeOutChannels
                                            )
                                        }
                                        interruptedBySeek = writeSamplesToTrack(
                                            floatScratch,
                                            outputSamples
                                        )
                                    }
                                }
                            }
                        }

                        dec.releaseOutputBuffer(outputIndex, false)

                        if (triggeredFormatMismatch) {
                            if (!isReleased()) {
                                if (!hasDeliveredAudio) {
                                    listener.onFallbackRequired(sessionToken, "PCM_FORMAT_MISMATCH")
                                } else {
                                    listener.onError(
                                        sessionToken,
                                        "PCM_FORMAT_MISMATCH",
                                        "音频 PCM 格式校验异常"
                                    )
                                }
                            }
                            break@decodeOuter
                        }

                        if (interruptedBySeek) {
                            continue@decodeOuter
                        }

                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            sawOutputEOS = true
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            if (!isReleased()) {
                if (!hasDeliveredAudio) {
                    listener.onFallbackRequired(
                        sessionToken,
                        t.message ?: "MediaExtractor/MediaCodec 解码异常"
                    )
                } else {
                    listener.onError(
                        sessionToken,
                        "PCM_DECODE_ERROR",
                        t.message ?: "原生 PCM 音频解码异常"
                    )
                }
            }
        } finally {
            releaseInternalResources(codec, extractor)
        }
    }

    private fun configureExtractorDataSource(extractor: MediaExtractor, urlStr: String) {
        when {
            urlStr.startsWith("http://", ignoreCase = true) ||
                urlStr.startsWith("https://", ignoreCase = true) -> {
                val headers = buildMergedHttpHeaders(urlStr, customHeaders)
                extractor.setDataSource(urlStr, headers)
            }
            urlStr.startsWith("content://", ignoreCase = true) -> {
                extractor.setDataSource(context, Uri.parse(urlStr), null)
            }
            urlStr.startsWith("file://", ignoreCase = true) -> {
                val path = Uri.parse(urlStr).path
                    ?: throw IllegalArgumentException("无效本地文件 URI: $urlStr")
                val file = File(path)
                if (!file.exists() || !file.canRead()) {
                    throw IllegalStateException("本地音频文件不存在或不可读: $path")
                }
                extractor.setDataSource(path)
            }
            else -> {
                val file = File(urlStr)
                if (!file.exists() || !file.canRead()) {
                    throw IllegalStateException("本地音频文件不存在或不可读: $urlStr")
                }
                extractor.setDataSource(file.absolutePath)
            }
        }
    }

    private fun consumeInitialSeekIfNeeded(extractor: MediaExtractor, codec: MediaCodec) {
        val initSeek = lock.withLock {
            val s = pendingSeekUs
            if (s >= 0L) {
                pendingSeekUs = -1L
                pendingSeekUsVolatile = -1L
            }
            s
        }
        if (initSeek >= 0L) {
            try {
                extractor.seekTo(initSeek, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                codec.flush()
                resetResamplerState()
                seekBaseUs = initSeek
                writtenFramesSinceSeek = 0L
                reportedPositionMs = initSeek / 1000L
                awaitingSeekPtsCalibration = true
                armSeekFadeIn()
            } catch (_: Throwable) {}
        }
    }

    private fun armSeekFadeIn() {
        val frames = ((activeOutputSampleRate.coerceAtLeast(8000) * SEEK_FADE_IN_MS) / 1000L)
            .toInt()
            .coerceAtLeast(1)
        fadeInTotalFrames = frames
        fadeInFramesRemaining = frames
    }

    private fun applyLinearFadeIn(pcm: FloatArray, sampleCount: Int, chCount: Int) {
        if (fadeInFramesRemaining <= 0 || fadeInTotalFrames <= 0 || chCount <= 0) return
        val totalFrames = sampleCount / chCount
        var f = 0
        while (f < totalFrames && fadeInFramesRemaining > 0) {
            val done = fadeInTotalFrames - fadeInFramesRemaining
            val gain = done.toFloat() / fadeInTotalFrames.toFloat()
            val base = f * chCount
            for (c in 0 until chCount) {
                pcm[base + c] *= gain
            }
            fadeInFramesRemaining--
            f++
        }
    }

    private fun updateTransparentLimiterGain(peak: Double, releaseAlpha: Double): Double {
        val desiredGain = if (peak > PEAK_GUARD_CEILING) PEAK_GUARD_CEILING / peak else 1.0
        if (desiredGain < transparentLimiterGain) {
            transparentLimiterGain = desiredGain
        } else if (desiredGain > transparentLimiterGain) {
            transparentLimiterGain =
                desiredGain + releaseAlpha * (transparentLimiterGain - desiredGain)
            if (desiredGain >= 1.0 && transparentLimiterGain > 0.999999) {
                transparentLimiterGain = 1.0
            }
        }
        return transparentLimiterGain
    }

    private fun applyTransparentPeakGuard(
        pcm: FloatArray,
        sampleCount: Int,
        chCount: Int,
        sampleRate: Int
    ) {
        if (sampleCount <= 0 || chCount <= 0) return
        val safeRate = sampleRate.coerceAtLeast(8000).toDouble()
        val releaseAlpha = exp(-1.0 / (safeRate * PEAK_GUARD_RELEASE_TAU_SEC))

        if (chCount == 1) {
            for (i in 0 until sampleCount) {
                val raw = pcm[i]
                val finite = raw.isFinite()
                val x = if (finite) raw.toDouble() else 0.0
                val gain = updateTransparentLimiterGain(abs(x), releaseAlpha)
                if (gain < 1.0) {
                    pcm[i] = (x * gain).toFloat()
                } else if (!finite) {
                    pcm[i] = 0f
                }
            }
            return
        }

        val limit = sampleCount - (sampleCount % 2)
        var i = 0
        while (i < limit) {
            val rawL = pcm[i]
            val rawR = pcm[i + 1]
            val finL = rawL.isFinite()
            val finR = rawR.isFinite()
            val l = if (finL) rawL.toDouble() else 0.0
            val r = if (finR) rawR.toDouble() else 0.0
            val peak = max(abs(l), abs(r))
            val gain = updateTransparentLimiterGain(peak, releaseAlpha)
            if (gain < 1.0) {
                pcm[i] = (l * gain).toFloat()
                pcm[i + 1] = (r * gain).toFloat()
            } else {
                if (!finL) pcm[i] = 0f
                if (!finR) pcm[i + 1] = 0f
            }
            i += 2
        }
        if (limit < sampleCount) {
            val rawTail = pcm[limit]
            val finTail = rawTail.isFinite()
            val x = if (finTail) rawTail.toDouble() else 0.0
            val gain = updateTransparentLimiterGain(abs(x), releaseAlpha)
            if (gain < 1.0) {
                pcm[limit] = (x * gain).toFloat()
            } else if (!finTail) {
                pcm[limit] = 0f
            }
        }
    }

    private fun waitPauseAndConsumeSeek(): Long {
        lock.withLock {
            while (!released) {
                if (pendingSeekUs >= 0L) {
                    return pendingSeekUs
                }
                // 首帧音频尚未送达（尚未触发 listener.onPrepared）时，绝不因 paused == true 阻塞在解码前，
                // 确保解码器先完成首帧解码、建好 AudioTrack 并回调 onPrepared，再于 writeSamplesToTrack 内安全暂停
                if (!paused || !hasDeliveredAudio) {
                    return -1L
                }
                try {
                    cond.await()
                } catch (_: InterruptedException) {
                    if (released) return -1L
                }
            }
            return -1L
        }
    }

    private fun applySeekLockedResult(
        extractor: MediaExtractor,
        codec: MediaCodec,
        targetUs: Long
    ) {
        // 先暂停并清空 AudioTrack 残留缓冲与位置基准，再驱动 MediaExtractor/MediaCodec 跳转
        synchronized(trackLock) {
            val track = audioTrack
            if (track != null && track.state == AudioTrack.STATE_INITIALIZED) {
                try {
                    track.pause()
                    track.flush()
                    trackHeadBaseFrames = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                } catch (_: Throwable) {
                    trackHeadBaseFrames = 0L
                }
            } else {
                trackHeadBaseFrames = 0L
            }
            framesWrittenSinceTrackReset = 0L
            totalTrackFramesWritten = 0L
        }

        try {
            extractor.seekTo(targetUs, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
            codec.flush()
        } catch (_: Throwable) {}

        resetResamplerState()
        dsp.resetState()
        seekBaseUs = targetUs
        writtenFramesSinceSeek = 0L
        reportedPositionMs = targetUs / 1000L
        awaitingSeekPtsCalibration = true
        armSeekFadeIn()

        synchronized(trackLock) {
            val track = audioTrack
            if (track != null && track.state == AudioTrack.STATE_INITIALIZED &&
                !isReleasedOrPaused() && hasDeliveredAudio
            ) {
                try {
                    track.setVolume(currentVolume)
                    track.play()
                } catch (_: Throwable) {}
            }
        }

        lock.withLock {
            if (pendingSeekUs == targetUs) {
                pendingSeekUs = -1L
                pendingSeekUsVolatile = -1L
            }
        }
    }

    private fun computeTargetOutputSampleRate(inRate: Int): Int {
        val nativeRate = try {
            AudioTrack.getNativeOutputSampleRate(AudioManager.STREAM_MUSIC).coerceIn(44100, 48000)
        } catch (_: Throwable) {
            48000
        }
        return if (inRate > nativeRate) nativeRate else inRate
    }

    private fun handleOutputFormatChanged(fmt: MediaFormat) {
        if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
            val durUs = fmt.getLong(MediaFormat.KEY_DURATION)
            if (durUs > 0L) {
                val durMs = durUs / 1000L
                if (durMs != reportedDurationMs) {
                    reportedDurationMs = durMs
                    if (hasDeliveredAudio && !isReleased()) {
                        listener.onDurationChanged(sessionToken, durMs)
                    }
                }
            }
        }

        val newInRate = readIntAttribute(fmt, MediaFormat.KEY_SAMPLE_RATE)
            ?.coerceIn(8000, 384000) ?: fallbackTrackSampleRate
        val newSrcCh = readIntAttribute(fmt, MediaFormat.KEY_CHANNEL_COUNT)
            ?.coerceAtLeast(1) ?: fallbackTrackChannels
        val newOutCh = newSrcCh.coerceIn(1, 2)
        val newOutRate = computeTargetOutputSampleRate(newInRate)
        val newMask = readChannelMask(fmt, null)
        if (newMask != 0) {
            activeChannelMask = newMask
        }
        val newEnc = readPcmEncoding(fmt)
        val newBitWidth = readExplicitBitWidth(fmt)

        val needReconfigurePipeline = (audioTrack == null) ||
            (newInRate != activeInputSampleRate) ||
            (newOutRate != activeOutputSampleRate) ||
            (newOutCh != activeOutChannels)
        val needRebuildTrack = (audioTrack == null) ||
            (newOutRate != activeOutputSampleRate) ||
            (newOutCh != activeOutChannels)
        val formatChangedForContainer = (newEnc != activePcmEncoding) ||
            (newSrcCh != activeSrcChannels) ||
            (newBitWidth != activeDeclaredBitWidth)

        val prevOutRate = activeOutputSampleRate
        activeInputSampleRate = newInRate
        activeOutputSampleRate = newOutRate
        activeSrcChannels = newSrcCh
        activeOutChannels = newOutCh
        activePcmEncoding = newEnc
        activeDeclaredBitWidth = newBitWidth
        if (formatChangedForContainer) {
            resolved24BitContainerMode = 0
        }

        if (needReconfigurePipeline) {
            if (writtenFramesSinceSeek > 0L) {
                seekBaseUs += (writtenFramesSinceSeek * 1_000_000L) / prevOutRate.coerceAtLeast(8000)
                writtenFramesSinceSeek = 0L
            }
            configureResampler(activeInputSampleRate, activeOutputSampleRate, activeOutChannels)
            dsp.configureFormat(activeOutputSampleRate, activeOutChannels)
            if (!hasDeliveredAudio && fadeInFramesRemaining > 0) {
                armSeekFadeIn()
            }
            if (needRebuildTrack) {
                rebuildAudioTrack(activeOutputSampleRate, activeOutChannels)
            }
        }
    }

    private fun rebuildAudioTrack(sampleRate: Int, outChannels: Int) {
        val oldTrack = synchronized(trackLock) {
            val prev = audioTrack
            audioTrack = null
            prev
        }
        if (oldTrack != null) {
            try {
                if (oldTrack.state == AudioTrack.STATE_INITIALIZED) {
                    oldTrack.pause()
                    oldTrack.flush()
                    oldTrack.stop()
                }
            } catch (_: Throwable) {}
            try {
                oldTrack.release()
            } catch (_: Throwable) {}
        }

        val channelMask = if (outChannels == 1) {
            AudioFormat.CHANNEL_OUT_MONO
        } else {
            AudioFormat.CHANNEL_OUT_STEREO
        }

        val minBufBytes = AudioTrack.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_FLOAT
        ).coerceAtLeast(outChannels * 4 * 1024)

        // 配置约 100ms 稳健浮点缓冲，对抗熄屏调度/GC 抖动，确保零欠载爆音
        val targetBytes = max(minBufBytes * 2, (sampleRate / 10) * outChannels * 4)
        val frameBytes = outChannels * 4
        val alignedBytes = ((targetBytes + frameBytes - 1) / frameBytes) * frameBytes
        targetTrackBufFrames = alignedBytes / frameBytes

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()

        val format = AudioFormat.Builder()
            .setSampleRate(sampleRate)
            .setChannelMask(channelMask)
            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
            .build()

        // 严禁设置 FLAG_LOW_LATENCY / PERFORMANCE_MODE_LOW_LATENCY / DIRECT，确保进入标准 MIXER
        val newTrack = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val builder = AudioTrack.Builder()
                .setAudioAttributes(attrs)
                .setAudioFormat(format)
                .setBufferSizeInBytes(alignedBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_NONE)
            }
            builder.build()
        } else {
            @Suppress("DEPRECATION")
            AudioTrack(
                attrs,
                format,
                alignedBytes,
                AudioTrack.MODE_STREAM,
                AudioManager.AUDIO_SESSION_ID_GENERATE
            )
        }

        if (newTrack.state != AudioTrack.STATE_INITIALIZED) {
            try {
                newTrack.release()
            } catch (_: Throwable) {}
            throw IllegalStateException("AudioTrack 初始化失败 (rate=$sampleRate, ch=$outChannels)")
        }

        newTrack.setVolume(currentVolume)
        totalTrackFramesWritten = 0L
        trackHeadBaseFrames = 0L
        framesWrittenSinceTrackReset = 0L

        synchronized(trackLock) {
            if (!released) {
                audioTrack = newTrack
                if (hasDeliveredAudio && !isReleasedOrPaused()) {
                    newTrack.play()
                }
            } else {
                try {
                    newTrack.release()
                } catch (_: Throwable) {}
            }
        }
    }

    private fun readTrackHeadFrames(track: AudioTrack): Long {
        return try {
            val rawHead = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
            if (rawHead < trackHeadBaseFrames) {
                trackHeadBaseFrames = 0L
            }
            rawHead
        } catch (_: Throwable) {
            trackHeadBaseFrames
        }
    }

    private fun computeAudiblePositionMs(track: AudioTrack?): Long {
        val rate = activeOutputSampleRate.coerceAtLeast(8000)
        val audibleFrames = if (track != null && track.state == AudioTrack.STATE_INITIALIZED) {
            val rawHead = readTrackHeadFrames(track)
            val playedSinceReset = (rawHead - trackHeadBaseFrames).coerceAtLeast(0L)
            val bufferedFrames = (framesWrittenSinceTrackReset - playedSinceReset).coerceAtLeast(0L)
            (writtenFramesSinceSeek - bufferedFrames).coerceAtLeast(0L)
        } else {
            writtenFramesSinceSeek
        }
        val elapsedUs = (audibleFrames * 1_000_000L) / rate
        val computedMs = ((seekBaseUs + elapsedUs) / 1000L).coerceAtLeast(0L)
        val dur = reportedDurationMs
        return if (dur > 0L) min(computedMs, dur) else computedMs
    }

    private fun writeSamplesToTrack(samples: FloatArray, totalSamples: Int): Boolean {
        val track = synchronized(trackLock) { audioTrack } ?: return false

        // 首次正式输出音频：先同步 Prepared 与精准起点 (seek 目标或 0L)，随后拉起 AudioTrack
        if (!hasDeliveredAudio) {
            hasDeliveredAudio = true
            val startPosMs = (seekBaseUs / 1000L).coerceAtLeast(0L)
            reportedPositionMs = startPosMs
            if (!isReleased()) {
                listener.onPrepared(sessionToken, reportedDurationMs)
            }
            synchronized(trackLock) {
                val active = audioTrack
                if (active != null && active.state == AudioTrack.STATE_INITIALIZED && !isReleasedOrPaused()) {
                    active.setVolume(currentVolume)
                    active.play()
                }
            }
        }

        var offset = 0
        val outCh = activeOutChannels
        while (offset < totalSamples && !isReleased()) {
            val needBreakForSeekOrPause = lock.withLock {
                while (!released && paused && pendingSeekUs < 0L) {
                    try {
                        cond.await()
                    } catch (_: InterruptedException) {
                        if (released) return true
                    }
                }
                released || pendingSeekUs >= 0L
            }
            if (needBreakForSeekOrPause) {
                return lock.withLock { pendingSeekUs >= 0L }
            }

            // WRITE_NON_BLOCKING + 12ms 条件等待，避免 WRITE_BLOCKING 在暂停/Seek 时卡住解码线程
            val written = track.write(
                samples,
                offset,
                totalSamples - offset,
                AudioTrack.WRITE_NON_BLOCKING
            )

            if (written > 0) {
                offset += written
                val frames = (written / outCh).toLong()
                writtenFramesSinceSeek += frames
                framesWrittenSinceTrackReset += frames
                totalTrackFramesWritten += frames
                reportedPositionMs = computeAudiblePositionMs(track)
            } else if (written == 0) {
                reportedPositionMs = computeAudiblePositionMs(track)
                lock.withLock {
                    if (!released && !paused && pendingSeekUs < 0L) {
                        try {
                            cond.await(12L, TimeUnit.MILLISECONDS)
                        } catch (_: InterruptedException) {
                            if (released) return false
                        }
                    }
                }
            } else {
                // AudioTrack 写入返回错误码（如 ERROR_DEAD_OBJECT），退出交由上层处理
                throw IllegalStateException("AudioTrack 写入异常错误码: $written")
            }
        }
        return lock.withLock { pendingSeekUs >= 0L }
    }

    /**
     * 曲尾排空等待：放宽至 1500ms 并结合硬件头连续无增长判定，防止蓝牙/深缓冲吞尾音
     * 返回 true 表示自然播完，返回 false 表示中途触发了新 Seek
     */
    private fun drainAudioTrackTail(extractor: MediaExtractor, codec: MediaCodec): Boolean {
        val track = synchronized(trackLock) { audioTrack } ?: return true
        if (track.state != AudioTrack.STATE_INITIALIZED || framesWrittenSinceTrackReset <= 0L) {
            return true
        }

        try {
            if (!isReleasedOrPaused()) {
                track.stop()
            }
        } catch (_: Throwable) {
            return true
        }

        val bufDurationMs = (targetTrackBufFrames * 1000L) / activeOutputSampleRate.coerceAtLeast(8000)
        val maxWaitMs = max(TAIL_DRAIN_MAX_WAIT_MS, bufDurationMs + 500L)
        var waitedMs = 0L
        var lastHeadFrames = -1L
        var stagnantCount = 0

        while (!isReleased() && waitedMs < maxWaitMs) {
            var wasPaused = false
            val state = lock.withLock {
                while (!released && paused && pendingSeekUs < 0L) {
                    wasPaused = true
                    try {
                        cond.await()
                    } catch (_: InterruptedException) {
                        if (released) return true
                    }
                }
                if (released) return true
                if (pendingSeekUs >= 0L) pendingSeekUs else -1L
            }

            if (state >= 0L) {
                // 排空期间收到 Seek：重建 AudioTrack 恢复可写态并跳转
                rebuildAudioTrack(activeOutputSampleRate, activeOutChannels)
                applySeekLockedResult(extractor, codec, state)
                return false
            }

            if (wasPaused) {
                stagnantCount = 0
            }

            val rawHead = readTrackHeadFrames(track)
            val playedSinceReset = (rawHead - trackHeadBaseFrames).coerceAtLeast(0L)
            reportedPositionMs = computeAudiblePositionMs(track)

            if (playedSinceReset >= framesWrittenSinceTrackReset) {
                break
            }

            if (lastHeadFrames >= 0L && rawHead <= lastHeadFrames) {
                stagnantCount++
                if (stagnantCount >= 8 && waitedMs >= 200L) {
                    break
                }
            } else {
                stagnantCount = 0
            }
            lastHeadFrames = rawHead

            lock.withLock {
                if (!released && !paused && pendingSeekUs < 0L) {
                    try {
                        cond.await(25L, TimeUnit.MILLISECONDS)
                        waitedMs += 25L
                    } catch (_: InterruptedException) {
                        return true
                    }
                }
            }
        }

        return true
    }

    private enum class SanityResult {
        OK,
        SILENT,
        MISMATCH
    }

    private fun inspectPcmSanity(samples: FloatArray, sampleCount: Int): SanityResult {
        if (sampleCount <= 0) return SanityResult.SILENT
        var maxAbs = 0f
        var excessiveFloatCount = 0
        var nearFullScaleCount = 0
        var bigJumpCount = 0
        var consecutiveSat = 0
        var maxConsecutiveSat = 0
        var signFlipAtSat = 0
        var prevSample = samples[0]

        for (i in 0 until sampleCount) {
            val v = samples[i]
            if (!v.isFinite()) {
                return SanityResult.MISMATCH
            }
            val av = abs(v)
            if (av > 2.0f) {
                return SanityResult.MISMATCH
            }
            if (av > maxAbs) {
                maxAbs = av
            }
            if (av > 1.05f) {
                excessiveFloatCount++
                if (excessiveFloatCount >= 8) {
                    return SanityResult.MISMATCH
                }
            }
            if (av >= 0.999f) {
                consecutiveSat++
                if (consecutiveSat > maxConsecutiveSat) {
                    maxConsecutiveSat = consecutiveSat
                }
                if (i > 0 && ((v > 0f && prevSample < 0f) || (v < 0f && prevSample > 0f))) {
                    signFlipAtSat++
                }
            } else {
                consecutiveSat = 0
            }
            if (av >= 0.98f) {
                nearFullScaleCount++
            }
            if (i > 0 && abs(v - prevSample) >= 1.0f) {
                bigJumpCount++
            }
            prevSample = v
        }

        if (sampleCount >= 64 && excessiveFloatCount * 20 > sampleCount) {
            return SanityResult.MISMATCH
        }
        if (maxConsecutiveSat >= 64 && signFlipAtSat >= 16) {
            return SanityResult.MISMATCH
        }
        if (sampleCount >= 64 &&
            nearFullScaleCount > (sampleCount * 45) / 100 &&
            bigJumpCount > (sampleCount * 25) / 100
        ) {
            return SanityResult.MISMATCH
        }
        if (maxAbs < 1e-5f) {
            return SanityResult.SILENT
        }
        return SanityResult.OK
    }

    private fun resolve24BitContainerMode(
        dup: ByteBuffer,
        offset: Int,
        sizeBytes: Int,
        srcCh: Int,
        force32Container: Boolean
    ): Int {
        if (resolved24BitContainerMode != 0) {
            return resolved24BitContainerMode
        }

        val frameStride3 = 3 * srcCh
        val frameStride4 = 4 * srcCh
        val mod3 = !force32Container && (sizeBytes % frameStride3) == 0
        val mod4 = (sizeBytes % frameStride4) == 0

        if (!force32Container && mod3 && !mod4) {
            resolved24BitContainerMode = 1
            return 1
        }

        val inspect32Container = force32Container || (!mod3 && mod4) || (mod3 && mod4 && sizeBytes >= 16)
        if (inspect32Container && sizeBytes >= 4) {
            val view = dup.duplicate()
            view.order(ByteOrder.LITTLE_ENDIAN)
            view.position(offset)
            view.limit(offset + sizeBytes)
            val ib = view.asIntBuffer()
            val count32 = sizeBytes / 4
            var nonZeroCount = 0
            var lowByteZeroCount = 0
            var signExt24Count = 0
            var topByteZeroCount = 0
            for (i in 0 until count32) {
                val v = ib.get(i)
                if (v == 0) continue
                nonZeroCount++
                if ((v and 0xFF) == 0) {
                    lowByteZeroCount++
                }
                if (((v shl 8) shr 8) == v) {
                    signExt24Count++
                }
                if ((v ushr 24) == 0) {
                    topByteZeroCount++
                }
                if (nonZeroCount >= 256) break
            }

            if (nonZeroCount == 0) {
                // 全静音帧暂不锁定容器对齐模式
                return if (force32Container || (!mod3 && mod4)) 2 else 1
            }

            val exclusiveRightAligned = (lowByteZeroCount < nonZeroCount) &&
                (signExt24Count == nonZeroCount || topByteZeroCount == nonZeroCount)
            val exclusiveLeftAligned = (signExt24Count < nonZeroCount) &&
                (topByteZeroCount < nonZeroCount)

            if (force32Container || (!mod3 && mod4)) {
                return when {
                    exclusiveRightAligned -> {
                        if (nonZeroCount >= 4) {
                            resolved24BitContainerMode = 3
                        }
                        3
                    }
                    exclusiveLeftAligned -> {
                        if (nonZeroCount >= 4) {
                            resolved24BitContainerMode = 2
                        }
                        2
                    }
                    else -> {
                        // 双兼容模棱两可帧（或非零样本不足 4 个）：保持未锁定状态，当次临时走左对齐
                        2
                    }
                }
            }

            // mod3 && mod4 时仅在具备足够非零样本与排他特征时才锁定容器模式
            if (nonZeroCount >= 8) {
                if (exclusiveRightAligned) {
                    resolved24BitContainerMode = 3
                    return 3
                }
                if (exclusiveLeftAligned && lowByteZeroCount * 20 >= nonZeroCount * 19) {
                    resolved24BitContainerMode = 2
                    return 2
                }
            } else {
                // 样本不足 8 个暂不提前锁定 3/4 字节模式，避免前奏误锁
                return 1
            }

            // 若在 4 字节视图下仍处于双兼容模棱两可态（低 8 位全 0 且高 8 位未打破 24-bit 约束），严禁错锁为 3 字节
            if (!exclusiveRightAligned && !exclusiveLeftAligned) {
                return 2
            }
        }

        if (mod3) {
            if (force32Container) return 2
            resolved24BitContainerMode = 1
            return 1
        }
        return if (force32Container) 2 else 1
    }

    private fun decodeRawPcmToScratch(buf: ByteBuffer, offset: Int, sizeBytes: Int): Int {
        if (sizeBytes <= 0) return 0
        val dup = buf.duplicate()
        dup.order(ByteOrder.LITTLE_ENDIAN)
        dup.position(offset)
        dup.limit(offset + sizeBytes)

        val srcCh = activeSrcChannels.coerceAtLeast(1)
        val totalSrcSamples: Int
        when (activePcmEncoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> {
                totalSrcSamples = sizeBytes / 4
                ensureFloatScratchCapacity(totalSrcSamples)
                val fb = dup.asFloatBuffer()
                fb.get(floatScratch, 0, totalSrcSamples)
            }
            ENCODING_PCM_24BIT_PACKED_COMPAT -> {
                val mode = resolve24BitContainerMode(
                    dup = dup,
                    offset = offset,
                    sizeBytes = sizeBytes,
                    srcCh = srcCh,
                    force32Container = false
                )
                if (mode == 2 || mode == 3) {
                    totalSrcSamples = sizeBytes / 4
                    ensureFloatScratchCapacity(totalSrcSamples)
                    val ib = dup.asIntBuffer()
                    if (mode == 3) {
                        for (i in 0 until totalSrcSamples) {
                            val s24 = (ib.get(i) shl 8) shr 8
                            floatScratch[i] = s24 / 8388608.0f
                        }
                    } else {
                        for (i in 0 until totalSrcSamples) {
                            floatScratch[i] = ib.get(i) / 2147483648.0f
                        }
                    }
                } else {
                    totalSrcSamples = sizeBytes / 3
                    ensureFloatScratchCapacity(totalSrcSamples)
                    for (i in 0 until totalSrcSamples) {
                        val b0 = dup.get().toInt() and 0xFF
                        val b1 = dup.get().toInt() and 0xFF
                        val b2 = dup.get().toInt() // 保留最高字节符号位
                        val sample24 = (b2 shl 16) or (b1 shl 8) or b0
                        floatScratch[i] = sample24 / 8388608.0f
                    }
                }
            }
            ENCODING_PCM_32BIT_COMPAT -> {
                if (activeDeclaredBitWidth == 24) {
                    val mode = resolve24BitContainerMode(
                        dup = dup,
                        offset = offset,
                        sizeBytes = sizeBytes,
                        srcCh = srcCh,
                        force32Container = true
                    )
                    totalSrcSamples = sizeBytes / 4
                    ensureFloatScratchCapacity(totalSrcSamples)
                    val ib = dup.asIntBuffer()
                    if (mode == 3) {
                        for (i in 0 until totalSrcSamples) {
                            val s24 = (ib.get(i) shl 8) shr 8
                            floatScratch[i] = s24 / 8388608.0f
                        }
                    } else {
                        for (i in 0 until totalSrcSamples) {
                            floatScratch[i] = ib.get(i) / 2147483648.0f
                        }
                    }
                } else {
                    totalSrcSamples = sizeBytes / 4
                    ensureFloatScratchCapacity(totalSrcSamples)
                    val ib = dup.asIntBuffer()
                    for (i in 0 until totalSrcSamples) {
                        floatScratch[i] = ib.get(i) / 2147483648.0f
                    }
                }
            }
            AudioFormat.ENCODING_PCM_8BIT -> {
                totalSrcSamples = sizeBytes
                ensureFloatScratchCapacity(totalSrcSamples)
                for (i in 0 until totalSrcSamples) {
                    val unsigned = dup.get().toInt() and 0xFF
                    floatScratch[i] = (unsigned - 128) / 128.0f
                }
            }
            else -> {
                // 默认 ENCODING_PCM_16BIT
                totalSrcSamples = sizeBytes / 2
                ensureFloatScratchCapacity(totalSrcSamples)
                val sb = dup.asShortBuffer()
                for (i in 0 until totalSrcSamples) {
                    floatScratch[i] = sb.get(i) / 32768.0f
                }
            }
        }
        return totalSrcSamples
    }

    private fun downmixScratchToOutChannels(totalSrcSamples: Int): Int {
        val srcCh = activeSrcChannels.coerceAtLeast(1)
        val outCh = activeOutChannels.coerceIn(1, 2)

        // 若输入为 1/2 声道，直接原样输出
        if (srcCh == outCh) {
            return totalSrcSamples - (totalSrcSamples % outCh)
        }

        // 若源音频超过 2 声道（如 5.1/7.1 无损母带），严格按声道拓扑安全下混为立体声 2 声道
        val frames = totalSrcSamples / srcCh
        val outSamples = frames * 2
        if (downmixScratch.size < outSamples) {
            downmixScratch = FloatArray(max(outSamples, downmixScratch.size * 2))
        }
        val norm = 1.0f / sqrt(srcCh / 2.0f)
        val hasLfeMask = (activeChannelMask and AudioFormat.CHANNEL_OUT_LOW_FREQUENCY) != 0
        for (f in 0 until frames) {
            val base = f * srcCh
            var l = floatScratch[base]
            var r = if (srcCh > 1) floatScratch[base + 1] else l

            when {
                srcCh == 3 -> {
                    // FL, FR, FC
                    val center = floatScratch[base + 2] * 0.70710677f
                    l += center
                    r += center
                }
                srcCh == 4 -> {
                    if (hasLfeMask) {
                        // FL, FR, FC, LFE
                        val center = floatScratch[base + 2] * 0.70710677f
                        val lfe = floatScratch[base + 3] * 0.35f
                        l += center + lfe
                        r += center + lfe
                    } else {
                        // Quad: FL, FR, BL, BR
                        l += floatScratch[base + 2]
                        r += floatScratch[base + 3]
                    }
                }
                srcCh == 5 -> {
                    // 5.0: FL, FR, FC, BL, BR
                    val center = floatScratch[base + 2] * 0.70710677f
                    l += center + floatScratch[base + 3]
                    r += center + floatScratch[base + 4]
                }
                srcCh >= 6 -> {
                    // 5.1 / 7.1: FL(0), FR(1), FC(2), LFE(3), BL(4), BR(5), [SL(6), SR(7), ...]
                    val center = floatScratch[base + 2] * 0.70710677f
                    val lfe = floatScratch[base + 3] * 0.35f
                    l += center + lfe + floatScratch[base + 4]
                    r += center + lfe + floatScratch[base + 5]
                    var extraCh = 6
                    while (extraCh < srcCh) {
                        val s = floatScratch[base + extraCh] * 0.70710677f
                        if ((extraCh - 6) % 2 == 0) l += s else r += s
                        extraCh++
                    }
                }
            }

            val outL = l * norm
            val outR = r * norm
            downmixScratch[f * 2] = if (outL.isFinite()) outL else 0f
            downmixScratch[f * 2 + 1] = if (outR.isFinite()) outR else 0f
        }

        ensureFloatScratchCapacity(outSamples)
        System.arraycopy(downmixScratch, 0, floatScratch, 0, outSamples)
        return outSamples
    }

    private fun configureResampler(inRate: Int, outRate: Int, channels: Int) {
        if (inRate > outRate && outRate > 0) {
            resampleEnabled = true
            resampleStep = inRate.toDouble() / outRate.toDouble()
            // 4 阶 Butterworth 抗混叠低通滤波器（fc = 0.43 * outRate，彻底抑制母带超声频段混叠噪声）
            val fc = outRate.toDouble() * 0.43
            val w0 = 2.0 * Math.PI * fc / inRate.toDouble()
            val cosW0 = cos(w0)
            val sinW0 = sin(w0)
            val qs = doubleArrayOf(0.541196100146197, 1.3065629648763766)
            for (stage in 0..1) {
                val alpha = sinW0 / (2.0 * qs[stage])
                val a0 = 1.0 + alpha
                aaB0[stage] = ((1.0 - cosW0) * 0.5) / a0
                aaB1[stage] = (1.0 - cosW0) / a0
                aaB2[stage] = ((1.0 - cosW0) * 0.5) / a0
                aaA1[stage] = (-2.0 * cosW0) / a0
                aaA2[stage] = (1.0 - alpha) / a0
            }
        } else {
            resampleEnabled = false
            resampleStep = 1.0
        }
        resetResamplerState()
    }

    private fun resetResamplerState() {
        resampleFracPos = 0.0
        resampleHistory.fill(0f)
        aaZ1.fill(0.0)
        aaZ2.fill(0.0)
        transparentLimiterGain = 1.0
    }

    private fun applyAntiAliasingLowPass(inFrames: Int, chCount: Int) {
        val total = inFrames * chCount
        val b0s0 = aaB0[0]; val b1s0 = aaB1[0]; val b2s0 = aaB2[0]; val a1s0 = aaA1[0]; val a2s0 = aaA2[0]
        val b0s1 = aaB0[1]; val b1s1 = aaB1[1]; val b2s1 = aaB2[1]; val a1s1 = aaA1[1]; val a2s1 = aaA2[1]

        var idx = 0
        while (idx < total) {
            for (c in 0 until chCount) {
                var x = floatScratch[idx + c].toDouble()
                // Stage 0
                val zIdx0 = c
                val y0 = b0s0 * x + aaZ1[zIdx0]
                aaZ1[zIdx0] = b1s0 * x - a1s0 * y0 + aaZ2[zIdx0]
                aaZ2[zIdx0] = b2s0 * x - a2s0 * y0
                x = y0
                // Stage 1
                val zIdx1 = 2 + c
                val y1 = b0s1 * x + aaZ1[zIdx1]
                aaZ1[zIdx1] = b1s1 * x - a1s1 * y1 + aaZ2[zIdx1]
                aaZ2[zIdx1] = b2s1 * x - a2s1 * y1
                floatScratch[idx + c] = y1.toFloat()
            }
            idx += chCount
        }
        for (k in 0 until 4) {
            if (abs(aaZ1[k]) < 1e-18) aaZ1[k] = 0.0
            if (abs(aaZ2[k]) < 1e-18) aaZ2[k] = 0.0
        }
    }

    private fun readResampleSample(frameIdx: Int, ch: Int, chCount: Int): Float {
        if (frameIdx < 0) {
            val histIdx = (3 + frameIdx).coerceIn(0, 2)
            return resampleHistory[histIdx * chCount + ch]
        }
        return floatScratch[frameIdx * chCount + ch]
    }

    private fun resampleInterleavedFloat(inSampleCount: Int, chCount: Int): Int {
        if (!resampleEnabled || inSampleCount <= 0 || chCount <= 0) {
            return inSampleCount
        }
        val inFrames = inSampleCount / chCount
        if (inFrames <= 0) return 0

        // 1. 先执行 4 阶 Butterworth 抗混叠低通滤波，防止 >24kHz 超声频段混叠为杂音
        applyAntiAliasingLowPass(inFrames, chCount)

        // 2. 跨帧连续 4 点 Cubic Hermite 重采样
        val estOutFrames = ((inFrames.toDouble() - resampleFracPos) / resampleStep)
            .toInt()
            .coerceAtLeast(0) + 4
        ensureResampleScratchCapacity(estOutFrames * chCount)

        var outFrameIdx = 0
        while (true) {
            val idx0 = floor(resampleFracPos).toInt()
            if (idx0 + 2 >= inFrames) break
            val t = (resampleFracPos - idx0.toDouble()).toFloat()
            val outBase = outFrameIdx * chCount
            ensureResampleScratchCapacity(outBase + chCount)
            for (c in 0 until chCount) {
                val xm1 = readResampleSample(idx0 - 1, c, chCount)
                val x0 = readResampleSample(idx0, c, chCount)
                val x1 = readResampleSample(idx0 + 1, c, chCount)
                val x2 = readResampleSample(idx0 + 2, c, chCount)

                val c0 = x0
                val c1 = 0.5f * (x1 - xm1)
                val c2 = xm1 - 2.5f * x0 + 2.0f * x1 - 0.5f * x2
                val c3 = 0.5f * (x2 - xm1) + 1.5f * (x0 - x1)
                val y = ((c3 * t + c2) * t + c1) * t + c0
                resampleScratch[outBase + c] = if (y.isFinite()) y else x0
            }
            outFrameIdx++
            resampleFracPos += resampleStep
        }

        // 3. 保存本块尾部 3 帧历史并更新跨块分数相位
        if (inFrames >= 3) {
            val srcStart = (inFrames - 3) * chCount
            System.arraycopy(floatScratch, srcStart, resampleHistory, 0, 3 * chCount)
        } else {
            val keep = 3 - inFrames
            for (f in 0 until keep) {
                for (c in 0 until chCount) {
                    resampleHistory[f * chCount + c] = resampleHistory[(f + inFrames) * chCount + c]
                }
            }
            System.arraycopy(floatScratch, 0, resampleHistory, keep * chCount, inFrames * chCount)
        }
        resampleFracPos -= inFrames.toDouble()

        val outSamples = outFrameIdx * chCount
        if (outSamples > 0) {
            ensureFloatScratchCapacity(outSamples)
            System.arraycopy(resampleScratch, 0, floatScratch, 0, outSamples)
        }
        return outSamples
    }

    private fun ensureResampleScratchCapacity(needed: Int) {
        if (resampleScratch.size < needed) {
            resampleScratch = FloatArray(max(needed, resampleScratch.size * 2))
        }
    }

    private fun ensureFloatScratchCapacity(needed: Int) {
        if (floatScratch.size < needed) {
            floatScratch = FloatArray(max(needed, floatScratch.size * 2))
        }
    }

    private fun readIntAttribute(fmt: MediaFormat, key: String): Int? {
        if (!fmt.containsKey(key)) return null
        return try {
            fmt.getInteger(key)
        } catch (_: Throwable) {
            try {
                fmt.getLong(key).toInt()
            } catch (_: Throwable) {
                try {
                    fmt.getString(key)?.trim()?.toIntOrNull()
                } catch (_: Throwable) {
                    null
                }
            }
        }
    }

    private fun readExplicitBitWidth(fmt: MediaFormat): Int {
        val keys = arrayOf("bits-per-sample", "bit-width", "raw-audio-bit-width")
        for (k in keys) {
            val v = readIntAttribute(fmt, k)
            if (v != null && (v == 8 || v == 16 || v == 24 || v == 32)) {
                return v
            }
        }
        return 0
    }

    private fun readChannelMask(primary: MediaFormat, fallback: MediaFormat?): Int {
        readIntAttribute(primary, MediaFormat.KEY_CHANNEL_MASK)?.let { return it }
        if (fallback != null) {
            readIntAttribute(fallback, MediaFormat.KEY_CHANNEL_MASK)?.let { return it }
        }
        return 0
    }

    private fun readPcmEncoding(fmt: MediaFormat): Int {
        val rawEnc = readIntAttribute(fmt, "pcm-encoding")
            ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                readIntAttribute(fmt, MediaFormat.KEY_PCM_ENCODING)
            } else {
                null
            }
        val explicitEnc = when (rawEnc) {
            AudioFormat.ENCODING_PCM_FLOAT,
            ENCODING_PCM_32BIT_COMPAT,
            ENCODING_PCM_24BIT_PACKED_COMPAT,
            AudioFormat.ENCODING_PCM_8BIT,
            AudioFormat.ENCODING_PCM_16BIT -> rawEnc
            else -> null
        }

        val bitWidth = readExplicitBitWidth(fmt)
        return when {
            explicitEnc == AudioFormat.ENCODING_PCM_FLOAT -> AudioFormat.ENCODING_PCM_FLOAT
            explicitEnc == ENCODING_PCM_32BIT_COMPAT -> ENCODING_PCM_32BIT_COMPAT
            explicitEnc == ENCODING_PCM_24BIT_PACKED_COMPAT -> ENCODING_PCM_24BIT_PACKED_COMPAT
            explicitEnc == AudioFormat.ENCODING_PCM_8BIT -> AudioFormat.ENCODING_PCM_8BIT
            bitWidth == 24 -> ENCODING_PCM_24BIT_PACKED_COMPAT
            bitWidth == 32 && explicitEnc == null -> ENCODING_PCM_32BIT_COMPAT
            bitWidth == 8 && explicitEnc == null -> AudioFormat.ENCODING_PCM_8BIT
            explicitEnc != null -> explicitEnc
            else -> AudioFormat.ENCODING_PCM_16BIT
        }
    }

    private fun releaseInternalResources(codec: MediaCodec?, extractor: MediaExtractor?) {
        val trackToRelease = synchronized(trackLock) {
            val t = audioTrack
            audioTrack = null
            t
        }
        if (trackToRelease != null) {
            try {
                if (trackToRelease.state == AudioTrack.STATE_INITIALIZED) {
                    trackToRelease.pause()
                    trackToRelease.flush()
                    trackToRelease.stop()
                }
            } catch (_: Throwable) {}
            try {
                trackToRelease.release()
            } catch (_: Throwable) {}
        }

        if (codec != null) {
            try {
                codec.stop()
            } catch (_: Throwable) {}
            try {
                codec.release()
            } catch (_: Throwable) {}
        }

        if (extractor != null) {
            try {
                extractor.release()
            } catch (_: Throwable) {}
        }
    }
}
