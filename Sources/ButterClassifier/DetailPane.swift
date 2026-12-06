import SwiftUI
import SwiftData
import AppKit

/// Bottom pane: waveform player and editing tools for the selected sample.
struct DetailPane: View {
    let sample: SampleFile
    let tagTargets: [SampleFile]
    let player: AudioPlayer
    let keyboardRouter: EditorKeyboardRouter
    @Binding var editorFocused: Bool
    @Binding var selection: ClosedRange<Double>?
    var onFilesChanged: () -> Void
    var onEditsChanged: (String) -> Void
    /// Re-analyze this file with the current engine/density settings.
    var onRescan: () -> Void = {}
    /// Butter onsets for a file with the current settings, without writing a sidecar.
    var onPreviewButterOnsets: (String) async -> [Double]? = { _ in nil }

    @AppStorage(AnalysisSettings.engineKey) private var engineRaw = AnalysisSettings.Engine.butter.rawValue
    @AppStorage(AnalysisSettings.onsetModeKey) private var onsetModeRaw = AnalysisSettings.OnsetMode.standard.rawValue
    @AppStorage(AnalysisSettings.onsetDensityKey) private var onsetDensityRaw = AnalysisSettings.OnsetDensity.med.rawValue
    /// Engine/mode/density recorded in the current sidecar.
    @State private var onsetProvenance = OnsetProvenance()
    /// Unsaved lite onsets for the current settings, drawn over the waveform until Keep/Revert.
    @State private var previewOnsets: [Double]?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewLoading = false
    @State private var rescanPending = false
    /// The tuner is for trying settings on one file before batching a library: hidden by
    /// default and closed again when another sample is selected (the pane is rebuilt per sample).
    @State private var showOnsetTuner = false
    @AppStorage("waveformMode") private var waveformModeRaw = WaveformMode.original.rawValue
    @AppStorage(WaveformColorTheme.storageKey) private var waveformThemeID = WaveformColorTheme.system.id
    @AppStorage("waveformPaneHeight") private var storedWaveformPaneHeight = 150.0
    @AppStorage("snapToZeroCrossings") private var snapToZeroCrossings = true
    @AppStorage("liveWaveformOverlay") private var liveOverlayRaw = LiveSpectrumAnalyzer.Overlay.none.rawValue
    @State private var liveWaveformHeight: CGFloat?
    @State private var renderModel: WaveformRenderModel = .empty
    @State private var spectrogramSettings = SpectrogramSettings.load()
    @State private var showSpectrogramSettings = false
    @State private var zeroCrossings: ZeroCrossingIndex?
    @State private var keyboardHandler = EditorKeyboardHandler()
    @State private var statusMessage = ""
    @State private var classifyMode = false
    @State private var edits = SampleEdits.empty
    @State private var editableOnsets: [Double] = []
    @State private var classifyUndoStack: [ClassificationSnapshot] = []
    @State private var classifyRedoStack: [ClassificationSnapshot] = []
    @State private var isRestoringClassifyHistory = false
    /// Blocks auto-persist while loadEdits (or undo/redo) applies state — SwiftUI onChange can fire after sync returns.
    @State private var suppressAutoPersistEdits = false
    @State private var loopRange: ClosedRange<Double>?
    @State private var bpmOverrideText = ""
    @State private var keyOverrideText = ""
    @State private var committedBpmOverride: Double?
    @State private var committedKeyOverride: String?
    @State private var lastKnownEditsMtime: Date?
    @State private var persistEditsTask: Task<Void, Never>?
    @State private var loadEditsTask: Task<Void, Never>?
    @State private var activeSamplePath = ""
    @State private var cachedAnalyzedOnsets: [Double] = []
    @State private var waveformZoom: Double = 1.0
    @State private var scrollFraction: Double = 0
    @AppStorage("waveformScrollMode") private var scrollModeRaw = WaveformScrollMode.continuous.rawValue

    private var scrollMode: WaveformScrollMode {
        WaveformScrollMode(rawValue: scrollModeRaw) ?? .continuous
    }

    private var waveformMode: WaveformMode {
        WaveformMode.migrated(waveformModeRaw)
    }

    private var waveformTheme: ResolvedWaveformTheme {
        WaveformColorTheme.theme(id: waveformThemeID).resolved()
    }

    /// Shared across all waveform modes so switching Orig/Super/Glass doesn't shrink the canvas.
    private var waveformMinHeight: CGFloat { 150 }

    private var waveformMaxHeight: CGFloat { 600 }

    private var displayWaveformHeight: CGFloat {
        let base = liveWaveformHeight ?? CGFloat(storedWaveformPaneHeight)
        return base.clamped(to: waveformMinHeight...waveformMaxHeight)
    }

    private var waveformDuration: Double {
        max(renderModel.duration, renderModel.waveform.duration, 0.0001)
    }

    private var waveformMaxZoom: Double {
        WaveformViewport.maxZoom(duration: waveformDuration)
    }

