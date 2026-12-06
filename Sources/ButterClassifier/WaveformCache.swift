import Foundation

struct CachedSpectralData {
    var duration: Double?
    var rms: [Double]
    var spectralCentroids: [Double]
    var spectralRolloff: [Double]
    var spectralFlatness: [Double]
    var spectralContrast: [Double]
    var zeroCrossingRate: [Double]
    var chroma: [[Double]]
    var chromaSmooth: [(hue: Double, saturation: Double, lightness: Double)]
    var timbreSmooth: [(hue: Double, saturation: Double, lightness: Double)]
}

/// In-memory + on-disk cache for decoded waveform peaks and upsampled spectral data.
/// Sidecar files live next to each sample, matching the YAML naming pattern:
///   `sample.wav` → `sample.wav.yaml`, `sample.wav.wfc`, `sample.wav.sfc`, `sample.wav.stf`
actor WaveformCache {
    static let shared = WaveformCache()

    private var waveformMemory: [String: WaveformData] = [:]
    private var waveformOrder: [String] = []
    private var stereoMemory: [String: StereoWaveformData] = [:]
    private var stereoOrder: [String] = []
    private var spectralMemory: [String: (yamlModifiedAt: Date, data: CachedSpectralData)] = [:]
    private var spectralOrder: [String] = []
    private var spectrogramMemory: [String: (audioModifiedAt: Date, fingerprint: UInt64, data: SpectrogramData)] = [:]
    private var spectrogramOrder: [String] = []
    private var inFlightWaveforms: [String: Task<WaveformData, Never>] = [:]
    private var inFlightSpectrograms: [String: Task<SpectrogramData?, Never>] = [:]

    private static let maxWaveformEntries = 256
    private static let maxStereoEntries = 128
    private static let maxSpectralEntries = 128
    private static let maxSpectrogramEntries = 48
    /// Bump when spectrogram compute/format changes so in-memory entries invalidate.
    private static let spectrogramAlgoVersion = 5

    private func touchOrder(_ key: String, in order: inout [String]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    private func storeLRU<Value>(
        _ value: Value,
        forKey key: String,
        dict: inout [String: Value],
        order: inout [String],
        limit: Int
    ) {
        dict[key] = value
        touchOrder(key, in: &order)
        while order.count > limit {
            let evicted = order.removeFirst()
            dict.removeValue(forKey: evicted)
        }
    }

    func waveform(for url: URL, mode: WaveformMode) async -> WaveformData {
        switch mode {
        case .original:
            let canonical = await loadCanonicalWaveform(url: url)
            guard canonical.mins.count > 0 else { return canonical }
            return WaveformLoader.subsample(canonical, to: WaveformLoader.displayBins)
        case .supersample:
            return await loadSupersampleWaveform(url: url)
        case .stereoOverlay:
            // Mono envelope for duration/fallback; stereo channels live in `stereoWaveform`.
            let stereo = await stereoWaveform(for: url)
            return stereo.left
        default:
            return await loadCanonicalWaveform(url: url)
        }
    }

    func stereoWaveform(for url: URL) async -> StereoWaveformData {
        let bins = WaveformLoader.displayBins
        let key = "\(cacheKey(url: url, bins: bins))|stereo"
        if let cached = stereoMemory[key] {
            touchOrder(key, in: &stereoOrder)
            return cached
        }

        if let disk = readStereoWaveformDiskCache(for: url) {
            storeLRU(disk, forKey: key, dict: &stereoMemory, order: &stereoOrder, limit: Self.maxStereoEntries)
            return disk
        }

        let audioPath = url.path
        let decoded = await Task.detached(priority: .userInitiated) {
            try? WaveformLoader.loadStereo(url: URL(fileURLWithPath: audioPath), bins: bins)
        }.value ?? .empty

        storeLRU(decoded, forKey: key, dict: &stereoMemory, order: &stereoOrder, limit: Self.maxStereoEntries)
        if !decoded.isEmpty {
            writeStereoWaveformDiskCache(for: url, data: decoded)
        }
        return decoded
    }

    func spectrogram(for audioURL: URL, settings: SpectrogramSettings = .load()) async -> SpectrogramData? {
        let fingerprint = settings.fingerprint
        let key = "\(audioURL.path)|stf\(Self.spectrogramAlgoVersion)|\(fingerprint)"
        let audioModifiedAt = fileModificationDate(audioURL) ?? .distantPast
        if let cached = spectrogramMemory[key],
           cached.audioModifiedAt == audioModifiedAt,
           cached.fingerprint == fingerprint {
            touchOrder(key, in: &spectrogramOrder)
            return cached.data
        }

        if let disk = readSpectrogramDiskCache(audioURL: audioURL, fingerprint: fingerprint) {
            storeLRU(
                (audioModifiedAt: audioModifiedAt, fingerprint: fingerprint, data: disk),
                forKey: key,
                dict: &spectrogramMemory,
                order: &spectrogramOrder,
                limit: Self.maxSpectrogramEntries
            )
            return disk
        }

        if let running = inFlightSpectrograms[key] {
            return await running.value
        }

        let path = audioURL.path
        let settingsCopy = settings
        let task = Task.detached(priority: .utility) { () -> SpectrogramData? in
            try? STFTSpectrogram.compute(url: URL(fileURLWithPath: path), settings: settingsCopy)
        }
        inFlightSpectrograms[key] = task
        let computed = await task.value
        inFlightSpectrograms.removeValue(forKey: key)
        guard let computed, !computed.isEmpty else { return nil }

        storeLRU(
            (audioModifiedAt: audioModifiedAt, fingerprint: fingerprint, data: computed),
            forKey: key,
            dict: &spectrogramMemory,
            order: &spectrogramOrder,
            limit: Self.maxSpectrogramEntries
        )
        writeSpectrogramDiskCache(audioURL: audioURL, fingerprint: fingerprint, data: computed)
        return computed
    }

    /// Ensure canonical waveform (`.wfc`) and Mel STFT spectrogram (`.stf`) sidecars exist.
    /// Fast no-op when disk caches are already valid.
    func precomputeWaveformAndSpectrogram(for audioURL: URL) async {
        async let wave: WaveformData = waveform(for: audioURL, mode: .original)
        async let spec: SpectrogramData? = spectrogram(for: audioURL)
        _ = await (wave, spec)
    }

    func spectral(for yamlURL: URL, audioURL: URL) async -> CachedSpectralData? {
        let key = yamlURL.path
        let yamlModifiedAt = fileModificationDate(yamlURL) ?? .distantPast
        if let cached = spectralMemory[key], cached.yamlModifiedAt == yamlModifiedAt {
            touchOrder(key, in: &spectralOrder)
            return cached.data
        }

        if let disk = readSpectralDiskCache(audioURL: audioURL, yamlURL: yamlURL) {
            storeLRU(
                (yamlModifiedAt: yamlModifiedAt, data: disk),
                forKey: key,
                dict: &spectralMemory,
                order: &spectralOrder,
                limit: Self.maxSpectralEntries
            )
            return disk
        }

        let yamlPath = yamlURL.path
        let result = await Task.detached(priority: .utility) {
            AnalysisResult.load(from: URL(fileURLWithPath: yamlPath))
        }.value
        guard let result else { return nil }

        let raw = CachedSpectralData(
            duration: result.duration,
            rms: result.rms,
            spectralCentroids: result.spectralCentroids,
            spectralRolloff: result.spectralRolloff,
            spectralFlatness: result.spectralFlatness,
            spectralContrast: result.spectralContrast,
            zeroCrossingRate: result.zeroCrossingRate,
            chroma: result.chroma,
            chromaSmooth: result.chromaSmooth,
            timbreSmooth: result.timbreSmooth
        )
        let upsampled = SpectralUpsampler.upsample(raw, duration: result.duration)
        storeLRU(
            (yamlModifiedAt: yamlModifiedAt, data: upsampled),
            forKey: key,
            dict: &spectralMemory,
            order: &spectralOrder,
            limit: Self.maxSpectralEntries
        )
        writeSpectralDiskCache(audioURL: audioURL, yamlURL: yamlURL, data: upsampled)
        return upsampled
    }

    private func loadCanonicalWaveform(url: URL) async -> WaveformData {
        let bins = WaveformLoader.canonicalBins
        let key = cacheKey(url: url, bins: bins)
        if let cached = waveformMemory[key] {
            touchOrder(key, in: &waveformOrder)
            return cached
        }

        if let disk = readWaveformDiskCache(for: url) {
            storeLRU(disk, forKey: key, dict: &waveformMemory, order: &waveformOrder, limit: Self.maxWaveformEntries)
            return disk
        }

        if let legacy = readLegacyWaveformDiskCache(for: url) {
            storeLRU(legacy, forKey: key, dict: &waveformMemory, order: &waveformOrder, limit: Self.maxWaveformEntries)
            writeWaveformBlob(to: waveformCacheURL(for: url), audioURL: url, data: legacy)
            return legacy
        }

        if let running = inFlightWaveforms[key] {
            return await running.value
        }

        let audioPath = url.path
        let task = Task.detached(priority: .userInitiated) { () -> WaveformData in
            (try? WaveformLoader.load(url: URL(fileURLWithPath: audioPath), bins: bins)) ?? .empty
        }
        inFlightWaveforms[key] = task
        let decoded = await task.value
        inFlightWaveforms.removeValue(forKey: key)

        storeLRU(decoded, forKey: key, dict: &waveformMemory, order: &waveformOrder, limit: Self.maxWaveformEntries)
        if decoded.mins.count > 0 {
            writeWaveformBlob(to: waveformCacheURL(for: url), audioURL: url, data: decoded)
        }
        return decoded
    }

    private func loadSupersampleWaveform(url: URL) async -> WaveformData {
        let bins = WaveformLoader.supersampleBins
        let key = cacheKey(url: url, bins: bins)
        if let cached = waveformMemory[key] {
            touchOrder(key, in: &waveformOrder)
            return cached
        }

        if let disk = readWaveformBlob(from: supersampleCacheURL(for: url), audioURL: url) {
            storeLRU(disk, forKey: key, dict: &waveformMemory, order: &waveformOrder, limit: Self.maxWaveformEntries)
            return disk
        }

        if let running = inFlightWaveforms[key] {
            return await running.value
        }

        let audioPath = url.path
        let task = Task.detached(priority: .userInitiated) { () -> WaveformData in
            (try? WaveformLoader.load(url: URL(fileURLWithPath: audioPath), bins: bins)) ?? .empty
        }
        inFlightWaveforms[key] = task
        let decoded = await task.value
        inFlightWaveforms.removeValue(forKey: key)

        storeLRU(decoded, forKey: key, dict: &waveformMemory, order: &waveformOrder, limit: Self.maxWaveformEntries)
        if decoded.mins.count > 0 {
            writeWaveformBlob(to: supersampleCacheURL(for: url), audioURL: url, data: decoded)
        }
        return decoded
    }

    private func cacheKey(url: URL, bins: Int) -> String {
        let mtime = fileModificationDate(url)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(mtime)|\(bins)"
    }

    private func fileModificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func waveformCacheURL(for audioURL: URL) -> URL {
        URL(fileURLWithPath: audioURL.path + ".wfc")
    }

    private func supersampleCacheURL(for audioURL: URL) -> URL {
        URL(fileURLWithPath: audioURL.path + ".wfx")
    }

    private func spectralCacheURL(for audioURL: URL) -> URL {
        URL(fileURLWithPath: audioURL.path + ".sfc")
    }

    private func spectrogramCacheURL(for audioURL: URL) -> URL {
        URL(fileURLWithPath: audioURL.path + ".stf")
    }

    /// Previous cache location (`sample.wfc`) — migrated to `sample.wav.wfc` on read.
    private func legacyWaveformCacheURL(for audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("wfc")
    }

    private func readLegacyWaveformDiskCache(for audioURL: URL) -> WaveformData? {
        readWaveformBlob(from: legacyWaveformCacheURL(for: audioURL), audioURL: audioURL)
    }

    private func readWaveformDiskCache(for audioURL: URL) -> WaveformData? {
        readWaveformBlob(from: waveformCacheURL(for: audioURL), audioURL: audioURL)
    }

    private func readWaveformBlob(from cacheURL: URL, audioURL: URL) -> WaveformData? {
        guard let data = try? Data(contentsOf: cacheURL), data.count >= 24 else { return nil }
        guard String(data: data.prefix(4), encoding: .ascii) == "WFC1" else { return nil }

        let sourceMtime = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: TimeInterval.self) }
        let audioMtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? -1
        guard abs(sourceMtime - audioMtime) < 0.001 else { return nil }

        let duration = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: Double.self) }
        let binCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self) })
        guard binCount > 0, binCount <= 65_536 else { return nil }

        let header = 24
        let payload = binCount * 2 * MemoryLayout<Float>.size
        guard data.count >= header + payload else { return nil }

        var maxs = [Float](repeating: 0, count: binCount)
        var mins = [Float](repeating: 0, count: binCount)
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            maxs.withUnsafeMutableBytes { dst in
                guard let address = dst.baseAddress else { return }
                memcpy(address, base.advanced(by: header), binCount * MemoryLayout<Float>.size)
            }
            mins.withUnsafeMutableBytes { dst in
                guard let address = dst.baseAddress else { return }
                memcpy(
                    address,
                    base.advanced(by: header + binCount * MemoryLayout<Float>.size),
                    binCount * MemoryLayout<Float>.size
                )
            }
        }
        return WaveformData(mins: mins, maxs: maxs, duration: duration)
    }

    private func writeWaveformDiskCache(for audioURL: URL, data: WaveformData) {
        writeWaveformBlob(to: waveformCacheURL(for: audioURL), audioURL: audioURL, data: data)
    }

    private func writeWaveformBlob(to cacheURL: URL, audioURL: URL, data: WaveformData) {
        let count = data.mins.count
        guard count > 0, count == data.maxs.count else { return }

        var blob = Data()
        blob.append(contentsOf: Array("WFC1".utf8))
        var mtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? 0
        var duration = data.duration
        var binCount = UInt32(count)
        blob.append(Data(bytes: &mtime, count: MemoryLayout<TimeInterval>.size))
        blob.append(Data(bytes: &duration, count: MemoryLayout<Double>.size))
        blob.append(Data(bytes: &binCount, count: MemoryLayout<UInt32>.size))
        data.maxs.withUnsafeBytes { blob.append(contentsOf: $0) }
        data.mins.withUnsafeBytes { blob.append(contentsOf: $0) }

        try? blob.write(to: cacheURL, options: .atomic)
    }

    private func readSpectralDiskCache(audioURL: URL, yamlURL: URL) -> CachedSpectralData? {
        let cacheURL = spectralCacheURL(for: audioURL)
        guard let data = try? Data(contentsOf: cacheURL), data.count >= 36 else { return nil }
        // SFC3 adds FEAT series; SFC2/SFC1 are ignored and rebuilt from YAML.
        guard String(data: data.prefix(4), encoding: .ascii) == "SFC3" else { return nil }

        let yamlMtime = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: TimeInterval.self) }
        let currentYamlMtime = fileModificationDate(yamlURL)?.timeIntervalSince1970 ?? -1
        guard abs(yamlMtime - currentYamlMtime) < 0.001 else { return nil }

        let frameCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) })
        guard frameCount > 0, frameCount <= 16_384 else { return nil }

        let duration = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Double.self) }
        let pitchClasses = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self) })
        guard pitchClasses == 12 else { return nil }

        let header = 28
        let rmsBytes = frameCount * MemoryLayout<Float>.size
        let seriesBytes = frameCount * MemoryLayout<Float>.size
        let chromaBytes = frameCount * pitchClasses * MemoryLayout<Float>.size
        let smoothBytes = frameCount * 3 * MemoryLayout<Float>.size
        let timbreBytes = frameCount * 3 * MemoryLayout<Float>.size
        // rms + centroids + rolloff + flatness + contrast + zcr + chroma + smooth + timbre
        let payload = rmsBytes + seriesBytes * 5 + chromaBytes + smoothBytes + timbreBytes
        guard data.count >= header + payload else { return nil }

        func readFloats(offset: Int, count: Int) -> [Double] {
            var values = [Float](repeating: 0, count: count)
            data.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                values.withUnsafeMutableBytes { dst in
                    guard let address = dst.baseAddress else { return }
                    memcpy(address, base.advanced(by: offset), count * MemoryLayout<Float>.size)
                }
            }
            return values.map(Double.init)
        }

        func hslFrames(from flat: [Double]) -> [(hue: Double, saturation: Double, lightness: Double)] {
            (0..<frameCount).map { frame in
                let base = frame * 3
                return (hue: flat[base], saturation: flat[base + 1], lightness: flat[base + 2])
            }
        }

        var offset = header
        let rms = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let centroids = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let rolloff = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let flatness = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let contrast = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let zcr = readFloats(offset: offset, count: frameCount)
        offset += seriesBytes
        let chromaFlat = readFloats(offset: offset, count: frameCount * pitchClasses)
        offset += chromaBytes
        let smoothFlat = readFloats(offset: offset, count: frameCount * 3)
        offset += smoothBytes
        let timbreFlat = readFloats(offset: offset, count: frameCount * 3)

        let chroma: [[Double]] = (0..<frameCount).map { frame in
            let base = frame * pitchClasses
            return Array(chromaFlat[base..<(base + pitchClasses)])
        }

        return CachedSpectralData(
            duration: duration,
            rms: rms,
            spectralCentroids: centroids,
            spectralRolloff: rolloff,
            spectralFlatness: flatness,
            spectralContrast: contrast,
            zeroCrossingRate: zcr,
            chroma: chroma,
            chromaSmooth: hslFrames(from: smoothFlat),
            timbreSmooth: hslFrames(from: timbreFlat)
        )
    }

    private func writeSpectralDiskCache(audioURL: URL, yamlURL: URL, data: CachedSpectralData) {
        let frameCount = max(
            data.chroma.count, data.chromaSmooth.count, data.timbreSmooth.count, data.rms.count,
            data.spectralCentroids.count, data.spectralRolloff.count, data.spectralFlatness.count,
            data.spectralContrast.count, data.zeroCrossingRate.count
        )
        guard frameCount > 0,
              data.rms.count == frameCount,
              data.spectralCentroids.count == frameCount else { return }

        func padded(_ values: [Double]) -> [Float] {
            (0..<frameCount).map { i in Float(i < values.count ? values[i] : 0) }
        }

        let pitchClasses = 12
        var blob = Data()
        blob.append(contentsOf: Array("SFC3".utf8))
        var yamlMtime = fileModificationDate(yamlURL)?.timeIntervalSince1970 ?? 0
        var frameCount32 = UInt32(frameCount)
        var duration = data.duration ?? 0
        var pitchCount32 = UInt32(pitchClasses)
        blob.append(Data(bytes: &yamlMtime, count: MemoryLayout<TimeInterval>.size))
        blob.append(Data(bytes: &frameCount32, count: MemoryLayout<UInt32>.size))
        blob.append(Data(bytes: &duration, count: MemoryLayout<Double>.size))
        blob.append(Data(bytes: &pitchCount32, count: MemoryLayout<UInt32>.size))

        appendFloats(padded(data.rms), to: &blob)
        appendFloats(padded(data.spectralCentroids), to: &blob)
        appendFloats(padded(data.spectralRolloff), to: &blob)
        appendFloats(padded(data.spectralFlatness), to: &blob)
        appendFloats(padded(data.spectralContrast), to: &blob)
        appendFloats(padded(data.zeroCrossingRate), to: &blob)
        let chromaFlat = (0..<frameCount).flatMap { frame in
            let row = frame < data.chroma.count ? data.chroma[frame] : []
            return (0..<pitchClasses).map { pitch in
                Float(pitch < row.count ? row[pitch] : 0)
            }
        }
        appendFloats(chromaFlat, to: &blob)
        let smoothFlat = (0..<frameCount).flatMap { frame -> [Float] in
            guard frame < data.chromaSmooth.count else { return [0, 0, 0] }
            let f = data.chromaSmooth[frame]
            return [Float(f.hue), Float(f.saturation), Float(f.lightness)]
        }
        appendFloats(smoothFlat, to: &blob)
        let timbreFlat = (0..<frameCount).flatMap { frame -> [Float] in
            guard frame < data.timbreSmooth.count else { return [0, 0, 0] }
            let f = data.timbreSmooth[frame]
            return [Float(f.hue), Float(f.saturation), Float(f.lightness)]
        }
        appendFloats(timbreFlat, to: &blob)

        try? blob.write(to: spectralCacheURL(for: audioURL), options: .atomic)
    }

    private func appendFloats(_ values: [Float], to blob: inout Data) {
        values.withUnsafeBytes { blob.append(contentsOf: $0) }
    }

    // MARK: - Stereo waveform disk cache (WFC2)

    private func stereoWaveformCacheURL(for audioURL: URL) -> URL {
        URL(fileURLWithPath: audioURL.path + ".wfc2")
    }

    private func readStereoWaveformDiskCache(for audioURL: URL) -> StereoWaveformData? {
        let cacheURL = stereoWaveformCacheURL(for: audioURL)
        guard let data = try? Data(contentsOf: cacheURL), data.count >= 28 else { return nil }
        guard String(data: data.prefix(4), encoding: .ascii) == "WFC2" else { return nil }

        let sourceMtime = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: TimeInterval.self) }
        let audioMtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? -1
        guard abs(sourceMtime - audioMtime) < 0.001 else { return nil }

        let duration = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: Double.self) }
        let binCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self) })
        guard binCount > 0, binCount <= 16_384 else { return nil }

        let header = 24
        let channelBytes = binCount * 2 * MemoryLayout<Float>.size
        guard data.count >= header + channelBytes * 2 else { return nil }

        func readChannel(at offset: Int) -> WaveformData {
            var maxs = [Float](repeating: 0, count: binCount)
            var mins = [Float](repeating: 0, count: binCount)
            data.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                maxs.withUnsafeMutableBytes { dst in
                    guard let address = dst.baseAddress else { return }
                    memcpy(address, base.advanced(by: offset), binCount * MemoryLayout<Float>.size)
                }
                mins.withUnsafeMutableBytes { dst in
                    guard let address = dst.baseAddress else { return }
                    memcpy(
                        address,
                        base.advanced(by: offset + binCount * MemoryLayout<Float>.size),
                        binCount * MemoryLayout<Float>.size
                    )
                }
            }
            return WaveformData(mins: mins, maxs: maxs, duration: duration)
        }

        let left = readChannel(at: header)
        let right = readChannel(at: header + channelBytes)
        return StereoWaveformData(left: left, right: right, duration: duration)
    }

    private func writeStereoWaveformDiskCache(for audioURL: URL, data: StereoWaveformData) {
        let count = data.left.mins.count
        guard count > 0,
              count == data.left.maxs.count,
              count == data.right.mins.count,
              count == data.right.maxs.count else { return }

        var blob = Data()
        blob.append(contentsOf: Array("WFC2".utf8))
        var mtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? 0
        var duration = data.duration
        var binCount = UInt32(count)
        blob.append(Data(bytes: &mtime, count: MemoryLayout<TimeInterval>.size))
        blob.append(Data(bytes: &duration, count: MemoryLayout<Double>.size))
        blob.append(Data(bytes: &binCount, count: MemoryLayout<UInt32>.size))
        data.left.maxs.withUnsafeBytes { blob.append(contentsOf: $0) }
        data.left.mins.withUnsafeBytes { blob.append(contentsOf: $0) }
        data.right.maxs.withUnsafeBytes { blob.append(contentsOf: $0) }
        data.right.mins.withUnsafeBytes { blob.append(contentsOf: $0) }

        try? blob.write(to: stereoWaveformCacheURL(for: audioURL), options: .atomic)
    }

    // MARK: - Spectrogram disk cache (STF2 — Mel STFT + settings fingerprint)

    private func readSpectrogramDiskCache(audioURL: URL, fingerprint: UInt64) -> SpectrogramData? {
        let cacheURL = spectrogramCacheURL(for: audioURL)
        guard let data = try? Data(contentsOf: cacheURL), data.count >= 56 else { return nil }
        guard String(data: data.prefix(4), encoding: .ascii) == "STF2" else { return nil }

        let sourceMtime = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: TimeInterval.self) }
        let audioMtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? -1
        guard abs(sourceMtime - audioMtime) < 0.001 else { return nil }

        let storedFingerprint = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt64.self) }
        guard storedFingerprint == fingerprint else { return nil }

        let duration = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: Double.self) }
        let sampleRate = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: Double.self) }
        let bandCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 36, as: UInt32.self) })
        let frameCount = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self) })
        let hopSamples = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 44, as: UInt32.self) })
        let minDB = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 48, as: Float.self) }
        let maxDB = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 52, as: Float.self) }

        guard bandCount > 0, bandCount <= 512,
              frameCount > 0, frameCount <= 500_000 else { return nil }

        let header = 56
        let payload = bandCount * frameCount * MemoryLayout<Float>.size
        guard data.count >= header + payload else { return nil }

        var powers = [Float](repeating: 0, count: bandCount * frameCount)
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            powers.withUnsafeMutableBytes { dst in
                guard let address = dst.baseAddress else { return }
                memcpy(address, base.advanced(by: header), payload)
            }
        }

        return SpectrogramData(
            duration: duration,
            sampleRate: sampleRate,
            bandCount: bandCount,
            frameCount: frameCount,
            hopSamples: hopSamples,
            powersDB: powers,
            minDB: minDB,
            maxDB: maxDB
        )
    }

    private func writeSpectrogramDiskCache(audioURL: URL, fingerprint: UInt64, data: SpectrogramData) {
        guard !data.isEmpty,
              data.powersDB.count == data.bandCount * data.frameCount else { return }

        var blob = Data()
        blob.append(contentsOf: Array("STF2".utf8))
        var mtime = fileModificationDate(audioURL)?.timeIntervalSince1970 ?? 0
        var fp = fingerprint
        var duration = data.duration
        var sampleRate = data.sampleRate
        var bandCount = UInt32(data.bandCount)
        var frameCount = UInt32(data.frameCount)
        var hopSamples = UInt32(data.hopSamples)
        var minDB = data.minDB
        var maxDB = data.maxDB
        blob.append(Data(bytes: &mtime, count: MemoryLayout<TimeInterval>.size))
        blob.append(Data(bytes: &fp, count: MemoryLayout<UInt64>.size))
        blob.append(Data(bytes: &duration, count: MemoryLayout<Double>.size))
        blob.append(Data(bytes: &sampleRate, count: MemoryLayout<Double>.size))
        blob.append(Data(bytes: &bandCount, count: MemoryLayout<UInt32>.size))
        blob.append(Data(bytes: &frameCount, count: MemoryLayout<UInt32>.size))
        blob.append(Data(bytes: &hopSamples, count: MemoryLayout<UInt32>.size))
        blob.append(Data(bytes: &minDB, count: MemoryLayout<Float>.size))
        blob.append(Data(bytes: &maxDB, count: MemoryLayout<Float>.size))
        data.powersDB.withUnsafeBytes { blob.append(contentsOf: $0) }

        try? blob.write(to: spectrogramCacheURL(for: audioURL), options: .atomic)
    }
}
