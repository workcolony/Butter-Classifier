import Foundation

/// LUP-style waveform renderers (Phase 3).
enum WaveformMode: String, CaseIterable, Identifiable {
    case original
    case supersample
    case stereoOverlay
    case glass
    case timbre
    case chromagram
    case ribbonPitch
    case ribbonTimbre
    case bands
    case feat
    case spectrogram

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "Original"
        case .supersample: return "Supersample"
        case .stereoOverlay: return "Stereo"
        case .glass: return "Glass"
        case .timbre: return "Timbre"
        case .chromagram: return "Chroma"
        case .ribbonPitch: return "Ribbon Pitch"
        case .ribbonTimbre: return "Ribbon Timbre"
        case .bands: return "Bands"
        case .feat: return "Feat"
        case .spectrogram: return "Spectrogram"
        }
    }

    /// Compact segmented-control labels (avoids toolbar wrap thrash).
    var shortLabel: String {
        switch self {
        case .original: return "Orig"
        case .supersample: return "Super"
        case .stereoOverlay: return "L·R"
        case .glass: return "Glass"
        case .timbre: return "Timbre"
        case .chromagram: return "Chroma"
        case .ribbonPitch: return "Rib·P"
        case .ribbonTimbre: return "Rib·T"
        case .bands: return "Bands"
        case .feat: return "Feat"
        case .spectrogram: return "Spec"
        }
    }

    /// Maps legacy stored `"ribbon"` (with separate Pitch/Timbre toggle) to Ribbon Pitch.
    static func migrated(_ raw: String) -> WaveformMode {
        if raw == "ribbon" { return .ribbonPitch }
        return WaveformMode(rawValue: raw) ?? .original
    }

    var needsAnalysis: Bool {
        switch self {
        case .original, .supersample, .stereoOverlay, .spectrogram: return false
        case .glass, .timbre, .chromagram, .ribbonPitch, .ribbonTimbre, .bands, .feat: return true
        }
    }

    /// Tint series for Ribbon Pitch / Ribbon Timbre modes.
    var ribbonTint: GlassTintSource? {
        switch self {
        case .ribbonPitch: return .pitch
        case .ribbonTimbre: return .timbre
        default: return nil
        }
    }

    var needsStereoWaveform: Bool {
        self == .stereoOverlay
    }

    /// Mel spectrogram is computed on-demand from audio (Accelerate STFT), not from YAML.
    var needsSpectrogram: Bool {
        self == .spectrogram
    }

    /// Soft chroma wash: Pitch Glass uses harmonic chroma_smooth; Timbre Glass uses SSP-style band energy.
    var usesGlassTint: Bool {
        self == .glass || self == .timbre
    }

    var waveformBins: Int {
        switch self {
        case .original, .stereoOverlay: return WaveformLoader.displayBins
        case .supersample: return WaveformLoader.canonicalBins
        default: return WaveformLoader.displayBins
        }
    }

    /// Original = subsampled view; supersample = full canonical resolution.
    var usesCanonicalWaveform: Bool {
        self == .original || self == .supersample || self == .stereoOverlay
    }
}

/// Which HSL series tints Glass / Ribbon.
enum GlassTintSource: String, CaseIterable, Identifiable {
    case pitch
    case timbre

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pitch: return "Pitch"
        case .timbre: return "Timbre"
        }
    }
}

struct WaveformDrawStats: Equatable {
    var chromaMax: Double = 1
    var rmsMax: Double = 1
    var centroidMin: Double = 0
    var centroidMax: Double = 1
    var contrastMin: Double = 0
    var contrastMax: Double = 1
    var chromaSmoothIsFlat: Bool = true
}

/// Everything needed to draw any waveform mode for one sample.
struct WaveformRenderModel: Equatable {
    var duration: Double
    var waveform: WaveformData
    var stereo: StereoWaveformData
    var rms: [Double]
    var spectralCentroids: [Double]
    var spectralRolloff: [Double]
    var spectralFlatness: [Double]
    var spectralContrast: [Double]
    var zeroCrossingRate: [Double]
    /// One frame per analysis hop; each frame has 12 pitch-class values.
    var chroma: [[Double]]
    /// Harmonic Pitch Glass HSL (hue 0–360).
    var chromaSmooth: [(hue: Double, saturation: Double, lightness: Double)]
    /// SSP/lite Timbre Glass HSL (band energy → hue, RMS → lightness).
    var timbreSmooth: [(hue: Double, saturation: Double, lightness: Double)]
    var spectrogram: SpectrogramData
    var spectrogramFingerprint: UInt64 = 0
    var drawStats: WaveformDrawStats

