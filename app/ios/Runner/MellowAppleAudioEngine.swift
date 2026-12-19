import Foundation
import AVFoundation
import MediaToolbox
import MediaPlayer
import os

#if os(iOS)
import UIKit
import AVKit
import Flutter
typealias PlatformImage = UIImage
#elseif os(macOS)
import AppKit
import CoreAudio
import FlutterMacOS
typealias PlatformImage = NSImage
#endif

// MARK: - 音频路由外放检测与 RBJ Biquad 实时声学滤波器（64-bit 双精度）

#if os(iOS)
private func isCurrentAppleRouteBuiltInSpeaker() -> Bool {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    if outputs.isEmpty {
        return true
    }
    var hasBuiltInSpeaker = false
    for output in outputs {
        switch output.portType {
        case .builtInSpeaker:
            hasBuiltInSpeaker = true
        case .headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP,
             .airPlay, .carAudio, .usbAudio, .HDMI, .lineOut:
            return false
        default:
            break
        }
    }
    return hasBuiltInSpeaker
}
#elseif os(macOS)
private func getDefaultMacOutputDeviceId() -> AudioDeviceID {
    var deviceId = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &size,
        &deviceId
    )
    guard status == noErr else { return AudioObjectID(kAudioObjectUnknown) }
    return deviceId
}

private func getMacDeviceTransportType(_ deviceId: AudioDeviceID) -> UInt32? {
    guard deviceId != kAudioObjectUnknown else { return nil }
    var transportType: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        deviceId,
        &address,
        0,
        nil,
        &size,
        &transportType
    )
    guard status == noErr else { return nil }
    return transportType
}

private func isCurrentMacOutputBuiltInSpeaker() -> Bool {
    let deviceId = getDefaultMacOutputDeviceId()
    guard deviceId != kAudioObjectUnknown else { return false }
    guard let transportType = getMacDeviceTransportType(deviceId),
          transportType == kAudioDeviceTransportTypeBuiltIn else {
        return false
    }
    var dataSource: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDataSource,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        deviceId,
        &address,
        0,
        nil,
        &size,
        &dataSource
    )
    if status == noErr && dataSource == 0x6864706E { // 'hdpn'
        return false
    }
    return true
}
#endif

private struct BiquadCoeffs {
    var b0: Double = 1.0
    var b1: Double = 0.0
    var b2: Double = 0.0
    var a1: Double = 0.0
    var a2: Double = 0.0

    static let identity = BiquadCoeffs()

    static func peaking(
        frequency: Double,
        sampleRate: Double,
        gainDb: Double,
        q: Double = 1.15
    ) -> BiquadCoeffs {
        guard sampleRate > 100.0, frequency > 1.0, frequency < sampleRate * 0.46, abs(gainDb) >= 0.05 else {
            return .identity
        }
        let a = pow(10.0, gainDb / 40.0)
        let omega = 2.0 * Double.pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let b0 = 1.0 + alpha * a
        let b1 = -2.0 * cosW
        let b2 = 1.0 - alpha * a
        let a0 = 1.0 + alpha / a
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha / a

        guard abs(a0) > 1e-12 else { return .identity }
        let invA0 = 1.0 / a0
        return BiquadCoeffs(
            b0: b0 * invA0,
            b1: b1 * invA0,
            b2: b2 * invA0,
            a1: a1 * invA0,
            a2: a2 * invA0
        )
    }

