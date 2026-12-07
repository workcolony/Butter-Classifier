# Changelog

All notable changes to Butter Classifier are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-12-06

### Added
- Native macOS SwiftUI + SwiftData sample library manager with watched folders and fast index-only scanning (`LibraryScanner`).
- Persistent Python analyzer worker pool (`audio_analyzer.py` + `worker.py`) alongside in-process C++ `ButterLite` (`srdp-lite`) and `Lite+Butter` onset modes.
- Waveform player with gapless loop, reverse, ping-pong, rate/pitch coupling, zero-crossing snapping, and 10+ BASE modes (Original, Supersample, Stereo, Glass/Pitch/Timbre, Chroma, Ribbon, Bands, Feat, Mel Spec) plus SSP-style live OVER meters (`LiveSpectrumAnalyzer`).
- LUP-style PROC effects panel (`ProcEffects`, `ProcRunner`, `ProcScriptParser`, `ProcPresetStore`) and non-destructive trim, slice-at-onsets, and normalize exports.
- Tag sidecars (`_tags.yaml`), auto-tagging (`TagSuggester`), Tag Zones preset editor, LUP-style Library Finder, and classification edit sidecars (`_edits.yaml`).
- Self-contained `.app` bundle builder (`scripts/make_app.sh` + `python/build_runtime.sh`).
- `ButterClassifierTests` unit test target covering sidecars, DSP, upsampling, caching, selection, and `ButterLite`.

### Fixed
- Hardened YAML sidecar quoting/escaping and switched analysis sidecar writes to atomic temp-file replacement across Swift, C++, and Python.
- Separated transient playback rate/pitch preview display from committed `_edits.yaml` overrides and fixed non-idempotent onset scaling.
- Fixed DSP edge cases (`AudioEditor.stutter`, `walk`, `grainScatter`, Cytomic SVF, 2× `vDSP_fft_zrip` scaling, `AudioPlayer` tap/file races) and Essentia sample-rate/MFCC unpacking bugs.
- Fixed deterministic `SpectrogramSettings` fingerprinting, binary cache alignment/caps, `WaveformCanvas` `CGImage` spectrogram rasterization, bounded `WaveformCache` LRU, `AnalyzerRunner` IPC framing/lifecycle, and AppKit `NSEvent` sheet guards.
