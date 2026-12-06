import SwiftUI

/// Scroll/zoom math and viewport coordinate conversion for the waveform editor.
struct WaveformViewport: Equatable {
    let viewportW: CGFloat
    let duration: Double
    let zoom: Double
    let scrollFraction: Double

    var contentW: CGFloat { max(viewportW, viewportW * CGFloat(zoom)) }
    var maxScroll: CGFloat { max(0, contentW - viewportW) }
    var scrollX: CGFloat { CGFloat(min(max(scrollFraction, 0), 1)) * maxScroll }
    var visibleStart: Double { Double(scrollX / max(contentW, 1)) * duration }
    var visibleDuration: Double { Double(viewportW / max(contentW, 1)) * duration }
    var visibleEnd: Double { min(duration, visibleStart + visibleDuration) }

    static let minZoom: Double = 1
    /// Minimum max-zoom even for very short clips.
    static let maxZoomFloor: Double = 128
    /// Hard cap so content width stays practical for rendering/panning.
    static let maxZoomCap: Double = 4096
    /// Visible window at full zoom (~250 ms).
    static let maxZoomTargetVisibleSeconds: Double = 0.25

    /// Maximum horizontal zoom for a clip of the given duration.
    static func maxZoom(duration: Double) -> Double {
        guard duration.isFinite, duration > maxZoomTargetVisibleSeconds else {
            return maxZoomFloor
        }
        let needed = ceil(duration / maxZoomTargetVisibleSeconds)
        return min(maxZoomCap, max(maxZoomFloor, needed))
    }

    /// Maps slider position `t` ∈ [0, 1] → zoom with more travel near 1×.
    static func zoom(fromSlider t: Double, maxZoom: Double) -> Double {
        let maxZ = max(maxZoom, minZoom)
        let clamped = min(1, max(0, t))
        if maxZ <= minZoom { return minZoom }
        return minZoom * pow(maxZ / minZoom, clamped)
    }

    /// Inverse of `zoom(fromSlider:maxZoom:)`.
    static func slider(fromZoom zoom: Double, maxZoom: Double) -> Double {
        let maxZ = max(maxZoom, minZoom)
        let z = min(maxZ, max(minZoom, zoom))
        if maxZ <= minZoom { return 0 }
        return log(z / minZoom) / log(maxZ / minZoom)
    }

    func contentX(for time: Double) -> CGFloat {
        CGFloat(time / max(duration, 0.0001)) * contentW
    }

    func viewportX(for time: Double) -> CGFloat {
        contentX(for: time) - scrollX
    }

    func time(atViewportX x: CGFloat) -> Double {
        let contentX = scrollX + x
        let frac = max(0, min(1, Double(contentX / max(contentW, 1))))
        return frac * duration
    }
}

