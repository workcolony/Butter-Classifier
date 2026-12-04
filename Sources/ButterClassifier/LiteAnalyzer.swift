import AVFoundation
import ButterLite
import Foundation

/// In-process SRDP-lite analysis (no Python). Used directly by the Lite engine
/// and for onset selection by the Lite + Butter engine.
enum LiteAnalyzer {
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    enum WriteOutcome: Sendable {
        case wrote
        case skipped(existing: SidecarOwnership.Analyzer)
    }

    /// Analyzes `path` and writes `path.yaml` (analyzer: srdp-lite).
    /// Without `force`, refuses to replace an existing sidecar (Butter or lite).
    @discardableResult
    static func writeSidecar(
        path: String,
        density: AnalysisSettings.OnsetDensity,
        force: Bool = false
    ) throws -> WriteOutcome {
        let yamlPath = path + ".yaml"
        switch SidecarOwnership.decision(yamlPath: yamlPath, writing: .lite, force: force) {
        case .skip(let existing):
            return .skipped(existing: existing)
        case .write:
            break
        }

        let (pcm, sampleRate) = try decodeMono(path: path)
        var analysis = BLAnalysis()
        guard pcm.withUnsafeBufferPointer({
            bl_analyze($0.baseAddress, pcm.count, 1, sampleRate, density.liteLevel, &analysis)
        }) == 0 else { throw Failure(message: "lite analysis failed") }
        defer { bl_free(&analysis) }
        try? FileManager.default.removeItem(atPath: yamlPath)
        guard bl_write_yaml(yamlPath, &analysis, sampleRate, density.liteLevel) == 0 else {
            throw Failure(message: "could not write \(yamlPath)")
        }
        return .wrote
    }

    /// Interior onset times (seconds) chosen by lite, without the 0.0 anchor.
    static func onsets(path: String, density: AnalysisSettings.OnsetDensity) throws -> [Double] {
        let (pcm, sampleRate) = try decodeMono(path: path)
        var analysis = BLAnalysis()
        guard pcm.withUnsafeBufferPointer({
            bl_analyze($0.baseAddress, pcm.count, 1, sampleRate, density.liteLevel, &analysis)
        }) == 0 else { throw Failure(message: "lite analysis failed") }
        defer { bl_free(&analysis) }
        guard let ptr = analysis.onsets else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(analysis.n_onsets))).filter { $0 > 0 }
    }

    private static func decodeMono(path: String) throws -> ([Float], Double) {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw Failure(message: "empty audio")
        }
        try file.read(into: buffer)
        guard let channels = buffer.floatChannelData else { throw Failure(message: "unsupported audio format") }
        let n = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<channelCount {
            let src = channels[c]
            for i in 0..<n { mono[i] += src[i] }
        }
        if channelCount > 1 {
            let scale = 1 / Float(channelCount)
            for i in 0..<n { mono[i] *= scale }
        }
        return (mono, format.sampleRate)
    }
}

extension AnalysisSettings.OnsetDensity {
    /// BL_DENS_* level; the cases are declared in the same RELAX…BUSY order.
    var liteLevel: Int32 {
        Int32(Self.allCases.firstIndex(of: self) ?? 2)
    }
}
