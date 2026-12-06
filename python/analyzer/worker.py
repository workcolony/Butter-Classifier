"""Persistent analyzer worker.

Imports audio_analyzer (paying the heavy librosa/essentia import cost once),
then processes one file per JSON line on stdin, for the lifetime of the app
session. The analysis itself is delegated to the original, unmodified
process_audio_file, so YAML output is identical to running the script directly.

Protocol (all stdout lines are also streamed to the app's log):
  in:  {"path": "/abs/file.wav", "bpm": 120.0|null, "quick": false, "force": false,
        "density": "RELAX|LOOSE|MED|TIGHT|BUSY"?, "onset_mode": "standard|leveled|lite"?,
        "onsets": [seconds, ...]?,             # supplied onsets skip detection (Lite + Butter)
        "onsets_only": true?}                  # return onsets in BC_DONE, write nothing (tuner preview)
  out: <<<BC_READY>>>                      once imports are done
  out: <<<BC_DONE>>> {"path": ..., "ok": true|false, "error": "..."?}
"""
import gc
import json
import os
import sys

# Reserve original stdout strictly for JSON/sentinel protocol lines; redirect all
# print() / library stdout chatter to stderr so framing cannot be corrupted.
_PROTO_OUT = sys.stdout
sys.stdout = sys.stderr


def _send_proto(msg):
    _PROTO_OUT.write(msg + "\n")
    _PROTO_OUT.flush()


sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import audio_analyzer  # noqa: E402  (heavy: librosa, essentia, numba JIT)


def warm_up():
    """Analyze a short synthetic clip so librosa's lazy imports and numba JIT happen
    before the first real file (otherwise the first file takes several times longer)."""
    import tempfile
    import numpy as np
    import soundfile as sf
    sr = 22050
    t = np.arange(sr * 2) / sr
    y = (np.sin(2 * np.pi * 110 * t) * np.exp(-(t % 0.5) * 8)).astype(np.float32)
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "warmup.wav")
        sf.write(path, y, sr)
        audio_analyzer.analyze_file(path, onset_mode="leveled")


def _peek_analyzer(yaml_path):
    """Read the top-level analyzer: field without a full YAML parse."""
    try:
        with open(yaml_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("analyzer:"):
                    value = line.split(":", 1)[1].strip().strip("\"'")
                    return value or None
                # Stop after the scalar header region; analyzer is near the top for lite/Butter.
                if line.startswith("onset_infos:") or line.startswith("rms:") or line.startswith("chroma"):
                    break
    except OSError:
        return None
    return None


try:
    warm_up()
except Exception as e:  # a failed warm-up only costs speed
    print(f"warm-up skipped: {type(e).__name__}: {e}", file=sys.stderr, flush=True)

_send_proto("<<<BC_READY>>>")

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    path = "?"
    try:
        req = json.loads(line)
        path = req["path"]
        if req.get("onsets_only"):
            onsets = audio_analyzer.detect_file_onsets(
                path,
                onset_density=req.get("density") or "MED",
                onset_mode=req.get("onset_mode") or "standard",
            )
            _send_proto("<<<BC_DONE>>> " + json.dumps({"path": path, "ok": True, "onsets": onsets}))
            continue
        yaml_path = path + ".yaml"
        previous_analyzer = None
        if os.path.exists(yaml_path):
            previous_analyzer = _peek_analyzer(yaml_path)
            if not req.get("force"):
                # Analyze never overwrites; Re-analyze passes force=true.
                name = os.path.basename(path)
                label = previous_analyzer or "unknown"
                print(f"skipped {name}: existing {label} sidecar; Re-analyze to replace", file=sys.stderr, flush=True)
                _send_proto("<<<BC_DONE>>> " + json.dumps({
                    "path": path, "ok": True, "skipped": True, "existing_analyzer": label,
                }))
                continue
        wrote = bool(audio_analyzer.process_audio_file(
            path,
            yaml_path,
            bpm_override=req.get("bpm"),
            quick=bool(req.get("quick", False)),
            onset_density=req.get("density") or "MED",
            onset_mode=req.get("onset_mode") or "standard",
            onset_times=req.get("onsets"),
        ))
        result = {"path": path, "ok": wrote}
        if wrote and previous_analyzer and req.get("force"):
            result["replaced_analyzer"] = previous_analyzer
        gc.collect()
    except Exception as e:  # keep the worker alive no matter what
        result = {"path": path, "ok": False, "error": f"{type(e).__name__}: {e}"}
    sys.stderr.flush()
    _send_proto("<<<BC_DONE>>> " + json.dumps(result))
