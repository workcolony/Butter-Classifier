#!/usr/bin/env python3
"""
A/B onset timing and display-series resolution across analysis engines.

Runs the current Butter analyzer, optionally a baseline copy of it (e.g. the
previous git revision), and the SRDP-lite engine (via `srdp_harness`) on copies
of each input file, then scores onsets against:

  * ground truth, when `<file>.truth.json` (a list of onset seconds) sits next
    to the input — see --make-synthetic;
  * the measured attack: the point where a 1 ms amplitude envelope first rises
    past 20% of its local peak, searching ±80 ms but never past halfway to a
    neighbouring onset. Butter's refinement targets 10% (+1 ms
    pre-roll), so expect a few ms of negative bias there — it is a sanity
    check, not an independent truth.

Never writes next to the inputs; everything happens under --work.

Usage (from the repo root, with the bundled runtime):
  Runtime/python/bin/python3 scripts/ab_onsets.py FILE... \
      [--baseline <(git show HEAD:python/analyzer/audio_analyzer.py)] \
      [--harness ../Percussa\\ SSP/serendipity-ssp/build-mac/srdp_harness]
  Runtime/python/bin/python3 scripts/ab_onsets.py --make-synthetic OUT.wav
"""
import argparse
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np
import soundfile as sf
import yaml

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MATCH_WINDOW = 0.050  # seconds; an onset within this of a truth onset is a hit
AGREE_WINDOW = 0.025  # seconds; engines "agree" on an onset within this


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.path.insert(0, os.path.dirname(path))
    spec.loader.exec_module(mod)
    return mod


def make_synthetic_pads(path, sr=48000):
    """Gentle material only: overlapping pad/bass swells, 20–150 ms attacks, levels −6…−30 dB."""
    rng = np.random.default_rng(11)
    dur = 12.0
    y = rng.normal(0, 0.0003, int(sr * dur))
    notes = [  # (start s, attack s, level dB, freqs Hz)
        (0.40, 0.020, -6, (110, 220)), (1.60, 0.080, -18, (261.6, 329.6, 392)),
        (2.70, 0.150, -12, (196, 246.9)), (3.50, 0.040, -30, (523.3,)),
        (4.60, 0.100, -24, (55, 110)), (5.80, 0.060, -9, (293.7, 370, 440)),
        (6.90, 0.030, -27, (659.3, 784)), (8.00, 0.120, -15, (82.4, 164.8)),
        (9.20, 0.050, -21, (349.2, 440, 523.3)), (10.30, 0.090, -12, (130.8, 196)),
    ]
    for t, attack, level, freqs in notes:
        n = int(sr * 1.6)
        tt = np.arange(n) / sr
        amp = np.minimum(1.0, tt / attack) * np.exp(-np.maximum(0, tt - attack) * 1.2) * 10 ** (level / 20)
        tone = sum(np.sin(2 * np.pi * f * tt + rng.uniform(0, 6.28)) for f in freqs) / len(freqs)
        i = int(t * sr)
        y[i:i + n] += tone * amp
    y /= max(1.0, np.abs(y).max() / 0.95)
    sf.write(path, y.astype(np.float32), sr)
    with open(path + '.truth.json', 'w') as f:
        json.dump([t for t, *_ in notes], f)
    print(f'wrote {path} ({len(notes)} truth onsets)')


def make_synthetic(path, sr=48000):
    rng = np.random.default_rng(7)
    dur = 8.0
    y = rng.normal(0, 0.0005, int(sr * dur))
    truth = []
    for t in np.arange(0.5, dur - 0.5, 0.5):  # sharp hits: kick/noise burst
        n = int(sr * 0.25)
        tt = np.arange(n) / sr
        hit = np.sin(2 * np.pi * 60 * tt) * np.exp(-tt * 18) * 0.7
        hit += rng.normal(0, 1, n) * np.exp(-tt * 60) * 0.3
        i = int(t * sr)
        y[i:i + n] += hit
        truth.append(t)
    for t in (0.75, 2.25, 3.9, 5.6, 6.8):  # soft pad notes, 40 ms attack
        n = int(sr * 0.6)
        tt = np.arange(n) / sr
        amp = np.minimum(1.0, tt / 0.040) * np.exp(-np.maximum(0, tt - 0.04) * 3) * 0.25
        note = sum(np.sin(2 * np.pi * f * tt) for f in (220, 277.2, 329.6)) / 3
        i = int(t * sr)
        y[i:i + n] += note * amp
        truth.append(t)
    y /= max(1.0, np.abs(y).max() / 0.95)
    sf.write(path, y.astype(np.float32), sr)
    with open(path + '.truth.json', 'w') as f:
        json.dump(sorted(truth), f)
    print(f'wrote {path} ({len(truth)} truth onsets)')


