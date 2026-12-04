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
import sys
import os
import json

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import audio_analyzer  # noqa: E402  (heavy: librosa, essentia, numba JIT)


def warm_up():
    """Analyze a short synthetic clip so librosa's lazy imports and numba JIT happen
    before the first real file (otherwise the first file takes several times longer)."""
    import contextlib
    import io
    import tempfile
    import numpy as np
    import soundfile as sf
    sr = 22050
    t = np.arange(sr * 2) / sr
    y = (np.sin(2 * np.pi * 110 * t) * np.exp(-(t % 0.5) * 8)).astype(np.float32)
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "warmup.wav")
        sf.write(path, y, sr)
        with contextlib.redirect_stdout(io.StringIO()):
            audio_analyzer.analyze_file(path, onset_mode="leveled")


try:
    warm_up()
except Exception as e:  # a failed warm-up only costs speed
    print(f"warm-up skipped: {type(e).__name__}: {e}", flush=True)

print("<<<BC_READY>>>", flush=True)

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
            print("<<<BC_DONE>>> " + json.dumps({"path": path, "ok": True, "onsets": onsets}), flush=True)
            continue
        yaml_path = path + ".yaml"
        if req.get("force") and os.path.exists(yaml_path):
            os.remove(yaml_path)
        if not os.path.exists(yaml_path):
            audio_analyzer.process_audio_file(
                path,
                yaml_path,
                bpm_override=req.get("bpm"),
                quick=bool(req.get("quick", False)),
                onset_density=req.get("density") or "MED",
                onset_mode=req.get("onset_mode") or "standard",
                onset_times=req.get("onsets"),
            )
        result = {"path": path, "ok": os.path.exists(yaml_path)}
    except Exception as e:  # keep the worker alive no matter what
        result = {"path": path, "ok": False, "error": f"{type(e).__name__}: {e}"}
    sys.stdout.flush()
    print("<<<BC_DONE>>> " + json.dumps(result), flush=True)
