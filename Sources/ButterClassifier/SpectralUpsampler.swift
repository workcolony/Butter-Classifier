import Foundation

enum SpectralUpsampler {
    static let displayFrames = WaveformLoader.canonicalBins

    static func upsample(_ raw: CachedSpectralData, duration: Double?) -> CachedSpectralData {
        let sourceFrames = max(
            raw.chroma.count,
            raw.rms.count,
            raw.spectralCentroids.count,
            raw.spectralRolloff.count,
            raw.spectralFlatness.count,
            raw.spectralContrast.count,
            raw.zeroCrossingRate.count,
            raw.chromaSmooth.count,
            raw.timbreSmooth.count
        )
        guard sourceFrames > 1 else { return raw }

        let target = displayFrames

        return CachedSpectralData(
            duration: duration ?? raw.duration,
            rms: resample1D(raw.rms, to: target),
            spectralCentroids: resample1D(raw.spectralCentroids, to: target),
            spectralRolloff: resample1D(raw.spectralRolloff, to: target),
            spectralFlatness: resample1D(raw.spectralFlatness, to: target),
            spectralContrast: resample1D(raw.spectralContrast, to: target),
            zeroCrossingRate: resample1D(raw.zeroCrossingRate, to: target),
            chroma: resampleChroma(raw.chroma, to: target),
            chromaSmooth: resampleSmooth(raw.chromaSmooth, to: target),
            timbreSmooth: resampleSmooth(raw.timbreSmooth, to: target)
        )
    }

    private static func resample1D(_ values: [Double], to count: Int) -> [Double] {
        guard !values.isEmpty else { return Array(repeating: 0, count: count) }
        if values.count == 1 { return Array(repeating: values[0], count: count) }
        return (0..<count).map { sample(values, index: $0, target: count) }
    }

    private static func resampleChroma(_ chroma: [[Double]], to count: Int) -> [[Double]] {
        let n = chroma.count
        guard n > 0 else { return [] }
        let pitchClasses = 12
        if n == 1 {
            let row = (0..<pitchClasses).map { p in p < chroma[0].count ? chroma[0][p] : 0 }
            return Array(repeating: row, count: count)
        }
        return (0..<count).map { frame in
            let pos = Double(frame) / Double(max(1, count - 1)) * Double(n - 1)
            let i0 = min(max(0, Int(pos)), n - 2)
            let i1 = i0 + 1
            let frac = pos - Double(i0)
            let row0 = chroma[i0]
            let row1 = chroma[i1]
            return (0..<pitchClasses).map { pitch in
                let a = pitch < row0.count ? row0[pitch] : 0
                let b = pitch < row1.count ? row1[pitch] : 0
                return a * (1 - frac) + b * frac
            }
        }
    }

    private static func resampleSmooth(
        _ frames: [(hue: Double, saturation: Double, lightness: Double)],
        to count: Int
    ) -> [(hue: Double, saturation: Double, lightness: Double)] {
        let n = frames.count
        guard n > 0 else { return [] }
        if n == 1 {
            return Array(repeating: frames[0], count: count)
        }
        return (0..<count).map { i in
            let pos = Double(i) / Double(max(1, count - 1)) * Double(n - 1)
            let idx = min(max(0, Int(pos)), n - 2)
            let frac = pos - Double(idx)
            let a = frames[idx]
            let b = frames[idx + 1]
            var delta = (b.hue - a.hue).truncatingRemainder(dividingBy: 360)
            if delta > 180 { delta -= 360 }
            if delta < -180 { delta += 360 }
            var hue = (a.hue + delta * frac).truncatingRemainder(dividingBy: 360)
            if hue < 0 { hue += 360 }
            return (
                hue: hue,
                saturation: a.saturation * (1 - frac) + b.saturation * frac,
                lightness: a.lightness * (1 - frac) + b.lightness * frac
            )
        }
    }

    private static func sample(_ values: [Double], index: Int, target: Int) -> Double {
        let n = values.count
        let pos = Double(index) / Double(max(1, target - 1)) * Double(max(1, n - 1))
        let idx = min(max(0, Int(pos)), n - 2)
        let frac = pos - Double(idx)
        return values[idx] * (1 - frac) + values[idx + 1] * frac
    }
}