def attack_time(env, sr, t, prev_t=None, next_t=None):
    lo = t - 0.08 if prev_t is None else max(t - 0.08, (prev_t + t) / 2)
    hi = t + 0.08 if next_t is None else min(t + 0.08, (t + next_t) / 2)
    a, z = max(0, int(lo * sr)), min(len(env), int(hi * sr))
    seg = env[a:z]
    if len(seg) < 2:
        return t
    p = int(seg.argmax())
    i = p
    while i > 0 and seg[i] > 0.2 * seg[p]:
        i -= 1
    return (a + i) / sr


def inner(onsets, dur):
    return sorted(float(t) for t in onsets if 0.02 < t < dur - 0.02)


def nearest(ts, t):
    return min(ts, key=lambda u: abs(u - t)) if ts else None


def run_butter(mod, path):
    with contextlib.redirect_stdout(io.StringIO()):
        r = mod.analyze_file(path)
    return r


def run_onset_variant(mod, path, density, mode):
    """Only the onset stage of the current analyzer, for quick mode/density sweeps."""
    import librosa
    from essentia import array as e_array
    from essentia.standard import OnsetRate
    y, sr = librosa.load(path, sr=None, mono=True)
    y_onset = y if sr == mod.ONSET_RATE_SR else librosa.resample(y, orig_sr=sr, target_sr=mod.ONSET_RATE_SR)
    raw, _ = OnsetRate()(e_array(y_onset))
    return {'onset_times': mod.detect_onsets(y, sr, raw, density=density, mode=mode)}


