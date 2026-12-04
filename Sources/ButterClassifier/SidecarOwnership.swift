import Foundation

/// Peek / gate rules for analysis YAML ownership (Butter ↔ SSP lite).
/// Foreign or existing sidecars are only replaced when `force` (Re-analyze) is set.
enum SidecarOwnership {
    enum Analyzer: String, Sendable {
        case lite = "srdp-lite"
        case butter = "butter"
        case liteButter = "butter+lite"
        case unknown

        var label: String {
            switch self {
            case .lite: return "srdp-lite"
            case .butter: return "butter"
            case .liteButter: return "butter+lite"
            case .unknown: return "unknown"
            }
        }

        init(analyzerField: String?) {
            switch analyzerField?.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "srdp-lite": self = .lite
            case "butter+lite": self = .liteButter
            case "butter": self = .butter
            case .none, .some(""): self = .unknown
            default: self = .unknown
            }
        }

        /// What this app engine writes into `analyzer:`.
        init(engine: AnalysisSettings.Engine) {
            switch engine {
            case .lite: self = .lite
            case .butter: self = .butter
            case .liteButter: self = .liteButter
            }
        }
    }

    enum Decision: Sendable {
        case write
        /// Existing sidecar must not be replaced without Re-analyze.
        case skip(existing: Analyzer)
    }

    /// Reads only the `analyzer:` scalar from a sidecar (cheap string scan).
    static func peekAnalyzer(yamlPath: String) -> Analyzer? {
        guard FileManager.default.fileExists(atPath: yamlPath) else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: yamlPath), options: [.mappedIfSafe]) else {
            return .unknown
        }
        let text = YAMLValues.keepingTopLevelKeys(["analyzer"], in: data)
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("analyzer:") else { continue }
            var value = trimmed.dropFirst("analyzer:".count).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") || value.hasPrefix("'") {
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            return Analyzer(analyzerField: String(value))
        }
        // Pre-engine Butter sidecars have no analyzer key.
        return .unknown
    }

    /// Whether `writing` may replace the file at `yamlPath`.
    static func decision(yamlPath: String, writing: Analyzer, force: Bool) -> Decision {
        guard let existing = peekAnalyzer(yamlPath: yamlPath) else { return .write }
        if force { return .write }
        // Same analyzer without force: still skip — Analyze is for missing YAML only.
        _ = writing
        return .skip(existing: existing)
    }

    static func skipMessage(fileName: String, existing: Analyzer) -> String {
        "skipped \(fileName): existing \(existing.label) sidecar; Re-analyze to replace"
    }

    static func replaceMessage(fileName: String, previous: Analyzer, writing: Analyzer) -> String {
        "replacing \(fileName): \(previous.label) → \(writing.label)"
    }

    /// Thrown when a write is refused because a sidecar already exists and `force` is false.
    struct SkipError: Error, LocalizedError {
        let existing: Analyzer
        var errorDescription: String? {
            "existing \(existing.label) sidecar; Re-analyze to replace"
        }
    }
}
