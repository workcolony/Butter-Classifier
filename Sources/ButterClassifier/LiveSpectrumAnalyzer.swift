import Foundation
import Accelerate
import AVFoundation
import Observation
import SwiftUI

/// SSP OVER-style live meters from stereo PCM taps.
/// Mirrors `serendipity-ssp/core/Spectrum.{h,cpp}` (FFT 256 → 128 bins, Blackman, gated Need*)
/// and the `drawLive*` painters in `SerendipityEditor.cpp`.
@MainActor
@Observable
final class LiveSpectrumAnalyzer {
    static let shared = LiveSpectrumAnalyzer()

    // MARK: - Overlay

    /// SSP live OVER set. Raw values are persisted in `@AppStorage("liveWaveformOverlay")`.
    enum Overlay: String, CaseIterable, Identifiable {
        case none
        case wigg
        case rta
        case oct
        case fall
        case vuH
        case vuV
        case phas
        case wide
        case bal
        case splt
        case pers
        case env
        case crest
        case beat
        /// Soft full-pane wash when an onset crosses the playhead (UI-driven; no FFT).
        case flash

        var id: String { rawValue }

        var label: String {
            switch self {
            case .none: return "None"
            case .wigg: return "WIGG"
            case .rta: return "RTA"
            case .oct: return "OCT"
            case .fall: return "FALL"
            case .vuH: return "VUH"
            case .vuV: return "VUV"
            case .phas: return "PHAS"
            case .wide: return "WIDE"
            case .bal: return "BAL"
            case .splt: return "SPLT"
            case .pers: return "PERS"
            case .env: return "ENV"
            case .crest: return "CRST"
            case .beat: return "BEAT"
            case .flash: return "FLASH"
            }
        }

        var shortLabel: String { label }

        /// Every overlay except `.none`, in picker order — for keyboard / button cycling.
        static var cycle: [Overlay] { allCases.filter { $0 != .none } }

        /// Maps persisted legacy raw values ("vu", "phase") onto the SSP set.
        /// Unknown values fall back to `.none`.
        static func migrated(_ raw: String) -> Overlay {
            if let current = Overlay(rawValue: raw) { return current }
            switch raw {
            case "vu": return .vuH
            case "phase": return .phas
            default: return .none
            }
        }

        /// False for `.none` and UI-only overlays (FLASH) that don't need the stereo tap analyzer.
        var needsWork: Bool {
            switch self {
            case .none, .flash: return false
            default: return true
            }
        }

        /// `Spectrum::needsFromOverlay` (before implied dependencies are resolved).
        var need: Need {
            switch self {
            case .none, .flash: return []
            case .wigg, .rta, .oct: return .fft
            case .fall: return [.fft, .fall]
            case .vuH, .vuV: return .peak
            case .phas: return [.corr, .goni]
            case .wide: return .width
            case .bal: return [.peak, .bal]
            case .splt: return .goni
            case .pers: return [.goni, .pers]
            case .env: return [.peak, .env]
            case .crest: return [.peak, .rms]
            case .beat: return [.fft, .beat]
            }
        }
    }

    /// Bitmask mirroring `Spectrum::Need` — only requested work runs in `ingest`.
    struct Need: OptionSet {
        let rawValue: UInt16
        static let peak = Need(rawValue: 1 << 0)
        static let rms = Need(rawValue: 1 << 1)
        static let corr = Need(rawValue: 1 << 2)
        static let width = Need(rawValue: 1 << 3)
        static let bal = Need(rawValue: 1 << 4)
        static let goni = Need(rawValue: 1 << 5)
        static let pers = Need(rawValue: 1 << 6)
        static let env = Need(rawValue: 1 << 7)
        static let fft = Need(rawValue: 1 << 8)
        static let beat = Need(rawValue: 1 << 9)
        static let fall = Need(rawValue: 1 << 10)

        /// Adds the implied dependencies from `Spectrum::analyze`.
        var resolved: Need {
            var n = self
            if n.contains(.pers) { n.insert(.goni) }
            if !n.isDisjoint(with: [.env, .bal, .rms]) { n.insert(.peak) }
            if !n.isDisjoint(with: [.fall, .beat]) { n.insert(.fft) }
            return n
        }
    }

    // MARK: - Snapshot

    struct Snapshot: Equatable {
        var levelL: Float = 0
        var levelR: Float = 0
        var corr: Float = 0
        var bins: [Float] = Array(repeating: 0, count: 128)
        var goniL: [Float] = Array(repeating: 0, count: 64)
        var goniR: [Float] = Array(repeating: 0, count: 64)
        /// Column-major `[col * 24 + row]`, col 0 = oldest, row 0 = lowest band.
        var fall: [Float] = Array(repeating: 0, count: 64 * 24)
        /// Index 0 = oldest.
        var envHist: [Float] = Array(repeating: 0, count: 96)
        /// Mid/side trail coordinates in −1…+1, index 0 = oldest.
        var persX: [Float] = Array(repeating: 0, count: 96)
        var persY: [Float] = Array(repeating: 0, count: 96)
        var rms01: Float = 0
        var crest01: Float = 0
        var width01: Float = 0
        var bal01: Float = 0
        var beat01: Float = 0
        var active = false

        /// Peak of the stereo peak meters (0…1).
        var level: Float { max(levelL, levelR) }
    }

    // MARK: - Constants