    static func lowShelf(
        frequency: Double,
        sampleRate: Double,
        gainDb: Double,
        slope: Double = 0.80
    ) -> BiquadCoeffs {
        guard sampleRate > 100.0, frequency > 1.0, frequency < sampleRate * 0.46, abs(gainDb) > 0.01 else {
            return .identity
        }
        let a = pow(10.0, gainDb / 40.0)
        let omega = 2.0 * Double.pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let inner = max(0.0, (a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        let alpha = (sinW / 2.0) * sqrt(inner)
        let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

        let b0 = a * ((a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha)
        let b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW)
        let b2 = a * ((a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha)
        let a0 = (a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha
        let a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW)
        let a2 = (a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha

        guard abs(a0) > 1e-12 else { return .identity }
        let invA0 = 1.0 / a0
        return BiquadCoeffs(
            b0: b0 * invA0,
            b1: b1 * invA0,
            b2: b2 * invA0,
            a1: a1 * invA0,
            a2: a2 * invA0
        )
    }

    static func highShelf(
        frequency: Double,
        sampleRate: Double,
        gainDb: Double,
        slope: Double = 0.7071067811865476
    ) -> BiquadCoeffs {
        guard sampleRate > 100.0, frequency > 1.0, frequency < sampleRate * 0.46, abs(gainDb) > 0.01 else {
            return .identity
        }
        let a = pow(10.0, gainDb / 40.0)
        let omega = 2.0 * Double.pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let inner = max(0.0, (a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        let alpha = (sinW / 2.0) * sqrt(inner)
        let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

        let b0 = a * ((a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha)
        let b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosW)
        let b2 = a * ((a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha)
        let a0 = (a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha
        let a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosW)
        let a2 = (a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha

        guard abs(a0) > 1e-12 else { return .identity }
        let invA0 = 1.0 / a0
        return BiquadCoeffs(
            b0: b0 * invA0,
            b1: b1 * invA0,
            b2: b2 * invA0,
            a1: a1 * invA0,
            a2: a2 * invA0
        )
    }
}

private struct BiquadState {
    var z1: Double = 0.0
    var z2: Double = 0.0

    @inline(__always)
    mutating func process(_ x: Double, coeffs: BiquadCoeffs) -> Double {
        let y = coeffs.b0 * x + z1
        z1 = coeffs.b1 * x - coeffs.a1 * y + z2
        z2 = coeffs.b2 * x - coeffs.a2 * y
        return y
    }

    mutating func reset() {
        z1 = 0.0
        z2 = 0.0
    }

    mutating func flushDenormal() {
        if abs(z1) < 1e-18 { z1 = 0.0 }
        if abs(z2) < 1e-18 { z2 = 0.0 }
    }
}

private struct ChannelDspChain {
    var b0 = BiquadState()
    var b1 = BiquadState()
    var b2 = BiquadState()
    var b3 = BiquadState()
    var b4 = BiquadState()
    var b5 = BiquadState()
    var b6 = BiquadState()
    var b7 = BiquadState()
    var b8 = BiquadState()
    var b9 = BiquadState()
    var bass = BiquadState()
    var air = BiquadState()

    mutating func reset() {
        b0.reset(); b1.reset(); b2.reset(); b3.reset(); b4.reset()
        b5.reset(); b6.reset(); b7.reset(); b8.reset(); b9.reset()
        bass.reset(); air.reset()
    }

    mutating func flushDenormals() {
        b0.flushDenormal(); b1.flushDenormal(); b2.flushDenormal(); b3.flushDenormal(); b4.flushDenormal()
        b5.flushDenormal(); b6.flushDenormal(); b7.flushDenormal(); b8.flushDenormal(); b9.flushDenormal()
        bass.flushDenormal(); air.flushDenormal()
    }
}

private struct DspParameterSnapshot {
    var enabled: Bool = true
    var isBypassed: Bool = true
    var activeBandMask: UInt16 = 0
    var hasBassBoost: Bool = false
    var hasAirShelf: Bool = false
    var useSpatialMs: Bool = false
    var preampLinear: Double = 1.0
    var stereoWidth: Double = 1.0
    var midGain: Double = 1.0

    var c0 = BiquadCoeffs.identity
    var c1 = BiquadCoeffs.identity
    var c2 = BiquadCoeffs.identity
    var c3 = BiquadCoeffs.identity
    var c4 = BiquadCoeffs.identity
    var c5 = BiquadCoeffs.identity
    var c6 = BiquadCoeffs.identity
    var c7 = BiquadCoeffs.identity
    var c8 = BiquadCoeffs.identity
    var c9 = BiquadCoeffs.identity
    var bassCoeffs = BiquadCoeffs.identity
    var airCoeffs = BiquadCoeffs.identity
}

private final class DspParameterHub {
    static let bandFrequencies: [Double] = [
        31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0
    ]

    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let ptr = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock_s())
        return ptr
    }()
    private var enabled: Bool = true
    private var bandGainsDb: [Double] = Array(repeating: 0.0, count: 10)
    private var bassBoost: Double = 0.0
    private var spatializer: Double = 0.0
    private var sampleRate: Double = 44100.0
    private var isSpeakerOutput: Bool = false
    private var snapshot = DspParameterSnapshot()

    init() {
        #if os(iOS)
        isSpeakerOutput = isCurrentAppleRouteBuiltInSpeaker()
        #elseif os(macOS)
        isSpeakerOutput = isCurrentMacOutputBuiltInSpeaker()
        #endif
        rebuildSnapshotLocked()
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func update(enabled: Bool, gains: [Double], bassBoost: Double, spatializer: Double) {
        os_unfair_lock_lock(lock)
        self.enabled = enabled
        for i in 0..<10 {
            let v = i < gains.count ? gains[i] : 0.0
            self.bandGainsDb[i] = max(-12.0, min(12.0, v))
        }
        self.bassBoost = max(0.0, min(1.0, bassBoost))
        self.spatializer = max(0.0, min(1.0, spatializer))
        rebuildSnapshotLocked()
        os_unfair_lock_unlock(lock)
    }

    func updateSampleRate(_ sr: Double) {
        guard sr > 100.0 else { return }
        os_unfair_lock_lock(lock)
        if abs(self.sampleRate - sr) > 1.0 {
            self.sampleRate = sr
            rebuildSnapshotLocked()
        }
        os_unfair_lock_unlock(lock)
    }

    func updateSpeakerOutput(_ isSpeaker: Bool) {
        os_unfair_lock_lock(lock)
        if self.isSpeakerOutput != isSpeaker {
            self.isSpeakerOutput = isSpeaker
            rebuildSnapshotLocked()
        }
        os_unfair_lock_unlock(lock)
    }

    func tryReadSnapshot(into out: inout DspParameterSnapshot) -> Bool {
        guard os_unfair_lock_trylock(lock) else { return false }
        out = snapshot
        os_unfair_lock_unlock(lock)
        return true
    }

    func copyCurrentSnapshot() -> DspParameterSnapshot {
        os_unfair_lock_lock(lock)
        let copy = snapshot
        os_unfair_lock_unlock(lock)
        return copy
    }

    private func rebuildSnapshotLocked() {
        var s = DspParameterSnapshot()
        s.enabled = enabled

        let sr = max(8000.0, sampleRate)
        let nyquistSafeLimit = sr * 0.46

        let effBand0 = isSpeakerOutput ? min(bandGainsDb[0], 1.2) : bandGainsDb[0]
        let effBand1 = isSpeakerOutput ? min(bandGainsDb[1], 2.5) : bandGainsDb[1]

        var mask: UInt16 = 0
        if enabled {
            for i in 0..<10 {
                let g: Double
                if i == 0 {
                    g = effBand0
                } else if i == 1 {
                    g = effBand1
                } else {
                    g = bandGainsDb[i]
                }
                if abs(g) >= 0.05 && Self.bandFrequencies[i] < nyquistSafeLimit {
                    mask |= (1 << i)
                }
            }
        }
        let hasActiveEq = enabled && (mask != 0 || bassBoost >= 0.01 || spatializer >= 0.01)

        if !hasActiveEq {
            s.isBypassed = true
            s.preampLinear = 1.0
            s.midGain = 1.0
            s.stereoWidth = 1.0
            snapshot = s
            return
        }

        s.isBypassed = false
        s.activeBandMask = mask

        var activeStages: [BiquadCoeffs] = []
        activeStages.reserveCapacity(12)

        if (mask & (1 << 0)) != 0 {
            s.c0 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[0], sampleRate: sr, gainDb: effBand0)
            activeStages.append(s.c0)
        }
        if (mask & (1 << 1)) != 0 {
            s.c1 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[1], sampleRate: sr, gainDb: effBand1)
            activeStages.append(s.c1)
        }
        if (mask & (1 << 2)) != 0 {
            s.c2 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[2], sampleRate: sr, gainDb: bandGainsDb[2])
            activeStages.append(s.c2)
        }
        if (mask & (1 << 3)) != 0 {
            s.c3 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[3], sampleRate: sr, gainDb: bandGainsDb[3])
            activeStages.append(s.c3)
        }
        if (mask & (1 << 4)) != 0 {
            s.c4 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[4], sampleRate: sr, gainDb: bandGainsDb[4])
            activeStages.append(s.c4)
        }
        if (mask & (1 << 5)) != 0 {
            s.c5 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[5], sampleRate: sr, gainDb: bandGainsDb[5])
            activeStages.append(s.c5)
        }
        if (mask & (1 << 6)) != 0 {
            s.c6 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[6], sampleRate: sr, gainDb: bandGainsDb[6])
            activeStages.append(s.c6)
        }
        if (mask & (1 << 7)) != 0 {
            s.c7 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[7], sampleRate: sr, gainDb: bandGainsDb[7])
            activeStages.append(s.c7)
        }
        if (mask & (1 << 8)) != 0 {
            s.c8 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[8], sampleRate: sr, gainDb: bandGainsDb[8])
            activeStages.append(s.c8)
        }
        if (mask & (1 << 9)) != 0 {
            s.c9 = BiquadCoeffs.peaking(frequency: Self.bandFrequencies[9], sampleRate: sr, gainDb: bandGainsDb[9])
            activeStages.append(s.c9)
        }

        let bassDb = bassBoost >= 0.01 ? bassBoost * (isSpeakerOutput ? 0.55 : 1.0) * 4.5 : 0.0
        if bassDb > 0.0 && 80.0 < nyquistSafeLimit {
            s.hasBassBoost = true
            s.bassCoeffs = BiquadCoeffs.lowShelf(frequency: 80.0, sampleRate: sr, gainDb: bassDb)
            activeStages.append(s.bassCoeffs)
        }

        let spatial = spatializer >= 0.01 ? spatializer : 0.0
        if spatial > 0.0 {
            if isSpeakerOutput {
                // 内置扬声器外放时禁用反相 M/S 扩宽，仅保留 <= +0.8 dB 6500Hz 柔和空气感（并纳入 Auto-Preamp）
                s.useSpatialMs = false
                s.midGain = 1.0
                s.stereoWidth = 1.0
                if 6500.0 < nyquistSafeLimit {
                    let airDb = spatial * 0.8
                    s.hasAirShelf = true
                    s.airCoeffs = BiquadCoeffs.highShelf(frequency: 6500.0, sampleRate: sr, gainDb: airDb)
                    activeStages.append(s.airCoeffs)
                }
            } else {
                // 人声零衰减 M/S 扩宽矩阵：rawMidGain 固定 1.0，rawSideGain = 1.0 + spatial * 0.24 并等功率归一化
                s.useSpatialMs = true
                let rawMidGain = 1.0
                let rawSideGain = 1.0 + spatial * 0.24
                let msPowerNorm = 1.0 / sqrt(0.5 * (rawMidGain * rawMidGain + rawSideGain * rawSideGain))
                s.midGain = rawMidGain * msPowerNorm
                s.stereoWidth = rawSideGain * msPowerNorm
            }
        }

        // 脉冲响应 L1 感知安全前级（稳态峰值 G_inf 与 1024 步脉冲 L1 振铃增益融合）
        s.preampLinear = computeMeasuredAutoPreamp(
            sampleRate: sr,
            stages: activeStages,
            sideGain: s.useSpatialMs ? s.stereoWidth : 1.0
        )
        snapshot = s
    }

    private func computeMeasuredAutoPreamp(
        sampleRate sr: Double,
        stages: [BiquadCoeffs],
        sideGain: Double
    ) -> Double {
        let fMin = 25.0
        let fMax = max(fMin * 2.0, min(20000.0, 0.46 * sr))
        let logRatio = log(fMax / fMin)
        var maxMagSq = 0.0

        for k in 0..<64 {
            let fk = fMin * exp(logRatio * (Double(k) / 63.0))
            let w = 2.0 * Double.pi * fk / sr
            let cosW = cos(w)
            let sinW = sin(w)
            let cos2W = cos(2.0 * w)
            let sin2W = sin(2.0 * w)
            var magSq = 1.0

            for stage in stages {
                let numRe = stage.b0 + stage.b1 * cosW + stage.b2 * cos2W
                let numIm = -(stage.b1 * sinW + stage.b2 * sin2W)
                let denRe = 1.0 + stage.a1 * cosW + stage.a2 * cos2W
                let denIm = -(stage.a1 * sinW + stage.a2 * sin2W)
                let denMagSq = max(1e-12, denRe * denRe + denIm * denIm)
                magSq *= (numRe * numRe + numIm * numIm) / denMagSq
            }
            if magSq > maxMagSq {
                maxMagSq = magSq
            }
        }

        let gInf = max(1.0, sqrt(max(0.0, maxMagSq)))

        var gL1 = 1.0
        if !stages.isEmpty {
            var states = Array(repeating: BiquadState(), count: stages.count)
            var l1Sum = 0.0
            for i in 0..<1024 {
                var x = (i == 0) ? 1.0 : 0.0
                for idx in 0..<stages.count {
                    x = states[idx].process(x, coeffs: stages[idx])
                }
                if x.isFinite {
                    l1Sum += abs(x)
                }
            }
            if l1Sum.isFinite {
                gL1 = max(1.0, l1Sum)
            }
        }

        let effGain = max(gInf, 0.65 * gInf + 0.35 * gL1) * max(1.0, sideGain)
        return min(1.0, 0.85 / effGain)
    }
}

