import Foundation
import SwiftUI

/// UserDefaults-backed Mel STFT options (ROADMAP #13).
struct SpectrogramSettings: Equatable, Codable, Sendable {
    static let storageKey = "spectrogramSettings.v2"

    enum FFTSize: Int, CaseIterable, Identifiable, Codable {
        case n512 = 512
        case n1024 = 1024
        case n2048 = 2048
        case n4096 = 4096
        var id: Int { rawValue }
        var label: String { "\(rawValue)" }
    }

    enum Window: String, CaseIterable, Identifiable, Codable {
        case blackman
        case hann
        case hamming
        case rectangular
        var id: String { rawValue }
        var label: String {
            switch self {
            case .blackman: return "Blackman"
            case .hann: return "Hann"
            case .hamming: return "Hamming"
            case .rectangular: return "Rectangular"
            }
        }
    }

    enum MelBands: Int, CaseIterable, Identifiable, Codable {
        case b24 = 24
        case b48 = 48
        case b64 = 64
        case b96 = 96
        case b128 = 128
        var id: Int { rawValue }
        var label: String { "\(rawValue)" }
    }

    enum DynamicRangeDB: Int, CaseIterable, Identifiable, Codable {
        case db60 = 60
        case db80 = 80
        case db100 = 100
        case db120 = 120
        var id: Int { rawValue }
        var label: String { "−\(rawValue) dB" }
        var floatValue: Float { Float(rawValue) }
    }

    /// Hop as fraction of FFT (overlap = 1 − 1/overlapFactor).
    enum Overlap: Int, CaseIterable, Identifiable, Codable {
        case x2 = 2
        case x4 = 4
        case x8 = 8
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .x2: return "2× (50%)"
            case .x4: return "4× (75%)"
            case .x8: return "8× (87.5%)"
            }
        }
        var hopDivisor: Int { rawValue }
    }

    enum AmplitudeScale: String, CaseIterable, Identifiable, Codable {
        case peakRelative
        case absolute
        var id: String { rawValue }
        var label: String {
            switch self {
            case .peakRelative: return "Peak-relative"
            case .absolute: return "Absolute (dBFS)"
            }
        }
    }

    var fftSize: FFTSize = .n2048
    var window: Window = .blackman
    var melBands: MelBands = .b96
    var dynamicRangeDB: DynamicRangeDB = .db80
    var overlap: Overlap = .x4
    var amplitudeScale: AmplitudeScale = .peakRelative
    /// When true, keep chosen hop even for files longer than 90 s.
    var highQuality: Bool = false

    /// Stable deterministic 64-bit FNV-1a fingerprint for `.stf` / memory cache invalidation.
    var fingerprint: UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ value: UInt64) {
            var v = value
            for _ in 0..<8 {
                hash ^= v & 0xff
                hash &*= 1_099_511_628_211
                v >>= 8
            }
        }
        func mixString(_ value: String) {
            for byte in value.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xff
            hash &*= 1_099_511_628_211
        }
        mix(UInt64(bitPattern: Int64(fftSize.rawValue)))
        mixString(window.rawValue)
        mix(UInt64(bitPattern: Int64(melBands.rawValue)))
        mix(UInt64(bitPattern: Int64(dynamicRangeDB.rawValue)))
        mix(UInt64(bitPattern: Int64(overlap.rawValue)))
        mixString(amplitudeScale.rawValue)
        mix(highQuality ? 1 : 0)
        return hash
    }

    static var `default`: SpectrogramSettings { SpectrogramSettings() }

    static func load() -> SpectrogramSettings {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(SpectrogramSettings.self, from: data) {
            return decoded
        }
        // Migrate v1 if present.
        if let data = UserDefaults.standard.data(forKey: "spectrogramSettings.v1"),
           let decoded = try? JSONDecoder().decode(SpectrogramSettings.self, from: data) {
            decoded.save()
            return decoded
        }
        return .default
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

/// Gear sheet for Spec mode.
struct SpectrogramSettingsSheet: View {
    @Binding var settings: SpectrogramSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Spectrogram").font(.headline)
            Form {
                Picker("FFT size", selection: $settings.fftSize) {
                    ForEach(SpectrogramSettings.FFTSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                Picker("Window", selection: $settings.window) {
                    ForEach(SpectrogramSettings.Window.allCases) { window in
                        Text(window.label).tag(window)
                    }
                }
                Picker("Overlap", selection: $settings.overlap) {
                    ForEach(SpectrogramSettings.Overlap.allCases) { overlap in
                        Text(overlap.label).tag(overlap)
                    }
                }
                Picker("Mel bands", selection: $settings.melBands) {
                    ForEach(SpectrogramSettings.MelBands.allCases) { bands in
                        Text(bands.label).tag(bands)
                    }
                }
                Picker("Dynamic range", selection: $settings.dynamicRangeDB) {
                    ForEach(SpectrogramSettings.DynamicRangeDB.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                Picker("Amplitude", selection: $settings.amplitudeScale) {
                    ForEach(SpectrogramSettings.AmplitudeScale.allCases) { scale in
                        Text(scale.label).tag(scale)
                    }
                }
                Toggle("High quality (long files)", isOn: $settings.highQuality)
                    .help("Keep chosen overlap on files longer than 90 s (slower, larger cache).")
            }
            .formStyle(.grouped)
            HStack {
                Button("Reset Defaults") {
                    settings = .default
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 400, minHeight: 420)
    }
}