def run_lite(harness, path):
    out = path + '.yaml'
    if os.path.exists(out):
        os.remove(out)
    subprocess.run([harness, 'analyze', path, '--out', out],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with open(out) as f:
        r = yaml.safe_load(f)
    os.remove(out)
    return r


def series_stats(r, dur):
    rms = r.get('rms') or []
    if rms and isinstance(rms[0], list):
        rms = rms[0]
    cs = np.array(r.get('chroma_smooth') or [[0, 0, 0]], dtype=float)
    return len(rms) / dur if dur else 0.0, float(cs[:, 2].std()) if cs.ndim == 2 else 0.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('files', nargs='*')
    ap.add_argument('--baseline', help='path to an older audio_analyzer.py to compare against')
    ap.add_argument('--harness', default=os.path.join(
        os.path.dirname(REPO), 'Percussa SSP', 'serendipity-ssp', 'build-mac', 'srdp_harness'))
    ap.add_argument('--work', default=os.path.join(REPO, '.build', 'ab'))
    ap.add_argument('--make-synthetic', metavar='OUT_WAV')
    ap.add_argument('--variants', default='',
                    help='comma list of mode:DENSITY onset-only runs, e.g. standard:MED,leveled:BUSY')
    ap.add_argument('--skip-full', action='store_true', help='skip the full current-analyzer run')
    ap.add_argument('--skip-lite', action='store_true')
    args = ap.parse_args()

    if args.make_synthetic:
        make_synthetic(args.make_synthetic)
        root, ext = os.path.splitext(args.make_synthetic)
        make_synthetic_pads(root + '_pads' + ext)
        return

    engines = {'butter': load_module('butter_new', os.path.join(REPO, 'python', 'analyzer', 'audio_analyzer.py'))}
    if args.baseline:
        tmp = os.path.join(tempfile.mkdtemp(), 'audio_analyzer_baseline.py')
        shutil.copy(args.baseline, tmp)
        engines = {'old': load_module('butter_old', tmp), **engines}
    current = engines['butter']
    if args.skip_full:
        del engines['butter']
    variants = [v.split(':') for v in args.variants.split(',') if v]
    have_lite = os.access(args.harness, os.X_OK) and not args.skip_lite
    os.makedirs(args.work, exist_ok=True)

    totals = {}
    for n, src in enumerate(args.files):
        name = os.path.basename(src)
        work = os.path.join(args.work, f'{n:02d}_{name}')
        shutil.copy(src, work)
        y, sr = sf.read(work, always_2d=True)
        mono = np.abs(y).mean(axis=1)
        dur = len(mono) / sr
        k = max(1, int(sr * 0.001))
        env = np.convolve(mono, np.ones(k) / k, 'same')
        truth_path = src + '.truth.json'
        truth = json.load(open(truth_path)) if os.path.exists(truth_path) else None

        results = {}
        for key, mod in engines.items():
            results[key] = run_butter(mod, work)
        for mode, density in variants:
            results[f'{mode[:3]}:{density}'] = run_onset_variant(current, work, density, mode)
        if have_lite:
            results['lite'] = run_lite(args.harness, work)

        print(f'\n{name}  ({dur:.2f} s{", truth " + str(len(truth)) if truth else ""})')
        onsets = {k: inner(r['onset_times'], dur) for k, r in results.items() if r}
        for key, r in results.items():
            if not r:
                print(f'  {key:10s} failed')
                continue
            on = onsets[key]
            fps, light_std = series_stats(r, dur)
            att = [(t - attack_time(env, sr, t,
                                    on[i - 1] if i > 0 else None,
                                    on[i + 1] if i + 1 < len(on) else None)) * 1000
                   for i, t in enumerate(on)]
            line = (f'  {key:10s} n={len(on):3d}  attack err mean {np.mean(att) if att else 0:+6.1f} ms'
                    f'  |err| med {np.median(np.abs(att)) if att else 0:5.1f} ms'
                    f'  series {fps:5.1f} fps  chroma_smooth L std {light_std:.3f}')
            t = totals.setdefault(key, {'att': [], 'truth': [], 'hits': 0, 'nt': 0, 'matched': 0, 'n': 0})
            t['att'] += att
            if truth:
                errs = []
                for tt in truth:
                    u = nearest(on, tt)
                    if u is not None and abs(u - tt) <= MATCH_WINDOW:
                        errs.append((u - tt) * 1000)
                matched = sum(1 for u in on if any(abs(u - tt) <= MATCH_WINDOW for tt in truth))
                line += (f'\n         truth: recall {len(errs)}/{len(truth)}  precision {matched}/{len(on)}'
                         f'  err mean {np.mean(errs) if errs else 0:+.1f} ms  |err| max {np.max(np.abs(errs)) if errs else 0:.1f} ms')
                t['truth'] += errs
                t['hits'] += len(errs)
                t['nt'] += len(truth)
                t['matched'] += matched
                t['n'] += len(on)
            print(line)
        if 'butter' in onsets and 'lite' in onsets:
            b, l = onsets['butter'], onsets['lite']
            agree = sum(1 for u in b if l and abs(nearest(l, u) - u) <= AGREE_WINDOW)
            print(f'  agreement: {agree}/{len(b)} butter onsets have a lite onset within {AGREE_WINDOW * 1000:.0f} ms')

    print('\nTotals')
    for key, t in totals.items():
        a = np.array(t['att']) if t['att'] else np.zeros(1)
        line = f'  {key:10s} onsets {len(t["att"]):4d}  attack err mean {a.mean():+6.1f} ms  |err| median {np.median(np.abs(a)):5.1f} ms'
        if t['nt']:
            e = np.array(t['truth']) if t['truth'] else np.zeros(1)
            line += f'  | truth recall {t["hits"]}/{t["nt"]} precision {t["matched"]}/{t["n"]} |err| mean {np.abs(e).mean():.1f} ms'
        print(line)


if __name__ == '__main__':
    main()
