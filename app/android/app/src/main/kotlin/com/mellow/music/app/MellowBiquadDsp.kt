package com.mellow.music.app

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sign
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tanh

/**
 * Android 原生 32/64 位浮点实时声学 DSP 处理链
 *
 * 声学链架构：
 * 1. 默认 Bit-Transparent 纯净直通：关闭音效或全频段近零且无低音/环绕增强时 0 运算直通原始 PCM；
 * 2. Auto Headroom Preamp：依据有效正峰值增益自动下压 `-(maxPositiveDb + 1.0)` dB 余量防削顶；
 * 3. 10 频段双精度 RBJ Peaking Biquad IIR（31Hz~16kHz，全程 Double 递推防止低频失稳/毛刺）；
 * 4. 柔和 80Hz 二阶 Low-Shelf 低频动态增强（0 ~ +5.0 dB）；
 * 5. 输出设备感知 3D 环绕保护：外放严禁反相 M/S 抵消（仅极微弱高频空气感），耳机/蓝牙耳机开启柔和 M/S 拓宽（1.0 ~ 1.35）；
 * 6. 末端渐进软限幅：常规信号 |x| <= 0.88 100% 线性无失真，仅对 > 0.88 偶发尖峰渐进压缩至 <= 0.985。
 */
class MellowBiquadDsp {

    companion object {
        const val BAND_COUNT = 10
        private const val TOTAL_BIQUAD_STAGES = 12 // 0..9: 10段EQ, 10: 80Hz Low-Shelf, 11: 外放空气感 High-Shelf
        private const val STAGE_LOW_SHELF = 10
        private const val STAGE_AIR_SHELF = 11

        private val BAND_CENTER_FREQS_HZ = doubleArrayOf(
            31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0
        )

        private const val PEAKING_Q = 1.4142135623730951 // 1 倍频程平滑串联带宽
        private const val LOW_SHELF_FREQ_HZ = 80.0
        private const val LOW_SHELF_SLOPE = 0.85
        private const val AIR_SHELF_FREQ_HZ = 6500.0
        private const val AIR_SHELF_SLOPE = 0.7071067811865476

        private const val SOFT_LIMITER_THRESHOLD = 0.88
        private const val SOFT_LIMITER_CEILING = 0.985
        private const val SOFT_LIMITER_HEADROOM = SOFT_LIMITER_CEILING - SOFT_LIMITER_THRESHOLD
        private const val BYPASS_CLIP_LIMIT = 0.99
        private const val WET_RAMP_DURATION_SEC = 0.010

        private const val DENORMAL_EPSILON = 1e-18
    }

    private class CoeffSnapshot(
        val sampleRate: Int,
        val isBypassed: Boolean,
        val preampGain: Double,
        val useHeadphoneMs: Boolean,
        val stereoWidth: Double,
        val stageActive: BooleanArray,
        val b0: DoubleArray,
        val b1: DoubleArray,
        val b2: DoubleArray,
        val a1: DoubleArray,
        val a2: DoubleArray
    )

    private val paramLock = Any()

    // 当前声学参数状态（在 paramLock 下更新）
    private var fxEnabled: Boolean = true
    private val fxBandGainsDb = FloatArray(BAND_COUNT) { 0f }
    private var fxBassBoost: Float = 0f
    private var fxSpatializer: Float = 0f
    private var isHeadphoneOutput: Boolean = false
    private var currentSampleRate: Int = 44100
    private var currentChannelCount: Int = 2

    @Volatile
    private var activeSnapshot: CoeffSnapshot = buildSnapshotLocked()

    // Direct Form II Transposed 双精度滤波器状态延迟线（仅由音频解码线程单线程访问）
    private val z1 = DoubleArray(2 * TOTAL_BIQUAD_STAGES)
    private val z2 = DoubleArray(2 * TOTAL_BIQUAD_STAGES)
    private var wasBypassedInAudioThread: Boolean = true
    private var isFirstProcessAfterReset: Boolean = true
    private var currentWetMix: Double = 0.0
    private var lastWetSnapshot: CoeffSnapshot? = null