    nonisolated static let fftSize = 256
    nonisolated static let binCount = 128
    nonisolated static let goniCount = 64
    nonisolated static let fallCols = 64
    nonisolated static let fallRows = 24
    nonisolated static let envCount = 96
    nonisolated static let persCount = 96

    nonisolated private static let minDB: Float = -100
    nonisolated private static let maxDB: Float = -30
    /// RTA bin ballistics (Spectrum.h kAttack / kRelease).
    nonisolated private static let attack: Float = 0.88
    nonisolated private static let release: Float = 0.42
    nonisolated private static let peakMinDB: Float = -48
    nonisolated private static let peakMaxDB: Float = 0
    /// SNAPPINESS peak ballistics (plan), snappier than Spectrum.h 0.55 / 0.12.
    nonisolated private static let peakAtk: Float = 0.75
    nonisolated private static let peakRel: Float = 0.28
    nonisolated private static let rmsAtk: Float = 0.35
    nonisolated private static let rmsRel: Float = 0.08
    nonisolated private static let corrSmooth: Float = 0.25
    nonisolated private static let widthSmooth: Float = 0.20
    nonisolated private static let beatDecay: Float = 0.82
    nonisolated private static let beatFluxThreshold: Float = 0.045
    nonisolated private static let crestRangeDB: Float = 18

    private(set) var snapshot = Snapshot()

    // MARK: - Internal state (not observed)

    @ObservationIgnored private var window: [Float] = []
    @ObservationIgnored private var lin: [Float] = Array(repeating: 0, count: 128)
    @ObservationIgnored private var out: [Float] = Array(repeating: 0, count: 128)
    @ObservationIgnored private var prevOut: [Float] = Array(repeating: 0, count: 128)
    @ObservationIgnored private var goniL: [Float] = Array(repeating: 0, count: 64)
    @ObservationIgnored private var goniR: [Float] = Array(repeating: 0, count: 64)
    @ObservationIgnored private var fall: [Float] = Array(repeating: 0, count: 64 * 24)
    @ObservationIgnored private var envHist: [Float] = Array(repeating: 0, count: 96)
    @ObservationIgnored private var persX: [Float] = Array(repeating: 0, count: 96)
    @ObservationIgnored private var persY: [Float] = Array(repeating: 0, count: 96)

    @ObservationIgnored private var envL: Float = 0
    @ObservationIgnored private var envR: Float = 0
    @ObservationIgnored private var rmsLin: Float = 0
    @ObservationIgnored private var levelL: Float = 0
    @ObservationIgnored private var levelR: Float = 0
    @ObservationIgnored private var rms01: Float = 0
    @ObservationIgnored private var crest01: Float = 0
    @ObservationIgnored private var width01: Float = 0
    @ObservationIgnored private var bal01: Float = 0
    @ObservationIgnored private var beat01: Float = 0
    @ObservationIgnored private var corr: Float = 0

    @ObservationIgnored private var lastOverlay: Overlay = .none

    /// Volume-scaled L/R scratch (reused between taps).
    @ObservationIgnored private var scratchL: [Float] = []
    @ObservationIgnored private var scratchR: [Float] = []
    @ObservationIgnored private var fftFrame: [Float] = Array(repeating: 0, count: 256)
    @ObservationIgnored private var fftReal: [Float] = Array(repeating: 0, count: 128)
    @ObservationIgnored private var fftImag: [Float] = Array(repeating: 0, count: 128)

    /// Process-lifetime FFT setup (shared singleton never deinits in practice).
    @ObservationIgnored private var fftSetup: OpaquePointer?

    private init() {
        window = (0..<Self.fftSize).map { i in
            let x = Float(i) / Float(Self.fftSize - 1)
            // Blackman
            return 0.42 - 0.5 * cos(2 * Float.pi * x) + 0.08 * cos(4 * Float.pi * x)
        }
        let log2n = vDSP_Length(log2(Double(Self.fftSize)))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }

    // MARK: - Public API

    func needs(for overlay: Overlay) -> Bool {
        overlay.needsWork
    }

    func ingest(buffer: AVAudioPCMBuffer, overlay: Overlay, volume: Float) {
        guard overlay.needsWork else {
            idle()
            return
        }
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }

        if overlay != lastOverlay {
            // Switching meters: drop stale histories from the previous one.
            resetState()
            lastOverlay = overlay
        }

        // Copy into volume-scaled scratch (handles interleaved + planar, mono → dual mono).
        if scratchL.count < frames {
            scratchL = Array(repeating: 0, count: frames)
            scratchR = Array(repeating: 0, count: frames)
        }
        let interleaved = buffer.format.isInterleaved
        let stride = interleaved ? channelCount : 1
        let leftPtr = channels[0]
        let rightPtr: UnsafeMutablePointer<Float>
        let rightOffset: Int
        if channelCount > 1 {
            rightPtr = interleaved ? channels[0] : channels[1]
            rightOffset = interleaved ? 1 : 0
        } else {
            rightPtr = channels[0]
            rightOffset = 0
        }
        for i in 0..<frames {
            scratchL[i] = leftPtr[i * stride] * volume
            scratchR[i] = rightPtr[i * stride + rightOffset] * volume
        }

