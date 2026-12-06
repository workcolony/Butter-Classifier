import Foundation
import Accelerate

/// Mel spectrogram via windowed STFT (Accelerate vDSP) + triangular Mel filterbank.
enum STFTSpectrogram {
    static let longFileSeconds: Double = 90
    static let fMinHz: Double = 32.7
    static let fMaxCapHz: Double = 16_000

    static func compute(url: URL, settings: SpectrogramSettings = .load()) throws -> SpectrogramData {
        let decoded = try SpectrogramSupport.decodeMono(url: url)
        guard decoded.frameCount > 0 else { return .empty }

        let fftSize = settings.fftSize.rawValue
        let baseHop = max(1, fftSize / settings.overlap.hopDivisor)
        let duration = Double(decoded.frameCount) / decoded.sampleRate
        let hop: Int = {
            if settings.highQuality { return baseHop }
            // Coarsen long files by ~2× unless HQ is forced.
            return duration > longFileSeconds ? max(1, baseHop * 2) : baseHop
        }()
        let fMax = min(fMaxCapHz, decoded.sampleRate * 0.5 * 0.98)
        let native = stftMel(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            fftSize: fftSize,
            hopSamples: hop,
            bandCount: settings.melBands.rawValue,
            dynamicRangeDB: settings.dynamicRangeDB.floatValue,
            windowKind: settings.window,
            amplitudeScale: settings.amplitudeScale,
            fMin: fMinHz,
            fMax: fMax
        )
        return SpectrogramSupport.upsample(native, to: SpectrogramSupport.displayFrames)
    }

    // MARK: - STFT + Mel

    private static func makeWindow(kind: SpectrogramSettings.Window, fftSize: Int) -> [Float] {
        var window = [Float](repeating: 0, count: fftSize)
        switch kind {
        case .blackman:
            vDSP_blkman_window(&window, vDSP_Length(fftSize), 0)
        case .hann:
            vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        case .hamming:
            vDSP_hamm_window(&window, vDSP_Length(fftSize), 0)
        case .rectangular:
            for i in 0..<fftSize { window[i] = 1 }
        }
        return window
    }

    private static func stftMel(
        samples: [Float],
        sampleRate: Double,
        fftSize: Int,
        hopSamples: Int,
        bandCount: Int,
        dynamicRangeDB: Float,
        windowKind: SpectrogramSettings.Window,
        amplitudeScale: SpectrogramSettings.AmplitudeScale,
        fMin: Double,
        fMax: Double
    ) -> SpectrogramData {
        let frameCount = samples.count
        let hop = max(1, hopSamples)
        guard frameCount > 0, bandCount > 0, sampleRate > 0, fftSize >= 256 else { return .empty }

        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return .empty
        }
        defer { vDSP_destroy_fftsetup(setup) }

        let window = makeWindow(kind: windowKind, fftSize: fftSize)
        let windowSum = max(Float(1e-6), window.reduce(0, +))
        let powerScale = 1.0 / (windowSum * windowSum)

        let nBins = fftSize / 2 + 1
        let filterbank = melFilterbank(
            sampleRate: sampleRate,
            nFFT: fftSize,
            nMels: bandCount,
            fMin: fMin,
            fMax: fMax
        )

        let outFrames = max(1, (frameCount + hop - 1) / hop)
        var powers = [Float](repeating: 0, count: outFrames * bandCount)

        var frame = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var spectrum = [Float](repeating: 0, count: nBins)
        var melRow = [Float](repeating: 0, count: bandCount)

        var globalMax: Float = 1e-20
        var outFrame = 0
        var pos = 0

