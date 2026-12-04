import Foundation
import Yams

/// Parsed contents of an audio_analyzer.py YAML output file.
struct AnalysisResult {
    enum LoadMode {
        /// Waveform / chromagram views — all arrays.
        case full
        /// Library index + scan cache — scalars, onset data, subsampled rms/centroids.
        case index
        /// Tag suggestions — scalars + onset band data only.
        case tagging
    }

    var duration: Double?
    var bpm: Double?
    /// Detected key from chroma_cens, e.g. `"Am"` / `"F#"`.
    var keyEst: String?
    var loudnessLUFS: Double?
    var kickiness: Double?
    var swing8th: Double?
    var swing16th: Double?
    var pitchSalience: Double?
    var sampleRate: Int?
    /// Which engine and settings wrote the sidecar (absent in sidecars from before engines existed).
    var analyzer: String?
    var onsetMode: String?
    var onsetDensity: String?
    var onsetTimes: [Double] = []
    var rms: [Double] = []
    var spectralCentroids: [Double] = []
    var spectralRolloff: [Double] = []
    var spectralFlatness: [Double] = []
    var spectralContrast: [Double] = []
    var zeroCrossingRate: [Double] = []
    var chroma: [[Double]] = []
    var chromaSmooth: [(hue: Double, saturation: Double, lightness: Double)] = []
    var timbreSmooth: [(hue: Double, saturation: Double, lightness: Double)] = []
    var onsetInfos: [OnsetInfo] = []

    struct OnsetInfo {
        var onset: Double
        var loudness: Double
        var bands: [Double]
        var bandBools: [Int]
    }

    static func load(from url: URL) -> AnalysisResult? {
        load(from: url, mode: .full)
    }

    private static let scalarKeys: Set<String> = [
        "duration", "bpm_est", "key_est", "integrated_loudness_ebur128", "kickiness",
        "avg_swing_8th", "avg_swing_16th", "pitch_salience", "sample_rate",
        "analyzer", "onset_mode", "onset_density",
    ]

    /// Top-level keys each mode reads; everything else (MFCC, CENS, cepstrum, HPCP, …) is
    /// dropped before parsing — full Butter sidecars are 1–9 MB and took Yams seconds.
    private static func keys(for mode: LoadMode) -> Set<String> {
        switch mode {
        case .full:
            return scalarKeys.union([
                "onset_times", "rms", "spectral_centroids", "spectral_rolloff",
                "spectral_flatness", "spectral_contrast", "zero_crossing_rate",
                "chroma", "chroma_smooth", "timbre_smooth", "onset_infos",
            ])
        case .index:
            return scalarKeys.union(["rms", "spectral_centroids"])
        case .tagging:
            return scalarKeys.union(["onset_times", "onset_infos"])
        }
    }