        let need = overlay.need.resolved
        scratchL.withUnsafeBufferPointer { l in
            scratchR.withUnsafeBufferPointer { r in
                analyze(left: l, right: r, frames: frames, need: need)
            }
        }
        publish()
    }

    /// Called while nothing is feeding the tap (paused / stopped): relax meters toward zero.
    func decay(overlay: Overlay) {
        guard overlay.needsWork else {
            idle()
            return
        }
        envL *= 0.82
        envR *= 0.82
        rmsLin *= 0.82
        levelL = peakToUnit(envL)
        levelR = peakToUnit(envR)
        rms01 = peakToUnit(rmsLin)
        crest01 *= 0.9
        corr *= 0.9
        width01 *= 0.9
        bal01 *= 0.9
        beat01 *= Self.beatDecay

        for i in 0..<Self.binCount {
            lin[i] *= 0.85
            out[i] *= 0.85
            prevOut[i] *= 0.85
        }
        for i in 0..<Self.goniCount {
            goniL[i] *= 0.82
            goniR[i] *= 0.82
        }
        for i in 0..<fall.count { fall[i] *= 0.9 }
        for i in 0..<Self.envCount { envHist[i] *= 0.9 }
        for i in 0..<Self.persCount {
            persX[i] *= 0.9
            persY[i] *= 0.9
        }

        let binMax = out.max() ?? 0
        if envL < 0.000_05, envR < 0.000_05, rmsLin < 0.000_05, binMax < 0.004, beat01 < 0.01 {
            idle()
            return
        }
        publish()
    }

    /// Clears all meters and histories and marks the snapshot inactive.
    func idle() {
        resetState()
        lastOverlay = .none
        snapshot = Snapshot()
    }

    // MARK: - Analysis (Spectrum::analyze)

    private func resetState() {
        envL = 0
        envR = 0
        rmsLin = 0
        levelL = 0
        levelR = 0
        rms01 = 0
        crest01 = 0
        width01 = 0
        bal01 = 0
        beat01 = 0
        corr = 0
        lin = Array(repeating: 0, count: 128)
        out = Array(repeating: 0, count: 128)
        prevOut = Array(repeating: 0, count: 128)
        goniL = Array(repeating: 0, count: 64)
        goniR = Array(repeating: 0, count: 64)
        fall = Array(repeating: 0, count: 64 * 24)
        envHist = Array(repeating: 0, count: 96)
        persX = Array(repeating: 0, count: 96)
        persY = Array(repeating: 0, count: 96)
    }

    private func publish() {
        snapshot = Snapshot(
            levelL: levelL,
            levelR: levelR,
            corr: corr,
            bins: out,
            goniL: goniL,
            goniR: goniR,
            fall: fall,
            envHist: envHist,
            persX: persX,
            persY: persY,
            rms01: rms01,
            crest01: crest01,
            width01: width01,
            bal01: bal01,
            beat01: beat01,
            active: true
        )
    }

    private func analyze(
        left L: UnsafeBufferPointer<Float>,
        right R: UnsafeBufferPointer<Float>,
        frames n: Int,
        need: Need
    ) {
        guard n > 0, !need.isEmpty else { return }

        let wantPeak = need.contains(.peak)
        let wantRms = need.contains(.rms)
        let wantCorr = need.contains(.corr)
        let wantWidth = need.contains(.width)
        let wantBal = need.contains(.bal)
        let wantGoni = need.contains(.goni)
        let wantPers = need.contains(.pers)
        let wantEnv = need.contains(.env)
        let wantFft = need.contains(.fft)
        let wantBeat = need.contains(.beat)
        let wantFall = need.contains(.fall)

        // --- time-domain pass (only scan what we need) ---
        if wantPeak || wantRms || wantCorr || wantWidth || wantBal || wantGoni {
            var peakL: Float = 0
            var peakR: Float = 0
            var sumL = 0.0, sumR = 0.0, sumLL = 0.0, sumRR = 0.0, sumLR = 0.0
            var sumSq = 0.0, eMid = 0.0, eSide = 0.0
            let scanPeak = wantPeak || wantRms || wantBal

            for i in 0..<n {
                let l = L[i]
                let r = R[i]
                if scanPeak {
                    peakL = max(peakL, abs(l))
                    peakR = max(peakR, abs(r))
                }
                if wantRms {
                    sumSq += 0.5 * (Double(l) * Double(l) + Double(r) * Double(r))
                }
                if wantCorr {
                    sumL += Double(l)
                    sumR += Double(r)
                    sumLL += Double(l) * Double(l)
                    sumRR += Double(r) * Double(r)
                    sumLR += Double(l) * Double(r)
                }
                if wantWidth {
                    let mid = 0.5 * (Double(l) + Double(r))
                    let side = 0.5 * (Double(l) - Double(r))
                    eMid += mid * mid
                    eSide += side * side
                }
            }

            if wantPeak {
                envL += (peakL >= envL ? Self.peakAtk : Self.peakRel) * (peakL - envL)
                envR += (peakR >= envR ? Self.peakAtk : Self.peakRel) * (peakR - envR)
                levelL = peakToUnit(envL)
                levelR = peakToUnit(envR)
            }
            if wantBal {
                let sum = levelL + levelR
                bal01 = sum > 1e-4 ? (levelR - levelL) / sum : 0
            }
            if wantRms {
                let blockRms = Float(sqrt(sumSq / Double(n)))
                rmsLin += (blockRms >= rmsLin ? Self.rmsAtk : Self.rmsRel) * (blockRms - rmsLin)
                rms01 = peakToUnit(rmsLin)
                let peakMono = max(envL, envR)
                let crestDb = 20 * log10(max(peakMono, 1e-12) / max(rmsLin, 1e-12))
                crest01 = min(1, max(0, crestDb / Self.crestRangeDB))
            }
            if wantWidth {
                let widthRaw = Float(eSide / max(eMid + eSide, 1e-12))
                width01 += Self.widthSmooth * (widthRaw - width01)
            }
            if wantCorr {
                var blockCorr: Float = 1
                let invN = 1.0 / Double(n)
                let meanL = sumL * invN
                let meanR = sumR * invN
                let varL = sumLL * invN - meanL * meanL
                let varR = sumRR * invN - meanR * meanR
                let cov = sumLR * invN - meanL * meanR
                if varL > 1e-12 && varR > 1e-12 {
                    blockCorr = Float(cov / sqrt(varL * varR))
                    blockCorr = min(1, max(-1, blockCorr))
                }
                corr += Self.corrSmooth * (blockCorr - corr)
            }
            if wantGoni {
                let takeG = min(n, Self.goniCount)
                let startG = n - takeG
                let step = max(1, takeG / Self.goniCount)
                var gi = 0
                var i = startG
                while i < n && gi < Self.goniCount {
                    goniL[gi] = L[i]
                    goniR[gi] = R[i]
                    gi += 1
                    i += step
                }
                while gi < Self.goniCount {
                    goniL[gi] = 0
                    goniR[gi] = 0
                    gi += 1
                }
                if wantPers {
                    persX.removeFirst(4)
                    persY.removeFirst(4)
                    for k in 0..<4 {
                        let idx = k * (Self.goniCount - 1) / 3
                        let l = goniL[idx], r = goniR[idx]
                        persX.append(min(1, max(-1, (l - r) * 0.5)))
                        persY.append(min(1, max(-1, (l + r) * 0.5)))
                    }
                }
            }
            if wantEnv {
                envHist.removeFirst()
                envHist.append(max(levelL, levelR))
            }
        }

        // --- FFT path (WIGG / RTA / OCT / FALL / BEAT) ---
        guard wantFft else { return }
        analyzeFFT(left: L, right: R, frames: n, wantBeat: wantBeat, wantFall: wantFall)
    }

    private func analyzeFFT(
        left L: UnsafeBufferPointer<Float>,
        right R: UnsafeBufferPointer<Float>,
        frames n: Int,
        wantBeat: Bool,
        wantFall: Bool
    ) {
        guard let fftSetup else { return }
        let take = min(n, Self.fftSize)
        let start = n - take
        for i in 0..<take {
            fftFrame[i] = 0.5 * (L[start + i] + R[start + i]) * window[i]
        }
        for i in take..<Self.fftSize { fftFrame[i] = 0 }

        let log2n = vDSP_Length(log2(Double(Self.fftSize)))
        let half = Self.fftSize / 2
        // vDSP real forward FFT is scaled by 2 relative to a plain DFT.
        let inv = 0.5 / Float(Self.fftSize)
        let dbRange = Self.maxDB - Self.minDB
        var flux: Float = 0

        fftReal.withUnsafeMutableBufferPointer { realBuf in
            fftImag.withUnsafeMutableBufferPointer { imagBuf in
                fftFrame.withUnsafeMutableBufferPointer { frameBuf in
                    frameBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                        var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                    }
                }
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                // Packed: real[0]=DC, imag[0]=Nyquist — use the first binCount bins.
                for i in 0..<Self.binCount {
                    let sample: Float
                    if i == 0 {
                        sample = abs(realBuf[0]) * inv
                    } else {
                        let r = realBuf[i]
                        let im = imagBuf[i]
                        sample = sqrt(r * r + im * im) * inv
                    }
                    let prev = lin[i]
                    lin[i] = prev + (sample >= prev ? Self.attack : Self.release) * (sample - prev)
                    let db = 20 * log10(max(lin[i], 1e-12))
                    out[i] = min(1, max(0, (db - Self.minDB) / dbRange))
                    if wantBeat {
                        let d = out[i] - prevOut[i]
                        if d > 0 { flux += d }
                        prevOut[i] = out[i]
                    }
                }
            }
        }

        if wantBeat {
            let fluxN = flux / Float(Self.binCount)
            if fluxN > Self.beatFluxThreshold {
                beat01 = min(1, beat01 + fluxN * 6)
            } else {
                beat01 *= Self.beatDecay
            }
        }

        if wantFall {
            fall.removeFirst(Self.fallRows)
            for r in 0..<Self.fallRows {
                let b0 = r * Self.binCount / Self.fallRows
                let b1 = (r + 1) * Self.binCount / Self.fallRows
                var peak: Float = 0
                for b in b0..<b1 { peak = max(peak, out[b]) }
                fall.append(peak)
            }
        }
    }

    private func peakToUnit(_ peakLin: Float) -> Float {
        let db = 20 * log10(max(peakLin, 1e-12))
        let u = (db - Self.peakMinDB) / (Self.peakMaxDB - Self.peakMinDB)
        return min(1, max(0, u))
    }
}