    static let empty = WaveformRenderModel(
        duration: 0,
        waveform: .empty,
        stereo: .empty,
        rms: [],
        spectralCentroids: [],
        spectralRolloff: [],
        spectralFlatness: [],
        spectralContrast: [],
        zeroCrossingRate: [],
        chroma: [],
        chromaSmooth: [],
        timbreSmooth: [],
        spectrogram: .empty,
        drawStats: WaveformDrawStats()
    )

    var hasSpectralData: Bool {
        !rms.isEmpty || !chroma.isEmpty || !chromaSmooth.isEmpty || !timbreSmooth.isEmpty
            || !spectralCentroids.isEmpty || !spectralRolloff.isEmpty || !spectralFlatness.isEmpty
    }

    var hasFeatSeries: Bool {
        !rms.isEmpty || !spectralRolloff.isEmpty || !spectralFlatness.isEmpty
            || !spectralContrast.isEmpty || !zeroCrossingRate.isEmpty || !spectralCentroids.isEmpty
    }

    var hasSpectrogramData: Bool {
        !spectrogram.isEmpty
    }

    var hasStereoData: Bool {
        !stereo.isEmpty
    }

    static func == (lhs: WaveformRenderModel, rhs: WaveformRenderModel) -> Bool {
        lhs.duration == rhs.duration
            && lhs.waveform == rhs.waveform
            && lhs.stereo == rhs.stereo
            && lhs.drawStats == rhs.drawStats
            && lhs.rms.count == rhs.rms.count
            && lhs.spectralCentroids.count == rhs.spectralCentroids.count
            && lhs.spectralRolloff.count == rhs.spectralRolloff.count
            && lhs.spectralFlatness.count == rhs.spectralFlatness.count
            && lhs.spectralContrast.count == rhs.spectralContrast.count
            && lhs.zeroCrossingRate.count == rhs.zeroCrossingRate.count
            && lhs.chroma.count == rhs.chroma.count
            && lhs.chromaSmooth.count == rhs.chromaSmooth.count
            && lhs.timbreSmooth.count == rhs.timbreSmooth.count
            && lhs.spectrogram.frameCount == rhs.spectrogram.frameCount
            && lhs.spectrogram.bandCount == rhs.spectrogram.bandCount
            && lhs.spectrogram.hopSamples == rhs.spectrogram.hopSamples
            && lhs.spectrogram.duration == rhs.spectrogram.duration
            && lhs.spectrogram.minDB == rhs.spectrogram.minDB
            && lhs.spectrogram.maxDB == rhs.spectrogram.maxDB
            && lhs.spectrogramFingerprint == rhs.spectrogramFingerprint
    }

    static func loadWaveformOnly(url: URL, mode: WaveformMode) async -> WaveformRenderModel {
        if mode == .stereoOverlay {
            let stereo = await WaveformCache.shared.stereoWaveform(for: url)
            let duration = stereo.duration > 0 ? stereo.duration : stereo.left.duration
            return WaveformRenderModel(
                duration: duration,
                waveform: stereo.left,
                stereo: stereo,
                rms: [],
                spectralCentroids: [],
                spectralRolloff: [],
                spectralFlatness: [],
                spectralContrast: [],
                zeroCrossingRate: [],
                chroma: [],
                chromaSmooth: [],
                timbreSmooth: [],
                spectrogram: .empty,
                drawStats: WaveformDrawStats()
            )
        }
        let waveform = await WaveformCache.shared.waveform(for: url, mode: mode)
        let duration = waveform.duration > 0 ? waveform.duration : 0
        return WaveformRenderModel(
            duration: duration,
            waveform: waveform,
            stereo: .empty,
            rms: [],
            spectralCentroids: [],
            spectralRolloff: [],
            spectralFlatness: [],
            spectralContrast: [],
            zeroCrossingRate: [],
            chroma: [],
            chromaSmooth: [],
            timbreSmooth: [],
            spectrogram: .empty,
            drawStats: WaveformDrawStats()
        )
    }