private final class TapDspContext {
    private static let limiterCeiling: Double = 0.871
    private static let limiterHardSafety: Double = 0.966
    private static let limiterLookaheadSec: Double = 0.005
    private static let limiterHoldSec: Double = 0.012
    private static let limiterAttackTauSec: Double = 0.0012
    private static let limiterReleaseFastTauSec: Double = 0.080
    private static let limiterReleaseSlowTauSec: Double = 0.250
    private static let bypassKneeThreshold: Double = 0.85
    private static let bypassKneeHeadroom: Double = 0.116
    private static let maxLookaheadFrames: Int = 8192
    private static let wetRampDurationSec: Double = 0.010

    let hub: DspParameterHub
    var sampleRate: Double = 44100.0
    var channelCount: Int = 2
    var isNonInterleaved: Bool = true
    var isFloat32: Bool = true

    var localSnapshot: DspParameterSnapshot
    var prevActiveSnapshot: DspParameterSnapshot? = nil
    var wetMix: Double = 0.0
    var smoothStereoWidth: Double = 1.0
    var smoothMidGain: Double = 1.0
    var smoothPreamp: Double = 1.0
    var limiterGain: Double = 1.0
    var limiterSlowEnv: Double = 1.0
    var wasBypassed: Bool = true
    var isFirstProcessAfterReset: Bool = true

    var leftChain = ChannelDspChain()
    var rightChain = ChannelDspChain()

    // 4 点 Hermite 采样间 True-Peak + 5ms 前瞻 + 12ms Peak Hold 双级自适应限幅器（预分配零实时内存申请）
    private var laDelayL: UnsafeMutablePointer<Double>
    private var laDelayR: UnsafeMutablePointer<Double>
    private var laDequeIdx: UnsafeMutablePointer<Int64>
    private var laDequeVal: UnsafeMutablePointer<Double>
    private var laLength: Int = 220
    private var laHoldLength: Int = 529
    private var laWindowLength: Int = 749
    private var laConfiguredRate: Double = 44100.0
    private var laWritePos: Int = 0
    private var laSampleIndex: Int64 = 0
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

    init(hub: DspParameterHub) {
        self.hub = hub
        self.laDelayL = UnsafeMutablePointer<Double>.allocate(capacity: Self.maxLookaheadFrames)
        self.laDelayR = UnsafeMutablePointer<Double>.allocate(capacity: Self.maxLookaheadFrames)
        self.laDequeIdx = UnsafeMutablePointer<Int64>.allocate(capacity: Self.maxLookaheadFrames)
        self.laDequeVal = UnsafeMutablePointer<Double>.allocate(capacity: Self.maxLookaheadFrames)
        self.laDelayL.initialize(repeating: 0.0, count: Self.maxLookaheadFrames)
        self.laDelayR.initialize(repeating: 0.0, count: Self.maxLookaheadFrames)
        self.laDequeIdx.initialize(repeating: 0, count: Self.maxLookaheadFrames)
        self.laDequeVal.initialize(repeating: 0.0, count: Self.maxLookaheadFrames)
        self.localSnapshot = hub.copyCurrentSnapshot()
        self.wetMix = localSnapshot.isBypassed ? 0.0 : 1.0
        self.smoothStereoWidth = localSnapshot.stereoWidth
        self.smoothMidGain = localSnapshot.midGain
        self.smoothPreamp = localSnapshot.preampLinear
        self.wasBypassed = localSnapshot.isBypassed
        self.prevActiveSnapshot = localSnapshot.isBypassed ? nil : localSnapshot
        resetLookaheadLimiter(sampleRate: self.sampleRate)
    }

    deinit {
        laDelayL.deallocate()
        laDelayR.deallocate()
        laDequeIdx.deallocate()
        laDequeVal.deallocate()
    }