/// Cached waveform bitmap — only redraws when the visible window or model changes.
struct WaveformCanvasLayer: View, Equatable {
    let mode: WaveformMode
    let theme: ResolvedWaveformTheme
    let model: WaveformRenderModel
    let ribbonTint: GlassTintSource
    let viewportW: CGFloat
    let height: CGFloat
    let visibleStart: Double
    let visibleEnd: Double
    let duration: Double
    let onsets: [Double]
    let activeOnsetIndex: Int?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.mode == rhs.mode
            && lhs.theme == rhs.theme
            && lhs.model == rhs.model
            && lhs.ribbonTint == rhs.ribbonTint
            && lhs.viewportW == rhs.viewportW
            && lhs.height == rhs.height
            && lhs.visibleStart == rhs.visibleStart
            && lhs.visibleEnd == rhs.visibleEnd
            && lhs.duration == rhs.duration
            && lhs.onsets == rhs.onsets
            && lhs.activeOnsetIndex == rhs.activeOnsetIndex
    }

    var body: some View {
        Canvas { ctx, size in
            switch mode {
            case .original, .supersample:
                Self.drawClassicWaveform(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration,
                    filled: true,
                    detailed: mode == .supersample
                )
            case .stereoOverlay:
                Self.drawStereoOverlay(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .glass, .timbre:
                Self.drawGlassWaveform(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    tint: mode == .timbre ? .timbre : .pitch,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .chromagram:
                Self.drawChromagram(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .ribbonPitch, .ribbonTimbre:
                Self.drawRibbon(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    tint: mode == .ribbonTimbre ? .timbre : .pitch,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .bands:
                Self.drawBands(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .feat:
                Self.drawFeat(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            case .spectrogram:
                Self.drawSpectrogram(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    model: model,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            }
            if !onsets.isEmpty {
                Self.drawOnsets(
                    ctx: ctx,
                    size: size,
                    theme: theme,
                    onsets: onsets,
                    activeIndex: activeOnsetIndex,
                    visibleStart: visibleStart,
                    visibleEnd: visibleEnd,
                    duration: duration
                )
            }
        }
        .drawingGroup()
    }

    // MARK: - Drawing

    private static func timeToX(_ time: Double, size: CGSize, visibleStart: Double, visibleEnd: Double) -> CGFloat {
        let span = max(visibleEnd - visibleStart, 0.0001)
        return CGFloat((time - visibleStart) / span) * size.width
    }

    /// How a pixel column samples the time axis.
    private enum ColumnSample {
        /// Zoomed out: peak-aggregate inclusive frames (non-overlapping partitions).
        case aggregate(start: Int, end: Int)
        /// Zoomed in: linear blend between two adjacent frames.
        case lerp(frame0: Int, frame1: Int, frac: Double)
    }

    /// Maps a pixel column onto source frames without gaps or overlapping bins.
    private static func columnSample(
        column: Int,
        pixelColumns: Int,
        startFrame: Int,
        endFrame: Int
    ) -> ColumnSample? {
        let count = endFrame - startFrame + 1
        guard count > 0, pixelColumns > 0, column >= 0, column < pixelColumns else { return nil }

        if count >= pixelColumns {
            let lo = startFrame + Int(floor(Double(column) * Double(count) / Double(pixelColumns)))
            let hi = startFrame + Int(floor(Double(column + 1) * Double(count) / Double(pixelColumns))) - 1
            let binStart = min(endFrame, max(startFrame, lo))
            let binEnd = min(endFrame, max(binStart, hi))
            return .aggregate(start: binStart, end: binEnd)
        }

        // Stretch / interpolate: continuous position across the visible frames.
        let pos = (Double(column) + 0.5) / Double(pixelColumns) * Double(count - 1)
        let i0 = min(count - 1, max(0, Int(floor(pos))))
        let i1 = min(count - 1, i0 + 1)
        let frac = pos - Double(i0)
        return .lerp(frame0: startFrame + i0, frame1: startFrame + i1, frac: frac)
    }

    private static func drawStereoOverlay(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        let stereo = model.stereo
        guard !stereo.isEmpty, duration > 0 else {
            drawClassicWaveform(
                ctx: ctx,
                size: size,
                theme: theme,
                model: model,
                visibleStart: visibleStart,
                visibleEnd: visibleEnd,
                duration: duration,
                filled: true,
                detailed: false
            )
            return
        }
        // R then L so overlap blends via source-over.
        drawChannelEnvelope(
            ctx: ctx,
            size: size,
            data: stereo.right,
            visibleStart: visibleStart,
            visibleEnd: visibleEnd,
            duration: duration,
            fill: theme.stereoRight.opacity(theme.stereoFillOpacity),
            stroke: theme.stereoRight.opacity(0.85)
        )
        drawChannelEnvelope(
            ctx: ctx,
            size: size,
            data: stereo.left,
            visibleStart: visibleStart,
            visibleEnd: visibleEnd,
            duration: duration,
            fill: theme.stereoLeft.opacity(theme.stereoFillOpacity),
            stroke: theme.stereoLeft.opacity(0.85)
        )
        if theme.showCenterLine {
            var mid = Path()
            mid.move(to: CGPoint(x: 0, y: size.height / 2))
            mid.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            ctx.stroke(mid, with: .color(.primary.opacity(theme.centerLineOpacity)), lineWidth: 0.5)
        }
    }

    private static func drawChannelEnvelope(
        ctx: GraphicsContext,
        size: CGSize,
        data: WaveformData,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double,
        fill: Color,
        stroke: Color
    ) {
        let bins = data.mins.count
        guard bins > 0, duration > 0 else { return }
        let startBin = max(0, min(bins - 1, Int(floor(visibleStart / duration * Double(bins)))))
        let endBin = max(startBin, min(bins - 1, Int(ceil(visibleEnd / duration * Double(bins)))))
        let count = endBin - startBin + 1
        guard count > 0 else { return }

        let midY = size.height / 2
        let halfH = size.height / 2 * 0.92
        let step = size.width / CGFloat(count)

        var envelope = Path()
        envelope.move(to: CGPoint(x: 0, y: midY))
        for (offset, i) in (startBin...endBin).enumerated() {
            let x = CGFloat(offset) * step
            let top = midY - CGFloat(data.maxs[i]) * halfH
            envelope.addLine(to: CGPoint(x: x, y: top))
        }
        for (offset, i) in (startBin...endBin).reversed().enumerated() {
            let x = CGFloat(count - 1 - offset) * step
            let bottom = midY - CGFloat(data.mins[i]) * halfH
            envelope.addLine(to: CGPoint(x: x, y: bottom))
        }
        envelope.closeSubpath()
        ctx.fill(envelope, with: .color(fill))
        ctx.stroke(envelope, with: .color(stroke), lineWidth: 1)
    }

    private static func drawClassicWaveform(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double,
        filled: Bool,
        detailed: Bool,
        fillOpacityOverride: Double? = nil
    ) {
        let bins = model.waveform.mins.count
        guard bins > 0, duration > 0 else { return }

        let startBin = max(0, min(bins - 1, Int(floor(visibleStart / duration * Double(bins)))))
        let endBin = max(startBin, min(bins - 1, Int(ceil(visibleEnd / duration * Double(bins)))))
        let count = endBin - startBin + 1
        guard count > 0 else { return }

        let midY = size.height / 2
        let halfH = size.height / 2 * 0.92
        let step = size.width / CGFloat(count)

        var envelope = Path()
        envelope.move(to: CGPoint(x: 0, y: midY))
        for (offset, i) in (startBin...endBin).enumerated() {
            let x = CGFloat(offset) * step
            let top = midY - CGFloat(model.waveform.maxs[i]) * halfH
            envelope.addLine(to: CGPoint(x: x, y: top))
        }
        for (offset, i) in (startBin...endBin).reversed().enumerated() {
            let x = CGFloat(count - 1 - offset) * step
            let bottom = midY - CGFloat(model.waveform.mins[i]) * halfH
            envelope.addLine(to: CGPoint(x: x, y: bottom))
        }
        envelope.closeSubpath()

        let fillOpacity = fillOpacityOverride
            ?? (detailed ? theme.supersampleFillOpacity : theme.waveFillOpacity)
        let strokeWidth: CGFloat = detailed ? theme.supersampleStrokeWidth : 1.5
        let strokeOpacity = detailed ? theme.supersampleStrokeOpacity : theme.waveStrokeOpacity

        if detailed && theme.showCenterLine {
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: midY))
            axis.addLine(to: CGPoint(x: size.width, y: midY))
            ctx.stroke(
                axis,
                with: .color(theme.waveStroke.opacity(theme.centerLineOpacity)),
                style: StrokeStyle(lineWidth: 0.5, dash: [4, 6])
            )
        }

        if filled {
            ctx.fill(envelope, with: .color(theme.waveFill.opacity(fillOpacity)))
        }
        ctx.stroke(envelope, with: .color(theme.waveStroke.opacity(strokeOpacity)), lineWidth: strokeWidth)
    }

    private static func drawGlassWaveform(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        tint: GlassTintSource,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        drawClassicWaveform(
            ctx: ctx,
            size: size,
            theme: theme,
            model: model,
            visibleStart: visibleStart,
            visibleEnd: visibleEnd,
            duration: duration,
            filled: true,
            detailed: false,
            fillOpacityOverride: min(theme.waveFillOpacity, 0.14)
        )

        let frames = max(
            model.timbreSmooth.count,
            model.chromaSmooth.count,
            model.chroma.count,
            model.rms.count
        )
        guard frames > 0, duration > 0 else { return }

        let startFrame = max(0, min(frames - 1, Int(floor(visibleStart / duration * Double(frames)))))
        let endFrame = max(startFrame, min(frames - 1, Int(ceil(visibleEnd / duration * Double(frames)))))
        let count = endFrame - startFrame + 1
        guard count > 0 else { return }

        // Dim the base so stacked translucent tints don't wash out to white when zoomed out.
        let dimRect = CGRect(origin: .zero, size: size)
        ctx.fill(Path(dimRect), with: .color(theme.background.opacity(0.42)))

        let pixelColumns = max(1, Int(ceil(size.width)))
        let framesPerColumn = Double(count) / Double(pixelColumns)
        let densityBoost = min(3.2, max(1.0, sqrt(max(framesPerColumn, 0.0001))))
        let columnW = size.width / CGFloat(pixelColumns)

        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            let color: Color
            switch sample {
            case .aggregate(let lo, let hi):
                color = glassColor(
                    model: model,
                    tint: tint,
                    at: dominantGlassFrame(model: model, tint: tint, from: lo, through: hi)
                )
            case .lerp(let f0, let f1, let frac):
                color = lerpedGlassColor(model: model, tint: tint, frame0: f0, frame1: f1, frac: frac)
            }

            let tintOpacity = min(0.78, theme.glassTintOpacity * densityBoost)
            let x = CGFloat(column) * columnW
            let rect = CGRect(x: x, y: 0, width: max(1, columnW + 0.5), height: size.height)
            ctx.fill(Path(rect), with: .color(color.opacity(tintOpacity)))
        }

        let midY = size.height / 2
        var gloss = Path()
        var glossStarted = false
        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            let amp: CGFloat
            switch sample {
            case .aggregate(let lo, let hi):
                amp = peakRMS(model: model, from: lo, through: hi)
            case .lerp(let f0, let f1, let frac):
                let a0 = peakRMS(model: model, from: f0, through: f0)
                let a1 = peakRMS(model: model, from: f1, through: f1)
                amp = a0 + (a1 - a0) * CGFloat(frac)
            }

            let x = pixelColumns <= 1 ? size.width / 2 : (CGFloat(column) + 0.5) / CGFloat(pixelColumns) * size.width
            let y = midY - amp * size.height * 0.38
            if !glossStarted {
                gloss.move(to: CGPoint(x: x, y: y))
                glossStarted = true
            } else {
                gloss.addLine(to: CGPoint(x: x, y: y))
            }
        }
        ctx.stroke(gloss, with: .color(theme.waveStroke.opacity(0.62)), lineWidth: 1.1)
    }

    private static func drawChromagram(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        let frames = model.chroma.count
        guard frames > 0, duration > 0 else { return }

        let startFrame = max(0, min(frames - 1, Int(floor(visibleStart / duration * Double(frames)))))
        let endFrame = max(startFrame, min(frames - 1, Int(ceil(visibleEnd / duration * Double(frames)))))
        let count = endFrame - startFrame + 1
        guard count > 0 else { return }

        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.background))

        let rows = 12
        let rowH = size.height / CGFloat(rows)
        drawChromaPitchGrid(ctx: ctx, size: size, rows: rows, theme: theme)

        let pixelColumns = max(1, Int(ceil(size.width)))
        let columnW = size.width / CGFloat(pixelColumns)

        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            let energies: [Double]
            switch sample {
            case .aggregate(let lo, let hi):
                energies = aggregatedChromaColumn(model: model, from: lo, through: hi)
            case .lerp(let f0, let f1, let frac):
                energies = lerpedChromaColumn(model: model, frame0: f0, frame1: f1, frac: frac)
            }
            let normalized = normalizedChromaColumn(energies)
            let x = CGFloat(column) * columnW
            let rectW = max(1, columnW + 0.5)

            for pitch in 0..<rows {
                let strength = normalized[pitch]
                guard strength >= 0.16 else { continue }

                let y = size.height - CGFloat(pitch + 1) * rowH
                let rect = CGRect(x: x, y: y, width: rectW, height: rowH + 0.5)
                let rgb = chromaHeatColor(pitchClass: pitch, strength: strength)
                let alpha = chromaHeatAlpha(strength: strength)
                ctx.fill(
                    Path(rect),
                    with: .color(Color(red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: alpha))
                )
            }
        }

        drawChromaDominantContour(
            ctx: ctx,
            size: size,
            theme: theme,
            model: model,
            startFrame: startFrame,
            endFrame: endFrame,
            pixelColumns: pixelColumns
        )

        drawChromaAmplitudeOverlay(
            ctx: ctx,
            size: size,
            theme: theme,
            model: model,
            startFrame: startFrame,
            endFrame: endFrame,
            pixelColumns: pixelColumns
        )
    }

    private static func drawChromaPitchGrid(
        ctx: GraphicsContext,
        size: CGSize,
        rows: Int,
        theme: ResolvedWaveformTheme
    ) {
        let rowH = size.height / CGFloat(rows)
        var grid = Path()
        for row in 1..<rows {
            let y = CGFloat(row) * rowH
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: size.width, y: y))
        }
        ctx.stroke(
            grid,
            with: .color(theme.waveStroke.opacity(0.10)),
            style: StrokeStyle(lineWidth: 0.5)
        )
    }

    private static func drawChromaDominantContour(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        startFrame: Int,
        endFrame: Int,
        pixelColumns: Int
    ) {
        let rows = 12
        var contour = Path()
        var started = false
        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            let pitch: Double
            switch sample {
            case .aggregate(let lo, let hi):
                pitch = Double(dominantPitchClass(model: model, from: lo, through: hi))
            case .lerp(let f0, let f1, let frac):
                let p0 = Double(dominantPitchClass(model: model, from: f0, through: f0))
                let p1 = Double(dominantPitchClass(model: model, from: f1, through: f1))
                // Shortest wrap on the 12-pitch circle.
                var delta = p1 - p0
                if delta > 6 { delta -= 12 }
                if delta < -6 { delta += 12 }
                pitch = p0 + delta * frac
            }

            let x = pixelColumns <= 1 ? size.width / 2 : (CGFloat(column) + 0.5) / CGFloat(pixelColumns) * size.width
            let y = size.height - (CGFloat(pitch) + 0.5) / CGFloat(rows) * size.height
            if !started {
                contour.move(to: CGPoint(x: x, y: y))
                started = true
            } else {
                contour.addLine(to: CGPoint(x: x, y: y))
            }
        }
        ctx.stroke(
            contour,
            with: .color(theme.playhead.opacity(0.72)),
            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
        )
    }

    private static func drawChromaAmplitudeOverlay(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        startFrame: Int,
        endFrame: Int,
        pixelColumns: Int
    ) {
        guard !model.rms.isEmpty else { return }

        var envelope = Path()
        var started = false
        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            let amp: CGFloat
            switch sample {
            case .aggregate(let lo, let hi):
                amp = peakRMS(model: model, from: lo, through: hi)
            case .lerp(let f0, let f1, let frac):
                let a0 = peakRMS(model: model, from: f0, through: f0)
                let a1 = peakRMS(model: model, from: f1, through: f1)
                amp = a0 + (a1 - a0) * CGFloat(frac)
            }

            let x = pixelColumns <= 1 ? size.width / 2 : (CGFloat(column) + 0.5) / CGFloat(pixelColumns) * size.width
            let y = size.height * (0.96 - amp * 0.18)
            if !started {
                envelope.move(to: CGPoint(x: x, y: y))
                started = true
            } else {
                envelope.addLine(to: CGPoint(x: x, y: y))
            }
        }
        ctx.stroke(
            envelope,
            with: .color(theme.waveStroke.opacity(0.42)),
            style: StrokeStyle(lineWidth: 1.0, lineCap: .round, lineJoin: .round)
        )
    }

    private static func lerpedChromaColumn(
        model: WaveformRenderModel,
        frame0: Int,
        frame1: Int,
        frac: Double
    ) -> [Double] {
        let a = aggregatedChromaColumn(model: model, from: frame0, through: frame0)
        let b = aggregatedChromaColumn(model: model, from: frame1, through: frame1)
        return zip(a, b).map { $0 + ($1 - $0) * frac }
    }

    private static func lerpedGlassColor(
        model: WaveformRenderModel,
        tint: GlassTintSource,
        frame0: Int,
        frame1: Int,
        frac: Double
    ) -> Color {
        let c0 = glassRGB(model: model, tint: tint, at: frame0)
        let c1 = glassRGB(model: model, tint: tint, at: frame1)
        return Color(
            red: c0.red + (c1.red - c0.red) * frac,
            green: c0.green + (c1.green - c0.green) * frac,
            blue: c0.blue + (c1.blue - c0.blue) * frac
        )
    }

    private static func aggregatedChromaColumn(model: WaveformRenderModel, from start: Int, through end: Int) -> [Double] {
        var energies = Array(repeating: 0.0, count: 12)
        for frame in start...end {
            guard frame < model.chroma.count else { continue }
            let row = model.chroma[frame]
            for pitch in 0..<min(12, row.count) {
                energies[pitch] = max(energies[pitch], row[pitch])
            }
        }
        return energies
    }

    private static func normalizedChromaColumn(_ energies: [Double]) -> [Double] {
        let peak = energies.max() ?? 0
        guard peak > 0.0001 else { return energies }
        return energies.map { $0 / peak }
    }

    private static func dominantPitchClass(model: WaveformRenderModel, from start: Int, through end: Int) -> Int {
        let energies = aggregatedChromaColumn(model: model, from: start, through: end)
        var bestPitch = 0
        var bestEnergy = -Double.infinity
        for (pitch, energy) in energies.enumerated() where energy > bestEnergy {
            bestEnergy = energy
            bestPitch = pitch
        }
        return bestPitch
    }

    private static func chromaHeatColor(pitchClass: Int, strength: Double) -> (red: Double, green: Double, blue: Double) {
        let hue = Double(pitchClass) / 12
        let saturation = 0.42 + 0.48 * strength
        let lightness = 0.16 + 0.44 * strength
        return hslToRgb(h: hue, s: saturation, l: lightness)
    }

    private static func chromaHeatAlpha(strength: Double) -> Double {
        min(0.92, max(0, (strength - 0.14) / 0.86) * 0.88)
    }

    private static func chromaPitchColor(pitchClass: Int, strength: Double) -> (red: Double, green: Double, blue: Double) {
        let hue = Double(pitchClass) / 12
        return hslToRgb(h: hue, s: 0.55, l: 0.35 + 0.4 * min(1, strength))
    }

    private static func drawRibbon(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        tint: GlassTintSource,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        let frames = max(model.spectralCentroids.count, model.rms.count, model.timbreSmooth.count, model.chromaSmooth.count)
        guard frames > 1, duration > 0 else {
            drawClassicWaveform(
                ctx: ctx,
                size: size,
                theme: theme,
                model: model,
                visibleStart: visibleStart,
                visibleEnd: visibleEnd,
                duration: duration,
                filled: false,
                detailed: false
            )
            return
        }

        let startFrame = max(0, min(frames - 2, Int(floor(visibleStart / duration * Double(frames)))))
        let endFrame = max(startFrame + 1, min(frames - 1, Int(ceil(visibleEnd / duration * Double(frames)))))

        let centroids = model.spectralCentroids
        let minC = model.drawStats.centroidMin
        let maxC = model.drawStats.centroidMax
        let maxR = max(model.drawStats.rmsMax, 0.001)
        let span = max(visibleEnd - visibleStart, 0.0001)
        let centroidSpan = max(maxC - minC, 0.0001)

        for i in startFrame..<endFrame {
            let t0 = Double(i) / Double(frames - 1) * duration
            let t1 = Double(i + 1) / Double(frames - 1) * duration
            let x0 = CGFloat((t0 - visibleStart) / span) * size.width
            let x1 = CGFloat((t1 - visibleStart) / span) * size.width
            let c0 = centroids.isEmpty ? 0.5 : ((centroids[safe: i] ?? minC) - minC) / centroidSpan
            let c1 = centroids.isEmpty
                ? 0.5
                : ((centroids[safe: min(i + 1, centroids.count - 1)] ?? minC) - minC) / centroidSpan
            let y0 = size.height * (0.88 - 0.76 * CGFloat(c0))
            let y1 = size.height * (0.88 - 0.76 * CGFloat(c1))
            // Thick at low pitch (bottom), thin at high pitch (top); RMS adds a lighter pulse.
            let lowBias = pow(max(0, 1 - c0), 1.6)
            let rmsNorm = (model.rms[safe: i] ?? 0) / maxR
            let w0 = CGFloat(1.2 + lowBias * 18 + rmsNorm * 4)
            let rgb = glassRGB(model: model, tint: tint, at: i)

            var segment = Path()
            segment.move(to: CGPoint(x: x0, y: y0))
            segment.addLine(to: CGPoint(x: x1, y: y1))
            ctx.stroke(
                segment,
                with: .color(Color(red: rgb.red, green: rgb.green, blue: rgb.blue).opacity(0.85)),
                style: StrokeStyle(lineWidth: w0, lineCap: .round, lineJoin: .round)
            )
        }
    }

    /// Lup/SSP BANDS: peak envelope split into low/mid/high strata by centroid.
    private static func drawBands(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        let bins = model.waveform.mins.count
        guard bins > 0, duration > 0, size.width >= 2 else { return }
        let cents = model.spectralCentroids
        let contrast = model.spectralContrast
        let cMin = model.drawStats.centroidMin
        let cSpan = max(model.drawStats.centroidMax - cMin, 1e-9)

        let cols = Int(size.width)
        for x in 0..<cols {
            let t = visibleStart + (Double(x) + 0.5) / Double(cols) * (visibleEnd - visibleStart)
            let u = t / duration
            let bi = min(bins - 1, max(0, Int(u * Double(bins))))
            let env = Double(max(abs(model.waveform.maxs[bi]), abs(model.waveform.mins[bi])))
            let yEnv = Int(env * Double(size.height - 1))
            guard yEnv > 0 else { continue }

            let centNorm: Float = {
                guard !cents.isEmpty else { return 0.35 }
                let ci = min(cents.count - 1, max(0, Int(u * Double(cents.count))))
                return Float((cents[ci] - cMin) / cSpan)
            }()
            let contrastMin = model.drawStats.contrastMin
            let contrastSpan = max(model.drawStats.contrastMax - contrastMin, 1e-9)
            let contrastNorm: Float = {
                guard !contrast.isEmpty else { return 0.4 }
                let ci = min(contrast.count - 1, max(0, Int(u * Double(contrast.count))))
                return Float((contrast[ci] - contrastMin) / contrastSpan)
            }()

            let highF = min(max(0.16 + 0.5 * centNorm, 0.12), 0.7)
            let lowF = min(max(0.45 * (1 - centNorm), 0.12), 0.6)
            let midF = max(0.08, 1 - highF - lowF)
            let yLow = Int(Float(yEnv) * lowF)
            let yMid = Int(Float(yEnv) * midF)
            let yHigh = Int(Float(yEnv) * highF)
            let lowTop = size.height - CGFloat(yLow)
            let midTop = lowTop - CGFloat(yMid)
            let highTop = midTop - CGFloat(yHigh)

            let base = theme.waveFill
            let lowAmt = 0.35 + 0.25 * Double(contrastNorm)
            let midAmt = 0.55 + 0.25 * Double(centNorm)
            let highAmt = 0.7 + 0.25 * Double(centNorm)
            if yLow > 0 {
                ctx.fill(
                    Path(CGRect(x: CGFloat(x), y: lowTop, width: 1, height: CGFloat(yLow))),
                    with: .color(base.opacity(lowAmt))
                )
            }
            if yMid > 0 {
                ctx.fill(
                    Path(CGRect(x: CGFloat(x), y: midTop, width: 1, height: CGFloat(yMid))),
                    with: .color(base.opacity(midAmt))
                )
            }
            if yHigh > 0 {
                ctx.fill(
                    Path(CGRect(x: CGFloat(x), y: highTop, width: 1, height: CGFloat(yHigh))),
                    with: .color(theme.onset.opacity(highAmt))
                )
            }
        }
    }

    /// SSP FEAT: six analysis series as washes + outlines.
    private static func drawFeat(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        struct Series {
            var values: [Double]
            var color: Color
            var wash: Double
        }
        let series: [Series] = [
            Series(values: model.rms, color: Color(red: 0.35, green: 0.85, blue: 0.45), wash: 0.38),
            Series(values: model.spectralRolloff, color: Color(red: 0.95, green: 0.55, blue: 0.2), wash: 0.22),
            Series(values: model.spectralFlatness, color: Color(red: 0.45, green: 0.65, blue: 0.95), wash: 0.22),
            Series(values: model.spectralContrast, color: Color(red: 0.85, green: 0.35, blue: 0.75), wash: 0.20),
            Series(values: model.zeroCrossingRate, color: Color(red: 0.95, green: 0.85, blue: 0.3), wash: 0.20),
            Series(values: model.spectralCentroids, color: Color(red: 0.95, green: 0.35, blue: 0.35), wash: 0.28),
        ]
        let normalizedSeriesList: [(norm: [Float], color: Color, wash: Double)] = series.compactMap { s in
            guard !s.values.isEmpty else { return nil }
            return (normalizedSeries(s.values), s.color, s.wash)
        }
        guard !normalizedSeriesList.isEmpty, duration > 0 else { return }

        for s in normalizedSeriesList {
            drawSeriesWash(
                ctx: ctx, size: size, norm: s.norm,
                visibleStart: visibleStart, visibleEnd: visibleEnd, duration: duration,
                color: s.color, opacity: s.wash
            )
        }
        for s in normalizedSeriesList {
            drawSeriesOutline(
                ctx: ctx, size: size, norm: s.norm,
                visibleStart: visibleStart, visibleEnd: visibleEnd, duration: duration,
                color: s.color
            )
        }
    }

    private static func normalizedSeries(_ values: [Double]) -> [Float] {
        guard let mn = values.min(), let mx = values.max(), mx > mn else {
            return values.map { _ in 0.5 }
        }
        let invSpan = 1.0 / (mx - mn)
        return values.map { Float(($0 - mn) * invSpan) }
    }

    private static func drawSeriesWash(
        ctx: GraphicsContext,
        size: CGSize,
        norm: [Float],
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double,
        color: Color,
        opacity: Double
    ) {
        let n = norm.count
        guard n > 0 else { return }
        let cols = max(2, Int(size.width))
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for x in 0..<cols {
            let t = visibleStart + Double(x) / Double(cols - 1) * (visibleEnd - visibleStart)
            let u = t / duration
            let i = min(n - 1, max(0, Int(u * Double(n))))
            let y = size.height - CGFloat(norm[i]) * size.height * 0.92
            path.addLine(to: CGPoint(x: CGFloat(x), y: y))
        }
        path.addLine(to: CGPoint(x: CGFloat(cols - 1), y: size.height))
        path.closeSubpath()
        ctx.fill(path, with: .color(color.opacity(opacity)))
    }

    private static func drawSeriesOutline(
        ctx: GraphicsContext,
        size: CGSize,
        norm: [Float],
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double,
        color: Color
    ) {
        let n = norm.count
        guard n > 1 else { return }
        let cols = max(2, Int(size.width))
        var path = Path()
        for x in 0..<cols {
            let t = visibleStart + Double(x) / Double(cols - 1) * (visibleEnd - visibleStart)
            let u = t / duration
            let i = min(n - 1, max(0, Int(u * Double(n))))
            let y = size.height - CGFloat(norm[i]) * size.height * 0.92
            let pt = CGPoint(x: CGFloat(x), y: y)
            if x == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        ctx.stroke(path, with: .color(color.opacity(0.9)), lineWidth: 1.25)
    }

    private static func drawSpectrogram(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        model: WaveformRenderModel,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        let spec = model.spectrogram
        guard !spec.isEmpty, duration > 0 else {
            drawClassicWaveform(
                ctx: ctx,
                size: size,
                theme: theme,
                model: model,
                visibleStart: visibleStart,
                visibleEnd: visibleEnd,
                duration: duration,
                filled: true,
                detailed: false
            )
            return
        }

        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.background))

        let frames = spec.frameCount
        let bands = spec.bandCount
        let startFrame = max(0, min(frames - 1, Int(floor(visibleStart / duration * Double(frames)))))
        let endFrame = max(startFrame, min(frames - 1, Int(ceil(visibleEnd / duration * Double(frames)))))
        let frameSpan = endFrame - startFrame + 1
        guard frameSpan > 0 else { return }

        let pixelColumns = max(1, Int(ceil(size.width)))
        // Vertical LOD: aggregate Mel bands into display rows when viewport is short.
        let displayRows = min(bands, max(48, Int(ceil(size.height))))

        let minDB = Double(spec.minDB)
        let maxDB = Double(max(spec.maxDB, spec.minDB + 1))
        let dbSpan = max(maxDB - minDB, 1)
        let thresholdDB = Float(minDB) + 0.5
        let map = theme.spectrogramColormap

        let lut: [(r: UInt8, g: UInt8, b: UInt8)] = (0..<256).map { idx in
            let c = map.rgb(at: Double(idx) / 255.0)
            return (
                UInt8(min(255, max(0, Int((c.red * 255.0).rounded())))),
                UInt8(min(255, max(0, Int((c.green * 255.0).rounded())))),
                UInt8(min(255, max(0, Int((c.blue * 255.0).rounded()))))
            )
        }

        let bandB0 = (0..<displayRows).map { row -> Int in
            let bandPos = (Double(row) + 0.5) / Double(displayRows) * Double(bands - 1)
            return min(bands - 1, max(0, Int(floor(bandPos))))
        }
        let bandB1 = bandB0.map { min(bands - 1, $0 + 1) }
        let bandFrac = (0..<displayRows).map { row -> Float in
            let bandPos = (Double(row) + 0.5) / Double(displayRows) * Double(bands - 1)
            return Float(bandPos - Double(bandB0[row]))
        }

        var rgba = [UInt8](repeating: 0, count: pixelColumns * displayRows * 4)

        for column in 0..<pixelColumns {
            guard let sample = columnSample(
                column: column,
                pixelColumns: pixelColumns,
                startFrame: startFrame,
                endFrame: endFrame
            ) else { continue }

            for row in 0..<displayRows {
                let b0 = bandB0[row]
                let b1 = bandB1[row]
                let fracB = bandFrac[row]

                let peakDB: Float
                switch sample {
                case .aggregate(let lo, let hi):
                    var sum: Float = 0
                    var count = 0
                    for frame in lo...hi {
                        let base = frame * bands
                        let v0 = spec.powersDB[base + b0]
                        let v1 = spec.powersDB[base + b1]
                        sum += v0 + fracB * (v1 - v0)
                        count += 1
                    }
                    peakDB = count > 0 ? sum / Float(count) : Float(minDB)
                case .lerp(let f0, let f1, let frac):
                    let base0 = f0 * bands
                    let base1 = f1 * bands
                    let a0 = spec.powersDB[base0 + b0]
                    let a1 = spec.powersDB[base0 + b1]
                    let c0 = a0 + fracB * (a1 - a0)
                    let d0 = spec.powersDB[base1 + b0]
                    let d1 = spec.powersDB[base1 + b1]
                    let c1 = d0 + fracB * (d1 - d0)
                    peakDB = c0 + Float(frac) * (c1 - c0)
                }

                guard peakDB > thresholdDB else { continue }

                let t = min(1.0, max(0.0, (Double(peakDB) - minDB) / dbSpan))
                let lutIdx = min(255, max(0, Int((t * 255.0).rounded())))
                let color = lut[lutIdx]
                let imgY = displayRows - 1 - row
                let px = (imgY * pixelColumns + column) * 4
                rgba[px] = color.r
                rgba[px + 1] = color.g
                rgba[px + 2] = color.b
                rgba[px + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let provider = CGDataProvider(data: Data(rgba) as CFData),
           let cgImage = CGImage(
               width: pixelColumns,
               height: displayRows,
               bitsPerComponent: 8,
               bitsPerPixel: 32,
               bytesPerRow: pixelColumns * 4,
               space: colorSpace,
               bitmapInfo: bitmapInfo,
               provider: provider,
               decode: nil,
               shouldInterpolate: false,
               intent: .defaultIntent
           ) {
            ctx.draw(Image(decorative: cgImage, scale: 1.0), in: CGRect(origin: .zero, size: size))
        }
    }

    private static func drawOnsets(
        ctx: GraphicsContext,
        size: CGSize,
        theme: ResolvedWaveformTheme,
        onsets: [Double],
        activeIndex: Int?,
        visibleStart: Double,
        visibleEnd: Double,
        duration: Double
    ) {
        guard duration > 0 else { return }
        let pad = max(0.02, (visibleEnd - visibleStart) * 0.02)
        for (index, onset) in onsets.enumerated() {
            guard onset >= visibleStart - pad, onset <= visibleEnd + pad else { continue }
            let x = timeToX(onset, size: size, visibleStart: visibleStart, visibleEnd: visibleEnd)
            let isActive = activeIndex == index
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: size.height))
            if isActive {
                ctx.stroke(
                    path,
                    with: .color(theme.onsetActiveGlow),
                    style: StrokeStyle(lineWidth: 6, lineCap: .round)
                )
                ctx.stroke(
                    path,
                    with: .color(theme.onsetActiveCore),
                    style: StrokeStyle(lineWidth: 2)
                )
            } else {
                ctx.stroke(path, with: .color(theme.onset), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
    }

    private static func glassColor(
        model: WaveformRenderModel,
        tint: GlassTintSource,
        at frame: Int
    ) -> Color {
        let rgb = glassRGB(model: model, tint: tint, at: frame)
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    private static func glassRGB(
        model: WaveformRenderModel,
        tint: GlassTintSource,
        at frame: Int
    ) -> (red: Double, green: Double, blue: Double) {
        if let hsl = resolvedGlassHSL(model: model, tint: tint, at: frame) {
            let saturation = min(1, hsl.saturation * 1.28 + 0.14)
            let lightness = min(0.68, hsl.lightness * 0.72 + 0.10)
            return hslToRgb(h: hsl.hue / 360, s: saturation, l: lightness)
        }
        if tint == .pitch,
           frame < model.chroma.count,
           let maxPitch = model.chroma[frame].enumerated().max(by: { $0.element < $1.element })?.offset {
            return chromaPitchColor(pitchClass: maxPitch, strength: 1)
        }
        let pitch = LibraryFeatures.pitchScalar(fromCentroid: model.spectralCentroids[safe: frame] ?? 2000)
        return LibraryFeatures.color(forPitch: pitch)
    }

    /// Pitch Glass uses harmonic chroma_smooth, falling back to Timbre when pitch is flat (drums).
    private static func resolvedGlassHSL(
        model: WaveformRenderModel,
        tint: GlassTintSource,
        at frame: Int
    ) -> (hue: Double, saturation: Double, lightness: Double)? {
        switch tint {
        case .timbre:
            guard frame < model.timbreSmooth.count else { return nil }
            return model.timbreSmooth[frame]
        case .pitch:
            if !model.drawStats.chromaSmoothIsFlat, frame < model.chromaSmooth.count {
                return model.chromaSmooth[frame]
            }
            if frame < model.timbreSmooth.count {
                return model.timbreSmooth[frame]
            }
            if frame < model.chromaSmooth.count {
                return model.chromaSmooth[frame]
            }
            return nil
        }
    }

    private static func dominantGlassFrame(
        model: WaveformRenderModel,
        tint: GlassTintSource,
        from start: Int,
        through end: Int
    ) -> Int {
        guard start < end else { return start }
        var bestFrame = start
        var bestRMS = -Double.infinity
        for frame in start...end {
            let rms = model.rms[safe: frame] ?? 0
            if rms > bestRMS {
                bestRMS = rms
                bestFrame = frame
            }
        }
        if bestRMS > 0 { return bestFrame }

        var bestStrength = -Double.infinity
        for frame in start...end {
            guard let hsl = resolvedGlassHSL(model: model, tint: tint, at: frame) else { continue }
            let strength = hsl.saturation + hsl.lightness
            if strength > bestStrength {
                bestStrength = strength
                bestFrame = frame
            }
        }
        if bestStrength > 0 { return bestFrame }

        return start + (end - start) / 2
    }

    private static func peakRMS(model: WaveformRenderModel, from start: Int, through end: Int) -> CGFloat {
        guard !model.rms.isEmpty else { return 0.2 }
        let maxR = max(model.drawStats.rmsMax, 0.001)
        var peak = 0.0
        for frame in start...end {
            peak = max(peak, model.rms[safe: frame] ?? 0)
        }
        return CGFloat(peak / maxR)
    }

    private static func hslToRgb(h: Double, s: Double, l: Double) -> (red: Double, green: Double, blue: Double) {
        guard s > 0 else { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func hue2rgb(_ t: Double) -> Double {
            var t = t
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1/6 { return p + (q - p) * 6 * t }
            if t < 1/2 { return q }
            if t < 2/3 { return p + (q - p) * (2/3 - t) * 6 }
            return p
        }
        return (hue2rgb(h + 1/3), hue2rgb(h), hue2rgb(h - 1/3))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}

private extension LibraryFeatures {
    static func pitchScalar(fromCentroid hz: Double) -> Double {
        let norm = (log(max(1, hz)) - log(200)) / (log(8000) - log(200))
        return min(1, max(0, norm))
    }
}