    /**
     * 更新音效参数（线程安全无锁发布系数快照，不重置历史延迟线 z1/z2 防止拖动滑块产生爆音）
     */
    fun updateEffects(
        enabled: Boolean,
        bandGainsDb: FloatArray,
        bassBoost: Float,
        spatializer: Float
    ) {
        synchronized(paramLock) {
            fxEnabled = enabled
            for (i in 0 until BAND_COUNT) {
                val g = if (i < bandGainsDb.size) bandGainsDb[i] else 0f
                fxBandGainsDb[i] = g.coerceIn(-12f, 12f)
            }
            fxBassBoost = bassBoost.coerceIn(0f, 1f)
            fxSpatializer = spatializer.coerceIn(0f, 1f)
            activeSnapshot = buildSnapshotLocked()
        }
    }

    /**
     * 更新当前输出音频设备是否为耳机/蓝牙耳机（决定是否开启 M/S 声场拓宽）
     */
    fun setHeadphoneOutput(connected: Boolean) {
        synchronized(paramLock) {
            if (isHeadphoneOutput == connected) return
            isHeadphoneOutput = connected
            activeSnapshot = buildSnapshotLocked()
        }
    }

    /**
     * 音频流采样率/声道数变更时由解码线程调用，重算系数并清空历史状态
     */
    fun configureFormat(sampleRate: Int, channelCount: Int) {
        val safeSampleRate = sampleRate.coerceIn(8000, 384000)
        val safeChannels = channelCount.coerceIn(1, 2)
        synchronized(paramLock) {
            val changed = (currentSampleRate != safeSampleRate || currentChannelCount != safeChannels)
            currentSampleRate = safeSampleRate
            currentChannelCount = safeChannels
            if (changed) {
                activeSnapshot = buildSnapshotLocked()
            }
        }
        resetState()
    }

    /**
     * 重置滤波器内部延迟线（仅在切歌、初始化或 Seek 时调用）
     */
    fun resetState() {
        z1.fill(0.0)
        z2.fill(0.0)
        wasBypassedInAudioThread = true
        isFirstProcessAfterReset = true
        currentWetMix = 0.0
        lastWetSnapshot = null
    }

    /**
     * 原地处理交错浮点 PCM 缓冲（仅在音频解码线程调用）
     * 返回 true 表示已应用声学 DSP 与软限幅；返回 false 表示处于纯直通旁路状态
     */
    fun process(pcm: FloatArray, sampleCount: Int, channelCount: Int): Boolean {
        if (sampleCount <= 0 || channelCount <= 0) return false
        val snap = activeSnapshot

        if (isFirstProcessAfterReset) {
            isFirstProcessAfterReset = false
            z1.fill(0.0)
            z2.fill(0.0)
            if (snap.isBypassed) {
                currentWetMix = 0.0
                lastWetSnapshot = null
                wasBypassedInAudioThread = true
                return false
            } else {
                currentWetMix = 1.0
                lastWetSnapshot = snap
                wasBypassedInAudioThread = false
            }
        }

        val effSnap: CoeffSnapshot
        val targetWet: Double
        if (snap.isBypassed) {
            val prev = lastWetSnapshot
            if (currentWetMix <= 0.0 || prev == null) {
                currentWetMix = 0.0
                lastWetSnapshot = null
                wasBypassedInAudioThread = true
                return false
            }
            // 从开启态切向直通态时，维持上一组有效系数完成 10ms 干湿斜坡淡出后再彻底切直通
            effSnap = prev
            targetWet = 0.0
        } else {
            effSnap = snap
            lastWetSnapshot = snap
            targetWet = 1.0
            if (wasBypassedInAudioThread) {
                z1.fill(0.0)
                z2.fill(0.0)
                currentWetMix = 0.0
                wasBypassedInAudioThread = false
            }
        }

        val chCount = channelCount.coerceIn(1, 2)
        val preamp = effSnap.preampGain
        val stageActive = effSnap.stageActive
        val b0Arr = effSnap.b0
        val b1Arr = effSnap.b1
        val b2Arr = effSnap.b2
        val a1Arr = effSnap.a1
        val a2Arr = effSnap.a2
        val rampStep = 1.0 / (effSnap.sampleRate.coerceAtLeast(8000) * WET_RAMP_DURATION_SEC)

        if (chCount == 1) {
            var i = 0
            while (i < sampleCount) {
                currentWetMix = stepWetMix(currentWetMix, targetWet, rampStep)
                val dry = pcm[i].toDouble()
                var x = dry * preamp
                for (stage in 0 until TOTAL_BIQUAD_STAGES) {
                    if (!stageActive[stage]) continue
                    val y = b0Arr[stage] * x + z1[stage]
                    z1[stage] = b1Arr[stage] * x - a1Arr[stage] * y + z2[stage]
                    z2[stage] = b2Arr[stage] * x - a2Arr[stage] * y
                    x = y
                }
                pcm[i] = blendDryWetSample(dry, x, currentWetMix)
                i++
            }
        } else {
            val useMs = effSnap.useHeadphoneMs
            val width = effSnap.stereoWidth
            var i = 0
            val limit = sampleCount - (sampleCount % 2)
            while (i < limit) {
                currentWetMix = stepWetMix(currentWetMix, targetWet, rampStep)
                val dryL = pcm[i].toDouble()
                val dryR = pcm[i + 1].toDouble()
                var l = dryL * preamp
                var r = dryR * preamp

                for (stage in 0 until TOTAL_BIQUAD_STAGES) {
                    if (!stageActive[stage]) continue
                    val b0 = b0Arr[stage]
                    val b1 = b1Arr[stage]
                    val b2 = b2Arr[stage]
                    val a1 = a1Arr[stage]
                    val a2 = a2Arr[stage]

                    val idxL = stage
                    val yL = b0 * l + z1[idxL]
                    z1[idxL] = b1 * l - a1 * yL + z2[idxL]
                    z2[idxL] = b2 * l - a2 * yL
                    l = yL

                    val idxR = TOTAL_BIQUAD_STAGES + stage
                    val yR = b0 * r + z1[idxR]
                    z1[idxR] = b1 * r - a1 * yR + z2[idxR]
                    z2[idxR] = b2 * r - a2 * yR
                    r = yR
                }

                if (useMs) {
                    val mid = 0.5 * (l + r)
                    val side = 0.5 * (l - r) * width
                    l = mid + side
                    r = mid - side
                }

                pcm[i] = blendDryWetSample(dryL, l, currentWetMix)
                pcm[i + 1] = blendDryWetSample(dryR, r, currentWetMix)
                i += 2
            }
        }

        flushDenormals(chCount)

        if (snap.isBypassed && currentWetMix <= 0.0) {
            currentWetMix = 0.0
            lastWetSnapshot = null
            z1.fill(0.0)
            z2.fill(0.0)
            wasBypassedInAudioThread = true
        }
        return true
    }

