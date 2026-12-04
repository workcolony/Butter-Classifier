import Foundation

/// Helpers for tempo/key ↔ playback rate/pitch coupling (#8–11).
enum MusicalTranspose {
    static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static let minRate = 0.25
    static let maxRate = 4.0

    /// Parse a key label into pitch-class 0…11 and optional minor flag.
    static func parseKey(_ raw: String) -> (pitchClass: Int, minor: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var s = trimmed
        var minor = false
        let lower = s.lowercased()
        if lower.hasSuffix("minor") {
            minor = true
            s = String(s.dropLast(5)).trimmingCharacters(in: .whitespaces)
        } else if lower.hasSuffix("min") {
            minor = true
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespaces)
        } else if lower.hasSuffix("m") && s.count > 1 {
            minor = true
            s = String(s.dropLast())
        } else if lower.hasSuffix("maj") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespaces)
        }
        let flat = s.replacingOccurrences(of: "♭", with: "b").replacingOccurrences(of: "♯", with: "#")
        let upper = flat.uppercased()
        let aliases: [String: Int] = [
            "C": 0, "B#": 0,
            "C#": 1, "DB": 1,
            "D": 2,
            "D#": 3, "EB": 3,
            "E": 4, "FB": 4,
            "F": 5, "E#": 5,
            "F#": 6, "GB": 6,
            "G": 7,
            "G#": 8, "AB": 8,
            "A": 9,
            "A#": 10, "BB": 10,
            "B": 11, "CB": 11,
        ]
        guard let pc = aliases[upper] else { return nil }
        return (pc, minor)
    }

    static func formatKey(pitchClass: Int, minor: Bool) -> String {
        let name = noteNames[((pitchClass % 12) + 12) % 12]
        return minor ? name + "m" : name
    }

    /// Semitone distance from `from` to `to` (shortest signed path, −6…+6 when possible).
    static func semitoneDelta(from: String, to: String) -> Int? {
        guard let a = parseKey(from), let b = parseKey(to) else { return nil }
        var delta = b.pitchClass - a.pitchClass
        if delta > 6 { delta -= 12 }
        if delta < -6 { delta += 12 }
        // Prefer preserving mode; if modes differ, still move by pitch-class only.
        return delta
    }

    static func transposeKey(_ key: String, semitones: Double) -> String? {
        guard let parsed = parseKey(key) else { return nil }
        let steps = Int((semitones).rounded())
        return formatKey(pitchClass: parsed.pitchClass + steps, minor: parsed.minor)
    }

    static func semitones(fromPitchRatio ratio: Double) -> Double {
        guard ratio > 0 else { return 0 }
        return 12.0 * log2(ratio)
    }

    static func pitchRatio(fromSemitones semitones: Double) -> Double {
        pow(2.0, semitones / 12.0)
    }

    static func clampRate(_ value: Double) -> Double {
        min(maxRate, max(minRate, value))
    }

    /// Parse `"1.5"`, `"1.5×"`, `"1.5x"`, `"150%"` → rate in 0.25…4.
    static func parseRate(_ raw: String) -> Double? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "×", with: "x")
        s = s.replacingOccurrences(of: " ", with: "")
        let percent: Bool
        if s.hasSuffix("%") {
            percent = true
            s = String(s.dropLast())
        } else if s.lowercased().hasSuffix("x") {
            percent = false
            s = String(s.dropLast())
        } else {
            percent = false
        }
        guard let value = Double(s), value.isFinite, value > 0 else { return nil }
        let rate = percent ? value / 100.0 : value
        return clampRate(rate)
    }

    static func formatRate(_ rate: Double) -> String {
        let rounded = (rate * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.001 {
            return String(format: "%.0f×", rounded)
        }
        return String(format: "%.2g×", rounded)
    }

    static func effectiveBpm(native: Double, rate: Double) -> Double {
        native * rate
    }

    static func rate(forTargetBpm target: Double, native: Double) -> Double? {
        guard native > 0, target > 0 else { return nil }
        return clampRate(target / native)
    }

    static func pitchRatio(fromKey from: String, to: String) -> Double? {
        guard let delta = semitoneDelta(from: from, to: to) else { return nil }
        return clampRate(pitchRatio(fromSemitones: Double(delta)))
    }
}
