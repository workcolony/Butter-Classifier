# Butter Classifier — Roadmap

Living backlog of planned work. Phases 1–6 are complete; see [`LUP-ADAPTATION-PLAN.md`](LUP-ADAPTATION-PLAN.md) for shipped history.

Last updated: 2026-12-03 (19 items; added #18 stem separation, #19 alternate analysis engine)

---

## Priority overview

```mermaid
flowchart TD
    A[12 Tag layout bug] --> B[8–11 Tempo/key + FX UI]
    B --> C[1 Zero-crossing snap]
    C --> L[19 Onset fix + alt engine]
    L --> D[2 Tag suggestions L1+L2]
    D --> E[3 Library Phase A]
    E --> F[13 Spectrogram v1]
    F --> G[4 Script editor]
    G --> H[5 pygmu worker]
    H --> I[14 MIDI keyboard]
    I --> K[18 Stem separation]
    K --> J[17 MuScriptor transcription]
```

| Priority | # | Item | Effort |
|----------|---|------|--------|
| Now | 12 | Tag controls alignment bug | ~15 min |
| Next | 8–11 | Tempo/key + FX coupling *(implemented 2026-12-03, uncommitted)* | done |
| Soon | 1 | Zero-crossing snap | ~1–2 days |
| Soon | 19 | Lite engine + Timbre/Pitch Glass shipped; hybrid refine still open | ~1–2 days left |
| Then | 2 | Tag suggestions (instrument + genre) | ~1 week |
| Medium | 3, 7, 13, 15, 16 | Library feel, add-folder verify, spectrogram, stereo overlay, Get Info | varies |
| Later | 4, 5, 6, 14, 17, 18 | Script editor, pygmu, Tag Zones, MIDI keyboard, audio→MIDI transcription, stem separation | larger |

---

## 1. Zero-crossing snap

**What:** Snap playhead, onsets, selection edges, and loop points to the nearest zero crossing on commit (not during playback).

**Why:** The editor already has all interaction points (`WaveformView`, loop drag, `addOnset`, selection). The gap is sample-accurate data — `WaveformData` only has min/max display bins.

**Approach:**
1. Add `ZeroCrossingIndex` — decode mono PCM once (or cache alongside waveform load), scan for crossings in a ±2–8 ms window.
2. Expose `snapTime(_:direction:)` that picks nearest crossing; for loops, prefer matching crossing direction at start/end.
3. Hook on **mouseup / commit** in classify mode, trim selection, and seek — not on every playhead tick.
4. Settings toggle + Option bypass.

**Effort:** ~1–2 days. Self-contained, no new dependencies.

---

## 2. Better tag suggestions (instrument + genre)

**What we have:** `TagSuggester` with filename tokens, simple audio heuristics, and Tag Zone scalar matching. Genre is thin; instrument detection beyond kick/snare/top is limited. Analyzer already computes MFCCs, chroma, spectral rolloff, ZCR, swing — but `TagSuggester` doesn't use most of it.

**Approach (layered):**

**Layer 1 — Quick wins**
- Expand `tag-token-rules.json`: `rock`, `hip-hop`, `jazz`, `pop`, `dnb`, `house`, `trap`, etc.
- Parse parent folder names for genre (`…/Techno/Kicks/…`).
- Use existing scalars better: BPM bands, swing → funk/jazz hints, onset density → drums vs pads.

**Layer 2 — Feature profiles**
- Add `InstrumentProfile` scoring in `TagSuggester.fromAudio` (kick, snare, hi-hat, bass, pad, guitar/keys).
- Use MFCC means from YAML as distance-to-reference vectors.
- Genre profiles: tempo + energy + brightness + harmonic/percussive ratio.

**Layer 3 — Analyzer-side classifier** *(if heuristics plateau)*
- Optional Python step: Essentia, PANNs/YAMNet, or sklearn on MFCCs.
- Write `instrument_hints` / `genre_hints` into YAML.
- Swift reads hints with high confidence; filename rules win on conflict.

**Layer 4 — Learn from library**
- When user confirms tags, store feature vector → tag pairs for kNN or co-occurrence boost.

**Recommendation:** Layer 1+2 first — no new ML deps.

---

## 3. Library browser → more LUP-like

**What we have:** `LibraryFinderView` — horizontal glyph strip, sorted by X axis; Y axis only changes bar height. Tag AND-filter, optional tag-zone scrub, ←/→ navigation, preview panel. Functional but feels like a macOS sheet, not LUP's lobby.

**Gaps vs LUP:**

| Gap | Approach |
|-----|----------|
| 1D layout | True **2D crate**: X and Y axes place columns in x/y space (scatter), not just height. |
| Visual density | Darker canvas, tighter columns, less chrome; glyph colors from analysis. |
| Tag filtering | AND vs OR toggle; persistent tag chips. |
| Keyboard | Shift+arrow range select; up/down when 2D layout exists; auto-scroll focused column. |
| Play behavior | Option: play on focus / audition strip without clicking Play. |
| Workflow | Batch tag from Library; "add to selection" back to main browser. |

**Phased plan:**
- **Phase A** (feel): dark theme, column density, play-on-focus, OR tag filter.
- **Phase B** (function): 2D axis layout, 2D keyboard navigation.
- **Phase C** (workflow): multi-select + batch tag/analyze.

---

## 4. Monaco-style PROC script editor

**What:** Syntax highlighting, line numbers, and routine-name awareness in the PROC script tab (today it's a plain `TextEditor`).

**Approach (pragmatic tiers):**

| Tier | What | Tradeoff |
|------|------|----------|
| **A — "Monaco feel"** | `NSTextView` wrapper: monospaced font, line numbers, `#` comments greyed, routine IDs highlighted, invalid routine names underlined | No web deps; 80% of the UX benefit |
| **B — Autocomplete** | Popup from `ProcCatalog` routine IDs + param names when typing | Small addition on top of A |
| **C — Full Monaco** | `WKWebView` + bundled Monaco | True editor, but heavy |

**Recommendation:** Tier A+B.

---

## 5. pygmu / CDP port

**What:** LUP's deeper spectral/granular effects come from pygmu (Python) and CDP. Butter already has Swift approximations but they're not equivalent.

**Approach:**
1. **Audit gap** — compare LUP preset chains against `proc-routines.json`; tag each as "Swift OK", "needs pygmu", or "needs CDP".
2. **Python worker path** — add `proc_worker.py` beside `audio_analyzer.py`; IPC for preview/commit WAV paths.
3. **Swift port path** — only for 2–3 high-value routines where Python latency hurts.
4. **CDP** — likely external binary; only if specific transforms are irreplaceable.

**Recommendation:** Start with audit + Python worker for `spectblur`-class routines; don't attempt full CDP install.

---

## 6. Tag Zones — simplify or remove

**What it does today:**
1. **Library filter scrub** — vertical slider picks tags from depth bands in a preset.
2. **Tag suggestions** — `TagSuggester.fromTagZones` suggests tags when scalars fall inside a zone band.
3. Full **Tag Zones editor** (toolbar → Tag Zones).

**Options:**

| Option | Effect |
|--------|--------|
| Keep, hide scrub | Remove Library "Tag zone scrub" toggle; keep editor for power users |
| Fold into Library | Drop separate Tag Zones window; use axis pickers + tag chips only |
| Remove entirely | Delete zone-based suggestions; rely on filename + improved audio classifier |

**Recommendation:** Don't invest more until tag suggestions improve (#2). If audio classification gets good enough, zones become redundant.

---

## 7. Add folder UX *(may be done — verify)*

**What:** Two-button folder picker ("Add to Library" vs "Add and Scan"), plus analyzer/scan progress in the bottom status bar (not buried above the file table).

**Status:** Implemented 2026-07-11 (`AddFolderPanel.swift`, bottom status bar in `ContentView`). Verify in a fresh run.

---

## 8–11. Tempo, key, and playback FX coupling *(implemented 2026-12-03, uncommitted)*

Grouped workstream — items 8–11 belong together.

### 8. Display native tempo & key

Analyzer writes `key_est` from mean `chroma_cens` (dominant PC + minor/major third heuristic). Hydrated onto `SampleFile.keyEst`. Header shows BPM and Key whenever analyzed; edit overrides still win for classification.

### 9. Preview adjusted tempo/key from speed & pitch

Header shows `native → effective` while playback rate/pitch ≠ 1× (`MusicalTranspose`).

### 10. Bidirectional tempo/key override ↔ speed/pitch

BPM/Key fields commit via Return: save overrides and back-solve rate/pitch from native. Linked 🔗 keeps tape-style lock. Fields follow FX while rate/pitch ≠ 1×.

### 11. Text entry for speed & pitch

`PlaybackRateField` beside each slider parses `1.5` / `1.5×` / `150%` (clamp 0.25–4×). Option-click slider still resets.

**Key files:** `DetailPane.swift`, `PlaybackSpeedSlider.swift`, `MusicalTranspose.swift`, `AudioPlayer.swift`, `audio_analyzer.py`, `Models.swift`, `AnalysisResult.swift`, `LibraryScanner.swift`.

---

## 12. Tag controls alignment bug *(fixed 2026-12-03, uncommitted)*

**Symptom:** When a file has no tags, the "add tags" field and Add/Pick/Suggest buttons appear on the left. With tags present, they appear on the right. They should always stay on the right.

**Root cause:** In `SampleTagsEditor`, tags and controls share one `HStack`. When `FlowLayout` has no tag chips, controls sit at the leading edge.

**Fix:** Split the row — tags in a leading `FlowLayout`, controls in a trailing group pinned right:

```swift
HStack(alignment: .top, spacing: 8) {
    FlowLayout { /* tag chips */ }
    Spacer(minLength: 8)
    HStack { /* add field + Add/Pick/Suggest — always trailing */ }
}
```

**File:** `TagPickerSheet.swift` (`SampleTagsEditor`).

---

## 13. Spectrogram waveform mode

**Status:** Mel STFT v1 shipped 2026-07-23 (`STFTSpectrogram`, `.stf` cache). Resonate (François ICMC 2025) mothballed in `ResonateSpectrogram.swift` for reference. Remaining: settings panel + LOD controls.

**What:** `WaveformMode.spectrogram` with a settings panel similar to LUP's spectrogram settings.

**Shipped defaults:**

| Setting | Value |
|---------|---------|
| Type | Regular STFT (Accelerate) |
| FFT size | 2048 |
| Window | Blackman |
| Time overlap | 4× (hop 512; 1024 above 90 s) |
| Frequency scale | Mel (96 bands) |
| Color map | Per waveform theme |
| Amplitude range | −80 … 0 dB (peak-relative) |
| Cache | `.stf` sidecar next to sample |

**Still todo:**
1. `SpectrogramSettings` struct (UserDefaults-backed, like waveform themes).
2. Settings sheet (gear menu on mode picker).
3. LOD: decimate bins/time for files > 90 s unless high-quality is forced; cache size cap.
4. Optional: absolute dB floor (−120), window/FFT pickers.

---

## 14. MIDI integration

**What:** Control sample playback and workflow via MIDI keyboard or controller.

### Core playback control (v0)

- **Note-on triggers play** — map MIDI notes to currently selected sample (or audition pad bank)
- **Note-off behavior** — stop on release, one-shot, or gate while held (configurable)
- **Velocity → volume** — map note velocity to playback gain
- **Pitch bend / key follow** — transpose playback by semitones from a base note (synergy with #8–11)
- **Sustain pedal (CC64)** — hold samples or latch loop playback

### Sample triggering modes

| Mode | Behavior |
|------|----------|
| One-shot | Each note-on plays from start (or cursor) |
| Retrigger | Restarts on every note-on while playing |
| Choke group | New note stops the previous (drum one-shots) |
| Round-robin | Cycle through selected files on repeated hits |
| Multi-sample map | Spread selected files across a keyboard range |

### Navigation & workflow

- **MIDI → file list** — program change or note range selects next/previous sample
- **MIDI → Library browser** — trigger audition from glyph canvas via mapped notes
- **MIDI learn** — click a control, press a MIDI message, store the binding
- **MPC-style pads** — assign recent / favorited / tagged samples to a 4×4 grid

### Transport & editor control

- **Play/pause/stop** — dedicated CC or note mappings
- **Seek/scrub** — encoder or pitch wheel mapped to playhead position
- **Loop brace nudge** — CC adjusts loop in/out while classify mode is on
- **Tag confirm/dismiss** — map "apply suggestion" / "next file" to buttons or footswitches

### Tempo & FX coupling

- **Clock sync** — receive MIDI clock to lock playback rate to external tempo
- **MIDI CC → speed/pitch** — real-time FX control from knobs
- **Note → target key** — play a note to set pitch-shift target (bidirectional key override)

### Technical approaches on macOS

| Approach | Pros | Cons |
|----------|------|------|
| Core MIDI | Native, low latency, no deps | More boilerplate |
| AVFoundation MIDI | Fits existing `AudioPlayer` / `AVAudioEngine` stack | Less flexible for hot-plug |
| Virtual MIDI port | Other apps can send notes to Butter | Needs IAC driver for some users |

### Architecture sketch

```
MIDIInputManager
  ├── device enumeration + hot-plug
  ├── MIDILearnStore (UserDefaults / JSON)
  └── route messages → MIDIAction enum

MIDIAction → AudioPlayer / SampleListNavigation / DetailPane
  ├── .triggerPlay(note, velocity)
  ├── .stop
  ├── .selectSample(index)
  ├── .setPlaybackRate(ccValue)
  └── .nudgeLoop(delta)
```

### Settings UI

- Input device picker (multi-device)
- Channel filter (1–16, omni)
- Base note / octave for sample mapping
- Velocity curve
- "MIDI enabled" master toggle (off by default)
- Learn mode indicator in status bar

### Phased rollout

1. **v0** — note-on plays/stops current sample, velocity → volume
2. **v1** — MIDI learn for play/stop/next/prev; base-note transpose
3. **v2** — multi-sample keyboard map, choke groups, pad mode
4. **v3** — clock sync, CC → FX, Library audition via MIDI

**Depends on:** Solid playback UX (#8–11) before advanced MIDI/FX coupling.

**Note:** This is MIDI *input* (keyboard/controller → Butter). For audio → MIDI *transcription*, see **#17**.

---

## 17. Audio → MIDI transcription (MuScriptor)

**What:** Transcribe a sample's audio into multi-instrument MIDI using [MuScriptor](https://github.com/muscriptor/muscriptor) — note onsets/offsets with instrument group labels, written as a sidecar next to the WAV.

**Why:** Enables melody/harmony inspection, MIDI export, and (later) instrument-aware tag suggestions. Complements analysis YAML (BPM, onsets, MFCCs) with full polyphonic pitch content.

**Reference docs:**
- [`MUSCRIPTOR-REFERENCE.md`](MUSCRIPTOR-REFERENCE.md) — API, models, instrument groups, local fork
- [`MUSCRIPTOR-INTEGRATION-PLAN.md`](MUSCRIPTOR-INTEGRATION-PLAN.md) — phased rollout, sidecar design
- Validated decoder fixes: `../midi classifier` branch `local/butter-reference`

**Not the same as #14:** #14 is MIDI keyboard control of playback; #17 is machine transcription of audio content.

### Phased rollout

| Phase | Scope |
|-------|--------|
| **A** | Batch transcribe → `sample.wav.mid` sidecar; subprocess or worker |
| **A′** | Standalone `MidiPreviewPlayer` — audition MIDI in-app; `AudioPlayer` unchanged; no WAV/MIDI sync |
| **B** | Persistent `TranscriptionRunner` (mirror `AnalyzerRunner`) |
| **C** | Structured `notes.yaml` + in-app piano roll (unsynced playhead OK) |
| **C′** | Synced WAV+MIDI compare (`TranscriptionPreviewEngine`); mix, stereo A/B |
| **D** | Tag ↔ instrument conditioning bidirectional |

### Sidecar

| File | Owner | Purpose |
|------|-------|---------|
| `sample.wav.mid` | Transcription worker | Standard MIDI export |
| `sample.wav_notes.yaml` *(optional)* | Transcription worker | Note events for native UI |

### Must carry from local spike

Decoder patches in `muscriptor/events.py` — without them, first notes at 5 s chunk boundaries and tie-prologue openings are dropped. See [`LOCAL-PATCHES.md`](../midi%20classifier/docs/LOCAL-PATCHES.md).

### Packaging notes

- Model weights: HuggingFace gated, CC BY-NC 4.0
- `small` variant realistic for CPU app bundle; larger variants optional download
- PyTorch + muscriptor add significant bundle size

**Effort:** Phase A ~3–5 days; Phase A′ ~2–4 days on top of A; full Phase C ~2–3 weeks; Phase C′ ~1 week on top of A′ + C.

**Depends on:** Stable analyze/playback UX (#8–11) recommended before heavy ML jobs in-app.

---

## 18. Stem separation

**What:** Split a sample into stems (drums, bass, vocals, other — and with larger models guitar, piano, or dozens of instrument groups), written as new WAVs next to the source. Runs locally; no audio leaves the machine.

**Why:** Turns full mixes and dense loops into usable material (drum-only loops, acapellas, "everything but vocals"). Stems also give tag suggestions (#2) a strong signal — per-stem energy says whether a file is drums, has vocals, is bass-heavy — and give transcription (#17) cleaner input per instrument.

**Inspiration:** [INTERSECT](https://github.com/tucktuckg00se/INTERSECT) ships this in a sampler plugin ([stem separation docs](https://tucktuckg00se.github.io/INTERSECT/stem-separation/)). INTERSECT itself is GPL-3 / JUCE C++, so **no code reuse** — we borrow the workflow and the (MIT-licensed) models only.

### Candidate models (all MIT per INTERSECT's docs; verify on adoption)

| Model | Stems | Download | RAM | CPU time (3-min song, 12-core) |
|-------|-------|----------|-----|--------------------------------|
| SCNet (starrytong), 8-bit | 4: drums, bass, other, vocals | 13 MB | 3 GB | ~2 min |
| Mini-BS-RoFormer V2.5 (HiDolen) | 4 | 97 MB | 5 GB | ~3 min |
| BS-RoFormer SW (jarredou) | 6: + guitar, piano | 739 MB | 6 GB | ~11 min |
| MVSep Mega 53 (ZFTurbo) | 53 instruments, grouped; stems overlap | ~1.4 GB | 9 GB | ~15 min |

**Recommendation:** Bundle SCNet (tiny, fast enough on CPU, covers the common 4-stem case). Offer larger models as optional downloads with checksum verification, like INTERSECT does. Samples are usually short, so even the big models are seconds-to-minutes per file, not per song.

### Output modes

| Mode | Result |
|------|--------|
| Separate | One WAV per selected stem |
| Combine | Selected stems summed into one WAV ("no vocals", "drums + bass") |

Output folder: `<name>_stems/` beside the source (mirrors `<name>_slices/`), files named `<name>.<stem>.wav`. Each stem gets a `_stems.yaml` provenance record (`source`, `model`, `stem`) so the library can group stems under their parent and new stems inherit the parent's edits (BPM override, loop, key).

### Approach

1. **Runtime choice** — Python worker using ONNX Runtime (CoreML execution provider on Apple Silicon) fits the existing `Runtime/` + persistent worker pool. Native Swift via ONNX Runtime's C API or Core ML conversion is an option later if worker latency hurts.
2. **`separator_worker.py`** beside `audio_analyzer.py`; same request/response IPC as analysis workers. Separate pool or a dedicated single worker — models are RAM-heavy, so **don't** run one per core; cap by available RAM.
3. **`StemRunner`** (mirror `AnalyzerRunner`) — queue, progress in bottom status bar, cancel; batch over selection/folder.
4. **UI** — Detail pane / context menu "Separate Stems…" sheet: model picker (installed / download), stem checklist, mode, output folder.
5. **Library** — new stems indexed automatically; file table shows them nested or badged with their parent; optional auto-analyze of new stems.
6. **Tag feedback (later)** — per-stem RMS ratios written to the source's YAML (`stem_energy: {drums: 0.62, vocals: 0.03, …}`) and consumed by `TagSuggester`.

### Packaging notes

- ONNX Runtime + numpy only for SCNet; no PyTorch needed if models are pre-exported to ONNX.
- ONNX Runtime 1.24 dropped x86_64 macOS — **Apple Silicon only** unless we pin an older runtime.
- Model downloads live in `~/Library/Application Support/ButterClassifier/models/`, not the app bundle.

**Effort:** Phase A (worker + SCNet + Separate/Combine + sheet) ~3–5 days; optional model downloads ~1–2 days; stem-energy tag hints ~1 day after #2 Layer 2.

**Key files:** new `python/analyzer/separator_worker.py`, `StemRunner.swift`, `StemSeparationSheet.swift`; `AnalyzerRuntime.swift`, `LibraryScanner.swift`, `DetailPane.swift`, `SampleFileTableView.swift`, `python/build_runtime.sh`.

**Depends on:** Nothing hard; shares worker/runtime infrastructure with analysis. Pairs well with #2 (tag suggestions) and #17 (transcription input).

---

## 19. Alternate analysis engine (SRDP-lite) — selectable

**What:** Let the user pick which engine writes `sample.wav.yaml`: the current Python **Butter** analyzer, the **SRDP-lite** engine from the Serendipity SSP project (`serendipity-ssp/core/LiteAnalysis.cpp`), or a **Hybrid** that keeps Butter's full feature set but takes onsets and display series from lite.

**Why:** Lite sidecars made on the SSP have looked better in some cases — tighter onsets and more shading in Glass/Ribbon views. A first A/B (2026-12-03, `100MPC01.wav`, 3 s MPC drum loop, 11 hits) confirms both and points at causes in `audio_analyzer.py`:

| | Butter | SRDP-lite |
|---|---|---|
| Onset error vs measured attack (sample envelope, 20% of local peak) | **−20.5 ms mean**, range −31 … −9 ms (sawtooth) | **+0.3 ms mean**, ±5 ms |
| Feature frame hop | 1024 @ 22050 Hz = **46 ms** (65 frames) | 720 @ 48 kHz = **15 ms** (200 frames) |
| `chroma_smooth` variation (lightness std) | **0.000** — flat on drums | 0.181 |
| BPM | 117.5 | 118.7 (true ≈ 117.6 from onset spacing) |
| Run time | ~4 s warm (~100 s cold incl. imports) | ~0.1 s, no Python |

**Likely causes (Butter side):**
1. **Onset quantization.** `librosa.load` resamples to 22050 Hz, but Essentia `OnsetRate` assumes 44.1 kHz (hop 512). Times are rescaled ×2 afterwards, so onsets land on a **23.2 ms grid** — the sawtooth in the error column.
2. **Early bias.** On top of the grid, onsets sit ~20 ms before the attack (frame-start reporting; the `+0.005` fudge is too small and gets doubled by the rescale). Slices and loop braces start in pre-transient silence.
3. **Coarse series.** RMS / centroid / chroma frames are 46 ms; `SpectralUpsampler` interpolates but can't add detail.
4. **`chroma_smooth` is pitch-only.** Harmonic separation + `nn_filter` + 9-frame median removes everything percussive, so drum loops render as one flat color. Lite's version is a stand-in (band energy → hue, RMS → lightness) — not musically "chroma", but it tracks hits, which is what the visuals show.

**What lite lacks:** MFCC, 12-bin chroma / CENS, HPCP, key inputs, kickiness, swing, LUFS, pitch salience, `onset_infos.bands` / `band_bools` (used by tag suggestions). `spectral_contrast` is an RMS stand-in. So **lite alone degrades tagging and Library axes**; it wins on timing and visuals.

### Decisions (2026-12-03)

- **Onset fix first** — done (phase 1 below). Re-making existing sidecars is fine; no migration needed.
- **Ship both engines.** Butter and Lite are both selectable; testing is a light sanity check, not a gate.
- **Two visual tint modes:** keep Butter's harmonic `chroma_smooth` as **Pitch**, add a lite-style band-energy/RMS series as **Timbre**. Both live in the sidecar; the waveform mode picker chooses.
- **Separate lite copies.** Butter gets its own port of `LiteAnalysis.cpp` so it can be tuned for desktop/library use without affecting the SSP build. Note the SSP commit it was forked from.

### Phase 1 — Butter onset fix *(implemented, uncommitted)*

`audio_analyzer.py`: `OnsetRate` now gets its own 44.1 kHz copy resampled from the **native-rate** file (keeps the highs its HFC detector needs; no more ×2 rescale or `+0.005` fudge). New `refine_onsets()` moves each onset to the start of its attack at sample resolution (1 ms envelope, 10% floor→peak rise, 1 ms pre-roll, search clamped between neighbours). `BeatsLoudness` / swing / `onset_infos` use the refined times.

A/B with `scripts/ab_onsets.py` — 16 files from `~/Music/Samples and Loops` (drum loops, one-shots, bass, strings, pad, 8-bit arp, brass, vocal, guitar, drone, flute) plus a synthetic file with known onsets:

| | Old Butter | **New Butter** | Lite |
|---|---|---|---|
| Synthetic truth: mean abs error | 18.1 ms (all early) | **2.9 ms** (sharp hits exactly −1 ms) | 3.6 ms |
| Synthetic truth: recall / precision | 14/19, 14/14 | **15/19, 15/15** | 14/19, 14/14 |
| Median error vs attack, clean material (UKD, SMO, bass, strings, arp) | 13–18 ms early | **1–3.5 ms** | ~5 ms (15 ms grid) |
| Onsets found (all files) | 240 | **403** | 383 |
| FM arp loop (16th notes) | 0 onsets | **14** | 8 |

Notes:
- **~70% more onsets** overall — the old 22 kHz path was missing hits (busy drum loops roughly doubled). Drones and reverb-heavy material also gain onsets (Mid Drone 35 → 79; lite finds 101), so a density control (like lite's RELAX…BUSY) is worth adding.
- **Soft attacks under loud material** are still weak: 3 of 5 synthetic pad notes are missed by every engine, and the ones found land 28–98 ms late (the attack starts inside a kick's tail, so the floor is high).
- The "vs attack" score is unreliable on dense/reverberant files (MPC AIF, jazz drums, pad, vocal, flute): when the envelope never drops below 20% of peak, it runs to its window edge. Every engine scores badly there; treat those rows as noise.
- One-shots starting at t≈0 (snare, guitar) correctly have no interior onsets in Butter; lite fires 2–4 onsets on their decay.

### Phase 1b — Onset density + Leveled scan mode *(implemented, uncommitted)*

**Analyze menu → Onset Scan** (Standard / Leveled) and **Onset Density** (Relax · Loose · Med · Tight · Busy; default Standard + Med). Passed to the worker as `onset_mode` / `density`, recorded in the YAML, also available as `--onset-mode` / `--density` on the CLI.

- **Density** (both modes): every candidate onset is scored by its *leveled band rise* — the dB climb of its strongest band's RMS over 25 ms. Candidates below the density's threshold (10 → 3 dB) drop out, and a minimum gap applies (120 → 30 ms). Relax thins drone wobble and reverb tails (Mid Drone: 45 onsets at Med, 7 at Relax).
- **Leveled** (optional): bottom-up band detector for gentle attacks. Four bands (20–150, 150–600, 600–3k, 3k+ Hz) are each measured in dB with a floor 45 dB below that band's peak, so a quiet pad swelling 10 dB scores like a loud kick rising 10 dB (the "RMS leveler"). Band peaks are added where OnsetRate found nothing, if they clear a higher bar (15 → 6 dB), hold at least half the rise for 80 ms (swell, not beating/vibrato), and are within 30 dB of the loudest band. Each added onset is refined against its own band's envelope.

Sweep (`scripts/ab_onsets.py --variants …`, synthetic hits + pads file and a pads-only file with 20–150 ms attacks at −6 … −30 dB, plus 9 library files):

| | Standard Med | Leveled Relax | **Leveled Med** | Leveled Busy |
|---|---|---|---|---|
| Synthetic truth recall | 19/29 | 25/29 | **28/29** | 28/29 |
| Synthetic precision | 19/24 | 25/27 | **28/31** | 30/37 |
| Drums / bass / strings | baseline | sparser | **≈ same as Standard** | ≈ same |
| Mid Drone / flute / pad loop onsets | 45 / 44 / 15 | 13 / 16 / 9 | 65 / 60 / 20 | 152 / 104 / 34 |

The first untuned leveled pass fired on wobble (drone 186 onsets, flute 188 at Med); the separate band threshold + sustain + relevance checks fixed that.

**Known gap:** slow attacks still land late — 80–150 ms swells come out 20–47 ms after the true start, because the refine threshold sits above the previous note's tail. Next lever: backtrack to where the band's rise *begins* (slope onset) instead of a fraction of floor→peak.

### Phase 2 — Lite engine in Butter *(implemented, uncommitted)*

**Analyze menu → Engine:**

| Engine | What runs | Sidecar `analyzer:` |
|--------|-----------|---------------------|
| **Butter** | Python analyzer, Butter onsets (Standard/Leveled scan) | `butter` |
| **Lite** | In-app SRDP-lite only — no Python, ~0.1 s/file, one job per core. No MFCC/chroma/swing/LUFS/tag bands | `srdp-lite` |
| **Lite + Butter** | Lite picks onsets in Swift, Python worker does the full analysis around them (onsets refined to the attack) | `butter+lite` |

- `Sources/ButterLite/` — C++ target with a C API (`bl_analyze`, `bl_write_yaml`), forked from serendipity-ssp `core/LiteAnalysis.cpp` @ `4d19f5e`. Uses the file's real sample rate; writes integer `sample_rate`, `onset_density`, no end-of-file onset anchor. Verified identical onsets to the SSP harness on a 48 kHz file.
- `LiteAnalyzer.swift` decodes with AVAudioFile (mono mixdown) and calls the C API. Onset Density applies to all engines; Onset Scan only to Butter.
- Worker accepts `"onsets": [...]`; `analyze_file(onset_times=…)` skips OnsetRate and refines the given onsets.
- `AnalysisResult` reads float or int `sample_rate`.

**Still todo:** `analyzer_version`; Library filter by engine; per-file engine in Get Info (#16); quick-scan (RMS-only) still goes through Python.

### Phase 3 — Timbre / Pitch tint modes

**Status:** Shipped 2026-12-03 (UI + writers). Re-analyze samples to get true `timbre_smooth` from Butter; older sidecars synthesize from rms/centroids, and lite mirrors band-energy into both keys.

1. ~~Butter writes a `timbre_smooth` series (lite-style band energy → hue, RMS → lightness) next to `chroma_smooth`; lite writes both keys (band-energy series).~~
2. ~~Waveform mode picker: **Glass** (Pitch) + **Timbre** (SSP-style soft wash); Ribbon has a Pitch/Timbre tint toggle. Pitch falls back to Timbre when `chroma_smooth` is flat (drums).~~
3. Consider finer hop for `rms` / centroid display series in Butter (46 ms today) so Glass shading matches lite.

### Phase 4 *(optional)* — Hybrid

Butter scalars/MFCC/chroma/tag bands + lite onsets and series in one sidecar. Only if Phases 1–3 leave a visible gap.

**Re-run the A/B:** `Runtime/python/bin/python3 scripts/ab_onsets.py --baseline <old audio_analyzer.py> FILE...` (`--make-synthetic OUT.wav` writes a file with known onsets).

### Compatibility notes

- Lite writes `sample_rate: 48000.0` (float); `AnalysisResult` reads `sample_rate as? Int` → nil. Fix the reader to accept floats (or the writer to emit ints).
- `srdp_harness analyze` passes a fixed 48 kHz to `analyzeLite` — fine on SSP (loader resamples), must use the file's real rate in Butter.
- Lite refuses to overwrite a "rich" Butter sidecar unless OVR is on; Butter must honor the inverse (don't silently replace an `srdp-lite` sidecar the SSP owns) or at least warn.

**Effort:** Phase 1 done; lite port + engine picker ~2–3 days; Timbre/Pitch modes ~1–2 days; hybrid ~2 days if needed.

**Key files:** `python/analyzer/audio_analyzer.py`, new `Sources/ButterLite/`, `AnalyzerRunner.swift`, `AnalysisSettings.swift`, `AnalysisResult.swift`, `SpectralUpsampler.swift`, `WaveformCanvas.swift`; reference `serendipity-ssp/core/LiteAnalysis.cpp`, `docs/ANALYSIS.md`.

**Open questions:**
- Default engine for new libraries: Butter (full features, slower) or Lite (instant) with Butter on demand?
- Per-file density/mode (store in `_edits.yaml` so Re-analyze remembers a pad was scanned Leveled)?

---

## 20. Human Interface refinements

**Shipped (2026-12-03, uncommitted):**
- **Tune Onsets panel** — toggle on the Classify row opens an "Analysis settings" strip (Engine, Standard/Leveled, Relax…Busy, Re-analyze File, provenance label "Current: Lite · Med · settings differ"). Changing a setting previews onsets live as dashed lines (Lite in-app ~50 ms; Butter via a worker `onsets_only` request ~0.1 s); Keep re-analyzes and saves, Revert discards. Closes when another sample is selected. Same settings as batch analysis.
- **Onset flash** during playback (time-derived, high-contrast core + wash + edge caps) to spot onsets that don't match the audio.
- Playhead always contrasts with onset markers (auto-picked per theme).
- Re-analyze Replaces Edited Onsets preference (Analyze menu).

**Still to do (from the 2026-12-03 review):**
- ~~**Polish the tuner's look**~~ — *done 2026-12-03:* quieter “Tune” strip (small controls, light background).
- ~~**B. Split Analyze button**~~ — *done 2026-12-03:* primary Analyze runs selection; chevron menu holds batch / re-analyze / waveforms / fixed BPM / Settings.
- ~~**C. Settings window (⌘,)**~~ — *done 2026-12-03:* Settings holds engine/scan/density, re-analyze-replaces-edits, files in parallel, verbose log. Analyze menu is actions only, labeled with current settings ("Analyze Current Folder — Lite · Med"), plus "Analyze Selected at Fixed BPM…" (sheet; replaces the in-menu BPM text field) and "Analysis Settings…".
- ~~**D. Regroup the rows under the waveform**~~ — *done 2026-12-03:* Edit / Play / Process rows; Trim / Slice / Process FX appear only when applicable; Clear Edits confirms first.
- ~~**E. Polish**~~ — *done 2026-12-03:* view switches (Folders, Library, Tag Zones, PROC, Log) grouped apart from Analyze/Rescan; accessibility labels; ⌘R analyze / ⇧⌘R re-analyze; `[` / `]` onset density when the editor has focus.

**Keep:** keyboard routing (list arrows vs editor, Tab onset nav, Return, ⌘-arrows, undo/redo), waveform and scroll modes, Library / Tag Zones / PROC, meters.

---

## 15. Stereo overlay waveform mode

**What:** A waveform view that draws **L** and **R** on the same canvas as semi-transparent fills in two distinct colors. Where both channels overlap (mono or correlated signal), the colors blend into a third mixed hue. Where one channel dominates, that channel's color shows through — making stereo width, hard-panned content, and phase issues visible at a glance.

**Visual model:**

| Signal | What you see |
|--------|--------------|
| Mono / identical L+R | Uniform blended color (color₁ + color₂ at ~50% opacity each) |
| Hard left | Mostly color₁ (L) |
| Hard right | Mostly color₂ (R) |
| Out-of-phase / wide stereo | Alternating or mottled L/R colors within a bin |
| Silence | Background only |

**Current state:** `WaveformLoader` downmixes all channels to mono before binning (`WaveformData` is a single min/max pair per bin). `WaveformCanvas.drawClassicWaveform` draws one envelope. Peak meters already expose separate L/R levels in `AudioPlayer` / `PeakMeterView`.

**Approach:**

1. **Per-channel waveform data**
   - Extend cache format (`.wfc` / `.wfx`) or add `.wfc2` with `{ left: WaveformData, right: WaveformData }`.
   - `WaveformLoader.loadStereo(url:)` — bin L and R independently (reuse existing `bin()` logic per channel; for mono files, duplicate L into R or draw single channel centered).
   - `WaveformCache` loads/stores stereo pairs alongside existing mono caches.

2. **New mode**
   - Add `WaveformMode.stereoOverlay` (label: "Stereo" or "L/R") to the mode picker alongside Original, Supersample, Glass, etc.
   - `WaveformRenderModel` gains optional `leftWaveform` / `rightWaveform` (or `stereo: StereoWaveformData?`).

3. **Drawing**
   - In `WaveformCanvas`, draw R envelope first, then L (or vice versa) with `.color(leftColor.opacity(0.45))` and `.color(rightColor.opacity(0.45))`.
   - Use **source-over compositing** so overlap naturally produces the blend.
   - Optional thin stroke on top for readability at high zoom (reuse theme stroke colors).

4. **Colors**
   - Default pair: e.g. cyan (L) + magenta (R) → white-ish blend when mono; or theme-derived L/R from `WaveformColorTheme` (add `stereoLeft` / `stereoRight` to `ResolvedWaveformTheme`).
   - Respect existing theme picker; Snapper-style themes could use accent + complement.

5. **Interaction**
   - All existing editor interactions unchanged (playhead, selection, loop, onsets use time axis only — same bin count as mono).
   - Mono files: both envelopes identical → uniform blend (validates the "mono = blended color" expectation).

6. **Performance**
   - Same bin count as classic waveform; only draw cost is 2× fill passes. `.drawingGroup()` cache already used in `WaveformCanvas`.
   - No analysis YAML required — works on any file, like Original/Supersample.

**Effort:** ~1–2 days. Mostly loader/cache extension + one new draw path. Natural companion to #13 (spectrogram) as another waveform display mode.

**Key files:** `WaveformLoader.swift`, `WaveformData.swift` (or new `StereoWaveformData`), `WaveformCache.swift`, `WaveformMode.swift`, `WaveformCanvas.swift`, `WaveformColorTheme.swift`.

---

## 16. Get Info — sample metadata inspector *(view + edit)*

**What:** A **Get Info** command (⌘I or context menu) that opens a popup/sheet showing deep sample metadata from all sidecars and the SwiftData cache — organized in a **database-style grid** (key / value / type / source) for easy scanning, sorting, and drill-down. **Editable rows** write back to the appropriate sidecar; read-only rows (analysis machine output) are clearly marked.

**Data sources to surface:**

| Source | File | Examples | Editable? |
|--------|------|----------|-----------|
| Analysis | `sample.wav.yaml` | `duration`, `sample_rate`, `bpm_est`, `kickiness`, `pitch_salience`, `integrated_loudness_ebur128`, swing stats, `mfcc`, `chroma`, `rms`, `onset_times`, `onset_infos`, … | **Read-only** (re-analyze overwrites) |
| Edits | `sample.wav_edits.yaml` | `onset_times`, `loop_start`, `loop_end`, `bpm_override`, `key` | **Yes** |
| Tags | `sample.wav_tags.yaml` | `tags`, `suggested` (tag, confidence, source) | **Yes** (tags; dismiss/apply suggestions) |
| App cache | SwiftData `SampleFile` | Indexed scalars, `isAnalyzed`, `yamlModifiedAt`, library glyphs, path/folder | Derived (refreshed on save) |
| File system | Audio file | Size, modified date, format (via `AVAudioFile`) | Read-only |

Much of the analysis YAML is **not** loaded into Swift today (`AnalysisResult` only parses a subset for waveform/tagging). Get Info is the right place to expose the full dump without bloating the main UI — and to edit user-owned fields without opening Classify mode or the tag row.

**UI concept:**

```
┌─ Get Info: kick_808.wav ─────────────────────────────┐
│ [Summary] [Analysis] [Edits] [Tags] [Raw YAML]      │
├──────────────────────────────────────────────────────┤
│ 🔍 Filter…                          Sort: Key ▼     │
├──────────────┬─────────────────┬──────┬─────────────┤
│ Key          │ Value           │ Type │ Source      │
├──────────────┼─────────────────┼──────┼─────────────┤
│ bpm_est      │ 128.0           │ f64  │ analysis 🔒 │
│ kickiness    │ 72.4            │ f64  │ analysis 🔒 │
│ bpm_override │ [128.0]         │ f64  │ edits    ✎  │
│ key          │ [Am]            │ str  │ edits    ✎  │
│ loop_start   │ [0.120]         │ f64  │ edits    ✎  │
│ onset_times  │ [24 items]      │ arr  │ edits    ✎▸ │
│ tags         │ snare, 808      │ list │ tags     ✎  │
└──────────────┴─────────────────┴──────┴─────────────┘
│ Unsaved changes · Revert · Apply  ·  Copy  ·  ⌘S   │
└──────────────────────────────────────────────────────┘
```

**Approach:**

1. **Generic YAML tree flattening**
   - `SampleInfoModel` loads raw YAML via Yams into `[InfoRow]` with path notation (`mfcc[3][7]`, `onset_infos[2].bands`).
   - Row types: scalar, array (collapsible summary + count), nested object (drill-in or expandable tree).
   - Each row carries `isEditable`, `writeTarget` (`.edits`, `.tags`, `.none`).
   - Tag rows from `TagSidecar.Document`; edits from `EditSidecar`; merge with `SampleFile` cached fields (mark source column).

2. **Grid view**
   - SwiftUI `Table` or `OutlineGroup` for macOS-native feel — sortable columns (Key, Value, Type, Source).
   - Search/filter bar across keys and values.
   - **Inline edit:** double-click or ✎ on editable scalars → `TextField` / stepper; commit on Return or blur.
   - **Array editor:** drill-in pane for `onset_times` (add/remove/reorder rows), `tags` (chip list + add field), loop pair (start/end with validation).
   - Click read-only array → expansion + sparkline only (no edit).
   - Lock icon 🔒 on analysis rows; pencil ✎ on user-owned rows.

3. **Tabs / sections**
   - **Summary** — headline metrics; quick-edit BPM/key/tags when editable overrides exist.
   - **Analysis / Edits / Tags** — filtered views by source; Edits and Tags tabs default to edit-friendly layout.
   - **Raw YAML** — split pane: left = sidecar picker, right = monospaced text; **live sync** from grid edits for edits/tags sidecars; analysis tab read-only with "Re-analyze" button.

4. **Write path & sync**
   - Edits tab changes → `EditSidecar.save` → `LibraryScanner` refresh indexed fields (`editBpmOverride`, `editOnsetTimes`, etc.) → notify `DetailPane` / waveform to reload onsets & loop.
   - Tags tab changes → `TagSidecar.save` / `LibraryScanner.saveTags` → refresh catalog counts.
   - Suggested tags: apply (+) or dismiss (×) inline; same as main tag row.
   - **Apply / Revert** bar when dirty; ⌘S saves all pending sidecar writes.
   - Reuse existing validation (loop end > start, BPM > 0, key non-empty trim).

5. **What not to edit here (v1)**
   - Analysis YAML scalars/arrays — owned by analyzer; editing would be overwritten on re-analyze. Show with tooltip: "Re-analyze to refresh."
   - Optional later: "Promote to override" — copy `bpm_est` → `bpm_override` with one click (bridges analysis → edits without manual retype).

6. **Entry points**
   - Detail pane toolbar button (ⓘ) next to Reveal in Finder.
   - Context menu on file table row: "Get Info".
   - Keyboard shortcut ⌘I when a sample is selected.
   - Works with multi-select: show info for focused file; bulk-edit **tags only** in v2 (same tags applied to all selected).

7. **Stale / missing indicators**
   - Flag when `yamlModifiedAt` ≠ sidecar mtime, or file modified since last analyze.
   - Grey out analysis tab when `isAnalyzed == false` with "Analyze to populate" CTA.
   - Warn if edits conflict with open Classify session on same file (reload or block Apply).

8. **Performance**
   - Lazy-load full YAML on sheet open (don't parse 40+ array fields on every row select).
   - Cache parsed `SampleInfoModel` keyed by path + sidecar mtime; invalidate on Apply.
   - Cap inline array preview (first 256 elements) with "show all" for huge chroma/MFCC frames.

**Effort:** ~3–4 days (view + flattener + editable grid + sidecar write-back + DetailPane sync).

**Key files:** new `SampleInfoSheet.swift`, `SampleInfoModel.swift`, `YAMLValues.swift`, `EditSidecar.swift`, `TagSidecar.swift`, `LibraryScanner.swift`, `AnalysisResult.swift`, `DetailPane.swift`, `SampleFileTableView.swift`.

**Future extensions:**
- Copy row / copy section as YAML or JSON
- Diff view (analysis vs edits for onsets/BPM/key)
- "Promote to override" from analysis → edits
- Bulk tag edit for multi-select
- Export info report for selected files

---

## Still deferred (not on active backlog)

From original plan — larger bets, not prioritized:

- AU plugin chain
- Live collaborative rooms
- PUBS tab
- Full Monaco / WKWebView script editor (see #4 Tier C)
- Chroma pitch labels (C, C#, D… on chromagram Y axis)
- Glass/chroma tuning — per-theme contrast slider
- File list auto-scroll verification after shift+multi-select fix

---

## Suggested implementation order

1. **#12** Tag layout bug (done)
2. **#8–11** Tempo/key + FX UI (done 2026-12-03)
3. **#1** Zero-crossing snap
4. **#19** Onset timing fix (done) → lite engine picker → Timbre/Pitch tint modes
5. **#2** Tag suggestions L1+L2
6. **#3** Library Phase A
7. **#13** Spectrogram v1
8. **#15** Stereo overlay waveform
9. **#16** Get Info metadata inspector
10. **#4** Script editor Tier A+B
11. **#5** pygmu audit + worker
12. **#6** Tag Zones decision (after #2)
13. **#14** MIDI keyboard v0 → v3
14. **#18** Stem separation Phase A (SCNet bundled)
15. **#17** MuScriptor transcription Phase A → D (see integration plan)
16. **#7** Verify add-folder UX