// MARK: - Palette (SerendipityEditor.cpp colors, BGRA → RGB)

private struct LiveRGB: Sendable {
    let r: Double
    let g: Double
    let b: Double

    init(_ r: Int, _ g: Int, _ b: Int) {
        self.r = Double(r) / 255
        self.g = Double(g) / 255
        self.b = Double(b) / 255
    }

    private init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    var color: Color { Color(red: r, green: g, blue: b) }

    static func lerp(_ a: LiveRGB, _ b: LiveRGB, _ t: Float) -> LiveRGB {
        let u = Double(min(1, max(0, t)))
        return LiveRGB(
            r: a.r + (b.r - a.r) * u,
            g: a.g + (b.g - a.g) * u,
            b: a.b + (b.b - a.b) * u
        )
    }
}

private enum LivePalette {
    /// kLoop — green.
    static let loop = LiveRGB(0x3D, 0xFF, 0x88)
    /// kOnset — amber.
    static let onset = LiveRGB(0xFF, 0xB0, 0x00)
    /// kDim — mid grey.
    static let dim = LiveRGB(0x66, 0x66, 0x66)
    /// kHead — white.
    static let head = LiveRGB(0xFF, 0xFF, 0xFF)
    static let red = LiveRGB(0xE0, 0x40, 0x40)
    static let cyan = LiveRGB(0x40, 0xC0, 0xD0)
    static let purple = LiveRGB(0xB0, 0x40, 0xC0)
    static let redMagenta = LiveRGB(0xE0, 0x50, 0x60)
    static let track = LiveRGB(0x1C, 0x22, 0x28)
}