    private func resetLookaheadLimiter(sampleRate sr: Double, prefilled: Bool = false) {
        let safeSr = max(8000.0, min(384000.0, sr))
        laConfiguredRate = safeSr
        laLength = max(32, min(2046, Int(safeSr * Self.limiterLookaheadSec)))
        laHoldLength = max(32, Int(safeSr * Self.limiterHoldSec))
        laWindowLength = min(Self.maxLookaheadFrames - 2, laLength + laHoldLength)
        laDelayL.update(repeating: 0.0, count: Self.maxLookaheadFrames)
        laDelayR.update(repeating: 0.0, count: Self.maxLookaheadFrames)
        laWritePos = 0
        laSampleIndex = 0
        laFilledFrames = prefilled ? laLength : 0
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

    func resetStates() {
        leftChain.reset()
        rightChain.reset()
        resetLookaheadLimiter(sampleRate: sampleRate)
        isFirstProcessAfterReset = true
        wasBypassed = true
        wetMix = 0.0
        prevActiveSnapshot = nil
    }

    @inline(__always)
    private func applyFilterChain(_ x: Double, chain: inout ChannelDspChain, s: DspParameterSnapshot) -> Double {
        var out = x
        let mask = s.activeBandMask
        if mask != 0 {
            if (mask & (1 << 0)) != 0 { out = chain.b0.process(out, coeffs: s.c0) }
            if (mask & (1 << 1)) != 0 { out = chain.b1.process(out, coeffs: s.c1) }
            if (mask & (1 << 2)) != 0 { out = chain.b2.process(out, coeffs: s.c2) }
            if (mask & (1 << 3)) != 0 { out = chain.b3.process(out, coeffs: s.c3) }
            if (mask & (1 << 4)) != 0 { out = chain.b4.process(out, coeffs: s.c4) }
            if (mask & (1 << 5)) != 0 { out = chain.b5.process(out, coeffs: s.c5) }
            if (mask & (1 << 6)) != 0 { out = chain.b6.process(out, coeffs: s.c6) }
            if (mask & (1 << 7)) != 0 { out = chain.b7.process(out, coeffs: s.c7) }
            if (mask & (1 << 8)) != 0 { out = chain.b8.process(out, coeffs: s.c8) }
            if (mask & (1 << 9)) != 0 { out = chain.b9.process(out, coeffs: s.c9) }
        }
        if s.hasBassBoost {
            out = chain.bass.process(out, coeffs: s.bassCoeffs)
        }
        if s.hasAirShelf {
            out = chain.air.process(out, coeffs: s.airCoeffs)
        }
        return out
    }

    @inline(__always)
    private func stepWetMix(_ current: Double, target: Double, step: Double) -> Double {
        if current < target { return min(target, current + step) }
        if current > target { return max(target, current - step) }
        return current
    }

    @inline(__always)
    private func blendDryWetRaw(_ dry: Double, wet: Double, wetMix: Double) -> Double {
        if wetMix >= 0.999999 { return wet }
        if wetMix <= 0.000001 { return dry }
        let safeWet = wet.isFinite ? wet : 0.0
        return dry * (1.0 - wetMix) + safeWet * wetMix
    }

    @inline(__always)
    private func estimateTruePeakL(_ safeEqL: Double) -> Double {
        let mid = 0.5625 * (tpPrev1L + tpCurL) - 0.0625 * (tpPrev2L + safeEqL)
        let tp = max(abs(safeEqL), max(abs(tpCurL), abs(mid)))
        tpPrev2L = tpPrev1L
        tpPrev1L = tpCurL
        tpCurL = safeEqL
        return tp.isFinite ? tp : 0.0
    }

    @inline(__always)
    private func estimateTruePeakR(_ safeEqR: Double) -> Double {
        let mid = 0.5625 * (tpPrev1R + tpCurR) - 0.0625 * (tpPrev2R + safeEqR)
        let tp = max(abs(safeEqR), max(abs(tpCurR), abs(mid)))
        tpPrev2R = tpPrev1R
        tpPrev1R = tpCurR
        tpCurR = safeEqR
        return tp.isFinite ? tp : 0.0
    }

    @inline(__always)
    private func pushLookaheadPeak(_ inPeak: Double) -> Double {
        let cap = Self.maxLookaheadFrames
        while laDqSize > 0 {
            let backPos = (laDqTail - 1 + cap) % cap
            if laDequeVal[backPos] <= inPeak {
                laDqTail = backPos
                laDqSize -= 1
            } else {
                break
            }
        }
        laDequeIdx[laDqTail] = laSampleIndex
        laDequeVal[laDqTail] = inPeak
        laDqTail = (laDqTail + 1) % cap
        laDqSize += 1
        let minValidIdx = laSampleIndex - Int64(laWindowLength)
        while laDqSize > 0 && laDequeIdx[laDqHead] < minValidIdx {
            laDqHead = (laDqHead + 1) % cap
            laDqSize -= 1
        }
        return laDqSize > 0 ? laDequeVal[laDqHead] : inPeak
    }

    @inline(__always)
    private func updateSmoothLimiterGain(
        windowPeak: Double,
        attackAlpha: Double,
        releaseFastAlpha: Double,
        releaseSlowAlpha: Double
    ) -> Double {
        let desiredGain = (windowPeak > Self.limiterCeiling) ? (Self.limiterCeiling / windowPeak) : 1.0
        if desiredGain < limiterGain {
            limiterGain = desiredGain + attackAlpha * (limiterGain - desiredGain)
            if limiterGain < limiterSlowEnv {
                limiterSlowEnv = limiterGain
            }
        } else if desiredGain > limiterGain {
            let relAlpha = ((1.0 - limiterSlowEnv) > 0.08) ? releaseSlowAlpha : releaseFastAlpha
            limiterGain = desiredGain + relAlpha * (limiterGain - desiredGain)
            if desiredGain >= 1.0 && limiterGain > 0.999999 {
                limiterGain = 1.0
            }
            limiterSlowEnv = 1.0 + releaseSlowAlpha * (limiterSlowEnv - 1.0)
            if limiterSlowEnv > 0.999999 {
                limiterSlowEnv = 1.0
            }
        } else if limiterGain < limiterSlowEnv {
            limiterSlowEnv = limiterGain
        }
        return limiterGain
    }

    @inline(__always)
    private func softClipBypassSample(_ raw: Float) -> Float {
        if !raw.isFinite { return 0.0 }
        let x = Double(raw)
        let ax = abs(x)
        if ax <= Self.bypassKneeThreshold { return raw }
        let shaped = Self.bypassKneeThreshold +
            Self.bypassKneeHeadroom * tanh((ax - Self.bypassKneeThreshold) / Self.bypassKneeHeadroom)
        return Float(x >= 0.0 ? shaped : -shaped)
    }

    @inline(__always)
    private func softClipBypassDouble(_ x: Double) -> Float {
        if !x.isFinite { return 0.0 }
        let ax = abs(x)
        if ax <= Self.bypassKneeThreshold { return Float(x) }
        let shaped = Self.bypassKneeThreshold +
            Self.bypassKneeHeadroom * tanh((ax - Self.bypassKneeThreshold) / Self.bypassKneeHeadroom)
        return Float(x >= 0.0 ? shaped : -shaped)
    }

    @inline(__always)
    private func processStereoFrame(
        rawL: Float,
        rawR: Float,
        effSnap: DspParameterSnapshot,
        targetMix: Double,
        rampStep: Double,
        paramRampCoeff: Double,
        attackAlpha: Double,
        releaseFastAlpha: Double,
        releaseSlowAlpha: Double
    ) -> (Float, Float) {
        smoothStereoWidth += (effSnap.stereoWidth - smoothStereoWidth) * paramRampCoeff
        smoothMidGain += (effSnap.midGain - smoothMidGain) * paramRampCoeff
        smoothPreamp += (effSnap.preampLinear - smoothPreamp) * paramRampCoeff

        let dryL = rawL.isFinite ? Double(rawL) : 0.0
        let dryR = rawR.isFinite ? Double(rawR) : 0.0

        var eqL = applyFilterChain(dryL, chain: &leftChain, s: effSnap) * smoothPreamp
        var eqR = applyFilterChain(dryR, chain: &rightChain, s: effSnap) * smoothPreamp

        if effSnap.useSpatialMs || abs(smoothStereoWidth - 1.0) > 1e-5 || abs(smoothMidGain - 1.0) > 1e-5 {
            let mid = 0.5 * (eqL + eqR) * smoothMidGain
            let side = 0.5 * (eqL - eqR) * smoothStereoWidth
            eqL = mid + side
            eqR = mid - side
        }

        let safeEqL = eqL.isFinite ? eqL : 0.0
        let safeEqR = eqR.isFinite ? eqR : 0.0
        let tpL = estimateTruePeakL(safeEqL)
        let tpR = estimateTruePeakR(safeEqR)
        let windowPeak = pushLookaheadPeak(max(tpL, tpR))
        let delayedL = laDelayL[laWritePos]
        let delayedR = laDelayR[laWritePos]
        laDelayL[laWritePos] = safeEqL
        laDelayR[laWritePos] = safeEqR
        laWritePos += 1
        if laWritePos >= laLength { laWritePos = 0 }
        laSampleIndex += 1
        let gain = updateSmoothLimiterGain(
            windowPeak: windowPeak,
            attackAlpha: attackAlpha,
            releaseFastAlpha: releaseFastAlpha,
            releaseSlowAlpha: releaseSlowAlpha
        )
        let limitedWetL = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, delayedL * gain))
        let limitedWetR = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, delayedR * gain))

        if laFilledFrames < laLength {
            laFilledFrames += 1
            return (softClipBypassDouble(dryL), softClipBypassDouble(dryR))
        }

        wetMix = stepWetMix(wetMix, target: targetMix, step: rampStep)
        if wetMix <= 0.000001 {
            return (softClipBypassDouble(dryL), softClipBypassDouble(dryR))
        }
        let outL = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, blendDryWetRaw(dryL, wet: limitedWetL, wetMix: wetMix)))
        let outR = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, blendDryWetRaw(dryR, wet: limitedWetR, wetMix: wetMix)))
        return (Float(outL), Float(outR))
    }

    private func applyBypassPeakGuard(
        _ abl: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        // 连续可导 C1 软膝盖保护：|x| <= 0.85 逐 bit 零修改直通，超调平滑压入 [-0.966, 0.966]
        if isNonInterleaved && abl.count >= 2 && channelCount >= 2 {
            guard let lRaw = abl[0].mData, let rRaw = abl[1].mData else { return }
            let lPtr = lRaw.assumingMemoryBound(to: Float.self)
            let rPtr = rRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<frameCount {
                let rawL = lPtr[i]
                if !rawL.isFinite {
                    lPtr[i] = 0.0
                } else if abs(Double(rawL)) > Self.bypassKneeThreshold {
                    lPtr[i] = softClipBypassSample(rawL)
                }

                let rawR = rPtr[i]
                if !rawR.isFinite {
                    rPtr[i] = 0.0
                } else if abs(Double(rawR)) > Self.bypassKneeThreshold {
                    rPtr[i] = softClipBypassSample(rawR)
                }
            }
        } else if !isNonInterleaved && abl.count >= 1 && channelCount >= 2 {
            guard let dataRaw = abl[0].mData else { return }
            let ptr = dataRaw.assumingMemoryBound(to: Float.self)
            let stride = channelCount
            for i in 0..<frameCount {
                let idxL = i * stride
                let idxR = idxL + 1
                let rawL = ptr[idxL]
                if !rawL.isFinite {
                    ptr[idxL] = 0.0
                } else if abs(Double(rawL)) > Self.bypassKneeThreshold {
                    ptr[idxL] = softClipBypassSample(rawL)
                }

                let rawR = ptr[idxR]
                if !rawR.isFinite {
                    ptr[idxR] = 0.0
                } else if abs(Double(rawR)) > Self.bypassKneeThreshold {
                    ptr[idxR] = softClipBypassSample(rawR)
                }
            }
        } else if abl.count >= 1 {
            guard let dataRaw = abl[0].mData else { return }
            let ptr = dataRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<frameCount {
                let raw = ptr[i]
                if !raw.isFinite {
                    ptr[i] = 0.0
                } else if abs(Double(raw)) > Self.bypassKneeThreshold {
                    ptr[i] = softClipBypassSample(raw)
                }
            }
        }
    }

    func processAudioBufferList(_ bufferListPtr: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard isFloat32, frameCount > 0 else { return }

        _ = hub.tryReadSnapshot(into: &localSnapshot)
        let s = localSnapshot
        let safeSr = max(8000.0, min(384000.0, sampleRate))
        let attackAlpha = exp(-1.0 / (safeSr * Self.limiterAttackTauSec))
        let releaseFastAlpha = exp(-1.0 / (safeSr * Self.limiterReleaseFastTauSec))
        let releaseSlowAlpha = exp(-1.0 / (safeSr * Self.limiterReleaseSlowTauSec))
        let rampStep = 1.0 / (safeSr * Self.wetRampDurationSec)
        let paramRampCoeff = min(1.0, 220.0 / safeSr)
        let abl = UnsafeMutableAudioBufferListPointer(bufferListPtr)

        if isFirstProcessAfterReset {
            isFirstProcessAfterReset = false
            leftChain.reset()
            rightChain.reset()
            if s.isBypassed {
                resetLookaheadLimiter(sampleRate: safeSr, prefilled: false)
                wetMix = 0.0
                prevActiveSnapshot = nil
                wasBypassed = true
                applyBypassPeakGuard(abl, frameCount: frameCount)
                return
            } else {
                resetLookaheadLimiter(sampleRate: safeSr, prefilled: true)
                wetMix = 1.0
                prevActiveSnapshot = s
                wasBypassed = false
                smoothStereoWidth = s.stereoWidth
                smoothMidGain = s.midGain
                smoothPreamp = s.preampLinear
            }
        }

        let effSnap: DspParameterSnapshot
        let targetMix: Double
        if s.isBypassed {
            guard wetMix > 0.0, let prev = prevActiveSnapshot else {
                wetMix = 0.0
                prevActiveSnapshot = nil
                wasBypassed = true
                applyBypassPeakGuard(abl, frameCount: frameCount)
                return
            }
            effSnap = prev
            targetMix = 0.0
        } else {
            effSnap = s
            prevActiveSnapshot = s
            targetMix = 1.0
            if wasBypassed || abs(laConfiguredRate - safeSr) > 1.0 {
                if wasBypassed {
                    leftChain.reset()
                    rightChain.reset()
                    smoothStereoWidth = s.stereoWidth
                    smoothMidGain = s.midGain
                    smoothPreamp = s.preampLinear
                    wetMix = 0.0
                    wasBypassed = false
                    // Bypass -> Active：前 5ms 保持干声直通并在后台填满前瞻延迟线，消除静音跌坑与阶跃咔嗒声
                    resetLookaheadLimiter(sampleRate: safeSr, prefilled: false)
                } else {
                    resetLookaheadLimiter(sampleRate: safeSr, prefilled: wetMix >= 0.999999)
                }
            }
        }

        if isNonInterleaved && abl.count >= 2 && channelCount >= 2 {
            guard let lRaw = abl[0].mData, let rRaw = abl[1].mData else { return }
            let lPtr = lRaw.assumingMemoryBound(to: Float.self)
            let rPtr = rRaw.assumingMemoryBound(to: Float.self)

            for i in 0..<frameCount {
                let (outL, outR) = processStereoFrame(
                    rawL: lPtr[i],
                    rawR: rPtr[i],
                    effSnap: effSnap,
                    targetMix: targetMix,
                    rampStep: rampStep,
                    paramRampCoeff: paramRampCoeff,
                    attackAlpha: attackAlpha,
                    releaseFastAlpha: releaseFastAlpha,
                    releaseSlowAlpha: releaseSlowAlpha
                )
                lPtr[i] = outL
                rPtr[i] = outR
            }
        } else if !isNonInterleaved && abl.count >= 1 && channelCount >= 2 {
            guard let dataRaw = abl[0].mData else { return }
            let ptr = dataRaw.assumingMemoryBound(to: Float.self)
            let stride = channelCount

            for i in 0..<frameCount {
                let idxL = i * stride
                let idxR = idxL + 1
                let (outL, outR) = processStereoFrame(
                    rawL: ptr[idxL],
                    rawR: ptr[idxR],
                    effSnap: effSnap,
                    targetMix: targetMix,
                    rampStep: rampStep,
                    paramRampCoeff: paramRampCoeff,
                    attackAlpha: attackAlpha,
                    releaseFastAlpha: releaseFastAlpha,
                    releaseSlowAlpha: releaseSlowAlpha
                )
                ptr[idxL] = outL
                ptr[idxR] = outR
            }
        } else if abl.count >= 1 {
            // 单声道处理路径
            guard let dataRaw = abl[0].mData else { return }
            let ptr = dataRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<frameCount {
                smoothPreamp += (effSnap.preampLinear - smoothPreamp) * paramRampCoeff
                let raw = ptr[i]
                let dry = raw.isFinite ? Double(raw) : 0.0
                let eq = applyFilterChain(dry, chain: &leftChain, s: effSnap) * smoothPreamp
                let safeEq = eq.isFinite ? eq : 0.0
                let tp = estimateTruePeakL(safeEq)
                let windowPeak = pushLookaheadPeak(tp)
                let delayed = laDelayL[laWritePos]
                laDelayL[laWritePos] = safeEq
                laDelayR[laWritePos] = 0.0
                laWritePos += 1
                if laWritePos >= laLength { laWritePos = 0 }
                laSampleIndex += 1
                let gain = updateSmoothLimiterGain(
                    windowPeak: windowPeak,
                    attackAlpha: attackAlpha,
                    releaseFastAlpha: releaseFastAlpha,
                    releaseSlowAlpha: releaseSlowAlpha
                )
                let limitedWet = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, delayed * gain))
                if laFilledFrames < laLength {
                    laFilledFrames += 1
                    ptr[i] = softClipBypassDouble(dry)
                } else {
                    wetMix = stepWetMix(wetMix, target: targetMix, step: rampStep)
                    if wetMix <= 0.000001 {
                        ptr[i] = softClipBypassDouble(dry)
                    } else {
                        let out = max(-Self.limiterHardSafety, min(Self.limiterHardSafety, blendDryWetRaw(dry, wet: limitedWet, wetMix: wetMix)))
                        ptr[i] = Float(out)
                    }
                }
            }
        }

        leftChain.flushDenormals()
        rightChain.flushDenormals()

        if s.isBypassed && wetMix <= 0.0 {
            wetMix = 0.0
            prevActiveSnapshot = nil
            resetLookaheadLimiter(sampleRate: safeSr)
            leftChain.reset()
            rightChain.reset()
            wasBypassed = true
        }
    }
}

