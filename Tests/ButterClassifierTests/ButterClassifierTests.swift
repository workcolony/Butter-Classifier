import AVFoundation
import ButterLite
import XCTest
@testable import ButterClassifier

final class ButterClassifierTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("butter-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeTestWAV(to url: URL, frames: Int, sampleRate: Double = 44_100, freq: Double = 440, amplitude: Float = 0.5) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buffer.floatChannelData else {
            XCTFail("Failed to allocate test audio buffer")
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            ch[0][i] = amplitude * Float(sin(2.0 * Double.pi * freq * Double(i) / sampleRate))
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    // MARK: - 1. YAML Sidecars

    func testTagSidecarRoundTripsSpecialScalars() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audioPath = dir.appendingPathComponent("sample.wav").path

        let inputTags = ["kick", "808", "120", "no", "true", "null", "acid: lead #1", "-dash", "quote\"here"]
        try TagSidecar.save(inputTags, audioPath: audioPath)
        let loaded = TagSidecar.load(fromAudioPath: audioPath)
        XCTAssertEqual(loaded, inputTags)
    }

    func testEditSidecarEmptyOnsetsAndPrecision() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audioPath = dir.appendingPathComponent("long.wav").path

        let edits = SampleEdits(
            onsetTimes: [],
            loopStart: 1200.123456,
            loopEnd: 1200.654321,
            bpmOverride: 128.5,
            keyOverride: "F#m: dark"
        )
        try EditSidecar.save(edits, audioPath: audioPath)
        let loaded = EditSidecar.load(fromAudioPath: audioPath)
        XCTAssertEqual(loaded.onsetTimes, [])
        XCTAssertEqual(loaded.loopStart ?? 0, 1200.123456, accuracy: 1e-6)
        XCTAssertEqual(loaded.loopEnd ?? 0, 1200.654321, accuracy: 1e-6)
        XCTAssertEqual(loaded.bpmOverride ?? 0, 128.5, accuracy: 1e-6)
        XCTAssertEqual(loaded.keyOverride, "F#m: dark")
    }

    // MARK: - 2. Spectrogram Settings & Upsampling

    func testSpectrogramFingerprintDeterministicAndSensitive() {
        let a = SpectrogramSettings.default
        let b = SpectrogramSettings.default
        XCTAssertEqual(a.fingerprint, b.fingerprint)

        var c = a
        c.window = .hann
        XCTAssertNotEqual(a.fingerprint, c.fingerprint)

        var d = a
        d.amplitudeScale = .absolute
        XCTAssertNotEqual(a.fingerprint, d.fingerprint)
    }

    func testSpectrogramSupportUpsampleSingleFrame() {
        let single = SpectrogramData(
            duration: 0.05,
            sampleRate: 44_100,
            bandCount: 4,
            frameCount: 1,
            hopSamples: 512,
            powersDB: [-20, -30, -40, -50],
            minDB: -80,
            maxDB: 0
        )
        let up = SpectrogramSupport.upsample(single, to: 16)
        XCTAssertEqual(up.frameCount, 16)
        XCTAssertEqual(up.powersDB.count, 16 * 4)
        XCTAssertEqual(up.powerDB(frame: 15, band: 0), -20, accuracy: 1e-5)
    }

    // MARK: - 3. PROC Script Parser

    func testProcScriptParserRejectsNonFinite() throws {
        XCTAssertThrowsError(try ProcScriptParser.parse("gain db=nan"))
        XCTAssertThrowsError(try ProcScriptParser.parse("gain db=inf"))
        XCTAssertThrowsError(try ProcScriptParser.parse("gain db=-inf"))

        let parsed = try ProcScriptParser.parse("gain db=-3\nreverse\nnormalize target=-0.3")
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(ProcScriptParser.serialize(parsed), "gain db=-3.0\nreverse\nnormalize target=-0.3")
    }

    // MARK: - 4. ShiftSelectionSession

    @MainActor
    func testShiftSelectionReversalShrinksAndStopsAtBounds() {
        let session = ShiftSelectionSession()
        let onsets = [0.0, 0.5, 1.0, 1.5, 2.0]

        let s1 = session.extendToOnset(direction: 1, playhead: 0.5, existing: nil, onsets: onsets, duration: 3.0)
        XCTAssertEqual(s1, 0.5...1.0)

        let s2 = session.extendToOnset(direction: 1, playhead: 1.0, existing: s1, onsets: onsets, duration: 3.0)
        XCTAssertEqual(s2, 0.5...1.5)

        // Reversing direction shrinks back toward fixed anchor 0.5 instead of growing below 0.5.
        let s3 = session.extendToOnset(direction: -1, playhead: 1.5, existing: s2, onsets: onsets, duration: 3.0)
        XCTAssertEqual(s3, 0.5...1.0)

        XCTAssertNil(ShiftSelectionSession.onsetTime(direction: 1, from: 2.0, onsets: onsets))
        XCTAssertNil(ShiftSelectionSession.onsetTime(direction: -1, from: 0.0, onsets: onsets))
    }

    // MARK: - 5. SpectralUpsampler

    func testSpectralUpsamplerDownsamplesAndWrapsHue() {
        let longCount = SpectralUpsampler.displayFrames * 2
        let raw = CachedSpectralData(
            duration: 10.0,
            rms: (0..<longCount).map { Double($0) / Double(longCount - 1) },
            spectralCentroids: Array(repeating: 1000, count: longCount),
            spectralRolloff: Array(repeating: 2000, count: longCount),
            spectralFlatness: Array(repeating: 0.2, count: longCount),
            spectralContrast: Array(repeating: 0.5, count: longCount),
            zeroCrossingRate: Array(repeating: 0.1, count: longCount),
            chroma: Array(repeating: Array(repeating: 0.5, count: 12), count: longCount),
            chromaSmooth: [(hue: 350, saturation: 0.8, lightness: 0.5), (hue: 10, saturation: 0.8, lightness: 0.5)],
            timbreSmooth: []
        )
        let out = SpectralUpsampler.upsample(raw, duration: 10.0)
        XCTAssertEqual(out.rms.count, SpectralUpsampler.displayFrames)
        XCTAssertEqual(out.rms.last ?? 0, 1.0, accuracy: 1e-4)

        let midHue = out.chromaSmooth[out.chromaSmooth.count / 2].hue
        // Shortest arc between 350 and 10 passes through 0/360, never 180.
        XCTAssertTrue(midHue < 20 || midHue > 340, "Expected circular hue near 0/360, got \(midHue)")
    }

    // MARK: - 6. ButterLite C++ Engine

    func testButterLiteSanitizesCorruptSamplesAndComputesSineFlatness() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 44_100.0
        let n = 44_100
        var pcm = [Float](repeating: 0, count: n)
        for i in 0..<n {
            pcm[i] = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sr))
        }
        pcm[10] = .nan
        pcm[20] = .infinity
        pcm[30] = 1e30

        var badSrAnalysis = BLAnalysis()
        XCTAssertNotEqual(pcm.withUnsafeBufferPointer {
            bl_analyze($0.baseAddress, n, 1, .nan, Int32(BL_DENS_MED), &badSrAnalysis)
        }, 0)

        var analysis = BLAnalysis()
        let rc = pcm.withUnsafeBufferPointer {
            bl_analyze($0.baseAddress, n, 1, sr, Int32(BL_DENS_MED), &analysis)
        }
        XCTAssertEqual(rc, 0)
        defer { bl_free(&analysis) }

        XCTAssertGreaterThan(analysis.n_frames, 10)
        let flat = Array(UnsafeBufferPointer(start: analysis.flatness, count: Int(analysis.n_frames)))
        XCTAssertTrue(flat.allSatisfy(\.isFinite))
        let midFlat = flat[flat.count / 2]
        XCTAssertLessThan(midFlat, 0.15, "Pure sine spectral flatness should be near 0, got \(midFlat)")

        let yamlURL = dir.appendingPathComponent("sine.wav.yaml")
        XCTAssertEqual(bl_write_yaml(yamlURL.path, &analysis, sr, Int32(BL_DENS_MED)), 0)
        let parsed = AnalysisResult.load(from: yamlURL, mode: .full)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.analyzer, "srdp-lite")
    }

    // MARK: - 7. AudioEditor & ProcEffects DSP

    func testAudioEditorAndProcEffectsFiniteOnEdgeCases() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let shortURL = dir.appendingPathComponent("short.wav")
        try writeTestWAV(to: shortURL, frames: 441) // 10 ms at 44.1 kHz

        // Short clip stutter (< grainMs = 80) must not crash or over-read.
        let stutURL = try AudioEditor.stutter(url: shortURL, grainMs: 80, repeats: 4, startMs: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stutURL.path))

        let normURL = dir.appendingPathComponent("tone.wav")
        try writeTestWAV(to: normURL, frames: 22_050, amplitude: 0.4)

        let walkURL = try AudioEditor.walk(url: normURL, stepMs: 40, steps: 6, fadeMs: 25)
        let blurURL = try AudioEditor.spectralBlur(url: normURL, amount: 0.5, mix: 1.0)
        let gateURL = try ProcEffects.spectralGate(url: normURL, thresholdDB: -30, mix: 1.0)
        let svfURL = try ProcEffects.stateVar(url: normURL, cutoff: 8000, q: 0.5, mode: 0, mix: 1.0)

        for outURL in [stutURL, walkURL, blurURL, gateURL, svfURL] {
            let file = try AVAudioFile(forReading: outURL)
            let count = AVAudioFrameCount(file.length)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
            try file.read(into: buf)
            let ch = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<Int(buf.frameLength) {
                XCTAssertTrue(ch[i].isFinite, "Non-finite sample at \(i) in \(outURL.lastPathComponent)")
                XCTAssertLessThanOrEqual(abs(ch[i]), 1.01, "Clipped sample \(ch[i]) in \(outURL.lastPathComponent)")
            }
        }
    }

    // MARK: - 8. Bundled JSON Resource Lookup

    func testAppResourcesFindsAllBundledJSONAndMissingReturnsNil() {
        let resourceNames = [
            "tag-token-rules",
            "proc-routines",
            "default-proc-presets",
            "default-tagzone-preset",
        ]
        for name in resourceNames {
            let url = AppResources.url(forResource: name, withExtension: "json")
            XCTAssertNotNil(url, "Expected bundled resource \(name).json to resolve")
            if let url {
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing file at \(url.path)")
            }
        }

        XCTAssertNil(AppResources.url(forResource: "definitely-does-not-exist", withExtension: "json"))
        XCTAssertFalse(ProcCatalog.shared.groups.isEmpty)

        let sample = SampleFile(
            path: "/tmp/808_kick_128bpm.wav",
            name: "808_kick_128bpm.wav",
            folderPath: "/tmp",
            watchedFolderPath: "/tmp",
            modifiedAt: Date(),
            fileSize: 1024
        )
        let suggestions = TagSuggester.suggest(
            for: sample,
            analysis: nil,
            preset: TagZonePreset(name: "everything"),
            userVocabulary: [],
            mode: .metadataOnly
        )
        XCTAssertFalse(suggestions.isEmpty, "Expected TagSuggester to produce filename suggestions for 808 kick")
    }
}