// MARK: - Canvas

/// Draws SSP-style live overlays on top of the BASE waveform (all `drawLive*` modes).
struct LiveWaveformOverlayCanvas: View {
    let overlay: LiveSpectrumAnalyzer.Overlay
    let snapshot: LiveSpectrumAnalyzer.Snapshot
    let sizeHint: CGSize

    var body: some View {
        Canvas { ctx, size in
            drawOverlay(ctx: ctx, size: size)
        }
        .frame(width: sizeHint.width, height: sizeHint.height)
    }

    private func drawOverlay(ctx: GraphicsContext, size: CGSize) {
        guard overlay != .none, size.width > 8, size.height > 8 else { return }
        let s = snapshot
        switch overlay {
        case .none:
            break
        case .wigg:
            drawWiggle(ctx: ctx, size: size, bins: s.bins)
        case .rta:
            drawRta(ctx: ctx, size: size, bins: s.bins)
        case .oct:
            drawOct(ctx: ctx, size: size, bins: s.bins)
        case .fall:
            drawFall(ctx: ctx, size: size, fall: s.fall)
        case .vuH:
            drawVuH(ctx: ctx, size: size, levelL: s.levelL, levelR: s.levelR)
        case .vuV:
            drawVuV(ctx: ctx, size: size, levelL: s.levelL, levelR: s.levelR)
        case .phas:
            drawPhase(ctx: ctx, size: size, corr: s.corr, goniL: s.goniL, goniR: s.goniR)
        case .wide:
            drawWide(ctx: ctx, size: size, width: s.width01)
        case .bal:
            drawBal(ctx: ctx, size: size, bal: s.bal01)
        case .splt:
            drawSplit(ctx: ctx, size: size, goniL: s.goniL, goniR: s.goniR)
        case .pers:
            drawPers(ctx: ctx, size: size, px: s.persX, py: s.persY)
        case .env:
            drawEnv(ctx: ctx, size: size, env: s.envHist)
        case .crest:
            drawCrest(ctx: ctx, size: size, crest: s.crest01, peak: s.level, rms: s.rms01)
        case .beat:
            drawBeat(ctx: ctx, size: size, beat: s.beat01)
        case .flash:
            // Drawn in WaveformView from onset times (soft wash), not from the live snapshot.
            break
        }
    }

    // MARK: Helpers

    private func clamp01(_ v: Float) -> Float { min(1, max(0, v)) }

    /// `Canvas::blendRect` equivalent — translucent fill.
    private func blend(
        _ ctx: GraphicsContext,
        x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
        _ rgb: LiveRGB,
        _ amount: Float
    ) {
        guard w > 0, h > 0 else { return }
        ctx.fill(
            Path(CGRect(x: x, y: y, width: w, height: h)),
            with: .color(rgb.color.opacity(Double(min(1, max(0, amount)))))
        )
    }

    /// Peak-meter color on the −48…0 dBFS unit scale (≥ −1 dBFS red, ≥ −6 dBFS amber).
    private func vuMeterColor(_ level: Float) -> LiveRGB {
        let l = clamp01(level)
        if l >= 0.979 { return LivePalette.red }
        if l >= 0.875 { return LivePalette.onset }
        return LivePalette.loop
    }

    /// Hue sweep low → high (red → amber → cyan → purple) so OCT ≠ green RTA.
    private func octBandColor(_ tIn: Float) -> LiveRGB {
        let t = clamp01(tIn)
        if t < 0.33 {
            return LiveRGB.lerp(LivePalette.red, LivePalette.onset, t / 0.33)
        }
        if t < 0.66 {
            return LiveRGB.lerp(LivePalette.onset, LivePalette.cyan, (t - 0.33) / 0.33)
        }
        return LiveRGB.lerp(LivePalette.cyan, LivePalette.purple, (t - 0.66) / 0.34)
    }

    // MARK: WIGG

    private func drawWiggle(ctx: GraphicsContext, size: CGSize, bins: [Float]) {
        let n = LiveSpectrumAnalyzer.binCount
        guard bins.count >= n else { return }
        let cy = size.height / 2
        let pad: CGFloat = 4
        let denom = sqrt(Float(n - 1))
        var prevY = cy
        for i in 0..<n {
            let u = CGFloat(sqrt(Float(i)) / denom)
            let x = pad + u * (size.width - 2 * pad)
            var y = cy - CGFloat(bins[i] - 0.5) * size.height * 0.77
            y = min(max(y, 2), size.height - 2)
            if i == 0 { prevY = y }
            blend(ctx, x: x, y: min(prevY, y), w: 2, h: abs(y - prevY) + 2, LivePalette.loop, 1)
            prevY = y
        }
    }