    private fun stepWetMix(current: Double, target: Double, step: Double): Double {
        return when {
            current < target -> min(target, current + step)
            current > target -> max(target, current - step)
            else -> current
        }
    }

    private fun blendDryWetSample(dry: Double, wetRaw: Double, wetMix: Double): Float {
        if (wetMix >= 0.999999) {
            return softLimitDouble(wetRaw).toFloat()
        }
        val safeDry = if (dry.isFinite()) dry.coerceIn(-BYPASS_CLIP_LIMIT, BYPASS_CLIP_LIMIT) else 0.0
        if (wetMix <= 0.000001) {
            return safeDry.toFloat()
        }
        val safeWet = softLimitDouble(wetRaw)
        return (safeDry * (1.0 - wetMix) + safeWet * wetMix)
            .toFloat()
            .coerceIn(-BYPASS_CLIP_LIMIT.toFloat(), BYPASS_CLIP_LIMIT.toFloat())
    }

    private fun softLimitDouble(x: Double): Double {
        if (!x.isFinite()) return 0.0
        val ax = abs(x)
        if (ax <= SOFT_LIMITER_THRESHOLD) {
            return x
        }
        val excess = ax - SOFT_LIMITER_THRESHOLD
        val limited = SOFT_LIMITER_THRESHOLD +
            SOFT_LIMITER_HEADROOM * tanh(excess / SOFT_LIMITER_HEADROOM)
        return sign(x) * limited
    }

    private fun flushDenormals(chCount: Int) {
        val len = chCount * TOTAL_BIQUAD_STAGES
        for (k in 0 until len) {
            if (abs(z1[k]) < DENORMAL_EPSILON) z1[k] = 0.0
            if (abs(z2[k]) < DENORMAL_EPSILON) z2[k] = 0.0
        }
    }