        while pos < frameCount && outFrame < outFrames {
            for i in 0..<fftSize { frame[i] = 0 }
            let end = min(pos + fftSize, frameCount)
            let len = end - pos
            for i in 0..<len {
                frame[i] = samples[pos + i] * window[i]
            }

            real.withUnsafeMutableBufferPointer { realBuf in
                imag.withUnsafeMutableBufferPointer { imagBuf in
                    frame.withUnsafeMutableBufferPointer { frameBuf in
                        frameBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPtr in
                            var split = DSPSplitComplex(
                                realp: realBuf.baseAddress!,
                                imagp: imagBuf.baseAddress!
                            )
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(fftSize / 2))
                        }
                    }
                    var split = DSPSplitComplex(
                        realp: realBuf.baseAddress!,
                        imagp: imagBuf.baseAddress!
                    )
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                    spectrum[0] = realBuf[0] * realBuf[0]
                    spectrum[fftSize / 2] = imagBuf[0] * imagBuf[0]
                    for i in 1..<(fftSize / 2) {
                        let r = realBuf[i]
                        let im = imagBuf[i]
                        spectrum[i] = r * r + im * im
                    }
                }
            }

            for i in 0..<nBins {
                spectrum[i] *= powerScale
            }

            for m in 0..<bandCount {
                var sum: Float = 0
                let band = filterbank[m]
                let wCount = band.weights.count
                let baseBin = band.firstBin
                for j in 0..<wCount {
                    sum += band.weights[j] * spectrum[baseBin + j]
                }
                melRow[m] = sum
                if sum > globalMax { globalMax = sum }
            }

            let base = outFrame * bandCount
            for m in 0..<bandCount {
                powers[base + m] = melRow[m]
            }

            outFrame += 1
            pos += hop
        }

        let minDB = -dynamicRangeDB
        var maxDB: Float = minDB
        let ref: Float = {
            switch amplitudeScale {
            case .peakRelative: return max(globalMax, 1e-20)
            case .absolute: return 1.0 // power already ~|X|^2 / N; treat as relative to full-scale
            }
        }()
        for i in 0..<(outFrame * bandCount) {
            let db = 10 * log10(Double(powers[i] / ref) + 1e-20)
            let clipped = Float(max(Double(minDB), min(0, db)))
            powers[i] = clipped
            if clipped > maxDB { maxDB = clipped }
        }
        if maxDB <= minDB { maxDB = 0 }

        return SpectrogramData(
            duration: Double(frameCount) / sampleRate,
            sampleRate: sampleRate,
            bandCount: bandCount,
            frameCount: outFrame,
            hopSamples: hop,
            powersDB: Array(powers.prefix(outFrame * bandCount)),
            minDB: minDB,
            maxDB: maxDB
        )
    }

    private struct SparseMelBand {
        var firstBin: Int
        var weights: [Float]
    }

    private static func melFilterbank(
        sampleRate: Double,
        nFFT: Int,
        nMels: Int,
        fMin: Double,
        fMax: Double
    ) -> [SparseMelBand] {
        let nBins = nFFT / 2 + 1
        let edges = SpectrogramSupport.melFrequencies(count: nMels + 2, fMin: fMin, fMax: fMax)
        guard edges.count == nMels + 2 else {
            return Array(repeating: SparseMelBand(firstBin: 0, weights: []), count: nMels)
        }

        let fftFreqs = (0..<nBins).map { Double($0) * sampleRate / Double(nFFT) }
        var bands: [SparseMelBand] = []
        bands.reserveCapacity(nMels)

        for m in 0..<nMels {
            let left = edges[m]
            let center = edges[m + 1]
            let right = edges[m + 2]
            let rise = max(center - left, 1e-12)
            let fall = max(right - center, 1e-12)
            var firstBin = nBins
            var lastBin = -1
            var dense = [Float](repeating: 0, count: nBins)
            for k in 0..<nBins {
                let f = fftFreqs[k]
                let w: Float
                if f >= left && f <= center {
                    w = Float((f - left) / rise)
                } else if f > center && f <= right {
                    w = Float((right - f) / fall)
                } else {
                    continue
                }
                if w > 0 {
                    dense[k] = w
                    if k < firstBin { firstBin = k }
                    if k > lastBin { lastBin = k }
                }
            }
            if lastBin >= firstBin {
                bands.append(SparseMelBand(firstBin: firstBin, weights: Array(dense[firstBin...lastBin])))
            } else {
                bands.append(SparseMelBand(firstBin: 0, weights: []))
            }
        }
        return bands
    }
}