    // MARK: RTA

    private func drawRta(ctx: GraphicsContext, size: CGSize, bins: [Float]) {
        let n = LiveSpectrumAnalyzer.binCount
        guard bins.count >= n else { return }
        let bars = min(48, max(8, Int(size.width / 4)))
        let barW = size.width / CGFloat(bars)
        for i in 0..<bars {
            let b0 = i * n / bars
            let b1 = min(n, max(b0 + 1, (i + 1) * n / bars))
            var peak: Float = 0
            for j in b0..<b1 { peak = max(peak, bins[j]) }
            let bh = max(2, CGFloat(peak) * size.height * 0.92)
            // Stronger blend near the tip so peaks still read over BASE.
            let amt = 0.45 + 0.35 * peak
            blend(
                ctx,
                x: CGFloat(i) * barW, y: size.height - bh, w: max(1, barW - 1), h: bh,
                LiveRGB.lerp(LivePalette.dim, LivePalette.loop, 0.25 + 0.75 * peak),
                amt
            )
        }
    }

    // MARK: OCT

    private func drawOct(ctx: GraphicsContext, size: CGSize, bins: [Float]) {
        let n = LiveSpectrumAnalyzer.binCount
        guard bins.count >= n else { return }
        let bands = 16
        let barW = size.width / CGFloat(bands)
        for i in 0..<bands {
            // Geometric bin ranges across 1..binCount-1 (skip DC).
            let t0 = Float(i) / Float(bands)
            let t1 = Float(i + 1) / Float(bands)
            let e0 = pow(2, t0 * 7)
            let e1 = pow(2, t1 * 7)
            let b0 = min(n - 1, max(1, Int(e0)))
            let b1 = min(n, max(b0 + 1, Int(e1)))
            var peak: Float = 0
            for b in b0..<b1 { peak = max(peak, bins[b]) }
            let bh = max(2, CGFloat(peak) * size.height * 0.92)
            blend(
                ctx,
                x: CGFloat(i) * barW, y: size.height - bh, w: max(2, barW - 1), h: bh,
                octBandColor(Float(i) / Float(bands - 1)),
                0.48 + 0.35 * peak
            )
        }
    }

    // MARK: FALL

    /// Scrolling spectrogram — time →, freq ↑, heat color.
    private func drawFall(ctx: GraphicsContext, size: CGSize, fall: [Float]) {
        let cols = LiveSpectrumAnalyzer.fallCols
        let rows = LiveSpectrumAnalyzer.fallRows
        guard fall.count >= cols * rows else { return }
        let cellW = size.width / CGFloat(cols)
        let cellH = size.height / CGFloat(rows)
        for c in 0..<cols {
            let x0 = (CGFloat(c) * cellW).rounded(.down)
            let x1 = (CGFloat(c + 1) * cellW).rounded(.down)
            for r in 0..<rows {
                let v = fall[c * rows + r]
                if v < 0.04 { continue }
                let col = LiveRGB.lerp(
                    octBandColor(Float(r) / Float(rows - 1)),
                    LivePalette.head,
                    v * 0.35
                )
                // Row 0 = lowest band, drawn at the bottom.
                let yTop = (size.height - CGFloat(r + 1) * cellH).rounded(.down)
                let yBot = (size.height - CGFloat(r) * cellH).rounded(.down)
                blend(
                    ctx,
                    x: x0, y: yTop, w: max(1, x1 - x0), h: max(1, yBot - yTop),
                    col,
                    0.25 + 0.55 * v
                )
            }
        }
    }

    // MARK: VUH / VUV

    /// Stereo horizontal L/R overlay — two translucent bars in the lower scope.
    private func drawVuH(ctx: GraphicsContext, size: CGSize, levelL: Float, levelR: Float) {
        let l = clamp01(levelL)
        let r = clamp01(levelR)
        let stripH = max(4, size.height / 14)
        let gap: CGFloat = 2
        let yR = size.height - stripH - 2
        let yL = yR - stripH - gap
        let maxW = size.width - 4
        let amt: Float = 0.62
        blend(ctx, x: 2, y: yL, w: max(1, CGFloat(l) * maxW), h: stripH, vuMeterColor(l), amt)
        blend(ctx, x: 2, y: yR, w: max(1, CGFloat(r) * maxW), h: stripH, vuMeterColor(r), amt)
    }

    /// Stereo vertical L/R overlay — two translucent bars on the right edge.
    private func drawVuV(ctx: GraphicsContext, size: CGSize, levelL: Float, levelR: Float) {
        let l = clamp01(levelL)
        let r = clamp01(levelR)
        let barW = max(5, size.width / 28)
        let gap: CGFloat = 2
        let xR = size.width - barW - 2
        let xL = xR - barW - gap
        let maxH = size.height - 6
        let amt: Float = 0.62
        let hL = max(1, CGFloat(l) * maxH)
        let hR = max(1, CGFloat(r) * maxH)
        blend(ctx, x: xL, y: size.height - 2 - hL, w: barW, h: hL, vuMeterColor(l), amt)
        blend(ctx, x: xR, y: size.height - 2 - hR, w: barW, h: hR, vuMeterColor(r), amt)
    }

