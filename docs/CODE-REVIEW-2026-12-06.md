# Code Review & Hardening Pass (2026-12-06)

Summary of fixes landed from a full codebase review across `Sources/ButterClassifier/`, `Sources/ButterLite/`, `python/analyzer/`, `python/build_runtime.sh`, and `Package.swift`.

## Shipped Fixes

### 1. Caching, Binary Safety & Runtime Packaging
- **`SpectrogramSettings.fingerprint`:** Replaced Swift's randomized per-process `Hasher` with deterministic 64-bit FNV-1a so `.stf` spectrogram disk caches persist across app restarts.
- **`WaveformCache`:** Switched all binary header reads (`.wfc`, `.wfx`, `.wfc2`, `.sfc`, `.stf`) to `.loadUnaligned`, raised the `.wfx` bin cap to `65_536` (so `32_768`-bin supersample caches hit), checked `.wav.wfc` before legacy `.wfc`, added `spectralCentroids.count` to `.sfc` sizing, and added bounded LRU eviction + in-flight task deduplication.
- **`AudioFileMetadataHints`:** Widened WAV/AIFF chunk sizes to `UInt64` before adding padding and guarded `addingReportingOverflow`.
- **`python/build_runtime.sh`:** Guarded `grep` under `set -euo pipefail`, iterated dylib fixups across both `site-packages` and `butter-fixup` for transitive Homebrew dependencies, added `chmod u+w` before `install_name_tool`, passed paths via `sys.argv`, and switched `curl` to `-fsSL`.

### 2. Data Integrity, Sidecars & Crash Prevention
- **`TagSidecar` & `EditSidecar`:** Hardened `yamlScalar` quoting/escaping for numeric/boolean/special-character tags and `key:` values, preserved explicit `onset_times: []`, avoided double-reading YAML on save, and serialized edit timestamps at `%.6f`.
- **`DetailPane`:** Separated transient playback-rate/pitch display from committed BPM/Key overrides so auditioning never silently writes `_edits.yaml`; removed the non-idempotent `maxValue <= 1.0` onset multiplier; cancelled/tracked `loadEditsTask` across sample switches and `onDisappear`; guarded `watchExternalEdits` against active `persistEditsTask`; removed force-unwrap in Trim Selection.
- **Atomic Sidecar Writes:** Stopped deleting existing `.yaml` files before replacement analysis succeeds in `worker.py` and `LiteAnalyzer.swift`; switched Python (`audio_analyzer.py`) and C++ (`ButterLite.cpp`) YAML writes to temp-file + `os.replace` / `std::rename` with `ferror`+`fclose` checks; deferred `reanalyzeReplacesEditedOnsets` clearing until replacement analysis succeeds.
- **`ButterLite.cpp`:** Sanitized `NaN`/`Inf`/out-of-range samples before flux/median (`std::nth_element`) calculations, validated `std::isfinite(sr)`, checked `malloc` return values, fixed spectral flatness denominator across all bins, and removed BPM edge-bin harmonic clamping bias.
- **Audio & PROC DSP:** Fixed OOB buffer read in `AudioEditor.stutter`, `AudioEditor.walk` double-overlap, `vDSP_fft_zrip` 2× round-trip scaling + packed DC/Nyquist bin `0` handling (`spectralBlur`, `spectralGate`, `spectralDelay`, `spectralShift`), granular `norm += w` accumulation, Cytomic/TPT SVF stability + `peakingEQ` Nyquist clamping, non-finite script rejection (`ProcScriptParser`), parameter bounds clamping (`ProcRunner`), background execution + preview cleanup (`ProcShellView`), and `AudioPlayer` tap format/concurrency, `AVAudioFile` stop ordering, rate-change clock resync, post-mixer meter volume, and `deinit` cleanup.
- **`LibraryFeatures`:** Constrained `ensureIndexedAsync` to `@MainActor` and fell back to defaults when corrupt `.yaml` files fail to load.