// MARK: - MTAudioProcessingTap C 桥接回调

/// 直接绑定 C ABI，兼容 Xcode 15/16 (Unmanaged out-param) 与 Xcode 27+ (CM_RETURNS_RETAINED_PARAMETER) SDK 签名差异
@_silgen_name("MTAudioProcessingTapCreate")
private func mellowCreateAudioProcessingTap(
    _ allocator: CFAllocator?,
    _ callbacks: UnsafePointer<MTAudioProcessingTapCallbacks>,
    _ flags: MTAudioProcessingTapCreationFlags,
    _ tapOut: UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>
) -> OSStatus

private let mellowTapInitCallback: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let mellowTapFinalizeCallback: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<TapDspContext>.fromOpaque(storage).release()
}

private let mellowTapPrepareCallback: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
    let ctx = Unmanaged<TapDspContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let fmt = processingFormat.pointee
    ctx.sampleRate = fmt.mSampleRate > 100.0 ? fmt.mSampleRate : 44100.0
    ctx.channelCount = Int(fmt.mChannelsPerFrame)
    let isFloat = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    let isLittleEndian = (fmt.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0
    ctx.isFloat32 = isFloat && fmt.mBitsPerChannel == 32 && isLittleEndian
    ctx.isNonInterleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    ctx.hub.updateSampleRate(ctx.sampleRate)
    ctx.resetStates()
}

private let mellowTapUnprepareCallback: MTAudioProcessingTapUnprepareCallback = { tap in
    let ctx = Unmanaged<TapDspContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    ctx.resetStates()
}

private let mellowTapProcessCallback: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
    var sourceFrames: CMItemCount = 0
    let status = MTAudioProcessingTapGetSourceAudio(
        tap,
        numberFrames,
        bufferListInOut,
        flagsOut,
        nil,
        &sourceFrames
    )
    numberFramesOut.pointee = sourceFrames
    guard status == noErr, sourceFrames > 0 else { return }

    let ctx = Unmanaged<TapDspContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    if (flags & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream)) != 0 {
        ctx.resetStates()
    }
    ctx.processAudioBufferList(bufferListInOut, frameCount: Int(sourceFrames))
}

// MARK: - Apple 原生实时 DSP 音频与灵动岛 / Now Playing 引擎

final class MellowAppleAudioEngine: NSObject {
    static let shared = MellowAppleAudioEngine()

    private static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

    private let dspHub = DspParameterHub()
    private let artworkCache = NSCache<NSString, MPMediaItemArtwork>()
    private var defaultAppArtwork: MPMediaItemArtwork?

    private var channel: FlutterMethodChannel?
    private weak var fallbackSmtcChannel: FlutterMethodChannel?

    private var player: AVPlayer?
    private var currentAsset: AVURLAsset?
    private var currentItem: AVPlayerItem?
    private var timeObserver: Any?
    private var itemStatusObserver: NSKeyValueObservation?
    private var playerControlObserver: NSKeyValueObservation?
    private var playSessionToken: UInt64 = 0

    private var currentVolume: Float = 0.85
    private var isPrepared: Bool = false
    private var wantToPlay: Bool = false
    private var wasPlayingBeforeInterruption: Bool = false
    private var pendingSeekMs: Int64?
    private var remoteCommandsRegistered: Bool = false
    private var audioSessionObserversRegistered: Bool = false
    #if os(macOS)
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var dataSourceListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedBuiltInDeviceId: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    #endif

    // Now Playing 元数据缓存
    private var npTrackId: String = ""
    private var npTitle: String = ""
    private var npArtist: String = ""
    private var npAlbum: String = ""
    private var npCoverUrl: String = ""
    private var npDurationMs: Int64 = 0
    private var npPositionMs: Int64 = 0
    private var npIsPlaying: Bool = false
    private var npArtwork: MPMediaItemArtwork?
    private var npCurrentLyric: String = ""
    private var npNextLyric: String = ""
    private var lockscreenLyricEnabled: Bool = false
    private var isAppleAudioActive: Bool = false