    static func loadSpectrogram(
        url: URL,
        settings: SpectrogramSettings = .load()
    ) async -> WaveformRenderModel {
        async let waveformTask = WaveformCache.shared.waveform(for: url, mode: .spectrogram)
        async let spectrogramTask = WaveformCache.shared.spectrogram(for: url, settings: settings)
        let waveform = await waveformTask
        let spectrogram = await spectrogramTask ?? .empty
        let duration = waveform.duration > 0 ? waveform.duration : 0
        let resolvedDuration = spectrogram.duration > 0 ? spectrogram.duration : duration
        return WaveformRenderModel(
            duration: resolvedDuration,
            waveform: waveform,
            stereo: .empty,
            rms: [],
            spectralCentroids: [],
            spectralRolloff: [],
            spectralFlatness: [],
            spectralContrast: [],
            zeroCrossingRate: [],
            chroma: [],
            chromaSmooth: [],
            timbreSmooth: [],
            spectrogram: spectrogram,
            spectrogramFingerprint: settings.fingerprint,
            drawStats: WaveformDrawStats()
        )
    }

    static func load(
        url: URL,
        yamlURL: URL,
        mode: WaveformMode,
        isAnalyzed: Bool,
        spectrogramSettings: SpectrogramSettings = .load()
    ) async -> WaveformRenderModel {
        if mode == .spectrogram {
            return await loadSpectrogram(url: url, settings: spectrogramSettings)
        }
        if mode == .stereoOverlay {
            return await loadWaveformOnly(url: url, mode: mode)
        }

        let waveform = await WaveformCache.shared.waveform(for: url, mode: mode)
        let duration = waveform.duration > 0 ? waveform.duration : 0

        guard isAnalyzed, let spectral = await WaveformCache.shared.spectral(for: yamlURL, audioURL: url) else {
            return WaveformRenderModel(
                duration: duration,
                waveform: waveform,
                stereo: .empty,
                rms: [],
                spectralCentroids: [],
                spectralRolloff: [],
                spectralFlatness: [],
                spectralContrast: [],
                zeroCrossingRate: [],
                chroma: [],
                chromaSmooth: [],
                timbreSmooth: [],
                spectrogram: .empty,
                drawStats: WaveformDrawStats()
            )
        }

        let resolvedDuration = spectral.duration ?? duration
        let drawStats = makeDrawStats(
            rms: spectral.rms,
            spectralCentroids: spectral.spectralCentroids,
            spectralContrast: spectral.spectralContrast,
            chroma: spectral.chroma,
            chromaSmooth: spectral.chromaSmooth
        )
        return WaveformRenderModel(
            duration: resolvedDuration,
            waveform: waveform,
            stereo: .empty,
            rms: spectral.rms,
            spectralCentroids: spectral.spectralCentroids,
            spectralRolloff: spectral.spectralRolloff,
            spectralFlatness: spectral.spectralFlatness,
            spectralContrast: spectral.spectralContrast,
            zeroCrossingRate: spectral.zeroCrossingRate,
            chroma: spectral.chroma,
            chromaSmooth: spectral.chromaSmooth,
            timbreSmooth: spectral.timbreSmooth,
            spectrogram: .empty,
            drawStats: drawStats
        )
    }

    private static func makeDrawStats(
        rms: [Double],
        spectralCentroids: [Double],
        spectralContrast: [Double],
        chroma: [[Double]],
        chromaSmooth: [(hue: Double, saturation: Double, lightness: Double)]
    ) -> WaveformDrawStats {
        var stats = WaveformDrawStats()
        stats.chromaMax = chroma.flatMap { $0 }.max() ?? 1
        stats.rmsMax = rms.max() ?? 1
        stats.centroidMin = spectralCentroids.min() ?? 0
        stats.centroidMax = spectralCentroids.max() ?? 1
        if stats.centroidMax <= stats.centroidMin {
            stats.centroidMax = stats.centroidMin + 1
        }
        stats.contrastMin = spectralContrast.min() ?? 0
        stats.contrastMax = max(spectralContrast.max() ?? 1, stats.contrastMin + 1e-9)
        if chromaSmooth.count > 2 {
            let n = Double(chromaSmooth.count)
            let mean = chromaSmooth.reduce(0.0) { $0 + $1.lightness } / n
            let variance = chromaSmooth.reduce(0.0) { acc, frame in
                let d = frame.lightness - mean
                return acc + d * d
            } / n
            stats.chromaSmoothIsFlat = sqrt(variance) < 0.02
        } else {
            stats.chromaSmoothIsFlat = true
        }
        return stats
    }
}