### 3. Subprocess, Python/Essentia, Rendering & AppKit Reliability
- **`AnalyzerRunner` & `worker.py`:** Separated `stderr` from `stdout`, buffered raw bytes per worker before UTF-8 line decoding, cleared `readabilityHandler` on EOF/cancel/death, added `stdinHandle` serial `writeQueue`, fixed thundering-herd startup spawns, capped mid-file retries, aborted batches cleanly on repeated startup deaths, terminated workers (with `SIGKILL` fallback) on `willTerminateNotification`, and isolated `worker.py` protocol output on dedicated stdout with `gc.collect()`.
- **`audio_analyzer.py`:** Fixed crashes on zero onsets/tempo (`calculate_swing`), empty/short clips (`leveled_band_rise`, `detect_file_onsets`, `spectral_contrast`), silent clips (`avg_rms == 0`), and >2ch downmixing; fixed Essentia `MFCC` unpacking (13 coefficients vs 40 mel bands), `sampleRate` propagation across `MFCC`/`RollOff`/`SpectralPeaks`/`HPCP`/`LoudnessEBUR128`/`PitchSalience`, `PitchSalience` spectrum input, basename-only `bpm_from_filename`, and `bpm_override` swing coupling.
- **`WaveformCanvas` & `WaveformMode`:** Precomputed `chromaSmoothIsFlat` and `contrastMin`/`contrastMax` in `WaveformDrawStats`, rendered `Feat` washes as single closed `Path`s, rasterized `Spectrogram` via a 256-entry RGBA LUT + single `CGImage`, fixed `SpectrogramSupport.upsample` for single-frame spectrograms, and added `spectrogramFingerprint` to `WaveformRenderModel.==`.
- **AppKit & UI:** Guarded wheel/keyboard local monitors against attached sheets, non-key windows, panels, and Settings; kept list arrow routing active when `detailSample == nil`; resolved `.system` background to sRGB for Dark Mode playhead contrast; fixed `TagZonesEditorView` depth scrub coordinate space.

### 4. Library Scanning, UI Fixes & Automated Tests
- **`LibraryScanner` & `ContentView`:** Protected unmounted external/network folders from index pruning, cleared stale scalar fields when sidecars go missing, fixed tag resurrection when `_tags.yaml` exists with empty tags, serialized `rescanAsync` with full `hydrateSidecars(paths: nil)`, and fixed `ProcShellView.onCommitted` / `startWaveformPrecompute` / `refreshAnalyzedFile` coordination races.
- **`SampleFileTableScrollHelper`, Stores, Tagging, Upsampling, STFT:** Fixed `scrollToken` change gating + `NSOutlineView` exclusion; switched bulk tag picker to `intersectionTags`; preserved user edits to bundled PROC presets in `ProcPresetStore`; added `Bundle.module` fallbacks for `swift run`/`swift test`; fixed `LibraryFinderView` playing-bar alignment; fixed `ShiftSelectionSession` reversal shrinking; rewrote `SpectralUpsampler` to downsample >8,192 frames without truncation and interpolate hue circularly; fixed `STFTSpectrogram` `.absolute` dBFS coherent-gain scaling and sparse Mel bands.
- **Unit Tests:** Added `ButterClassifierTests` in `Package.swift` (`Tests/ButterClassifierTests/ButterClassifierTests.swift`).

## Remaining Backlog (Deferred)
- Rebuild `Runtime/` with the updated `python/build_runtime.sh` before distributing `.app` bundles to machines without Homebrew SDL2.
- Split monolithic SwiftUI views (`DetailPane`, `ContentView`, `WaveformCanvas`, `WaveformColorTheme`) into smaller controllers/renderers.
- Unify duplicated `decodeMono` helpers (`WaveformLoader`, `SpectrogramData`, `LiteAnalyzer`) into a shared chunked streaming reader.
- Clean up unused/mothballed code (`ResonateSpectrogram`, `EditorKeyboardMonitor`, legacy unused `SampleFile` columns, `ribbonTint`) and add `.AVAudioEngineConfigurationChange` handling in `AudioPlayer`.
- Move `ProcRunner` intermediate/preview writes directly into temp `workDir` without touching source sample folders, and revisit `TagSuggester` zone/folder rule ordering.