    static func load(from url: URL, mode: LoadMode) -> AnalysisResult? {
        guard let data = try? Data(contentsOf: url),
              let root = try? Yams.load(yaml: YAMLValues.keepingTopLevelKeys(keys(for: mode), in: data)) as? [String: Any] else {
            return nil
        }

        func num(_ key: String) -> Double? {
            YAMLValues.double(root[key])
        }
        func numArray(_ value: Any?) -> [Double] {
            YAMLValues.doubleArray(value)
        }
        func sampledArray(_ value: Any?, maxCount: Int) -> [Double] {
            let full = numArray(value)
            guard full.count > maxCount else { return full }
            let step = Double(full.count) / Double(maxCount)
            return (0..<maxCount).map { i in
                full[min(full.count - 1, Int(Double(i) * step))]
            }
        }

        var r = AnalysisResult()
        r.duration = num("duration")
        r.bpm = num("bpm_est")
        if let key = root["key_est"] as? String {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            r.keyEst = trimmed.isEmpty ? nil : trimmed
        }
        r.loudnessLUFS = num("integrated_loudness_ebur128")
        r.kickiness = num("kickiness")
        r.swing8th = num("avg_swing_8th")
        r.swing16th = num("avg_swing_16th")
        r.pitchSalience = num("pitch_salience")
        r.sampleRate = num("sample_rate").map { Int($0.rounded()) }
        r.analyzer = root["analyzer"] as? String
        r.onsetMode = root["onset_mode"] as? String
        r.onsetDensity = root["onset_density"] as? String

        switch mode {
        case .full:
            r.onsetTimes = numArray(root["onset_times"])
            r.rms = numArray(root["rms"])
            r.spectralCentroids = numArray(root["spectral_centroids"])
            r.spectralRolloff = numArray(root["spectral_rolloff"])
            r.spectralFlatness = numArray(root["spectral_flatness"])
            r.spectralContrast = numArray(root["spectral_contrast"])
            r.zeroCrossingRate = numArray(root["zero_crossing_rate"])
            if let chromaFrames = root["chroma"] as? [[Any]] {
                r.chroma = chromaFrames.map { frame in
                    let values = numArray(frame as Any?)
                    return values.count == 12 ? values : Array(values.prefix(12))
                }.filter { $0.count == 12 }
            }
            if let smoothFrames = root["chroma_smooth"] as? [[Any]] {
                r.chromaSmooth = parseHSLFrames(smoothFrames, numArray: numArray)
            }
            if let timbreFrames = root["timbre_smooth"] as? [[Any]] {
                r.timbreSmooth = parseHSLFrames(timbreFrames, numArray: numArray)
            }
            // Lite used to write only chroma_smooth for its band-energy series.
            let analyzerName = (r.analyzer ?? "").lowercased()
            let isLiteSidecar = analyzerName.contains("lite") || r.onsetMode == "lite"
            if r.timbreSmooth.isEmpty, !r.chromaSmooth.isEmpty, isLiteSidecar || r.chroma.isEmpty {
                r.timbreSmooth = r.chromaSmooth
            }
            if r.timbreSmooth.isEmpty {
                r.timbreSmooth = Self.synthesizeTimbre(
                    rms: r.rms,
                    centroids: r.spectralCentroids
                )
            }
            if let infos = root["onset_infos"] as? [[String: Any]] {
                r.onsetInfos = parseOnsetInfos(infos, numArray: numArray)
            }
        case .index:
            r.rms = sampledArray(root["rms"], maxCount: 256)
            r.spectralCentroids = sampledArray(root["spectral_centroids"], maxCount: 256)
        case .tagging:
            r.onsetTimes = numArray(root["onset_times"])
            if let infos = root["onset_infos"] as? [[String: Any]] {
                r.onsetInfos = parseOnsetInfos(infos, numArray: numArray)
            }
        }
        return r
    }

    private static func parseHSLFrames(
        _ frames: [[Any]],
        numArray: (Any?) -> [Double]
    ) -> [(hue: Double, saturation: Double, lightness: Double)] {
        frames.compactMap { frame in
            let values = numArray(frame as Any?)
            guard values.count >= 3 else { return nil }
            return (hue: values[0], saturation: values[1], lightness: values[2])
        }
    }

    /// Approximate SSP/lite Timbre Glass from rms + centroids when `timbre_smooth` is absent.
    private static func synthesizeTimbre(
        rms: [Double],
        centroids: [Double]
    ) -> [(hue: Double, saturation: Double, lightness: Double)] {
        let count = max(rms.count, centroids.count)
        guard count > 0 else { return [] }
        let maxR = max(rms.max() ?? 0.001, 0.001)
        return (0..<count).map { i in
            let r = i < rms.count ? rms[i] : 0
            let c = i < centroids.count ? centroids[i] : 1000
            let hue: Double
            if c < 300 {
                hue = 30
            } else if c < 3000 {
                let t = (c - 300) / 2700
                hue = 30 + t * 150
            } else {
                let t = min(1, (c - 3000) / 9000)
                hue = 180 + t * 120
            }
            let light = min(0.7, (r / maxR) * 0.55 + 0.08)
            return (hue: hue, saturation: 0.45, lightness: light)
        }
    }

    private static func parseOnsetInfos(
        _ infos: [[String: Any]],
        numArray: (Any?) -> [Double]
    ) -> [OnsetInfo] {
        infos.compactMap { info in
            guard let onset = info["onset"] as? Double ?? (info["onset"] as? Int).map(Double.init) else { return nil }
            let loudness = info["loudness"] as? Double ?? 0
            let bands = numArray(info["bands"])
            let bandBools = (info["band_bools"] as? [Any])?.compactMap { $0 as? Int } ?? []
            return OnsetInfo(onset: onset, loudness: loudness, bands: bands, bandBools: bandBools)
        }
    }
}