    private fun buildSnapshotLocked(): CoeffSnapshot {
        val stageActive = BooleanArray(TOTAL_BIQUAD_STAGES) { false }
        val b0 = DoubleArray(TOTAL_BIQUAD_STAGES) { 1.0 }
        val b1 = DoubleArray(TOTAL_BIQUAD_STAGES) { 0.0 }
        val b2 = DoubleArray(TOTAL_BIQUAD_STAGES) { 0.0 }
        val a1 = DoubleArray(TOTAL_BIQUAD_STAGES) { 0.0 }
        val a2 = DoubleArray(TOTAL_BIQUAD_STAGES) { 0.0 }

        var allBandsFlat = true
        for (i in 0 until BAND_COUNT) {
            if (abs(fxBandGainsDb[i]) >= 0.05f) {
                allBandsFlat = false
                break
            }
        }

        val bypassed = !fxEnabled ||
            (allBandsFlat && fxBassBoost < 0.01f && fxSpatializer < 0.01f)

        if (bypassed) {
            return CoeffSnapshot(
                sampleRate = currentSampleRate,
                isBypassed = true,
                preampGain = 1.0,
                useHeadphoneMs = false,
                stereoWidth = 1.0,
                stageActive = stageActive,
                b0 = b0,
                b1 = b1,
                b2 = b2,
                a1 = a1,
                a2 = a2
            )
        }

        val fs = currentSampleRate.toDouble().coerceAtLeast(8000.0)
        val nyquistSafeLimit = fs * 0.46

        // 1. 计算 10 频段双精度 RBJ Peaking EQ 系数
        var maxBandPositiveDb = 0.0
        for (i in 0 until BAND_COUNT) {
            val gainDb = fxBandGainsDb[i].toDouble()
            if (gainDb > maxBandPositiveDb) {
                maxBandPositiveDb = gainDb
            }
            val fc = BAND_CENTER_FREQS_HZ[i]
            if (abs(gainDb) >= 0.05 && fc < nyquistSafeLimit) {
                computePeakingCoeffs(
                    fc = fc,
                    fs = fs,
                    q = PEAKING_Q,
                    gainDb = gainDb,
                    idx = i,
                    b0 = b0,
                    b1 = b1,
                    b2 = b2,
                    a1 = a1,
                    a2 = a2
                )
                stageActive[i] = true
            }
        }

        // 2. 柔和 80Hz Low-Shelf 低频增强（0 ~ +5.0 dB）
        val bassGainDb = if (fxBassBoost >= 0.01f) fxBassBoost.toDouble() * 5.0 else 0.0
        if (bassGainDb > 0.0 && LOW_SHELF_FREQ_HZ < nyquistSafeLimit) {
            computeLowShelfCoeffs(
                fc = LOW_SHELF_FREQ_HZ,
                fs = fs,
                slope = LOW_SHELF_SLOPE,
                gainDb = bassGainDb,
                idx = STAGE_LOW_SHELF,
                b0 = b0,
                b1 = b1,
                b2 = b2,
                a1 = a1,
                a2 = a2
            )
            stageActive[STAGE_LOW_SHELF] = true
        }

        // 3. 输出设备感知 3D 环绕保护
        val spatial = if (fxSpatializer >= 0.01f) fxSpatializer.toDouble() else 0.0
        val useHeadphoneMs = spatial > 0.0 && isHeadphoneOutput && currentChannelCount == 2
        val stereoWidth = if (useHeadphoneMs) 1.0 + 0.35 * spatial else 1.0

        // 外放扬声器（或单声道）下严禁反相 M/S 抵消或浑浊混响，仅附加极微弱高频空气感 (+0 ~ +1.5dB)
        var airGainDb = 0.0
        if (spatial > 0.0 && !useHeadphoneMs && AIR_SHELF_FREQ_HZ < nyquistSafeLimit) {
            airGainDb = spatial * 1.5
            computeHighShelfCoeffs(
                fc = AIR_SHELF_FREQ_HZ,
                fs = fs,
                slope = AIR_SHELF_SLOPE,
                gainDb = airGainDb,
                idx = STAGE_AIR_SHELF,
                b0 = b0,
                b1 = b1,
                b2 = b2,
                a1 = a1,
                a2 = a2
            )
            stageActive[STAGE_AIR_SHELF] = true
        }

        // 4. Auto Headroom Preamp：按有效正峰值增益自动下压 -(maxPositiveDb + 1.0) dB 余量
        val lowEqOverlap = max(
            0.0,
            max(
                fxBandGainsDb[0].toDouble(),
                max(fxBandGainsDb[1].toDouble(), fxBandGainsDb[2].toDouble() * 0.7)
            )
        )
        val lowShelfCombinedPeak = if (bassGainDb > 0.0) {
            bassGainDb + lowEqOverlap * 0.55
        } else {
            0.0
        }
        val maxPositiveDb = max(
            maxBandPositiveDb,
            max(lowShelfCombinedPeak, airGainDb)
        )

        val msExtraHeadroomDb = if (useHeadphoneMs) 1.5 * spatial else 0.0
        val totalHeadroomDownDb = if (maxPositiveDb > 0.0) {
            maxPositiveDb + 1.0 + msExtraHeadroomDb
        } else {
            msExtraHeadroomDb
        }
        val preampGain = if (totalHeadroomDownDb > 0.0) {
            10.0.pow(-totalHeadroomDownDb / 20.0)
        } else {
            1.0
        }

        return CoeffSnapshot(
            sampleRate = currentSampleRate,
            isBypassed = false,
            preampGain = preampGain,
            useHeadphoneMs = useHeadphoneMs,
            stereoWidth = stereoWidth,
            stageActive = stageActive,
            b0 = b0,
            b1 = b1,
            b2 = b2,
            a1 = a1,
            a2 = a2
        )
    }

