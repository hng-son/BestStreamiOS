import AVFoundation
import Darwin
import Foundation
import os

/// Studio-Grade CoreAudio 48kHz Stereo IMA-ADPCM Player (Zero-Distortion Mastering Chain):
/// - `.playback` category: plays cleanly even when iPhone physical mute switch is ON.
/// - Clean Linear Pre-Gain + Smooth RMS Auto-Leveler + True 3ms Lookahead Brickwall Peak Limiter:
///   * Signals below -1.0 dBFS pass 100% LINEARLY (zero `tanhf` harmonic distortion -> original studio tone preserved!).
///   * Even when Pixel 3 volume is very low (4-8/25), sounds loud, full, and crystal clear on iPhone!
/// - Adaptive Jitter Buffer: tight 20ms on LAN, smooth 35ms on WAN/4G.
final class LowLatencyAudioEngine: NSObject {
    static let shared = LowLatencyAudioEngine()

    private static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8]
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
        73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449,
        494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272,
        2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493,
        10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    private let ringCap = 16384
    private let ringMask = 16383
    private let bufL: UnsafeMutablePointer<Float>
    private let bufR: UnsafeMutablePointer<Float>

    // 3ms Lookahead delay line (144 samples @ 48kHz) for transparent zero-distortion Brickwall Limiting
    private let laLen = 144
    private let laBufL: UnsafeMutablePointer<Float>
    private let laBufR: UnsafeMutablePointer<Float>
    private var laIdx: Int = 0
    private var limGain: Float = 1.0
    private var rmsSq: Float = 0.04

    private var rIdx: Int = 0
    private var wIdx: Int = 0
    private var primed: Bool = false
    private var isLanMode: Bool = true
    private var targetRms: Float = 0.34
    private var baseMakeup: Float = 2.0
    private var lock = os_unfair_lock_s()

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var enabled: Bool = false

    private override init() {
        bufL = .allocate(capacity: ringCap)
        bufR = .allocate(capacity: ringCap)
        bufL.initialize(repeating: 0, count: ringCap)
        bufR.initialize(repeating: 0, count: ringCap)

        laBufL = .allocate(capacity: laLen)
        laBufR = .allocate(capacity: laLen)
        laBufL.initialize(repeating: 0, count: laLen)
        laBufR.initialize(repeating: 0, count: laLen)
        super.init()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteOrConfigChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteOrConfigChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        bufL.deallocate()
        bufR.deallocate()
        laBufL.deallocate()
        laBufR.deallocate()
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        if type == .ended {
            resumeIfEnabled()
        }
    }

    @objc private func handleRouteOrConfigChange(_ notification: Notification) {
        resumeIfEnabled()
    }

    func resumeIfEnabled() {
        os_unfair_lock_lock(&lock)
        let isOn = enabled
        if isOn {
            resetDspLocked()
        }
        os_unfair_lock_unlock(&lock)

        guard isOn else { return }
        DispatchQueue.main.async { [weak self] in
            self?.restartEngineCleanly()
        }
    }

    private func resetDspLocked() {
        rIdx = 0
        wIdx = 0
        primed = false
        laIdx = 0
        limGain = 1.0
        rmsSq = 0.04
        memset(laBufL, 0, laLen * MemoryLayout<Float>.size)
        memset(laBufR, 0, laLen * MemoryLayout<Float>.size)
    }

    private func restartEngineCleanly() {
        os_unfair_lock_lock(&lock)
        let isOn = enabled
        os_unfair_lock_unlock(&lock)
        guard isOn else { return }
        if let eng = engine, !eng.isRunning {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setPreferredSampleRate(48000)
                try session.setPreferredIOBufferDuration(0.005)
                try session.setActive(true)
                try eng.start()
            } catch {
                engine?.stop()
                engine = nil
                sourceNode = nil
                startEngineIfNeeded()
            }
        } else if engine == nil {
            startEngineIfNeeded()
        }
    }

    func setLevel(_ level: AudioBoostLevel) {
        let on = (level != .off)
        os_unfair_lock_lock(&lock)
        let wasOn = enabled
        enabled = on
        switch level {
        case .off:
            targetRms = 0.0
            baseMakeup = 0.0
        case .medium:
            targetRms = 0.24
            baseMakeup = 1.25
        case .loud:
            targetRms = 0.36
            baseMakeup = 2.15
        case .max:
            targetRms = 0.48
            baseMakeup = 3.40
        }
        if !on || !wasOn {
            resetDspLocked()
        }
        os_unfair_lock_unlock(&lock)

        if on {
            startEngineIfNeeded()
        } else {
            stopEngine()
        }
    }

    func setLanMode(_ lan: Bool) {
        os_unfair_lock_lock(&lock)
        isLanMode = lan
        os_unfair_lock_unlock(&lock)
    }

    func resetTiming() {
        os_unfair_lock_lock(&lock)
        resetDspLocked()
        os_unfair_lock_unlock(&lock)
    }

    private func startEngineIfNeeded() {
        if let eng = engine, eng.isRunning { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {}

        let eng = engine ?? AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!

        if sourceNode == nil {
            let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
                guard let self = self else { return noErr }
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                let count = Int(frameCount)
                guard abl.count >= 2,
                      let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                      let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                    return noErr
                }

                os_unfair_lock_lock(&self.lock)
                let avail = self.wIdx - self.rIdx
                if !self.enabled || !self.primed || avail < count {
                    if avail == 0 { self.primed = false }
                    os_unfair_lock_unlock(&self.lock)
                    memset(outL, 0, count * MemoryLayout<Float>.size)
                    memset(outR, 0, count * MemoryLayout<Float>.size)
                    return noErr
                }

                var r = self.rIdx
                let mask = self.ringMask
                var li = self.laIdx
                let laN = self.laLen
                var gLim = self.limGain
                var rSq = self.rmsSq
                let tgtRms = self.targetRms
                let makeup = self.baseMakeup

                // Smooth RMS leveler (~200ms window) + 3ms Lookahead Brickwall Limiter (ceiling = -0.5 dBFS = 0.94)
                let rmsCoeff: Float = 0.00012
                let ceiling: Float = 0.94
                let atkLim: Float = 0.045   // smooth 3ms attack -> catches peak cleanly before it hits output!
                let relLim: Float = 0.00045 // transparent ~45ms release -> preserves original bass & timbre!

                for i in 0..<count {
                    let pos = r & mask
                    let rawL = self.bufL[pos]
                    let rawR = self.bufR[pos]
                    r += 1

                    let pSq = 0.5 * (rawL * rawL + rawR * rawR)
                    if pSq > 0.00001 {
                        rSq += rmsCoeff * (pSq - rSq)
                    }
                    let curRms = sqrtf(max(rSq, 0.0025))
                    // Gentle secondary auto-leveling (clamped 0.85x..3.2x) on top of Pixel 3's Studio Pre-AGC
                    let agcGain = min(3.2, max(0.85, tgtRms / curRms)) * (makeup * 0.65)
                    let inL = rawL * agcGain
                    let inR = rawR * agcGain

                    // Lookahead: inspect incoming peak 3ms ahead while outputting delayed sample linearly!
                    let delayedL = self.laBufL[li]
                    let delayedR = self.laBufR[li]
                    self.laBufL[li] = inL
                    self.laBufR[li] = inR
                    li += 1
                    if li >= laN { li = 0 }

                    let peak = max(max(abs(inL), abs(inR)), max(abs(delayedL), abs(delayedR)))
                    let targetLim: Float = peak > ceiling ? (ceiling / peak) : 1.0
                    if targetLim < gLim {
                        gLim += atkLim * (targetLim - gLim)
                    } else {
                        gLim += relLim * (targetLim - gLim)
                    }

                    // 100% linear multiplication (NO tanh harmonic distortion!) with hard safety clamp at +-0.98
                    var oL = delayedL * gLim
                    var oR = delayedR * gLim
                    if oL > 0.98 { oL = 0.98 } else if oL < -0.98 { oL = -0.98 }
                    if oR > 0.98 { oR = 0.98 } else if oR < -0.98 { oR = -0.98 }
                    outL[i] = oL
                    outR[i] = oR
                }

                self.rIdx = r
                self.laIdx = li
                self.limGain = gLim
                self.rmsSq = rSq
                os_unfair_lock_unlock(&self.lock)
                return noErr
            }
            eng.attach(node)
            eng.connect(node, to: eng.mainMixerNode, format: format)
            sourceNode = node
            engine = eng
        }

        do {
            try eng.start()
        } catch {}
    }

    private func stopEngine() {
        engine?.pause()
    }

    func feedAdpcmPacket(_ data: Data) {
        guard data.count >= 11 else { return }
        os_unfair_lock_lock(&lock)
        if !enabled {
            os_unfair_lock_unlock(&lock)
            return
        }

        let numSamples = 1 + (data.count - 10)
        let scale: Float = 1.0 / 32768.0
        var w = wIdx
        let mask = ringMask

        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            var predL = Int(Int16(bitPattern: UInt16(p[4]) | (UInt16(p[5]) << 8)))
            var idxL = min(88, Int(p[6]))
            var predR = Int(Int16(bitPattern: UInt16(p[7]) | (UInt16(p[8]) << 8)))
            var idxR = min(88, Int(p[9]))

            bufL[w & mask] = Float(predL) * scale
            bufR[w & mask] = Float(predR) * scale
            w += 1

            for i in 1..<numSamples {
                let packed = Int(p[9 + i])

                let nL = packed & 0x0F
                let stepL = Self.stepTable[idxL]
                var diffL = stepL >> 3
                if (nL & 4) != 0 { diffL += stepL }
                if (nL & 2) != 0 { diffL += stepL >> 1 }
                if (nL & 1) != 0 { diffL += stepL >> 2 }
                predL = (nL & 8) != 0 ? (predL - diffL) : (predL + diffL)
                if predL > 32767 { predL = 32767 } else if predL < -32768 { predL = -32768 }
                idxL += Self.indexTable[nL]
                if idxL < 0 { idxL = 0 } else if idxL > 88 { idxL = 88 }

                let nR = (packed >> 4) & 0x0F
                let stepR = Self.stepTable[idxR]
                var diffR = stepR >> 3
                if (nR & 4) != 0 { diffR += stepR }
                if (nR & 2) != 0 { diffR += stepR >> 1 }
                if (nR & 1) != 0 { diffR += stepR >> 2 }
                predR = (nR & 8) != 0 ? (predR - diffR) : (predR + diffR)
                if predR > 32767 { predR = 32767 } else if predR < -32768 { predR = -32768 }
                idxR += Self.indexTable[nR]
                if idxR < 0 { idxR = 0 } else if idxR > 88 { idxR = 88 }

                let pos = w & mask
                bufL[pos] = Float(predL) * scale
                bufR[pos] = Float(predR) * scale
                w += 1
            }
        }

        wIdx = w
        let primeSamples = isLanMode ? 960 : 1680
        let maxCapSamples = isLanMode ? 2400 : 4800
        if wIdx - rIdx > maxCapSamples {
            rIdx = wIdx - primeSamples
        }
        if !primed && (wIdx - rIdx) >= primeSamples {
            primed = true
        }
        os_unfair_lock_unlock(&lock)
    }
}