    // MARK: PHAS

    /// Correlation bar (−1…+1) + compact L/R Lissajous in the scope mid.
    private func drawPhase(
        ctx: GraphicsContext,
        size: CGSize,
        corr: Float,
        goniL: [Float],
        goniR: [Float]
    ) {
        let c = min(1, max(-1, corr))
        let barH = max(4, size.height / 16)
        let by = size.height - barH - 2
        let midX = size.width / 2
        // Track + center tick (subtle).
        blend(ctx, x: 2, y: by, w: size.width - 4, h: barH, LivePalette.track, 0.35)
        blend(ctx, x: midX, y: by, w: 1, h: barH, LivePalette.dim, 1)
        // Needle from center toward ±1.
        let needle = c >= 0 ? LivePalette.loop : LivePalette.redMagenta
        let halfW = size.width / 2 - 4
        if c >= 0 {
            blend(ctx, x: midX, y: by + 1, w: max(1, CGFloat(c) * halfW), h: barH - 2, needle, 0.70)
        } else {
            let w = max(1, CGFloat(-c) * halfW)
            blend(ctx, x: midX - w, y: by + 1, w: w, h: barH - 2, needle, 0.70)
        }

        // Goniometer: nearly full-scope Lissajous, traces only.
        let availH = size.height - barH - 4
        let side = min(size.width - 4, availH)
        let n = LiveSpectrumAnalyzer.goniCount
        guard side >= 24, goniL.count >= n, goniR.count >= n else { return }
        let gx = (size.width - side) / 2
        let gy = max(0, (availH - side) / 2)
        let cx = gx + side / 2
        let cy = gy + side / 2
        let scale = Float(side / 2 - 1)
        var prev = CGPoint(x: cx, y: cy)
        let stroke = LivePalette.loop.color.opacity(0.72)
        for i in 0..<n {
            // Classic mid/side goni: X = (L−R), Y = (L+R).
            let l = goniL[i], r = goniR[i]
            var px = cx + CGFloat((l - r) * 0.5 * scale)
            var py = cy - CGFloat((l + r) * 0.5 * scale)
            px = min(max(px, gx), gx + side - 1)
            py = min(max(py, gy), gy + side - 1)
            if i > 0 {
                var segment = Path()
                segment.move(to: prev)
                segment.addLine(to: CGPoint(x: px, y: py))
                ctx.stroke(segment, with: .color(stroke), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            prev = CGPoint(x: px, y: py)
        }
    }

    // MARK: WIDE

    /// Stereo width — fatness bar + mid/side hint.
    private func drawWide(ctx: GraphicsContext, size: CGSize, width: Float) {
        let w01 = clamp01(width)
        let barH = max(6, size.height / 10)
        let by = size.height - barH - 2
        blend(ctx, x: 2, y: by, w: size.width - 4, h: barH, LivePalette.track, 0.30)
        let col = LiveRGB.lerp(LivePalette.loop, LivePalette.onset, w01)
        blend(ctx, x: 2, y: by + 1, w: max(2, CGFloat(w01) * (size.width - 4)), h: barH - 2, col, 0.70)
        // Soft horizontal "spread" wedges growing with width.
        let midX = size.width / 2
        let spread = CGFloat(w01) * (size.width / 2 - 4)
        for s in 0..<3 {
            let a = 0.15 + 0.12 * Float(s)
            let inset = spread * CGFloat(s + 1) / 3
            blend(ctx, x: midX - inset, y: 4 + CGFloat(s) * 3, w: max(1, inset * 2), h: 2, col, a)
        }
    }

    // MARK: BAL

    /// L↔R balance needle (−1 left … +1 right).
    private func drawBal(ctx: GraphicsContext, size: CGSize, bal: Float) {
        let b = min(1, max(-1, bal))
        let barH = max(6, size.height / 10)
        let by = (size.height - barH) / 2
        let midX = size.width / 2
        blend(ctx, x: 2, y: by, w: size.width - 4, h: barH, LivePalette.track, 0.28)
        blend(ctx, x: midX, y: by, w: 1, h: barH, LivePalette.dim, 1)
        let halfW = size.width / 2 - 4
        if b >= 0 {
            blend(ctx, x: midX, y: by + 1, w: max(1, CGFloat(b) * halfW), h: barH - 2, LivePalette.onset, 0.72)
        } else {
            let w = max(1, CGFloat(-b) * halfW)
            blend(ctx, x: midX - w, y: by + 1, w: w, h: barH - 2, LivePalette.purple, 0.72)
        }
        let label = Font.system(size: 10, weight: .semibold, design: .monospaced)
        ctx.draw(
            Text("L").font(label).foregroundStyle(LivePalette.dim.color),
            at: CGPoint(x: 6, y: by - 14),
            anchor: .topLeading
        )
        ctx.draw(
            Text("R").font(label).foregroundStyle(LivePalette.dim.color),
            at: CGPoint(x: size.width - 6, y: by - 14),
            anchor: .topTrailing
        )
    }

    // MARK: SPLT

    /// Dual waveform: L top half, R bottom half.
    private func drawSplit(ctx: GraphicsContext, size: CGSize, goniL: [Float], goniR: [Float]) {
        let n = LiveSpectrumAnalyzer.goniCount
        guard goniL.count >= n, goniR.count >= n else { return }
        let midY = (size.height / 2).rounded(.down)
        blend(ctx, x: 0, y: midY, w: size.width, h: 1, LivePalette.dim, 0.35)

        let step = (size.width - 4) / CGFloat(n - 1)
        let colW = max(2, step)
        func stroke(_ samples: [Float], y0: CGFloat, y1: CGFloat, _ rgb: LiveRGB) {
            let cy = (y0 + y1) / 2
            let amp = (y1 - y0) * 0.45
            var prevY = cy
            for i in 0..<n {
                let x = 2 + CGFloat(i) * step
                var y = cy - CGFloat(samples[i]) * amp
                y = min(max(y, y0 + 1), y1 - 1)
                if i > 0 {
                    let ya = min(prevY, y)
                    let yb = max(prevY, y)
                    blend(ctx, x: x, y: ya, w: colW, h: max(2, yb - ya + 1), rgb, 0.70)
                }
                prevY = y
            }
        }
        stroke(goniL, y0: 2, y1: midY - 1, LivePalette.cyan)
        stroke(goniR, y0: midY + 1, y1: size.height - 2, LivePalette.onset)
    }

    // MARK: PERS

    /// Phosphor persistence — fading mid/side trail.
    private func drawPers(ctx: GraphicsContext, size: CGSize, px: [Float], py: [Float]) {
        let n = LiveSpectrumAnalyzer.persCount
        guard px.count >= n, py.count >= n else { return }
        let cx = size.width / 2
        let cy = size.height / 2
        let scale = CGFloat(min(size.width, size.height) / 2 - 2)
        // The SSP scope is tiny; scale the dots up on larger canvases so the trail still reads.
        let dotScale = max(1, min(size.width, size.height) / 120)
        for i in 0..<n {
            let age = Float(i) / Float(n - 1) // 0 old → 1 new
            var x = cx + CGFloat(px[i]) * scale
            var y = cy - CGFloat(py[i]) * scale
            x = min(max(x, 1), size.width - 2)
            y = min(max(y, 1), size.height - 2)
            let col = LiveRGB.lerp(LivePalette.dim, LivePalette.loop, 0.35 + 0.65 * age)
            let sz = (age > 0.85 ? 3.0 : (age > 0.5 ? 2.0 : 1.0)) * dotScale
            blend(ctx, x: x - sz / 2, y: y - sz / 2, w: sz, h: sz, col, 0.20 + 0.55 * age)
        }
    }

    // MARK: ENV

    /// Scrolling amplitude envelope.
    private func drawEnv(ctx: GraphicsContext, size: CGSize, env: [Float]) {
        let n = LiveSpectrumAnalyzer.envCount
        guard env.count >= n else { return }
        let step = (size.width - 4) / CGFloat(n - 1)
        let colW = max(2, step)
        var prevY = size.height - 2
        for i in 0..<n {
            let v = clamp01(env[i])
            let x = 2 + CGFloat(i) * step
            let y = size.height - 2 - CGFloat(v) * (size.height - 4)
            let col = vuMeterColor(v)
            if i > 0 {
                let ya = min(prevY, y)
                let yb = max(prevY, y)
                blend(ctx, x: x, y: ya, w: colW, h: max(2, yb - ya + 1), col, 0.65)
                // Fill under curve lightly.
                blend(ctx, x: x, y: y, w: colW, h: size.height - 2 - y, col, 0.22)
            }
            prevY = y
        }
    }

    // MARK: CRST

    /// Crest / punch meter — peak vs RMS.
    private func drawCrest(ctx: GraphicsContext, size: CGSize, crest: Float, peak: Float, rms: Float) {
        let crest = clamp01(crest)
        let peak = clamp01(peak)
        let rms = clamp01(rms)
        let barW = max(10, size.width / 16)
        let x = size.width - barW * 2 - 6
        // RMS (left, dimmer) + peak (right).
        let hRms = max(1, CGFloat(rms) * (size.height - 6))
        let hPk = max(1, CGFloat(peak) * (size.height - 6))
        blend(ctx, x: x, y: size.height - 2 - hRms, w: barW - 1, h: hRms, LivePalette.loop, 0.45)
        blend(ctx, x: x + barW + 1, y: size.height - 2 - hPk, w: barW - 1, h: hPk, vuMeterColor(peak), 0.70)
        // Punch strip along the bottom.
        let stripH = max(4, size.height / 14)
        let punch = LiveRGB.lerp(LivePalette.loop, LivePalette.red, crest)
        blend(
            ctx,
            x: 2, y: size.height - stripH - 1,
            w: max(2, CGFloat(crest) * (size.width - barW * 2 - 12)), h: stripH,
            punch,
            0.65
        )
    }

    // MARK: BEAT

    /// Beat / onset flash — expanding ring + wash.
    private func drawBeat(ctx: GraphicsContext, size: CGSize, beat: Float) {
        let b = clamp01(beat)
        guard b >= 0.02 else { return }
        blend(ctx, x: 0, y: 0, w: size.width, h: size.height, LivePalette.onset, 0.08 + 0.22 * b)
        let cx = size.width / 2
        let cy = size.height / 2
        let maxR = min(size.width, size.height) / 2 - 2
        let r = max(4, CGFloat(b) * maxR)
        let ring = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        ctx.stroke(
            ring,
            with: .color(LivePalette.onset.color.opacity(Double(0.35 + 0.45 * b))),
            lineWidth: 2
        )
    }
}
