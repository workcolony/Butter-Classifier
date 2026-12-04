import Foundation
import AVFoundation

/// Sample-accurate zero-crossing lookup for snap-on-commit editing (#1).
struct ZeroCrossingIndex: Sendable {
    enum Prefer: Sendable {
        case nearest
        case rising
        case falling
        /// Prefer the same crossing polarity as at `time` (loop end ↔ start).
        case matching(time: Double)
    }

    let sampleRate: Double
    let duration: Double
    /// Crossing times in seconds, strictly increasing.
    private let times: [Double]
    /// `true` = rising (− → +), `false` = falling.
    private let rising: [Bool]

    var isEmpty: Bool { times.isEmpty }

    static let defaultWindowMs = 6.0

    static func build(samples: [Float], sampleRate: Double) -> ZeroCrossingIndex {
        guard sampleRate > 0, samples.count > 1 else {
            return ZeroCrossingIndex(sampleRate: max(sampleRate, 1), duration: 0, times: [], rising: [])
        }
        let duration = Double(samples.count) / sampleRate
        var times: [Double] = []
        var risingFlags: [Bool] = []
        times.reserveCapacity(samples.count / 32)
        risingFlags.reserveCapacity(samples.count / 32)

        var prev = samples[0]
        for i in 1..<samples.count {
            let cur = samples[i]
            if prev == 0 && cur == 0 {
                prev = cur
                continue
            }
            let crossed = (prev <= 0 && cur > 0) || (prev >= 0 && cur < 0) || (prev < 0 && cur == 0) || (prev > 0 && cur == 0)
            if crossed {
                // Linear interpolate to the zero between prev and cur.
                let denom = cur - prev
                let frac = abs(denom) > 1e-12 ? Double(-prev / denom) : 0
                let t = (Double(i - 1) + min(1, max(0, frac))) / sampleRate
                let isRising = cur > prev || (cur == prev && cur > 0)
                if times.last.map({ t - $0 > 1.0 / sampleRate }) ?? true {
                    times.append(t)
                    risingFlags.append(isRising || (prev < 0 && cur >= 0))
                }
            }
            prev = cur
        }
        return ZeroCrossingIndex(sampleRate: sampleRate, duration: duration, times: times, rising: risingFlags)
    }

    static func build(url: URL) throws -> ZeroCrossingIndex {
        let decoded = try WaveformLoader.decodeMono(url: url)
        return build(samples: decoded.samples, sampleRate: decoded.sampleRate)
    }

    func snap(_ time: Double, windowMs: Double = defaultWindowMs, prefer: Prefer = .nearest) -> Double {
        guard !times.isEmpty, duration > 0 else { return min(max(0, time), duration) }
        let clamped = min(max(0, time), duration)
        let window = max(0.001, windowMs / 1000)
        let lo = clamped - window
        let hi = clamped + window

        let wantRising: Bool?
        switch prefer {
        case .nearest: wantRising = nil
        case .rising: wantRising = true
        case .falling: wantRising = false
        case .matching(let other):
            wantRising = direction(at: other)
        }

        var bestIdx: Int?
        var bestDist = Double.infinity
        // Binary search lower bound for lo.
        var left = 0
        var right = times.count
        while left < right {
            let mid = (left + right) / 2
            if times[mid] < lo { left = mid + 1 } else { right = mid }
        }
        var i = left
        while i < times.count, times[i] <= hi {
            if let wantRising, rising[i] != wantRising {
                i += 1
                continue
            }
            let dist = abs(times[i] - clamped)
            if dist < bestDist {
                bestDist = dist
                bestIdx = i
            }
            i += 1
        }

        // If polarity filter found nothing in-window, fall back to nearest any polarity.
        if bestIdx == nil, wantRising != nil {
            return snap(clamped, windowMs: windowMs, prefer: .nearest)
        }
        guard let bestIdx else { return clamped }
        return times[bestIdx]
    }

    private func direction(at time: Double) -> Bool? {
        guard !times.isEmpty else { return nil }
        var left = 0
        var right = times.count - 1
        var best = 0
        var bestDist = Double.infinity
        while left <= right {
            let mid = (left + right) / 2
            let dist = abs(times[mid] - time)
            if dist < bestDist {
                bestDist = dist
                best = mid
            }
            if times[mid] < time {
                left = mid + 1
            } else if times[mid] > time {
                right = mid - 1
            } else {
                return rising[mid]
            }
        }
        // Also check neighbors from binary search landing.
        for idx in max(0, best - 1)...min(times.count - 1, best + 1) {
            let dist = abs(times[idx] - time)
            if dist < bestDist {
                bestDist = dist
                best = idx
            }
        }
        return rising[best]
    }
}

/// In-memory zero-crossing indexes keyed by audio path + mtime.
actor ZeroCrossingCache {
    static let shared = ZeroCrossingCache()

    private var memory: [String: (mtime: Date?, index: ZeroCrossingIndex)] = [:]

    func index(for url: URL) async -> ZeroCrossingIndex? {
        let path = url.path
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
        if let cached = memory[path], cached.mtime == mtime {
            return cached.index
        }
        let built = await Task.detached(priority: .utility) { () -> ZeroCrossingIndex? in
            try? ZeroCrossingIndex.build(url: URL(fileURLWithPath: path))
        }.value
        guard let built else { return nil }
        memory[path] = (mtime, built)
        return built
    }

    func invalidate(path: String) {
        memory.removeValue(forKey: path)
    }
}