    private fun computePeakingCoeffs(
        fc: Double,
        fs: Double,
        q: Double,
        gainDb: Double,
        idx: Int,
        b0: DoubleArray,
        b1: DoubleArray,
        b2: DoubleArray,
        a1: DoubleArray,
        a2: DoubleArray
    ) {
        val a = 10.0.pow(gainDb / 40.0)
        val w0 = 2.0 * PI * fc / fs
        val cosW0 = cos(w0)
        val alpha = sin(w0) / (2.0 * q)

        val rawB0 = 1.0 + alpha * a
        val rawB1 = -2.0 * cosW0
        val rawB2 = 1.0 - alpha * a
        val rawA0 = 1.0 + alpha / a
        val rawA1 = -2.0 * cosW0
        val rawA2 = 1.0 - alpha / a

        b0[idx] = rawB0 / rawA0
        b1[idx] = rawB1 / rawA0
        b2[idx] = rawB2 / rawA0
        a1[idx] = rawA1 / rawA0
        a2[idx] = rawA2 / rawA0
    }

    private fun computeLowShelfCoeffs(
        fc: Double,
        fs: Double,
        slope: Double,
        gainDb: Double,
        idx: Int,
        b0: DoubleArray,
        b1: DoubleArray,
        b2: DoubleArray,
        a1: DoubleArray,
        a2: DoubleArray
    ) {
        val a = 10.0.pow(gainDb / 40.0)
        val w0 = 2.0 * PI * fc / fs
        val cosW0 = cos(w0)
        val sinW0 = sin(w0)
        val sqrtA = sqrt(a)
        val inner = max(0.0, (a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        val alpha = (sinW0 / 2.0) * sqrt(inner)
        val twoSqrtAAlpha = 2.0 * sqrtA * alpha

        val rawB0 = a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha)
        val rawB1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)
        val rawB2 = a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha)
        val rawA0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha
        val rawA1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW0)
        val rawA2 = (a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha

        b0[idx] = rawB0 / rawA0
        b1[idx] = rawB1 / rawA0
        b2[idx] = rawB2 / rawA0
        a1[idx] = rawA1 / rawA0
        a2[idx] = rawA2 / rawA0
    }

    private fun computeHighShelfCoeffs(
        fc: Double,
        fs: Double,
        slope: Double,
        gainDb: Double,
        idx: Int,
        b0: DoubleArray,
        b1: DoubleArray,
        b2: DoubleArray,
        a1: DoubleArray,
        a2: DoubleArray
    ) {
        val a = 10.0.pow(gainDb / 40.0)
        val w0 = 2.0 * PI * fc / fs
        val cosW0 = cos(w0)
        val sinW0 = sin(w0)
        val sqrtA = sqrt(a)
        val inner = max(0.0, (a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        val alpha = (sinW0 / 2.0) * sqrt(inner)
        val twoSqrtAAlpha = 2.0 * sqrtA * alpha

        val rawB0 = a * ((a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha)
        val rawB1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosW0)
        val rawB2 = a * ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha)
        val rawA0 = (a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha
        val rawA1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosW0)
        val rawA2 = (a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha

        b0[idx] = rawB0 / rawA0
        b1[idx] = rawB1 / rawA0
        b2[idx] = rawB2 / rawA0
        a1[idx] = rawA1 / rawA0
        a2[idx] = rawA2 / rawA0
    }
}