    var body: some View {
        VStack(spacing: 8) {
            DetailPaneHeader(
                sample: sample,
                tagTargets: tagTargets,
                onsetCount: editableOnsets.count,
                bpmOverride: edits.bpmOverride,
                keyOverride: edits.keyOverride,
                playbackRate: Double(player.playbackRate),
                playbackPitch: Double(player.playbackPitch),
                statusMessage: statusMessage
            )
            waveformModeBar
            DetailPaneWaveform(
                sample: sample,
                player: player,
                mode: waveformMode,
                theme: waveformTheme,
                renderModel: renderModel,
                ribbonTint: waveformMode.ribbonTint ?? .pitch,
                classifyMode: classifyMode,
                editableOnsets: $editableOnsets,
                loopRange: $loopRange,
                zoom: $waveformZoom,
                scrollMode: scrollMode,
                scrollFraction: $scrollFraction,
                selection: $selection,
                onWillChangeOnsets: recordClassifyCheckpoint,
                onWillChangeLoop: recordClassifyCheckpoint,
                onSelectionDragBegan: { keyboardHandler.shiftSession.reset() },
                onPlaybackRegionChanged: syncPlaybackRegion,
                previewOnsets: previewOnsets
            )
            .frame(height: displayWaveformHeight)
            .animation(nil, value: displayWaveformHeight)
            waveformResizeHandle
            if showOnsetTuner {
                OnsetTuningBar(
                    engineRaw: $engineRaw,
                    onsetModeRaw: $onsetModeRaw,
                    onsetDensityRaw: $onsetDensityRaw,
                    provenance: onsetProvenance,
                    isAnalyzed: sample.isAnalyzed,
                    hasEditedOnsets: edits.onsetTimes != nil,
                    previewCount: previewOnsets?.count,
                    previewLoading: previewLoading,
                    rescanPending: rescanPending,
                    onRescan: rescan,
                    onRevertPreview: clearOnsetPreview
                )
            }
            ClassificationBar(
                classifyMode: $classifyMode,
                showOnsetTuner: $showOnsetTuner,
                bpmOverrideText: $bpmOverrideText,
                keyOverrideText: $keyOverrideText,
                hasLoop: loopRange != nil,
                onsetCount: editableOnsets.count,
                onAddOnset: addOnsetAtPlayhead,
                onDeleteNearestOnset: deleteNearestOnset,
                onResetOnsets: resetOnsets,
                onClearEditsFile: clearEditsFile,
                onSetLoopFromSelection: setLoopFromSelection,
                onClearLoop: clearLoop,
                onApplyScalars: applyScalars
            )
            DetailPaneControls(
                sample: sample,
                player: player,
                selection: $selection,
                sliceOnsets: editableOnsets,
                onFilesChanged: onFilesChanged,
                onStatus: { statusMessage = $0 }
            )
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture { editorFocused = true }
        .background {
            EditorKeyboardRegistrationView(
                router: keyboardRouter,
                handler: keyboardHandler,
                selection: $selection,
                playhead: { player.loadedPath == sample.path ? player.currentTime : 0 },
                duration: {
                    if player.loadedPath == sample.path, player.duration > 0 { return player.duration }
                    return sample.duration ?? renderModel.duration
                },
                onsets: { editableOnsets },
                seek: { t in
                    ensureSampleLoaded()
                    player.seek(to: t)
                },
                ensureLoaded: { ensureSampleLoaded() },
                onUndo: classifyMode ? { undoClassifyEdits() } : nil,
                onRedo: classifyMode ? { redoClassifyEdits() } : nil,
                registrationKey: "\(sample.path)|\(classifyMode)"
            )
        }
        .task(id: sample.path) {
            persistEditsTask?.cancel()
            persistEditsTask = nil
            loadEditsTask?.cancel()
            loadEditsTask = nil
            let leavingPath = activeSamplePath
            if !leavingPath.isEmpty && leavingPath != sample.path {
                flushPendingEdits(for: leavingPath)
            }
            activeSamplePath = sample.path
            selection = nil
            keyboardHandler.shiftSession.reset()
            statusMessage = ""
            classifyMode = false
            waveformZoom = 1.0
            scrollFraction = 0
            if storedWaveformPaneHeight < Double(waveformMinHeight) {
                storedWaveformPaneHeight = Double(waveformMinHeight)
            }
            player.playbackRegion = nil
            clearOnsetPreview()
            rescanPending = false
            loadEdits()
        }
        .task(id: sample.path) {
            await watchExternalEdits()
        }
        .task(id: sample.path) {
            zeroCrossings = nil
            let path = sample.path
            let index = await ZeroCrossingCache.shared.index(for: sample.url)
            guard !Task.isCancelled, sample.path == path else { return }
            zeroCrossings = index
        }
        .onChange(of: sample.yamlModifiedAt) { _, _ in
            // Re-analysis rewrote the sidecar: pick up its onsets.
            rescanPending = false
            clearOnsetPreview()
            loadEdits()
        }
        .onChange(of: onsetDensityRaw) { _, _ in refreshOnsetPreview() }
        .onChange(of: engineRaw) { _, _ in refreshOnsetPreview() }
        .onChange(of: onsetModeRaw) { _, _ in refreshOnsetPreview() }
        .onChange(of: showOnsetTuner) { _, shown in
            if !shown { clearOnsetPreview() }
        }
        .task(id: "\(sample.path)|\(waveformModeRaw)|\(sample.yamlModifiedAt?.timeIntervalSince1970 ?? 0)|\(spectrogramSettings.fingerprint)") {
            let path = sample.path
            let url = sample.url
            let yamlURL = sample.yamlURL
            let mode = waveformMode
            let analyzed = sample.isAnalyzed
            let specSettings = spectrogramSettings

            let quick = await WaveformRenderModel.loadWaveformOnly(url: url, mode: mode)
            guard !Task.isCancelled, sample.path == path else { return }
            renderModel = quick

            if mode == .spectrogram {
                // Let the list/scan breathe before the STFT pass.
                try? await Task.sleep(nanoseconds: 30_000_000)
                guard !Task.isCancelled, sample.path == path else { return }
                let full = await WaveformRenderModel.loadSpectrogram(url: url, settings: specSettings)
                guard !Task.isCancelled, sample.path == path else { return }
                renderModel = full
                return
            }

            if mode == .stereoOverlay {
                return
            }

            guard analyzed else { return }
            let full = await WaveformRenderModel.load(
                url: url,
                yamlURL: yamlURL,
                mode: mode,
                isAnalyzed: analyzed,
                spectrogramSettings: specSettings
            )
            guard !Task.isCancelled, sample.path == path else { return }
            renderModel = full
        }
        .onDisappear {
            flushPendingEdits(for: activeSamplePath)
            loadEditsTask?.cancel()
            loadEditsTask = nil
            previewTask?.cancel()
            previewTask = nil
        }
        .onChange(of: editableOnsets) { _, _ in
            guard !suppressAutoPersistEdits else { return }
            schedulePersistEdits()
        }
        .onChange(of: loopRange) { _, newLoop in
            player.loopRegion = newLoop
            guard !suppressAutoPersistEdits else { return }
            schedulePersistEdits()
        }
        .onChange(of: selection) { _, newSelection in
            syncPlaybackRegion(newSelection)
        }
        .onChange(of: waveformZoom) { _, z in
            if z <= 1.01 { scrollFraction = 0 }
        }
        .onChange(of: renderModel.duration) { _, _ in
            if waveformZoom > waveformMaxZoom {
                waveformZoom = waveformMaxZoom
            }
        }
        .onChange(of: classifyMode) { _, isOn in
            if !isOn { commitOnsetEdits() }
        }
        .onChange(of: player.playbackRate) { _, rate in
            syncBpmFieldFromPlaybackRate(Double(rate))
        }
        .onChange(of: player.playbackPitch) { _, pitch in
            syncKeyFieldFromPlaybackPitch(Double(pitch))
        }
    }

    /// Keep the BPM target field aligned with playback speed (#10 follow).
    private func syncBpmFieldFromPlaybackRate(_ rate: Double) {
        guard let native = sample.bpm, native > 0 else { return }
        if abs(rate - 1) < 0.001 {
            let restored = edits.bpmOverride.map { String(format: "%.1f", $0) } ?? ""
            if bpmOverrideText != restored { bpmOverrideText = restored }
            return
        }
        let next = String(format: "%.1f", MusicalTranspose.effectiveBpm(native: native, rate: rate))
        if bpmOverrideText != next { bpmOverrideText = next }
    }

    /// Keep the Key target field aligned with playback pitch (#10 follow).
    private func syncKeyFieldFromPlaybackPitch(_ pitch: Double) {
        guard let native = sample.nativeKey else { return }
        if abs(pitch - 1) < 0.001 {
            let restored = edits.keyOverride ?? ""
            if keyOverrideText != restored { keyOverrideText = restored }
            return
        }
        let semitones = MusicalTranspose.semitones(fromPitchRatio: pitch)
        let next = MusicalTranspose.transposeKey(native, semitones: semitones) ?? native
        if keyOverrideText != next { keyOverrideText = next }
    }

    private func syncPlaybackRegion(_ newSelection: ClosedRange<Double>?) {
        if let sel = newSelection, sel.upperBound - sel.lowerBound > 0.001 {
            player.playbackRegion = sel
        } else {
            player.playbackRegion = nil
            keyboardHandler.shiftSession.reset()
        }
    }

    private struct EditsSnapshot {
        let path: String
        let onsets: [Double]
        let loopRange: ClosedRange<Double>?
        let bpmOverride: Double?
        let keyOverride: String?
        let trackOnsets: Bool
        let analyzedOnsets: [Double]
    }

    private func watchExternalEdits() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let shouldReload = await MainActor.run { () -> Bool in
                guard activeSamplePath == sample.path else { return false }
                guard !classifyMode, !isRestoringClassifyHistory, persistEditsTask == nil else { return false }
                let diskMtime = EditSidecar.modificationDate(forAudioPath: sample.path)
                return diskMtime != lastKnownEditsMtime
            }
            guard shouldReload else { continue }
            await MainActor.run {
                loadEdits()
                onEditsChanged(sample.path)
            }
        }
    }

    private func commitOnsetEdits() {
        classifyUndoStack.removeAll()
        classifyRedoStack.removeAll()
    }

    private struct ClassificationSnapshot {
        var onsets: [Double]
        var loopRange: ClosedRange<Double>?
        var bpmText: String
        var keyText: String
        var bpmOverride: Double?
        var keyOverride: String?
    }

    private func currentClassifySnapshot() -> ClassificationSnapshot {
        ClassificationSnapshot(
            onsets: editableOnsets,
            loopRange: loopRange,
            bpmText: bpmOverrideText,
            keyText: keyOverrideText,
            bpmOverride: committedBpmOverride,
            keyOverride: committedKeyOverride
        )
    }

    private func applyClassifySnapshot(_ snapshot: ClassificationSnapshot) {
        suppressAutoPersistEdits = true
        isRestoringClassifyHistory = true
        editableOnsets = snapshot.onsets
        loopRange = snapshot.loopRange
        player.loopRegion = loopRange
        committedBpmOverride = snapshot.bpmOverride
        committedKeyOverride = snapshot.keyOverride
        bpmOverrideText = snapshot.bpmText
        keyOverrideText = snapshot.keyText
        isRestoringClassifyHistory = false
        suppressAutoPersistEdits = false
        persistEdits()
    }

    private func analyzedOnsets() -> [Double] {
        cachedAnalyzedOnsets
    }

    private func loadEdits() {
        guard activeSamplePath == sample.path else { return }
        loadEditsTask?.cancel()
        suppressAutoPersistEdits = true
        let path = sample.path
        let yamlURL = sample.yamlURL
        edits = EditSidecar.load(fromAudioPath: path)
        lastKnownEditsMtime = EditSidecar.modificationDate(forAudioPath: path)
        editableOnsets = sanitizedOnsets(edits.effectiveOnsets(fallback: []))
        classifyUndoStack.removeAll()
        classifyRedoStack.removeAll()
        loopRange = edits.loopRange
        player.loopRegion = loopRange
        committedBpmOverride = edits.bpmOverride
        committedKeyOverride = edits.keyOverride
        bpmOverrideText = edits.bpmOverride.map { String(format: "%.1f", $0) } ?? ""
        keyOverrideText = edits.keyOverride ?? ""
        cachedAnalyzedOnsets = []
        let placeholderOnsets = editableOnsets

        loadEditsTask = Task {
            await Task.yield()
            guard !Task.isCancelled, activeSamplePath == path else { return }
            suppressAutoPersistEdits = false

            let result = await Task.detached(priority: .utility) {
                AnalysisResult.load(from: yamlURL, mode: .tagging)
            }.value
            let onsets = result?.onsetTimes ?? []
            guard !Task.isCancelled, activeSamplePath == path else { return }
            onsetProvenance = OnsetProvenance(result)
            cachedAnalyzedOnsets = onsets
            if editableOnsets == placeholderOnsets {
                suppressAutoPersistEdits = true
                editableOnsets = sanitizedOnsets(edits.effectiveOnsets(fallback: onsets))
                await Task.yield()
                guard !Task.isCancelled, activeSamplePath == path else { return }
                suppressAutoPersistEdits = false
            }
        }
    }

    private func rescan() {
        clearOnsetPreview()
        rescanPending = true
        onRescan()
        // A failed analysis never rewrites the sidecar, which is what clears this.
        let path = sample.path
        Task {
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if activeSamplePath == path { rescanPending = false }
        }
    }

    private func clearOnsetPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewOnsets = nil
        previewLoading = false
    }

    /// Settings changed in the tuner: show the onsets a re-analyze would keep, without writing.
    /// Lite runs in-app (~50 ms); Butter asks a Python worker for onsets only (well under a second warm).
    private func refreshOnsetPreview() {
        previewTask?.cancel()
        guard showOnsetTuner else {
            clearOnsetPreview()
            return
        }
        let engine = AnalysisSettings.Engine(rawValue: engineRaw) ?? .butter
        let path = sample.path
        let density = AnalysisSettings.OnsetDensity(rawValue: onsetDensityRaw) ?? .med
        let previewButter = onPreviewButterOnsets
        previewLoading = true
        previewTask = Task {
            let onsets: [Double]?
            if engine.previewsWithLite {
                onsets = await Task.detached(priority: .userInitiated) {
                    (try? LiteAnalyzer.onsets(path: path, density: density)).map { [0] + $0 }
                }.value
            } else {
                onsets = await previewButter(path)
            }
            guard !Task.isCancelled, activeSamplePath == path else { return }
            previewLoading = false
            if let onsets {
                previewOnsets = onsets
            } else {
                statusMessage = "Couldn't preview onsets for this file"
            }
        }
    }

    private func sanitizedOnsets(_ onsets: [Double], audioPath: String? = nil) -> [Double] {
        let path = audioPath ?? sample.path
        let duration = (path == sample.path ? sample.duration : nil)
            ?? (player.loadedPath == path && player.duration > 0 ? player.duration : nil)
            ?? (path == sample.path && renderModel.duration > 0 ? renderModel.duration : nil)
        var values = onsets.filter(\.isFinite).filter { $0 >= 0 }
        guard let duration, duration > 0 else { return values.sorted() }
        values = values.filter { $0 <= duration * 1.05 }
        return values.sorted()
    }

    private func captureEditsSnapshot() -> EditsSnapshot {
        let analyzed = sanitizedOnsets(cachedAnalyzedOnsets, audioPath: activeSamplePath)
        let onsets = sanitizedOnsets(editableOnsets, audioPath: activeSamplePath)
        return EditsSnapshot(
            path: activeSamplePath,
            onsets: onsets,
            loopRange: loopRange,
            bpmOverride: committedBpmOverride,
            keyOverride: committedKeyOverride,
            trackOnsets: edits.onsetTimes != nil || onsetsDiffer(onsets, from: analyzed),
            analyzedOnsets: analyzed
        )
    }

    private func schedulePersistEdits() {
        guard !suppressAutoPersistEdits else { return }
        let snapshot = captureEditsSnapshot()
        guard !snapshot.path.isEmpty, snapshot.path == sample.path, snapshot.path == activeSamplePath else { return }
        persistEditsTask?.cancel()
        persistEditsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            writeEditsSnapshot(snapshot)
        }
    }

    private func flushPendingEdits(for path: String) {
        persistEditsTask?.cancel()
        persistEditsTask = nil
        guard !path.isEmpty, !suppressAutoPersistEdits else { return }
        let snapshot = captureEditsSnapshot()
        guard snapshot.path == path else { return }
        writeEditsSnapshot(snapshot)
    }

    private func writeEditsSnapshot(_ snapshot: EditsSnapshot) {
        guard !snapshot.path.isEmpty else { return }
        let next = editsFromSnapshot(snapshot)
        let existing = EditSidecar.load(fromAudioPath: snapshot.path)
        guard existing != next else { return }
        try? EditSidecar.save(next, audioPath: snapshot.path)
        if snapshot.path == sample.path && snapshot.path == activeSamplePath {
            edits = next
            lastKnownEditsMtime = EditSidecar.modificationDate(forAudioPath: snapshot.path)
        }
        onEditsChanged(snapshot.path)
    }

    private func editsFromSnapshot(_ snapshot: EditsSnapshot) -> SampleEdits {
        var next = SampleEdits()
        let analyzed = snapshot.analyzedOnsets
        if snapshot.trackOnsets || onsetsDiffer(snapshot.onsets, from: analyzed) {
            next.onsetTimes = snapshot.onsets
        }
        if let loop = snapshot.loopRange {
            next.loopStart = loop.lowerBound
            next.loopEnd = loop.upperBound
        }
        if let bpm = snapshot.bpmOverride, bpm.isFinite, bpm > 0 {
            next.bpmOverride = bpm
        }
        if let key = snapshot.keyOverride?.trimmingCharacters(in: .whitespaces), !key.isEmpty {
            next.keyOverride = key
        }
        return next
    }

    private func persistEdits() {
        writeEditsSnapshot(captureEditsSnapshot())
    }

    private func recordClassifyCheckpoint() {
        guard classifyMode, !isRestoringClassifyHistory else { return }
        classifyUndoStack.append(currentClassifySnapshot())
        if classifyUndoStack.count > 100 {
            classifyUndoStack.removeFirst(classifyUndoStack.count - 100)
        }
        classifyRedoStack.removeAll()
    }

    private func undoClassifyEdits() {
        guard classifyMode else { return }
        guard let previous = classifyUndoStack.popLast() else { return }
        classifyRedoStack.append(currentClassifySnapshot())
        applyClassifySnapshot(previous)
    }

    private func redoClassifyEdits() {
        guard classifyMode else { return }
        guard let next = classifyRedoStack.popLast() else { return }
        classifyUndoStack.append(currentClassifySnapshot())
        applyClassifySnapshot(next)
    }

    private func addOnsetAtPlayhead() {
        guard player.loadedPath == sample.path else {
            statusMessage = "Click the waveform to place the cursor, then Add Onset"
            return
        }
        let t = snapEditTime(player.currentTime)
        if let existing = editableOnsets.first(where: { abs($0 - t) < 0.01 }) {
            statusMessage = String(format: "Onset already at cursor (%.3fs)", existing)
            return
        }
        statusMessage = ""
        recordClassifyCheckpoint()
        editableOnsets.append(t)
        editableOnsets.sort()
        classifyMode = true
    }

    /// Snap edited times to a nearby zero crossing (Settings; hold Option to bypass).
    private func snapEditTime(_ time: Double) -> Double {
        guard snapToZeroCrossings,
              !NSEvent.modifierFlags.contains(.option),
              let index = zeroCrossings else {
            return time
        }
        return index.snap(time)
    }

    private func deleteNearestOnset() {
        let t = player.loadedPath == sample.path ? player.currentTime : 0
        guard let idx = editableOnsets.enumerated().min(by: { abs($0.element - t) < abs($1.element - t) })?.offset else { return }
        recordClassifyCheckpoint()
        editableOnsets.remove(at: idx)
    }

    private func resetOnsets() {
        recordClassifyCheckpoint()
        editableOnsets = sanitizedOnsets(analyzedOnsets())
    }

    private func clearEditsFile() {
        recordClassifyCheckpoint()
        try? FileManager.default.removeItem(at: EditSidecar.url(forAudioPath: sample.path))
        edits = .empty
        lastKnownEditsMtime = nil
        suppressAutoPersistEdits = true
        editableOnsets = sanitizedOnsets(analyzedOnsets())
        loopRange = nil
        player.loopRegion = nil
        committedBpmOverride = nil
        committedKeyOverride = nil
        bpmOverrideText = ""
        keyOverrideText = ""
        suppressAutoPersistEdits = false
        onEditsChanged(sample.path)
        statusMessage = "Cleared classification edits"
    }

    private func setLoopFromSelection() {
        guard let sel = selection, sel.upperBound > sel.lowerBound else { return }
        recordClassifyCheckpoint()
        loopRange = sel
        selection = nil
        classifyMode = true
    }

    private func clearLoop() {
        recordClassifyCheckpoint()
        loopRange = nil
        player.loopRegion = nil
    }

    private func applyScalars() {
        recordClassifyCheckpoint()
        let trimmedBpm = bpmOverrideText.trimmingCharacters(in: .whitespaces)
        if let bpm = Double(trimmedBpm), bpm.isFinite, bpm > 0 {
            committedBpmOverride = bpm
        } else if trimmedBpm.isEmpty {
            committedBpmOverride = nil
        }
        let trimmedKey = keyOverrideText.trimmingCharacters(in: .whitespaces)
        committedKeyOverride = trimmedKey.isEmpty ? nil : trimmedKey
        applyTempoKeyToPlaybackFX()
        persistEdits()
        statusMessage = "Saved classification edits"
    }

    /// Back-solve playback rate/pitch from target BPM/Key fields (#10).
    private func applyTempoKeyToPlaybackFX() {
        let linked = UserDefaults.standard.object(forKey: "playbackFXLocked") as? Bool ?? false
        let bpmText = bpmOverrideText.trimmingCharacters(in: .whitespaces)
        let keyText = keyOverrideText.trimmingCharacters(in: .whitespaces)
        let bpmRate: Double? = {
            guard let target = Double(bpmText), target > 0, let native = sample.bpm, native > 0 else { return nil }
            return MusicalTranspose.rate(forTargetBpm: target, native: native)
        }()
        let pitchRatio: Double? = {
            guard !keyText.isEmpty, let nativeKey = sample.nativeKey else { return nil }
            return MusicalTranspose.pitchRatio(fromKey: nativeKey, to: keyText)
        }()

        if let rate = bpmRate {
            player.playbackRate = Float(rate)
            // Tape-link only when the other axis wasn't given its own target.
            if linked, pitchRatio == nil { player.playbackPitch = Float(rate) }
        }
        if let ratio = pitchRatio {
            player.playbackPitch = Float(ratio)
            if linked, bpmRate == nil { player.playbackRate = Float(ratio) }
        }
    }

    private func onsetsDiffer(_ edited: [Double], from analyzed: [Double]) -> Bool {
        guard edited.count == analyzed.count else { return true }
        return zip(edited, analyzed).contains { abs($0 - $1) > 0.0005 }
    }

    private func scrollWaveform(by direction: Int) {
        guard waveformZoom > 1.01 else { return }
        let step = scrollMode.step(zoom: waveformZoom) * Double(direction)
        scrollFraction = scrollMode.snapFraction(scrollFraction + step, zoom: waveformZoom)
    }

    private func ensureSampleLoaded() {
        if player.loadedPath != sample.path {
            player.load(url: sample.url)
        }
    }

    private var waveformResizeHandle: some View {
        ZStack {
            VerticalPaneResizeHandle(
                onResizeDelta: { delta in
                    var next = displayWaveformHeight + delta
                    next = next.clamped(to: waveformMinHeight...waveformMaxHeight)
                    liveWaveformHeight = next
                },
                onResizeEnded: {
                    storedWaveformPaneHeight = Double(displayWaveformHeight)
                    liveWaveformHeight = nil
                }
            )
            Capsule()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 48, height: 3)
                .allowsHitTesting(false)
        }
        .frame(height: 12)
        .contentShape(Rectangle())
        .help("Drag to resize waveform (up to 4×)")
    }

    private var waveformModeBar: some View {
        FlowLayout(spacing: 10, rowSpacing: 8) {
            waveformModePicker.toolbarCluster()
            if waveformMode == .spectrogram {
                Button {
                    showSpectrogramSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Spectrogram settings (FFT, Mel bands, dynamic range)")
                .accessibilityLabel("Spectrogram settings")
                .toolbarCluster()
            }
            liveOverlayPicker.toolbarCluster()
            if waveformMode.needsAnalysis && !renderModel.hasSpectralData {
                Text("Analyze for \(waveformMode.label.lowercased()) view")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .toolbarCluster()
            } else if waveformMode.needsSpectrogram && !renderModel.hasSpectrogramData {
                Text("Computing mel spectrogram…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .toolbarCluster()
            }
            waveformZoomControls.toolbarCluster()
            waveformScrollControls.toolbarCluster()
            waveformThemeMenu.toolbarCluster()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showSpectrogramSettings) {
            SpectrogramSettingsSheet(settings: $spectrogramSettings)
                .onDisappear {
                    spectrogramSettings.save()
                }
        }
    }

    private var waveformModePicker: some View {
        Picker("Waveform", selection: Binding(
            get: { waveformMode },
            set: { waveformModeRaw = $0.rawValue }
        )) {
            ForEach(WaveformMode.allCases) { mode in
                Text(mode.shortLabel).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help("Orig / Super / L·R / Glass / Timbre / Chroma / Rib·P / Rib·T / Bands / Feat / Spec. Analysis modes need Analyze. Live overlays are separate.")
        .accessibilityLabel("Waveform display mode")
    }

    private var liveOverlayPicker: some View {
        let current = LiveSpectrumAnalyzer.Overlay.migrated(liveOverlayRaw)
        return HStack(spacing: 4) {
            Button {
                cycleLiveOverlay(-1)
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless)
            .help("Previous live overlay (⌘[)")
            .keyboardShortcut("[", modifiers: .command)

            Menu {
                ForEach(LiveSpectrumAnalyzer.Overlay.allCases) { overlay in
                    Button(overlay.label) {
                        liveOverlayRaw = overlay.rawValue
                    }
                }
            } label: {
                Text("Live: \(current.shortLabel)")
                    .font(.caption)
                    .frame(minWidth: 72, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .help("Live playback overlay: WIGG, RTA, OCT, FALL, VUH/VUV, PHAS, WIDE, BAL, SPLT, PERS, ENV, CRST, BEAT, FLASH (soft wash on onset).")
            .accessibilityLabel("Live waveform overlay")

            Button {
                cycleLiveOverlay(1)
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.borderless)
            .help("Next live overlay (⌘])")
            .keyboardShortcut("]", modifiers: .command)
        }
    }

    private func cycleLiveOverlay(_ delta: Int) {
        let current = LiveSpectrumAnalyzer.Overlay.migrated(liveOverlayRaw)
        // Cycle includes None at the end of allCases.
        let all = LiveSpectrumAnalyzer.Overlay.allCases
        guard let idx = all.firstIndex(of: current) else {
            liveOverlayRaw = LiveSpectrumAnalyzer.Overlay.none.rawValue
            return
        }
        let next = (idx + delta + all.count) % all.count
        liveOverlayRaw = all[next].rawValue
    }

    private var waveformZoomControls: some View {
        HStack(spacing: 8) {
            Text("Zoom").font(.caption).foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { WaveformViewport.slider(fromZoom: waveformZoom, maxZoom: waveformMaxZoom) },
                    set: { waveformZoom = WaveformViewport.zoom(fromSlider: $0, maxZoom: waveformMaxZoom) }
                ),
                in: 0...1
            )
            .frame(width: 120)
            .help("Trackpad: pinch or scroll vertically to zoom; swipe sideways to pan when zoomed. Option/⌘+scroll also zooms. Slider is logarithmic — finer near 1×.")
            Text(zoomLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Button {
                waveformZoom = 1
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.borderless)
            .help("Reset waveform zoom")
            .disabled(waveformZoom <= 1.01)
        }
    }

    private var zoomLabel: String {
        if waveformZoom < 10 {
            return String(format: "%.1f×", waveformZoom)
        }
        return "\(Int(waveformZoom.rounded()))×"
    }

    private var waveformScrollControls: some View {
        HStack(spacing: 8) {
            Picker("Scroll", selection: $scrollModeRaw) {
                ForEach(WaveformScrollMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)

            Button { scrollWaveform(by: -1) } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless)
            .disabled(waveformZoom <= 1.01)
            .help(scrollMode == .none ? "Nudge left" : "Scroll left")

            Button { scrollWaveform(by: 1) } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.borderless)
            .disabled(waveformZoom <= 1.01)
            .help(scrollMode == .none ? "Nudge right" : "Scroll right")
        }
    }

    private var waveformThemeMenu: some View {
        Menu {
            ForEach(WaveformColorTheme.all) { theme in
                Button {
                    waveformThemeID = theme.id
                } label: {
                    HStack {
                        WaveformThemeSwatch(theme: theme)
                        Text(theme.name)
                        if waveformThemeID == theme.id {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("Theme", systemImage: "paintpalette")
        }
        .menuStyle(.borderlessButton)
        .help("Waveform color theme")
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - Classification bar

/// Which engine, scan mode and density wrote the current sidecar's onsets.
struct OnsetProvenance: Equatable {
    var analyzed = false
    var recorded = false
    var engine: AnalysisSettings.Engine = .butter
    var mode: String?
    var density: String?

    init() {}

    init(_ result: AnalysisResult?) {
        guard let result else { return }
        analyzed = true
        recorded = result.analyzer != nil || result.onsetDensity != nil
        engine = AnalysisSettings.Engine(analyzer: result.analyzer)
        mode = result.onsetMode
        density = result.onsetDensity
    }

    var label: String {
        guard analyzed else { return "not analyzed" }
        guard recorded else { return "Butter (before onset settings)" }
        var parts = [engine.shortLabel]
        if engine == .butter, let mode, mode == AnalysisSettings.OnsetMode.leveled.rawValue { parts.append("Leveled") }
        if let density { parts.append(density.capitalized) }
        return parts.joined(separator: " · ")
    }

    func differs(engine current: AnalysisSettings.Engine, mode currentMode: String, density currentDensity: String) -> Bool {
        guard analyzed else { return false }
        guard recorded else { return true }
        if engine != current { return true }
        if let density, density != currentDensity { return true }
        if current == .butter, let mode, mode != currentMode { return true }
        return false
    }
}

/// Onset engine, scan mode and density beside the waveform they affect, with Re-scan and an
/// unsaved Lite preview (Keep / Revert) so tuning doesn't mean reopening the Analyze menu.
private struct OnsetTuningBar: View {
    @Binding var engineRaw: String
    @Binding var onsetModeRaw: String
    @Binding var onsetDensityRaw: String
    let provenance: OnsetProvenance
    let isAnalyzed: Bool
    let hasEditedOnsets: Bool
    let previewCount: Int?
    let previewLoading: Bool
    let rescanPending: Bool
    var onRescan: () -> Void
    var onRevertPreview: () -> Void

    private var engine: AnalysisSettings.Engine { AnalysisSettings.Engine(rawValue: engineRaw) ?? .butter }

    var body: some View {
        FlowLayout(spacing: 8, rowSpacing: 6) {
            Text("Tune")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .help("Used by every Analyze and Re-analyze action. Try settings here before analyzing a library.")
                .toolbarCluster()

            Picker("Engine", selection: $engineRaw) {
                ForEach(AnalysisSettings.Engine.allCases) { Text($0.shortLabel).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Butter: full analysis. Lite: instant, no Python, fewer features. Lite+Butter: Lite's onsets with Butter's full analysis.")
            .toolbarCluster()

            Picker("Scan", selection: $onsetModeRaw) {
                ForEach(AnalysisSettings.OnsetMode.allCases) { mode in
                    Text(mode == .standard ? "Standard" : "Leveled").tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .disabled(engine != .butter)
            .help("Leveled also catches gentle attacks such as pads and swells. Butter engine only.")
            .toolbarCluster()

            Picker("Density", selection: $onsetDensityRaw) {
                ForEach(AnalysisSettings.OnsetDensity.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Fewer (Relax) to more (Busy) onsets. [ / ] also steps density. Keep saves.")
            .toolbarCluster()

            actions.toolbarCluster()
            provenanceLabel.toolbarCluster()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 8) {
            if previewLoading {
                ProgressView().controlSize(.small)
                Text("Previewing…").font(.caption2).foregroundStyle(.secondary)
            } else if let count = previewCount {
                Text("Preview: \(count) onsets")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                Button("Keep") { onRescan() }
                    .controlSize(.small)
                    .help("Re-analyze this file with these settings and save the result")
                Button("Revert") { onRevertPreview() }
                    .controlSize(.small)
            } else if rescanPending {
                ProgressView().controlSize(.small)
                Text("Scanning…").font(.caption2).foregroundStyle(.secondary)
            } else {
                Button("Re-analyze File") { onRescan() }
                    .controlSize(.small)
                    .help(hasEditedOnsets && AnalysisSettings.reanalyzeReplacesEditedOnsets
                          ? "Re-analyze this file with these settings (replaces edited onsets)"
                          : "Re-analyze this file with these settings")
            }
        }
    }

    private var provenanceLabel: some View {
        let differs = provenance.differs(engine: engine, mode: onsetModeRaw, density: onsetDensityRaw)
        return HStack(spacing: 4) {
            Text("Current: \(provenance.label)")
                .foregroundStyle(.secondary)
            if hasEditedOnsets {
                Text("· edited").foregroundStyle(.orange)
            }
            if differs && isAnalyzed {
                Text("· settings differ").foregroundStyle(.orange)
            }
        }
        .font(.caption2)
    }
}

private struct ClassificationBar: View {
    @Binding var classifyMode: Bool
    @Binding var showOnsetTuner: Bool
    @Binding var bpmOverrideText: String
    @Binding var keyOverrideText: String
    let hasLoop: Bool
    let onsetCount: Int
    var onAddOnset: () -> Void
    var onDeleteNearestOnset: () -> Void
    var onResetOnsets: () -> Void
    var onClearEditsFile: () -> Void
    var onSetLoopFromSelection: () -> Void
    var onClearLoop: () -> Void
    var onApplyScalars: () -> Void

    @State private var confirmClearEdits = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Edit")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .leading)

            FlowLayout(spacing: 10, rowSpacing: 8) {
                Toggle("Classify", isOn: $classifyMode)
                    .toggleStyle(.button)
                    .help("Drag onsets and loop braces. Drag empty waveform to draw a loop. Option-click an onset to delete. Double-click to add an onset. ⌘Z/⇧⌘Z undo/redo onsets, loop, BPM, and key while Classify is on.")
                    .toolbarCluster()

                onsetControls.toolbarCluster()
                loopControls.toolbarCluster()
                scalarControls.toolbarCluster()

                HStack(spacing: 6) {
                    Text("\(onsetCount) onsets")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Toggle("Tune", isOn: $showOnsetTuner)
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .help("Try analysis settings (engine, scan, density) on this file and preview the onsets before analyzing a library")
                }
                .toolbarCluster()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            "Clear classification edits?",
            isPresented: $confirmClearEdits,
            titleVisibility: .visible
        ) {
            Button("Clear Edits File", role: .destructive) { onClearEditsFile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes _edits.yaml for this sample and reloads onsets from analysis. This cannot be undone.")
        }
    }

    private var onsetControls: some View {
        HStack(spacing: 8) {
            Button("Add Onset") { onAddOnset() }
                .controlSize(.small)
            Button("Delete Near") { onDeleteNearestOnset() }
                .controlSize(.small)
                .disabled(onsetCount == 0)
            Button("Reset Onsets") { onResetOnsets() }
                .controlSize(.small)
            Button("Clear Edits…") { confirmClearEdits = true }
                .controlSize(.small)
                .help("Delete _edits.yaml and reload onsets from analysis")
        }
    }

    private var loopControls: some View {
        HStack(spacing: 8) {
            Button("Set Loop") { onSetLoopFromSelection() }
                .controlSize(.small)
                .help("Set loop braces from waveform selection")
            Button("Clear Loop") { onClearLoop() }
                .controlSize(.small)
                .disabled(!hasLoop)
        }
    }

    private var scalarControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("BPM").font(.caption).foregroundStyle(.secondary)
                SingleClickTextField(text: $bpmOverrideText, placeholder: "—", commitsOnBlur: true) {
                    onApplyScalars()
                }
                .frame(width: 48)
                .textFieldStyle(.roundedBorder)
                .help("Target BPM — Enter saves override and sets playback speed. Escape cancels. Linked FX also moves pitch.")
            }
            HStack(spacing: 4) {
                Text("Key").font(.caption).foregroundStyle(.secondary)
                SingleClickTextField(text: $keyOverrideText, placeholder: "—", commitsOnBlur: true) {
                    onApplyScalars()
                }
                .frame(width: 52)
                .textFieldStyle(.roundedBorder)
                .help("Target key (e.g. Am, F#) — Enter saves override and sets pitch. Escape cancels. Linked FX also moves speed.")
            }
        }
    }
}

// MARK: - Subviews isolated from player ticks

private struct DetailPaneHeader: View {
    let sample: SampleFile
    let tagTargets: [SampleFile]
    let onsetCount: Int
    let bpmOverride: Double?
    let keyOverride: String?
    var playbackRate: Double = 1
    var playbackPitch: Double = 1
    let statusMessage: String

    private var nativeBpm: Double? { sample.bpm }
    private var displayBpm: Double? { bpmOverride ?? nativeBpm }
    private var nativeKey: String? { sample.nativeKey }
    private var displayKey: String? {
        let override = keyOverride?.trimmingCharacters(in: .whitespaces)
        if let override, !override.isEmpty { return override }
        return nativeKey
    }

    private var rateActive: Bool { abs(playbackRate - 1) > 0.001 }
    private var pitchActive: Bool { abs(playbackPitch - 1) > 0.001 }

    private var bpmLabel: String? {
        guard let native = nativeBpm else {
            return displayBpm.map { String(format: "%.1f", $0) }
        }
        if rateActive {
            let effective = MusicalTranspose.effectiveBpm(native: native, rate: playbackRate)
            return String(format: "%.1f → %.1f", native, effective)
        }
        if let override = bpmOverride, abs(override - native) > 0.05 {
            return String(format: "%.1f → %.1f", native, override)
        }
        return String(format: "%.1f", native)
    }

    private var keyLabel: String? {
        guard let native = nativeKey else { return displayKey }
        if pitchActive, let shifted = MusicalTranspose.transposeKey(
            native,
            semitones: MusicalTranspose.semitones(fromPitchRatio: playbackPitch)
        ) {
            if shifted != native { return "\(native) → \(shifted)" }
        }
        if let override = keyOverride?.trimmingCharacters(in: .whitespaces),
           !override.isEmpty, override != native {
            return "\(native) → \(override)"
        }
        return native
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(sample.name).font(.headline).lineLimit(1)
            if tagTargets.count > 1 {
                Text("\(tagTargets.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            if let d = sample.duration {
                metric("Duration", String(format: "%.2fs", d))
            }
            if let bpm = bpmLabel {
                metric("BPM", bpm)
            }
            if let key = keyLabel {
                metric("Key", key)
            }
            if let lufs = sample.loudnessLUFS {
                metric("LUFS", String(format: "%.1f", lufs))
            }
            if onsetCount > 0 {
                metric("Onsets", "\(onsetCount)")
            }
            Spacer()
            if !statusMessage.isEmpty {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }
    }
}

private struct DetailPaneWaveform: View {
    let sample: SampleFile
    let player: AudioPlayer
    let mode: WaveformMode
    let theme: ResolvedWaveformTheme
    let renderModel: WaveformRenderModel
    var ribbonTint: GlassTintSource = .pitch
    let classifyMode: Bool
    @Binding var editableOnsets: [Double]
    @Binding var loopRange: ClosedRange<Double>?
    @Binding var zoom: Double
    var scrollMode: WaveformScrollMode
    @Binding var scrollFraction: Double
    @Binding var selection: ClosedRange<Double>?
    var onWillChangeOnsets: (() -> Void)?
    var onWillChangeLoop: (() -> Void)?
    var onSelectionDragBegan: (() -> Void)?
    var onPlaybackRegionChanged: ((ClosedRange<Double>?) -> Void)?
    var previewOnsets: [Double]?

    var body: some View {
        let active = player.loadedPath == sample.path
        WaveformView(
            mode: mode,
            theme: theme,
            model: renderModel,
            currentTime: active ? player.currentTime : 0,
            isPlaying: active && player.isPlaying,
            isActiveSample: active,
            samplePath: sample.path,
            selection: $selection,
            classifyMode: classifyMode,
            editableOnsets: $editableOnsets,
            loopRange: $loopRange,
            zoom: $zoom,
            scrollMode: scrollMode,
            scrollFraction: $scrollFraction,
            onSeek: { t in
                if player.loadedPath != sample.path {
                    player.load(url: sample.url)
                }
                player.seek(to: t)
            },
            onWillChangeOnsets: onWillChangeOnsets,
            onWillChangeLoop: onWillChangeLoop,
            onSelectionDragBegan: onSelectionDragBegan,
            onPlaybackRegionChanged: onPlaybackRegionChanged,
            playbackVelocity: Double(player.playbackRate) * (player.isReversed ? -1 : 1),
            previewOnsets: previewOnsets,
            ribbonTint: ribbonTint
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DetailPaneControls: View {
    let sample: SampleFile
    @Bindable var player: AudioPlayer
    @Binding var selection: ClosedRange<Double>?
    let sliceOnsets: [Double]
    var onFilesChanged: () -> Void
    var onStatus: (String) -> Void

    @State private var fadeMs: Double = 5
    @State private var normalizeTarget: Double = -0.3
    @State private var errorMessage: String?
    @AppStorage("resumeFromStopPosition") private var resumeFromStopPosition = false
    @AppStorage("playbackFXLocked") private var playbackFXLocked = false

    private var sampleDuration: Double {
        if player.loadedPath == sample.path, player.duration > 0 {
            return player.duration
        }
        return sample.duration ?? 0
    }

    private var hasSelection: Bool {
        guard let selection else { return false }
        return selection.upperBound > selection.lowerBound
    }

    private var canSlice: Bool { sliceOnsets.count >= 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            playbackScrubber
            controlRow(label: "Play") {
                FlowLayout(spacing: 10, rowSpacing: 8) {
                    transportControls.toolbarCluster()
                    playbackRateControls.toolbarCluster()
                }
            }
            controlRow(label: "Process") {
                FlowLayout(spacing: 10, rowSpacing: 8) {
                    if hasSelection {
                        trimControls.toolbarCluster()
                    }
                    if canSlice {
                        sliceControls.toolbarCluster()
                    }
                    normalizeControls.toolbarCluster()
                    if playbackFX.isActive {
                        processFXButton.toolbarCluster()
                    }
                    revealInFinderButton.toolbarCluster()
                }
            }
        }
        .alert("Edit failed", isPresented: .init(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func controlRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var transportControls: some View {
        HStack(spacing: 14) {
            Button {
                player.togglePlay(url: sample.url)
            } label: {
                Image(systemName: player.isPlaying && player.loadedPath == sample.path
                      ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .help("Play/pause (Space)")
            .accessibilityLabel(player.isPlaying && player.loadedPath == sample.path ? "Pause" : "Play")

            Toggle(isOn: $player.isReversed) {
                Image(systemName: "backward.fill")
            }
            .toggleStyle(.button)
            .help("Reverse playback direction")
            .accessibilityLabel("Reverse playback")

            Toggle(isOn: $player.isLooping) {
                Image(systemName: "repeat")
            }
            .toggleStyle(.button)
            .help("Loop playback (green loop braces, or selection if no loop braces)")
            .accessibilityLabel("Loop playback")

            Toggle(isOn: $player.isRecursiveLooping) {
                Image(systemName: "arrow.left.arrow.right")
            }
            .toggleStyle(.button)
            .disabled(!player.isLooping)
            .opacity(player.isLooping ? 1 : 0.4)
            .help("Recursive loop: bounce back and forth gaplessly at each loop boundary (requires Loop)")
            .accessibilityLabel("Recursive loop")

            Toggle(isOn: Binding(
                get: { !resumeFromStopPosition },
                set: { resumeFromStopPosition = !$0 }
            )) {
                Image(systemName: resumeFromStopPosition ? "playpause.circle" : "arrow.uturn.backward.circle")
            }
            .toggleStyle(.button)
            .help("On: resume from the playback start position (or last cursor position). Off: resume from the stopped position. Playback always returns to the file start when it reaches the end.")
            .accessibilityLabel(resumeFromStopPosition ? "Resume from start position" : "Resume from stop position")
            .onAppear { player.resumeFromStopPosition = resumeFromStopPosition }
            .onChange(of: resumeFromStopPosition) { _, value in
                player.resumeFromStopPosition = value
            }
        }
    }

    private var playbackRateControls: some View {
        HStack(spacing: 14) {
            playbackSpeedControl
            Button {
                playbackFXLocked.toggle()
                if playbackFXLocked {
                    player.playbackPitch = player.playbackRate
                }
            } label: {
                Image(systemName: "link")
                    .symbolVariant(playbackFXLocked ? .fill : .none)
                    .foregroundStyle(playbackFXLocked ? Color.primary : Color.secondary.opacity(0.5))
            }
            .buttonStyle(.borderless)
            .help("Link speed and pitch for matched tape-style adjustments.")
            .accessibilityLabel(playbackFXLocked ? "Unlink speed and pitch" : "Link speed and pitch")
            playbackPitchControl
        }
    }

    private var processFXButton: some View {
        Button("Process FX") {
            runEdit { _ in
                try AudioEditor.applyPlaybackFX(
                    url: sample.url,
                    rate: player.playbackRate,
                    pitch: player.playbackPitch
                )
            }
        }
        .help("Bake current speed and pitch into a new WAV (e.g. sample_fx_s1.5_p2.wav).")
    }

    private var trimControls: some View {
        HStack(spacing: 14) {
            Button("Trim Selection") {
                runEdit { sel in
                    guard let sel else { throw AudioEditor.EditError.invalidSelection }
                    return try AudioEditor.trim(
                        url: sample.url,
                        start: sel.lowerBound,
                        end: sel.upperBound,
                        fadeMs: fadeMs,
                        playbackFX: playbackFX
                    )
                }
            }

            HStack(spacing: 4) {
                Text("Fade").font(.caption).foregroundStyle(.secondary)
                TextField("ms", value: $fadeMs, format: .number)
                    .frame(width: 40)
                    .textFieldStyle(.roundedBorder)
                Text("ms").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var sliceControls: some View {
        Button("Slice at Onsets") {
            runEdit { _ in try AudioEditor.slice(url: sample.url, onsets: sliceOnsets) }
        }
    }

    private var normalizeControls: some View {
        HStack(spacing: 14) {
            Button("Normalize") {
                runEdit { _ in try AudioEditor.normalize(
                    url: sample.url,
                    targetDBFS: normalizeTarget,
                    playbackFX: playbackFX
                ) }
            }
            HStack(spacing: 4) {
                TextField("dBFS", value: $normalizeTarget, format: .number)
                    .frame(width: 46)
                    .textFieldStyle(.roundedBorder)
                Text("dBFS").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var revealInFinderButton: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([sample.url])
        } label: {
            Image(systemName: "magnifyingglass.circle")
        }
        .help("Reveal in Finder")
        .accessibilityLabel("Reveal in Finder")
    }

    private var playbackFX: AudioEditor.PlaybackFX {
        AudioEditor.PlaybackFX(rate: player.playbackRate, pitch: player.playbackPitch)
    }

    private var playbackSpeedControl: some View {
        HStack(spacing: 4) {
            Image(systemName: "timer")
                .font(.caption)
                .foregroundStyle(.secondary)
            PlaybackSpeedSlider(rate: linkedSpeedBinding)
                .frame(width: 88)
            PlaybackRateField(rate: linkedSpeedBinding)
                .frame(width: 44)
        }
        .help("Playback speed / time stretch (0.25×–4×, pitch preserved). Type 1.5, 1.5×, or 150%. Option-click the slider handle to reset to 1×.")
    }

    private var playbackPitchControl: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform.path")
                .font(.caption)
                .foregroundStyle(.secondary)
            PlaybackSpeedSlider(rate: linkedPitchBinding)
                .frame(width: 88)
            PlaybackRateField(rate: linkedPitchBinding)
                .frame(width: 44)
        }
        .help("Pitch shift (0.25×–4×). Type 1.5, 1.5×, or 150%. Option-click the slider handle to reset to 1×.")
    }

    private var linkedSpeedBinding: Binding<Double> {
        Binding(
            get: { Double(player.playbackRate) },
            set: { value in
                let rate = Float(value)
                player.playbackRate = rate
                if playbackFXLocked {
                    player.playbackPitch = rate
                }
            }
        )
    }

    private var linkedPitchBinding: Binding<Double> {
        Binding(
            get: { Double(player.playbackPitch) },
            set: { value in
                let pitch = Float(value)
                player.playbackPitch = pitch
                if playbackFXLocked {
                    player.playbackRate = pitch
                }
            }
        )
    }

    private var playbackScrubber: some View {
        HStack(spacing: 8) {
            Text(formatTime(player.loadedPath == sample.path ? player.currentTime : 0))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
            PlaybackScrubber(
                currentTime: player.loadedPath == sample.path ? player.currentTime : 0,
                duration: max(sampleDuration, 0.01)
            ) { t in
                if player.loadedPath != sample.path {
                    player.load(url: sample.url)
                }
                player.seek(to: t)
            }
            Text(formatTime(sampleDuration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let s = max(0, seconds)
        if s >= 60 {
            return String(format: "%d:%05.2f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
        }
        return String(format: "%.2fs", s)
    }

    private func runEdit(_ operation: (ClosedRange<Double>?) throws -> URL) {
        do {
            let out = try operation(selection)
            onStatus("Created \((out.lastPathComponent))")
            onFilesChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