    var onPlayingStateChanged: ((Bool) -> Void)?

    var isPictureInPictureSupported: Bool {
        #if os(iOS)
        return AVPictureInPictureController.isPictureInPictureSupported()
        #else
        return false
        #endif
    }

    private override init() {
        super.init()
        artworkCache.countLimit = 20
        setupAudioSessionIfNeeded()
        setupMacRouteListenersIfNeeded()
        refreshDspOutputRoute()
        setupRemoteCommandsOnce()
    }

    func register(with messenger: FlutterBinaryMessenger) {
        let ch = FlutterMethodChannel(
            name: "com.kline.mellow_music/apple_audio",
            binaryMessenger: messenger
        )
        self.channel = ch
        ch.setMethodCallHandler { [weak self] call, result in
            self?.handleMethodCall(call, result: result)
        }
    }

    func attachFallbackSmtcChannel(_ smtcChannel: FlutterMethodChannel?) {
        self.fallbackSmtcChannel = smtcChannel
    }

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]

        switch call.method {
        case "isAvailable":
            result(true)

        case "play":
            guard let urlStr = args?["url"] as? String, !urlStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                result(FlutterError(code: "INVALID_ARGS", message: "url cannot be empty", details: nil))
                return
            }
            var customHeaders: [String: String]? = nil
            if let rawHeaders = args?["headers"] as? [String: Any] {
                var cleaned: [String: String] = [:]
                for (k, v) in rawHeaders {
                    let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedKey.isEmpty { continue }
                    if let s = v as? String {
                        cleaned[trimmedKey] = s
                    } else if !(v is NSNull) {
                        cleaned[trimmedKey] = "\(v)"
                    }
                }
                if !cleaned.isEmpty {
                    customHeaders = cleaned
                }
            }
            isAppleAudioActive = true
            play(urlString: urlStr, headers: customHeaders)
            result(true)

        case "pause":
            wasPlayingBeforeInterruption = false
            pause()
            result(true)

        case "resume":
            resume()
            result(true)

        case "stop":
            stop()
            result(true)

        case "seek":
            let posMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
            seek(positionMs: posMs)
            result(true)

        case "setVolume":
            let vol = (args?["volume"] as? NSNumber)?.doubleValue ?? 1.0
            setVolume(vol)
            result(true)

        case "applyAudioEffects":
            let enabled = (args?["enabled"] as? Bool) ?? true
            let rawGains = args?["bandGainsDb"] as? [NSNumber] ?? []
            let gains = rawGains.map { $0.doubleValue }
            let bassBoost = (args?["bassBoost"] as? NSNumber)?.doubleValue ?? 0.0
            let spatializer = (args?["spatializer"] as? NSNumber)?.doubleValue ?? 0.0
            dspHub.update(enabled: enabled, gains: gains, bassBoost: bassBoost, spatializer: spatializer)
            result(true)

        case "updateNowPlaying":
            let trackId = args?["trackId"] as? String ?? ""
            let title = args?["title"] as? String ?? ""
            let artist = args?["artist"] as? String ?? ""
            let album = args?["album"] as? String ?? ""
            let coverUrl = args?["coverUrl"] as? String ?? ""
            let durationMs = (args?["durationMs"] as? NSNumber)?.int64Value ?? 0
            let positionMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
            let isPlaying = (args?["isPlaying"] as? Bool) ?? false
            updateNowPlaying(
                trackId: trackId,
                title: title,
                artist: artist,
                album: album,
                coverUrl: coverUrl,
                durationMs: durationMs,
                positionMs: positionMs,
                isPlaying: isPlaying
            )
            result(true)

        case "updateLyricLine":
            let lyric = (args?["lyric"] as? String) ?? (args?["currentLine"] as? String) ?? ""
            let nextLyric = (args?["nextLyric"] as? String) ?? ""
            let lockscreenEnabled = (args?["lockscreenEnabled"] as? Bool) ?? (args?["enabled"] as? Bool)
            updateLyricLine(lyric: lyric, nextLyric: nextLyric, lockscreenEnabled: lockscreenEnabled)
            result(true)

        case "setLockscreenLyricEnabled":
            let enabled = (args?["enabled"] as? Bool) ?? false
            setLockscreenLyricEnabled(enabled)
            result(true)

        case "clearNowPlaying":
            clearNowPlaying()
            result(true)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 播放与音频管线构建

    func play(urlString: String, headers: [String: String]? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mediaUrl = resolveMediaURL(trimmed) else {
            wantToPlay = false
            wasPlayingBeforeInterruption = false
            emitPlaybackError(code: "INVALID_URL", message: "无效音频地址: \(trimmed)")
            return
        }

        if mediaUrl.isFileURL && !FileManager.default.fileExists(atPath: mediaUrl.path) {
            wantToPlay = false
            wasPlayingBeforeInterruption = false
            emitPlaybackError(code: "FILE_NOT_FOUND", message: "本地音频文件不存在: \(mediaUrl.path)")
            return
        }

        playSessionToken &+= 1
        let sessionToken = playSessionToken
        isPrepared = false
        pendingSeekMs = nil
        wantToPlay = true
        wasPlayingBeforeInterruption = false

        // 取消前一次尚未完成加载的异步资源，避免旧请求回调串音或占用网络
        currentAsset?.cancelLoading()
        currentAsset = nil
        cleanupPlayerObservers()
        player?.pause()

        var assetOptions: [String: Any] = [:]
        if !mediaUrl.isFileURL {
            var mergedHeaders: [String: String] = ["User-Agent": Self.desktopUserAgent]
            let host = mediaUrl.host?.lowercased() ?? ""
            if host.contains("music.126.net") || host.contains("163.com") {
                mergedHeaders["Referer"] = "https://music.163.com/"
            }
            if let customHeaders = headers, !customHeaders.isEmpty {
                for (k, v) in customHeaders {
                    let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                    if key.isEmpty { continue }
                    if let dupKey = mergedHeaders.keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                        mergedHeaders.removeValue(forKey: dupKey)
                    }
                    mergedHeaders[key] = v
                }
            }
            assetOptions["AVURLAssetHTTPHeaderFieldsKey"] = mergedHeaders
        }

        let asset = AVURLAsset(url: mediaUrl, options: assetOptions)
        currentAsset = asset
        asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.playSessionToken == sessionToken else { return }
                self.startPlayerWithAsset(asset, sessionToken: sessionToken)
            }
        }
    }

    private func startPlayerWithAsset(_ asset: AVURLAsset, sessionToken: UInt64) {
        guard playSessionToken == sessionToken, asset === currentAsset else { return }

        let item = AVPlayerItem(asset: asset)
        if let audioMix = buildDspAudioMix(for: asset) {
            item.audioMix = audioMix
        }

        let avPlayer: AVPlayer
        if let existing = player {
            existing.replaceCurrentItem(with: item)
            avPlayer = existing
        } else {
            avPlayer = AVPlayer(playerItem: item)
            player = avPlayer
        }

        currentItem = item
        avPlayer.volume = currentVolume
        avPlayer.automaticallyWaitsToMinimizeStalling = true

        attachObservers(to: avPlayer, item: item, sessionToken: sessionToken)
        // 仅当用户仍期望播放时才激活 AVAudioSession 并起播，彻底防止加载期暂停后的“幽灵自启”
        if wantToPlay {
            activateAudioSession()
            avPlayer.play()
        } else {
            avPlayer.pause()
            npIsPlaying = false
            refreshNowPlayingInfoDictionary()
        }
    }

    private func buildDspAudioMix(for asset: AVAsset) -> AVAudioMix? {
        var error: NSError?
        let status = asset.statusOfValue(forKey: "tracks", error: &error)
        guard status == .loaded else { return nil }

        let audioTracks = asset.tracks(withMediaType: .audio)
        guard let audioTrack = audioTracks.first else { return nil }

        let context = TapDspContext(hub: dspHub)
        let retainedPtr = Unmanaged.passRetained(context).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retainedPtr,
            init: mellowTapInitCallback,
            finalize: mellowTapFinalizeCallback,
            prepare: mellowTapPrepareCallback,
            unprepare: mellowTapUnprepareCallback,
            process: mellowTapProcessCallback
        )

        var tapUnmanaged: Unmanaged<MTAudioProcessingTap>?
        let err = mellowCreateAudioProcessingTap(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects,
            &tapUnmanaged
        )
        guard err == noErr, let createdTap = tapUnmanaged?.takeRetainedValue() else {
            // 如果创建失败，释放未由 finalize 接管的 context 引用
            Unmanaged<TapDspContext>.fromOpaque(retainedPtr).release()
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: audioTrack)
        params.audioTapProcessor = createdTap

        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }

    private func attachObservers(to avPlayer: AVPlayer, item: AVPlayerItem, sessionToken: UInt64) {
        itemStatusObserver = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.playSessionToken == sessionToken else { return }
                switch observedItem.status {
                case .readyToPlay:
                    self.isPrepared = true
                    let durSec = CMTimeGetSeconds(observedItem.duration)
                    if durSec.isFinite && durSec > 0 {
                        let durMs = Int64((durSec * 1000.0).rounded())
                        self.npDurationMs = durMs
                        self.channel?.invokeMethod("onDurationChanged", arguments: ["durationMs": durMs])
                    }
                    if let targetSeek = self.pendingSeekMs {
                        self.pendingSeekMs = nil
                        self.seek(positionMs: targetSeek)
                    }
                case .failed:
                    self.isPrepared = false
                    let msg = observedItem.error?.localizedDescription ?? "音频加载失败"
                    self.emitPlayingChanged(false)
                    self.emitPlaybackError(code: "PLAYER_ITEM_FAILED", message: msg)
                default:
                    break
                }
            }
        }

        playerControlObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self, self.playSessionToken == sessionToken else { return }
                switch p.timeControlStatus {
                case .playing:
                    if !self.wantToPlay {
                        p.pause()
                        self.npIsPlaying = false
                        self.emitPlayingChanged(false)
                        self.refreshNowPlayingInfoDictionary()
                        return
                    }
                    self.npIsPlaying = true
                    self.emitPlayingChanged(true)
                    self.refreshNowPlayingInfoDictionary()
                case .paused:
                    self.npIsPlaying = false
                    self.emitPlayingChanged(false)
                    self.refreshNowPlayingInfoDictionary()
                default:
                    break
                }
            }
        }

        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, self.playSessionToken == sessionToken else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite && sec >= 0 else { return }
            let posMs = Int64((sec * 1000.0).rounded())
            self.npPositionMs = posMs
            if avPlayer.timeControlStatus == .playing {
                self.channel?.invokeMethod("onPositionChanged", arguments: ["positionMs": posMs])
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleItemDidPlayToEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleItemFailedToPlay(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item
        )
    }

    @objc private func handleItemDidPlayToEnd(_ notification: Notification) {
        let item = notification.object as? AVPlayerItem
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let item = item, item === self.currentItem else { return }
            self.npIsPlaying = false
            self.emitPlayingChanged(false)
            self.channel?.invokeMethod("onPlayerComplete", arguments: nil)
        }
    }

    @objc private func handleItemFailedToPlay(_ notification: Notification) {
        let item = notification.object as? AVPlayerItem
        let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let item = item, item === self.currentItem else { return }
            self.npIsPlaying = false
            self.emitPlayingChanged(false)
            self.emitPlaybackError(code: "PLAY_TO_END_FAILED", message: err?.localizedDescription ?? "音频流中断")
        }
    }

    func pause() {
        wantToPlay = false
        player?.pause()
        npIsPlaying = false
        emitPlayingChanged(false)
        refreshNowPlayingInfoDictionary()
    }

    func resume() {
        wantToPlay = true
        if player?.currentItem != nil {
            activateAudioSession()
            player?.play()
            npIsPlaying = true
            emitPlayingChanged(true)
            refreshNowPlayingInfoDictionary()
        }
    }

    func stop() {
        playSessionToken &+= 1
        wantToPlay = false
        wasPlayingBeforeInterruption = false
        isPrepared = false
        pendingSeekMs = nil
        currentAsset?.cancelLoading()
        currentAsset = nil
        cleanupPlayerObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        currentItem = nil
        npIsPlaying = false
        emitPlayingChanged(false)
        clearNowPlaying()
    }

    func seek(positionMs: Int64) {
        let clampedMs = max(0, positionMs)
        npPositionMs = clampedMs
        guard isPrepared, let p = player else {
            pendingSeekMs = clampedMs
            return
        }
        let target = CMTime(value: clampedMs, timescale: 1000)
        p.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.channel?.invokeMethod("onPositionChanged", arguments: ["positionMs": clampedMs])
                self.refreshNowPlayingInfoDictionary()
            }
        }
    }

    func setVolume(_ volume: Double) {
        let clamped = Float(max(0.0, min(1.0, volume)))
        currentVolume = clamped
        player?.volume = clamped
    }

    // MARK: - 系统灵动岛 (iOS Dynamic Island) & macOS 控制中心 (Now Playing)

    func updateNowPlaying(
        trackId: String = "",
        title: String,
        artist: String,
        album: String,
        coverUrl: String,
        durationMs: Int64,
        positionMs: Int64,
        isPlaying: Bool? = nil
    ) {
        let normalizedTrackId = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNewTrack = !normalizedTrackId.isEmpty && normalizedTrackId != npTrackId
        if !normalizedTrackId.isEmpty {
            npTrackId = normalizedTrackId
        }
        if isNewTrack {
            npCurrentLyric = ""
            npNextLyric = ""
        }
        let coverChanged = coverUrl != npCoverUrl
        npTitle = title
        npArtist = artist
        npAlbum = album
        if durationMs > 0 {
            npDurationMs = durationMs
        } else if isNewTrack {
            npDurationMs = 0
        }
        if positionMs >= 0 { npPositionMs = positionMs }
        if let playing = isPlaying {
            npIsPlaying = playing
        }

        if coverChanged {
            npCoverUrl = coverUrl
            npArtwork = nil
            if !coverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let cached = artworkCache.object(forKey: coverUrl as NSString) {
                    npArtwork = cached
                } else {
                    fetchArtworkAsync(coverUrl: coverUrl)
                }
            }
        }

        if npIsPlaying {
            activateAudioSession()
        }
        onPlayingStateChanged?(npIsPlaying)
        refreshNowPlayingInfoDictionary()
    }

    func updateTimelineOnly(positionMs: Int64, durationMs: Int64) {
        if positionMs >= 0 { npPositionMs = positionMs }
        if durationMs > 0 { npDurationMs = durationMs }
        refreshNowPlayingInfoDictionary()
    }

    func updatePlaybackStateOnly(isPlaying: Bool) {
        npIsPlaying = isPlaying
        onPlayingStateChanged?(isPlaying)
        refreshNowPlayingInfoDictionary()
    }

    func setLockscreenLyricEnabled(_ enabled: Bool) {
        guard lockscreenLyricEnabled != enabled else { return }
        lockscreenLyricEnabled = enabled
        #if os(iOS)
        guard isBluetoothOrCarAudioRoute() else { return }
        #endif
        refreshNowPlayingInfoDictionary()
    }

    func updateLyricLine(lyric: String, nextLyric: String = "", lockscreenEnabled: Bool? = nil) {
        let cleanLyric = lyric.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNext = nextLyric.trimmingCharacters(in: .whitespacesAndNewlines)
        let prevEnabled = lockscreenLyricEnabled
        if let explicitEnabled = lockscreenEnabled {
            lockscreenLyricEnabled = explicitEnabled
        }
        if npCurrentLyric == cleanLyric && npNextLyric == cleanNext && prevEnabled == lockscreenLyricEnabled {
            return
        }
        npCurrentLyric = cleanLyric
        npNextLyric = cleanNext
        #if os(iOS)
        guard isBluetoothOrCarAudioRoute() else { return }
        #endif
        refreshNowPlayingInfoDictionary()
    }

    func clearNowPlaying() {
        npIsPlaying = false
        npTrackId = ""
        npTitle = ""
        npArtist = ""
        npAlbum = ""
        npCoverUrl = ""
        npDurationMs = 0
        npPositionMs = 0
        npArtwork = nil
        npCurrentLyric = ""
        npNextLyric = ""
        onPlayingStateChanged?(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    private func isBluetoothOrCarAudioRoute() -> Bool {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        for output in outputs {
            switch output.portType {
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio:
                return true
            default:
                break
            }
        }
        return false
        #else
        return false
        #endif
    }

    private func resolveDefaultArtwork() -> MPMediaItemArtwork? {
        if let cached = defaultAppArtwork {
            return cached
        }
        var iconImage: PlatformImage? = nil
        #if os(iOS)
        if let iconsDict = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primaryIcon = iconsDict["CFBundlePrimaryIcon"] as? [String: Any] {
            if let iconFiles = primaryIcon["CFBundleIconFiles"] as? [String] {
                for name in iconFiles.reversed() {
                    if let img = UIImage(named: name) {
                        iconImage = img
                        break
                    }
                }
            }
            if iconImage == nil, let iconName = primaryIcon["CFBundleIconName"] as? String {
                iconImage = UIImage(named: iconName)
            }
        }
        if iconImage == nil {
            iconImage = UIImage(named: "AppIcon")
        }
        #elseif os(macOS)
        let appIcon: NSImage? = NSApplication.shared.applicationIconImage
        if let img = appIcon, img.size.width > 0 && img.size.height > 0 {
            iconImage = img
        } else if let named = NSImage(named: NSImage.applicationIconName) {
            iconImage = named
        } else {
            let bundleIcon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
            if bundleIcon.size.width > 0 && bundleIcon.size.height > 0 {
                iconImage = bundleIcon
            }
        }
        #endif
        guard let image = iconImage, image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        defaultAppArtwork = artwork
        return artwork
    }

    private func refreshNowPlayingInfoDictionary() {
        guard !npTitle.isEmpty || !npArtist.isEmpty else { return }
        #if os(iOS)
        let allowLyricInTitle = isBluetoothOrCarAudioRoute()
        #else
        let allowLyricInTitle = true
        #endif
        let showLyricInNowPlaying = lockscreenLyricEnabled && !npCurrentLyric.isEmpty && allowLyricInTitle
        let displayTitle: String
        let displayArtist: String
        if showLyricInNowPlaying {
            displayTitle = npCurrentLyric
            if !npTitle.isEmpty && !npArtist.isEmpty {
                displayArtist = "\(npTitle) - \(npArtist)"
            } else if !npTitle.isEmpty {
                displayArtist = npTitle
            } else {
                displayArtist = npArtist
            }
        } else {
            displayTitle = npTitle
            displayArtist = npArtist
        }

        var info: [String: Any] = [
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPMediaItemPropertyTitle: displayTitle,
            MPMediaItemPropertyArtist: displayArtist,
            MPMediaItemPropertyAlbumTitle: npAlbum,
            MPMediaItemPropertyPlaybackDuration: Double(max(0, npDurationMs)) / 1000.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(max(0, npPositionMs)) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: npIsPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artwork = npArtwork ?? resolveDefaultArtwork() {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = npIsPlaying ? .playing : .paused
        #endif
    }

    private func fetchArtworkAsync(coverUrl: String) {
        guard let url = resolveMediaURL(coverUrl) else { return }

        let finishWithImage: (PlatformImage?) -> Void = { [weak self] img in
            guard let self = self, let image = img else { return }
            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.artworkCache.setObject(artwork, forKey: coverUrl as NSString)
            DispatchQueue.main.async {
                if self.npCoverUrl == coverUrl {
                    self.npArtwork = artwork
                    self.refreshNowPlayingInfoDictionary()
                }
            }
        }

        if url.isFileURL {
            DispatchQueue.global(qos: .utility).async {
                let image = PlatformImage(contentsOfFile: url.path)
                finishWithImage(image)
            }
            return
        }

        var request = URLRequest(url: url, timeoutInterval: 8.0)
        request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data = data, !data.isEmpty, let image = PlatformImage(data: data) else { return }
            finishWithImage(image)
        }.resume()
    }

    // MARK: - MPRemoteCommandCenter 锁屏 / 灵动岛 / 耳机远程指令

    private func setupRemoteCommandsOnce() {
        guard !remoteCommandsRegistered else { return }
        remoteCommandsRegistered = true

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        center.playCommand.addTarget { [weak self] _ in
            self?.dispatchMediaButton("play")
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.dispatchMediaButton("pause")
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.dispatchMediaButton("togglePlay")
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.dispatchMediaButton("next")
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.dispatchMediaButton("previous")
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let ms = Int64((posEvent.positionTime * 1000.0).rounded())
            self?.dispatchRemoteSeek(ms)
            return .success
        }
    }

    private func dispatchMediaButton(_ action: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isAppleAudioActive, let ch = self.channel {
                ch.invokeMethod("onMediaButton", arguments: ["action": action])
            } else if let smtc = self.fallbackSmtcChannel {
                smtc.invokeMethod("onButtonPressed", arguments: ["button": action.lowercased()])
            } else {
                self.channel?.invokeMethod("onMediaButton", arguments: ["action": action])
            }
        }
    }

    private func dispatchRemoteSeek(_ positionMs: Int64) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isAppleAudioActive {
                self.seek(positionMs: positionMs)
                self.channel?.invokeMethod("onSeekTo", arguments: ["positionMs": positionMs])
            } else if let smtc = self.fallbackSmtcChannel {
                smtc.invokeMethod("onSeekRequested", arguments: ["positionMs": positionMs])
            } else {
                self.channel?.invokeMethod("onSeekTo", arguments: ["positionMs": positionMs])
            }
        }
    }

    // MARK: - iOS AVAudioSession 后台保活与耳机拔出/来电中断处理

    private func setupAudioSessionIfNeeded() {
        #if os(iOS)
        // 仅注册系统音频会话状态监听，禁止在冷启动 init 阶段强占 AVAudioSession.setActive(true)
        guard !audioSessionObserversRegistered else { return }
        audioSessionObserversRegistered = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
        #endif
    }

    private func activateAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {}
        #endif
        refreshDspOutputRoute()
    }

    private func setupMacRouteListenersIfNeeded() {
        #if os(macOS)
        guard defaultOutputListenerBlock == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshDspOutputRoute()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            defaultOutputListenerBlock = block
        }
        #endif
    }

    #if os(macOS)
    private func syncMacBuiltInDataSourceListener() {
        let deviceId = getDefaultMacOutputDeviceId()
        let isBuiltIn = deviceId != kAudioObjectUnknown &&
            getMacDeviceTransportType(deviceId) == kAudioDeviceTransportTypeBuiltIn
        let targetDeviceId = isBuiltIn ? deviceId : AudioObjectID(kAudioObjectUnknown)
        guard targetDeviceId != observedBuiltInDeviceId else { return }

        if observedBuiltInDeviceId != kAudioObjectUnknown, let oldBlock = dataSourceListenerBlock {
            var oldAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                observedBuiltInDeviceId,
                &oldAddr,
                DispatchQueue.main,
                oldBlock
            )
            dataSourceListenerBlock = nil
        }
        observedBuiltInDeviceId = AudioObjectID(kAudioObjectUnknown)

        guard targetDeviceId != kAudioObjectUnknown else { return }
        var newAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshDspOutputRoute()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            targetDeviceId,
            &newAddr,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            dataSourceListenerBlock = block
            observedBuiltInDeviceId = targetDeviceId
        }
    }

    private func teardownMacRouteListeners() {
        if let block = defaultOutputListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                block
            )
            defaultOutputListenerBlock = nil
        }
        if observedBuiltInDeviceId != kAudioObjectUnknown, let block = dataSourceListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                observedBuiltInDeviceId,
                &address,
                DispatchQueue.main,
                block
            )
            dataSourceListenerBlock = nil
            observedBuiltInDeviceId = AudioObjectID(kAudioObjectUnknown)
        }
    }
    #endif

    private func refreshDspOutputRoute() {
        #if os(iOS)
        dspHub.updateSpeakerOutput(isCurrentAppleRouteBuiltInSpeaker())
        #elseif os(macOS)
        if Thread.isMainThread {
            syncMacBuiltInDataSourceListener()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.syncMacBuiltInDataSourceListener()
            }
        }
        dspHub.updateSpeakerOutput(isCurrentMacOutputBuiltInSpeaker())
        #else
        dspHub.updateSpeakerOutput(false)
        #endif
    }

    #if os(iOS)
    @objc private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case .began:
                let wasPlaying = self.npIsPlaying || self.wantToPlay || (self.player?.timeControlStatus == .playing)
                self.wasPlayingBeforeInterruption = wasPlaying
                if wasPlaying {
                    self.pause()
                    self.dispatchMediaButton("pause")
                }
            case .ended:
                let shouldResume = self.wasPlayingBeforeInterruption
                self.wasPlayingBeforeInterruption = false
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                if shouldResume && options.contains(.shouldResume) {
                    self.resume()
                    self.dispatchMediaButton("play")
                }
            @unknown default:
                break
            }
        }
    }

    @objc private func handleAudioSessionRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if reason == .oldDeviceUnavailable {
                if self.npIsPlaying || self.wantToPlay || (self.player?.timeControlStatus == .playing) {
                    self.wasPlayingBeforeInterruption = false
                    self.pause()
                    self.dispatchMediaButton("pause")
                }
            }
            self.refreshDspOutputRoute()
            self.refreshNowPlayingInfoDictionary()
        }
    }
    #endif

    // MARK: - 辅助工具

    private func resolveMediaURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        if trimmed.hasPrefix("file://") {
            return URL(string: trimmed)
        }
        return URL(fileURLWithPath: trimmed)
    }

    private func cleanupPlayerObservers() {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        playerControlObserver?.invalidate()
        playerControlObserver = nil
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let item = currentItem {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: item)
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: item)
        }
    }

    private func emitPlayingChanged(_ isPlaying: Bool) {
        onPlayingStateChanged?(isPlaying)
        channel?.invokeMethod("onPlayingChanged", arguments: ["isPlaying": isPlaying])
    }

    private func emitPlaybackError(code: String, message: String) {
        channel?.invokeMethod("onPlaybackError", arguments: ["code": code, "message": message])
    }

    deinit {
        #if os(macOS)
        teardownMacRouteListeners()
        #endif
        cleanupPlayerObservers()
        NotificationCenter.default.removeObserver(self)
    }
}
