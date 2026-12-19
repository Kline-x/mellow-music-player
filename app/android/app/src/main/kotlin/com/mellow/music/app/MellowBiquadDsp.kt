package com.mellow.music.app

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Android 原生 32/64 位浮点实时声学 DSP 处理链
 *
 * 声学链架构：
 * 1. 默认 Bit-Transparent 纯净直通：关闭音效或全频段近零且无低音/环绕增强时 0 运算直通原始 PCM；
 * 2. 脉冲响应 L1 感知 Auto-Preamp：64 点对数频率扫描 [25Hz..min(20kHz, 0.46*fs)] 结合 1024 步单位脉冲 L1 振铃上界，预留 M/S 侧向增益余量；
 * 3. 10 频段双精度 RBJ Peaking Biquad IIR（31Hz~16kHz，Q=1.15，全程 Double 递推防止低频失稳/毛刺）；
 * 4. 柔和 80Hz 二阶 Low-Shelf 低频动态增强（slope=0.80，0 ~ +4.5 dB）；
 * 5. 外放人声保护（已废除 48Hz 高通相位振铃）：外放收敛超低频附加增益（31Hz<=+1.2dB、62Hz<=+2.5dB、Low-Shelf*0.55），禁用反相 M/S 抵消（仅留 <= +0.8 dB 6500Hz 空气感并纳入 Auto-Preamp）；耳机开启人声零衰减等功率 M/S 拓宽；
 * 6. 4 点 Hermite 采样间 True-Peak + 5ms 前瞻 + 12ms Peak Hold + 双级自适应释放限幅器（-1.20 dBTP / -0.3 dBFS 硬护栏）。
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

        private const val PEAKING_Q = 1.15
        private const val LOW_SHELF_FREQ_HZ = 80.0
        private const val LOW_SHELF_SLOPE = 0.80
        private const val LOW_SHELF_MAX_DB = 4.5
        private const val SPEAKER_BAND0_MAX_DB = 1.2
        private const val SPEAKER_BAND1_MAX_DB = 2.5
        private const val SPEAKER_LOW_SHELF_SCALE = 0.55
        private const val AIR_SHELF_FREQ_HZ = 6500.0
        private const val AIR_SHELF_SLOPE = 0.7071067811865476
        private const val AIR_SHELF_MAX_DB = 0.8

        private const val LIMITER_CEILING = 0.871 // -1.20 dBTP
        private const val LIMITER_HARD_SAFETY = 0.966 // -0.3 dBFS
        private const val LIMITER_LOOKAHEAD_SEC = 0.005
        private const val LIMITER_HOLD_SEC = 0.012
        private const val LIMITER_ATTACK_TAU_SEC = 0.0012
        private const val LIMITER_RELEASE_FAST_TAU_SEC = 0.080
        private const val LIMITER_RELEASE_SLOW_TAU_SEC = 0.250
        private const val MAX_LOOKAHEAD_FRAMES = 8192
        private const val MAX_DELAY_FRAMES = 2048
        private const val WET_RAMP_DURATION_SEC = 0.010

        private const val DENORMAL_EPSILON = 1e-18
    }

    private class CoeffSnapshot(
        val sampleRate: Int,
        val isBypassed: Boolean,
        val preampGain: Double,
        val useHeadphoneMs: Boolean,
        val midGain: Double,
        val sideGain: Double,
        val attackAlpha: Double,
        val releaseFastAlpha: Double,
        val releaseSlowAlpha: Double,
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
    // 5ms 前瞻 + 12ms Peak Hold 平滑 True-Peak 限幅器延迟线与 O(1) 单调递减双端队列（预分配零 GC）
    private val laDelayL = DoubleArray(MAX_DELAY_FRAMES)
    private val laDelayR = DoubleArray(MAX_DELAY_FRAMES)
    private val laDequeIdx = LongArray(MAX_LOOKAHEAD_FRAMES)
    private val laDequeVal = DoubleArray(MAX_LOOKAHEAD_FRAMES)
    private var laLength: Int = 220
    private var laHoldLength: Int = 529
    private var laWindowLength: Int = 749
    private var laConfiguredRate: Int = 44100
    private var laWritePos: Int = 0
    private var laSampleIndex: Long = 0L
    private var laFilledFrames: Int = 0
    private var laDqHead: Int = 0
    private var laDqTail: Int = 0
    private var laDqSize: Int = 0
    private var tpPrev2L: Double = 0.0
    private var tpPrev1L: Double = 0.0
    private var tpCurL: Double = 0.0
    private var tpPrev2R: Double = 0.0
    private var tpPrev1R: Double = 0.0
    private var tpCurR: Double = 0.0
    private var wasBypassedInAudioThread: Boolean = true
    private var isFirstProcessAfterReset: Boolean = true
    private var currentWetMix: Double = 0.0
    private var lastWetSnapshot: CoeffSnapshot? = null
    private var limiterGain: Double = 1.0
    private var limiterSlowEnv: Double = 1.0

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
     * 重置滤波器内部延迟线与 5ms 前瞻限幅缓冲（仅在切歌、初始化或 Seek 时调用）
     */
    fun resetState() {
        z1.fill(0.0)
        z2.fill(0.0)
        wasBypassedInAudioThread = true
        isFirstProcessAfterReset = true
        currentWetMix = 0.0
        lastWetSnapshot = null
        resetLookaheadLimiter(activeSnapshot.sampleRate)
    }

    private fun resetLookaheadLimiter(sampleRate: Int, prefilled: Boolean = false) {
        val safeRate = sampleRate.coerceIn(8000, 384000)
        laConfiguredRate = safeRate
        laLength = (safeRate * LIMITER_LOOKAHEAD_SEC).toInt().coerceIn(32, MAX_DELAY_FRAMES)
        laHoldLength = (safeRate * LIMITER_HOLD_SEC).toInt().coerceAtLeast(32)
        laWindowLength = min(MAX_LOOKAHEAD_FRAMES - 2, laLength + laHoldLength)
        laDelayL.fill(0.0)
        laDelayR.fill(0.0)
        laWritePos = 0
        laSampleIndex = 0L
        laFilledFrames = if (prefilled) laLength else 0
        laDqHead = 0
        laDqTail = 0
        laDqSize = 0
        tpPrev2L = 0.0
        tpPrev1L = 0.0
        tpCurL = 0.0
        tpPrev2R = 0.0
        tpPrev1R = 0.0
        tpCurR = 0.0
        limiterGain = 1.0
        limiterSlowEnv = 1.0
    }

    /**
     * 原地处理交错浮点 PCM 缓冲（仅在音频解码线程调用）
     * 返回 true 表示已应用声学 DSP 与 5ms 前瞻平滑峰值限幅；返回 false 表示处于真正 Bit-Transparent 纯直通态
     */
    fun process(pcm: FloatArray, sampleCount: Int, channelCount: Int): Boolean {
        if (sampleCount <= 0 || channelCount <= 0) return false
        val snap = activeSnapshot

        if (isFirstProcessAfterReset) {
            isFirstProcessAfterReset = false
            z1.fill(0.0)
            z2.fill(0.0)
            if (snap.isBypassed) {
                resetLookaheadLimiter(snap.sampleRate, prefilled = false)
                currentWetMix = 0.0
                lastWetSnapshot = null
                wasBypassedInAudioThread = true
                return false
            } else {
                resetLookaheadLimiter(snap.sampleRate, prefilled = true)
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
                resetLookaheadLimiter(snap.sampleRate, prefilled = false)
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
            if (wasBypassedInAudioThread || laConfiguredRate != effSnap.sampleRate) {
                if (wasBypassedInAudioThread) {
                    z1.fill(0.0)
                    z2.fill(0.0)
                    currentWetMix = 0.0
                    wasBypassedInAudioThread = false
                    // Bypass -> Active：前 5ms 保持干声直通并在后台填满前瞻延迟线，消除静音跌坑与阶跃咔嗒声
                    resetLookaheadLimiter(effSnap.sampleRate, prefilled = false)
                } else {
                    resetLookaheadLimiter(effSnap.sampleRate, prefilled = currentWetMix >= 0.999999)
                }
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
        val attackAlpha = effSnap.attackAlpha
        val releaseFastAlpha = effSnap.releaseFastAlpha
        val releaseSlowAlpha = effSnap.releaseSlowAlpha
        val rampStep = 1.0 / (effSnap.sampleRate.coerceIn(8000, 384000) * WET_RAMP_DURATION_SEC)

        if (chCount == 1) {
            var i = 0
            while (i < sampleCount) {
                val raw = pcm[i].toDouble()
                val dry = if (raw.isFinite()) raw else 0.0
                var x = dry * preamp
                for (stage in 0 until TOTAL_BIQUAD_STAGES) {
                    if (!stageActive[stage]) continue
                    val y = b0Arr[stage] * x + z1[stage]
                    z1[stage] = b1Arr[stage] * x - a1Arr[stage] * y + z2[stage]
                    z2[stage] = b2Arr[stage] * x - a2Arr[stage] * y
                    x = y
                }
                val safeEq = if (x.isFinite()) x else 0.0
                val mid = 0.5625 * (tpPrev1L + tpCurL) - 0.0625 * (tpPrev2L + safeEq)
                val truePeak = max(abs(safeEq), max(abs(tpCurL), abs(mid)))
                tpPrev2L = tpPrev1L
                tpPrev1L = tpCurL
                tpCurL = safeEq
                val windowPeak = pushLookaheadPeak(truePeak)
                val delayed = laDelayL[laWritePos]
                laDelayL[laWritePos] = safeEq
                laDelayR[laWritePos] = 0.0
                laWritePos++
                if (laWritePos >= laLength) laWritePos = 0
                laSampleIndex++
                val gain = updateSmoothLimiterGain(
                    windowPeak,
                    attackAlpha,
                    releaseFastAlpha,
                    releaseSlowAlpha
                )
                val limitedWet = (delayed * gain).coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                if (laFilledFrames < laLength) {
                    laFilledFrames++
                    pcm[i] = dry.coerceIn(-1.0, 1.0).toFloat()
                } else {
                    currentWetMix = stepWetMix(currentWetMix, targetWet, rampStep)
                    val out = if (currentWetMix <= 0.000001) {
                        dry.coerceIn(-1.0, 1.0)
                    } else {
                        blendDryWetRaw(dry, limitedWet, currentWetMix)
                            .coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                    }
                    pcm[i] = out.toFloat()
                }
                i++
            }
        } else {
            val useMs = effSnap.useHeadphoneMs
            val midGain = effSnap.midGain
            val sideGain = effSnap.sideGain
            var i = 0
            val limit = sampleCount - (sampleCount % 2)
            while (i < limit) {
                val rawL = pcm[i].toDouble()
                val rawR = pcm[i + 1].toDouble()
                val dryL = if (rawL.isFinite()) rawL else 0.0
                val dryR = if (rawR.isFinite()) rawR else 0.0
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
                    val mid = 0.5 * (l + r) * midGain
                    val side = 0.5 * (l - r) * sideGain
                    l = mid + side
                    r = mid - side
                }

                val safeEqL = if (l.isFinite()) l else 0.0
                val safeEqR = if (r.isFinite()) r else 0.0
                val midL = 0.5625 * (tpPrev1L + tpCurL) - 0.0625 * (tpPrev2L + safeEqL)
                val tpL = max(abs(safeEqL), max(abs(tpCurL), abs(midL)))
                tpPrev2L = tpPrev1L
                tpPrev1L = tpCurL
                tpCurL = safeEqL
                val midR = 0.5625 * (tpPrev1R + tpCurR) - 0.0625 * (tpPrev2R + safeEqR)
                val tpR = max(abs(safeEqR), max(abs(tpCurR), abs(midR)))
                tpPrev2R = tpPrev1R
                tpPrev1R = tpCurR
                tpCurR = safeEqR
                val inPeak = max(tpL, tpR)
                val windowPeak = pushLookaheadPeak(inPeak)
                val delayedL = laDelayL[laWritePos]
                val delayedR = laDelayR[laWritePos]
                laDelayL[laWritePos] = safeEqL
                laDelayR[laWritePos] = safeEqR
                laWritePos++
                if (laWritePos >= laLength) laWritePos = 0
                laSampleIndex++
                val gain = updateSmoothLimiterGain(
                    windowPeak,
                    attackAlpha,
                    releaseFastAlpha,
                    releaseSlowAlpha
                )
                val limitedWetL = (delayedL * gain).coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                val limitedWetR = (delayedR * gain).coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                if (laFilledFrames < laLength) {
                    laFilledFrames++
                    pcm[i] = dryL.coerceIn(-1.0, 1.0).toFloat()
                    pcm[i + 1] = dryR.coerceIn(-1.0, 1.0).toFloat()
                } else {
                    currentWetMix = stepWetMix(currentWetMix, targetWet, rampStep)
                    if (currentWetMix <= 0.000001) {
                        pcm[i] = dryL.coerceIn(-1.0, 1.0).toFloat()
                        pcm[i + 1] = dryR.coerceIn(-1.0, 1.0).toFloat()
                    } else {
                        pcm[i] = blendDryWetRaw(dryL, limitedWetL, currentWetMix)
                            .coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                            .toFloat()
                        pcm[i + 1] = blendDryWetRaw(dryR, limitedWetR, currentWetMix)
                            .coerceIn(-LIMITER_HARD_SAFETY, LIMITER_HARD_SAFETY)
                            .toFloat()
                    }
                }
                i += 2
            }
        }

        flushDenormals(chCount)

        if (snap.isBypassed && currentWetMix <= 0.0) {
            currentWetMix = 0.0
            lastWetSnapshot = null
            z1.fill(0.0)
            z2.fill(0.0)
            resetLookaheadLimiter(snap.sampleRate, prefilled = false)
            wasBypassedInAudioThread = true
        }
        return true
    }

    private fun pushLookaheadPeak(inPeak: Double): Double {
        while (laDqSize > 0) {
            val backPos = (laDqTail - 1 + MAX_LOOKAHEAD_FRAMES) % MAX_LOOKAHEAD_FRAMES
            if (laDequeVal[backPos] <= inPeak) {
                laDqTail = backPos
                laDqSize--
            } else {
                break
            }
        }
        laDequeIdx[laDqTail] = laSampleIndex
        laDequeVal[laDqTail] = inPeak
        laDqTail = (laDqTail + 1) % MAX_LOOKAHEAD_FRAMES
        laDqSize++
        val minValidIdx = laSampleIndex - laWindowLength.toLong()
        while (laDqSize > 0 && laDequeIdx[laDqHead] < minValidIdx) {
            laDqHead = (laDqHead + 1) % MAX_LOOKAHEAD_FRAMES
            laDqSize--
        }
        return if (laDqSize > 0) laDequeVal[laDqHead] else inPeak
    }

    private fun stepWetMix(current: Double, target: Double, step: Double): Double {
        return when {
            current < target -> min(target, current + step)
            current > target -> max(target, current - step)
            else -> current
        }
    }

    private fun blendDryWetRaw(dry: Double, wetRaw: Double, wetMix: Double): Double {
        if (wetMix >= 0.999999) {
            return wetRaw
        }
        if (wetMix <= 0.000001) {
            return dry
        }
        val safeWet = if (wetRaw.isFinite()) wetRaw else 0.0
        return dry * (1.0 - wetMix) + safeWet * wetMix
    }

    private fun updateSmoothLimiterGain(
        windowPeak: Double,
        attackAlpha: Double,
        releaseFastAlpha: Double,
        releaseSlowAlpha: Double
    ): Double {
        val desiredGain = if (windowPeak > LIMITER_CEILING) LIMITER_CEILING / windowPeak else 1.0
        if (desiredGain < limiterGain) {
            limiterGain = desiredGain + attackAlpha * (limiterGain - desiredGain)
            if (limiterGain < limiterSlowEnv) {
                limiterSlowEnv = limiterGain
            }
        } else if (desiredGain > limiterGain) {
            val relAlpha = if ((1.0 - limiterSlowEnv) > 0.08) releaseSlowAlpha else releaseFastAlpha
            limiterGain = desiredGain + relAlpha * (limiterGain - desiredGain)
            limiterSlowEnv = 1.0 + releaseSlowAlpha * (limiterSlowEnv - 1.0)
            if (limiterSlowEnv > 0.999999) {
                limiterSlowEnv = 1.0
            }
            if (desiredGain >= 1.0 && limiterGain > 0.999999) {
                limiterGain = 1.0
            }
        } else {
            limiterSlowEnv = 1.0 + releaseSlowAlpha * (limiterSlowEnv - 1.0)
            if (limiterSlowEnv > 0.999999) {
                limiterSlowEnv = 1.0
            }
        }
        return limiterGain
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

        val hasAnyActiveFx = fxEnabled &&
            (!allBandsFlat || fxBassBoost >= 0.01f || fxSpatializer >= 0.01f)
        val bypassed = !hasAnyActiveFx

        val fs = currentSampleRate.toDouble().coerceAtLeast(8000.0)
        val attackAlpha = exp(-1.0 / (fs * LIMITER_ATTACK_TAU_SEC))
        val releaseFastAlpha = exp(-1.0 / (fs * LIMITER_RELEASE_FAST_TAU_SEC))
        val releaseSlowAlpha = exp(-1.0 / (fs * LIMITER_RELEASE_SLOW_TAU_SEC))

        if (bypassed) {
            return CoeffSnapshot(
                sampleRate = currentSampleRate,
                isBypassed = true,
                preampGain = 1.0,
                useHeadphoneMs = false,
                midGain = 1.0,
                sideGain = 1.0,
                attackAlpha = attackAlpha,
                releaseFastAlpha = releaseFastAlpha,
                releaseSlowAlpha = releaseSlowAlpha,
                stageActive = stageActive,
                b0 = b0,
                b1 = b1,
                b2 = b2,
                a1 = a1,
                a2 = a2
            )
        }

        val nyquistSafeLimit = fs * 0.46
        var useHeadphoneMs = false
        var midGain = 1.0
        var sideGain = 1.0
        val isSpeakerOutput = !isHeadphoneOutput

        if (fxEnabled) {
            // 1. 计算 10 频段双精度 RBJ Peaking EQ 系数（外放模式收敛超低频附加增益防振铃劈裂）
            for (i in 0 until BAND_COUNT) {
                var gainDb = fxBandGainsDb[i].toDouble()
                if (isSpeakerOutput) {
                    if (i == 0) {
                        gainDb = min(gainDb, SPEAKER_BAND0_MAX_DB)
                    } else if (i == 1) {
                        gainDb = min(gainDb, SPEAKER_BAND1_MAX_DB)
                    }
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

            // 2. 柔和 80Hz Low-Shelf 低频增强（slope=0.80，耳机 0 ~ +4.5 dB，外放收敛至 0.55x）
            val bassScale = if (isSpeakerOutput) SPEAKER_LOW_SHELF_SCALE else 1.0
            val bassGainDb = if (fxBassBoost >= 0.01f) {
                fxBassBoost.toDouble() * bassScale * LOW_SHELF_MAX_DB
            } else {
                0.0
            }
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

            // 3. 输出设备感知 3D 环绕保护（外放禁用反相 M/S 扩宽，耳机采用人声零衰减等功率矩阵）
            val spatial = if (fxSpatializer >= 0.01f) fxSpatializer.toDouble() else 0.0
            useHeadphoneMs = spatial > 0.0 && isHeadphoneOutput && currentChannelCount == 2
            if (useHeadphoneMs) {
                val rawMidGain = 1.0
                val rawSideGain = 1.0 + 0.24 * spatial
                val msPowerNorm = 1.0 / sqrt(0.5 * (rawMidGain * rawMidGain + rawSideGain * rawSideGain))
                midGain = rawMidGain * msPowerNorm
                sideGain = rawSideGain * msPowerNorm
            } else if (spatial > 0.0 && !useHeadphoneMs && AIR_SHELF_FREQ_HZ < nyquistSafeLimit) {
                // 外放扬声器（或单声道）仅保留 <= +0.8dB 6500Hz 柔和空气感并纳入 Auto-Preamp
                val airGainDb = spatial * AIR_SHELF_MAX_DB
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
        }

        // 4. 脉冲响应 L1 感知 Auto-Preamp（64 点稳态频响 + 1024 步脉冲振铃上界 + M/S 侧向增益余量）
        val effSide = if (useHeadphoneMs) sideGain else 1.0
        val preampGain = computeMeasuredAutoPreamp(
            fs = fs,
            stageActive = stageActive,
            b0 = b0,
            b1 = b1,
            b2 = b2,
            a1 = a1,
            a2 = a2,
            effSide = effSide
        )

        return CoeffSnapshot(
            sampleRate = currentSampleRate,
            isBypassed = false,
            preampGain = preampGain,
            useHeadphoneMs = useHeadphoneMs,
            midGain = midGain,
            sideGain = sideGain,
            attackAlpha = attackAlpha,
            releaseFastAlpha = releaseFastAlpha,
            releaseSlowAlpha = releaseSlowAlpha,
            stageActive = stageActive,
            b0 = b0,
            b1 = b1,
            b2 = b2,
            a1 = a1,
            a2 = a2
        )
    }

    private fun computeMeasuredAutoPreamp(
        fs: Double,
        stageActive: BooleanArray,
        b0: DoubleArray,
        b1: DoubleArray,
        b2: DoubleArray,
        a1: DoubleArray,
        a2: DoubleArray,
        effSide: Double
    ): Double {
        val fMin = 25.0
        val fMax = min(20000.0, 0.46 * fs).coerceAtLeast(fMin * 2.0)
        val logRatio = ln(fMax / fMin)
        var maxMagSq = 0.0

        for (k in 0 until 64) {
            val fk = fMin * exp(logRatio * (k.toDouble() / 63.0))
            val w = 2.0 * PI * fk / fs
            val cosW = cos(w)
            val sinW = sin(w)
            val cos2W = cos(2.0 * w)
            val sin2W = sin(2.0 * w)
            var magSq = 1.0

            for (stage in 0 until TOTAL_BIQUAD_STAGES) {
                if (!stageActive[stage]) continue
                val numRe = b0[stage] + b1[stage] * cosW + b2[stage] * cos2W
                val numIm = -(b1[stage] * sinW + b2[stage] * sin2W)
                val denRe = 1.0 + a1[stage] * cosW + a2[stage] * cos2W
                val denIm = -(a1[stage] * sinW + a2[stage] * sin2W)
                val denMagSq = max(1e-12, denRe * denRe + denIm * denIm)
                magSq *= (numRe * numRe + numIm * numIm) / denMagSq
            }
            if (magSq > maxMagSq) {
                maxMagSq = magSq
            }
        }

        val gInf = max(1.0, sqrt(maxMagSq))

        // 1024 步单位脉冲响应 L1 范数估算瞬态振铃过冲上界（仅在快照构建期间执行）
        val sZ1 = DoubleArray(TOTAL_BIQUAD_STAGES)
        val sZ2 = DoubleArray(TOTAL_BIQUAD_STAGES)
        var l1Sum = 0.0
        for (i in 0 until 1024) {
            var x = if (i == 0) 1.0 else 0.0
            for (stage in 0 until TOTAL_BIQUAD_STAGES) {
                if (!stageActive[stage]) continue
                val y = b0[stage] * x + sZ1[stage]
                sZ1[stage] = b1[stage] * x - a1[stage] * y + sZ2[stage]
                sZ2[stage] = b2[stage] * x - a2[stage] * y
                x = y
            }
            if (x.isFinite()) {
                l1Sum += abs(x)
            }
        }
        val gL1 = max(1.0, l1Sum)

        val effGain = max(gInf, 0.65 * gInf + 0.35 * gL1) * max(1.0, effSide)
        return min(1.0, 0.85 / effGain)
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
