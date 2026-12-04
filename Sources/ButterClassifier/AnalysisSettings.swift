import Foundation

/// Limits for the analyzer worker pool. Caps are conservative on small
/// machines; on machines with plenty of RAM we allow modest CPU
/// oversubscription since analysis mixes compute with file I/O.
enum AnalysisSettings {
    private static let bytesPerWorkerSmall: UInt64 = 800 * 1024 * 1024
    private static let bytesPerWorkerLarge: UInt64 = 600 * 1024 * 1024
    private static let reservedBytesSmall: UInt64 = 10 * 1024 * 1024 * 1024
    private static let reservedBytesLarge: UInt64 = 8 * 1024 * 1024 * 1024
    private static let largeMemoryThreshold: UInt64 = 32 * 1024 * 1024 * 1024

    private static var isLargeMemoryMachine: Bool {
        ProcessInfo.processInfo.physicalMemory >= largeMemoryThreshold
    }

    /// Maximum parallel workers that stay within CPU and RAM limits.
    static var safeMaxParallelWorkers: Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let physical = ProcessInfo.processInfo.physicalMemory
        let reserved = isLargeMemoryMachine ? reservedBytesLarge : reservedBytesSmall
        let perWorker = isLargeMemoryMachine ? bytesPerWorkerLarge : bytesPerWorkerSmall
        let available = physical > reserved ? physical - reserved : physical / 2
        var memoryCap = max(1, Int(available / perWorker))

        if physical < 12 * 1024 * 1024 * 1024 {
            memoryCap = min(memoryCap, 2)
        } else if physical < 24 * 1024 * 1024 * 1024 {
            memoryCap = min(memoryCap, 4)
        }

        // On high-RAM machines, allow up to 2× core count — workers often wait
        // on disk I/O and Activity Monitor shows headroom below core count.
        let cpuCap = isLargeMemoryMachine ? min(memoryCap, max(cores, cores * 2)) : cores
        return max(1, min(cpuCap, memoryCap))
    }

    static var defaultParallelWorkers: Int { safeMaxParallelWorkers }

    static func parallelWorkerOptions() -> [Int] {
        let max = safeMaxParallelWorkers
        guard max > 1 else { return [1] }
        var options = Set([1, 2, max])
        var n = 2
        while n < max {
            options.insert(n)
            n += n < 8 ? 1 : (n < 16 ? 2 : 4)
        }
        return options.sorted()
    }

    static func clamp(_ value: Int) -> Int {
        min(max(value, 1), safeMaxParallelWorkers)
    }

    /// How many onsets the analyzer keeps; mirrors ONSET_DENSITIES in audio_analyzer.py.
    enum OnsetDensity: String, CaseIterable, Identifiable {
        case relax = "RELAX", loose = "LOOSE", med = "MED", tight = "TIGHT", busy = "BUSY"
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    /// `leveled` adds the band-leveled detector for gentle attacks (pads, swells).
    enum OnsetMode: String, CaseIterable, Identifiable {
        case standard, leveled
        var id: String { rawValue }
        var label: String { self == .standard ? "Standard" : "Leveled (gentle attacks)" }
    }

    /// Which analyzer writes the sidecar.
    enum Engine: String, CaseIterable, Identifiable {
        /// Full Python analysis with Butter's onset detection.
        case butter
        /// In-app SRDP-lite only: instant, no Python; no MFCC/chroma/swing/LUFS.
        case lite
        /// Full Python analysis around onsets chosen by SRDP-lite.
        case liteButter = "lite+butter"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .butter: return "Butter"
            case .lite: return "Lite (fast, no Python)"
            case .liteButter: return "Lite + Butter (lite onsets, full analysis)"
            }
        }
        var shortLabel: String {
            switch self {
            case .butter: return "Butter"
            case .lite: return "Lite"
            case .liteButter: return "Lite+Butter"
            }
        }
        /// The engine named by a sidecar's `analyzer:` key; sidecars older than engines are Butter.
        init(analyzer: String?) {
            switch analyzer {
            case "srdp-lite": self = .lite
            case "butter+lite": self = .liteButter
            default: self = .butter
            }
        }
        /// Lite picks the onsets, so a lite preview shows what a re-scan will keep.
        var previewsWithLite: Bool { self != .butter }
    }

    static let engineKey = "analysisEngine"

    static var engine: Engine {
        UserDefaults.standard.string(forKey: engineKey).flatMap(Engine.init) ?? .butter
    }

    /// When on, a forced re-analyze drops `onset_times` from the edits sidecar so the new
    /// analysis onsets show (edited onsets otherwise always win).
    static let reanalyzeReplacesEditedOnsetsKey = "reanalyzeReplacesEditedOnsets"

    static var reanalyzeReplacesEditedOnsets: Bool {
        UserDefaults.standard.object(forKey: reanalyzeReplacesEditedOnsetsKey) as? Bool ?? true
    }

    static let onsetDensityKey = "onsetDensity"
    static let onsetModeKey = "onsetMode"

    static var onsetDensity: OnsetDensity {
        UserDefaults.standard.string(forKey: onsetDensityKey).flatMap(OnsetDensity.init) ?? .med
    }

    static var onsetMode: OnsetMode {
        UserDefaults.standard.string(forKey: onsetModeKey).flatMap(OnsetMode.init) ?? .standard
    }

    /// Reads the saved parallel-worker preference, falling back to the default.
    static func resolvedParallelWorkers() -> Int {
        let stored = UserDefaults.standard.integer(forKey: "parallelWorkers")
        if stored <= 0 { return defaultParallelWorkers }
        return clamp(stored)
    }
}
