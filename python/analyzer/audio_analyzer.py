import librosa
import yaml
import os
import time
import warnings
import numpy as np
import scipy
import soundfile as sf
from wavinfo import WavInfoReader
import argparse
from scipy.signal import butter, filtfilt
import essentia
import essentia.standard as ess
from essentia import array as e_array
from essentia.standard import BeatsLoudness, OnsetRate, PitchSalience, Loudness
#from mutagen.mp3 import MP3

# Silence librosa's "n_fft too large for input signal" warning: it fires on the
# short decimated buffers chroma_cens produces and is harmless (it zero-pads).
warnings.filterwarnings("ignore", message=r"n_fft=\d+ is too large", category=UserWarning)
# Silence essentia INFO logs (e.g. TriangularBands recomputing its filter bank).
essentia.log.infoActive = False

# Frame and hop sizes.
frame_size = 2048 # Bigger is better to detect lower frequencies - 1024 can detect down to 85hz
hop_size = 512 # Smaller is better to detect onsets quickly -- 256 means .005 secs
sig_digits = 3
YAML_DUMPER = getattr(yaml, 'CDumper', yaml.Dumper) # libyaml writer: identical output, ~3× faster on multi-MB sidecars
MAX_ABS_SAMPLE = 1000.0 # Float WAVs are nominally in [-1, 1]; a peak past this (e.g. an unstable-filter blowup to ~1e29) is treated as corrupt and the file is skipped.
STD_DEV_QUARTER = 0.02 # How statistically consistent the quarter note offset should be before we adjust the grid.   Smaller is stricter
GRID_OFFSET_DIVISOR = 8 # 8 for 32nd notes, 4 for 16th notes, 2 for 8th notes -- this is the size of the window that we consider when looking for an overall grid offset (like dcbias for rhythm)
ONSET_RATE_SR = 44100 # essentia OnsetRate only accepts 44.1 kHz audio
ONSET_SEARCH_BEFORE = 0.030 # seconds before a detector onset to look for the true attack (wider reaches into a previous legato note)
ONSET_SEARCH_AFTER = 0.050 # seconds after a detector onset to look for the attack peak
ONSET_RISE_FRACTION = 0.10 # attack starts where the envelope first rises past this fraction of floor→peak
ONSET_HOLD = 0.012 # peak-hold span; bridges zero crossings of tones down to ~40 Hz
ONSET_PREROLL = 0.0 # attack is snapped to its zero crossing, so no extra lead is needed
# Band-leveled onset detector (catches gentle attacks OnsetRate misses).
# Each band's RMS envelope is measured in dB with a floor ONSET_LEVEL_RANGE_DB
# below that band's peak, so a quiet pad swelling 8 dB scores like a loud kick
# rising 8 dB. Bands run bottom-up so low/mid swells aren't masked by highs.
ONSET_BANDS = ((20, 150, 0.025), (150, 600, 0.008), (600, 3000, 0.004), (3000, None, 0.002))  # (lo Hz, hi Hz, refine peak-hold s)
ONSET_HOP = 0.005 # seconds between envelope frames
ONSET_RISE_LAG = 0.025 # rise is measured over this span, long enough for slow attacks
ONSET_LEVEL_RANGE_DB = 45.0 # envelope floor below each band's peak
ONSET_ABS_FLOOR_DB = -75.0 # absolute floor so near-silent bands stay quiet
ONSET_DENSITIES = ('RELAX', 'LOOSE', 'MED', 'TIGHT', 'BUSY')
ONSET_MIN_RISE_DB = {'RELAX': 10.0, 'LOOSE': 8.0, 'MED': 6.0, 'TIGHT': 4.5, 'BUSY': 3.0} # leveled rise an onset needs
ONSET_MIN_GAP = {'RELAX': 0.12, 'LOOSE': 0.09, 'MED': 0.06, 'TIGHT': 0.045, 'BUSY': 0.03} # seconds between onsets
# Leveled mode only — onsets found by the band detector itself, which must clear a higher bar
# than OnsetRate onsets so beating chords, vibrato and drone wobble don't register.
ONSET_BAND_MIN_RISE_DB = {'RELAX': 15.0, 'LOOSE': 12.0, 'MED': 10.0, 'TIGHT': 8.0, 'BUSY': 6.0}
ONSET_BAND_MIN_GAP = {'RELAX': 0.30, 'LOOSE': 0.20, 'MED': 0.15, 'TIGHT': 0.12, 'BUSY': 0.10} # seconds between band onsets
ONSET_SUSTAIN = 0.080 # seconds the band must hold at least half its rise (swell, not wobble)
ONSET_BAND_RELEVANCE_DB = 30.0 # band must be within this of the loudest band after the rise


# Butterworth filter design functions
def butter_lowpass_filter(data, cutoff, fs, order=5):
    b, a = butter(order, cutoff / (0.5 * fs), btype='low', analog=False)
    y = filtfilt(b, a, data)
    return y

def butter_highpass_filter(data, cutoff, fs, order=5):
    b, a = butter(order, cutoff / (0.5 * fs), btype='high', analog=False)
    y = filtfilt(b, a, data)
    return y

def butter_bandpass_filter(data, lowcut, highcut, fs, order=5):
    nyquist = 0.5 * fs
    low = lowcut / nyquist
    high = highcut / nyquist
    b, a = butter(order, [low, high], btype='band')
    y = filtfilt(b, a, data)
    return y


# Function to truncate floating point values, just saving file size
def trunc(values, decs=0):
    return np.trunc(values*10**decs)/(10**decs)

# Function to compute the autocorrelation of a single frame's worth of audio
def autocorrelation(x):
    """
    Compute the autocorrelation of the signal, and find the lag at which the
    autocorrelation first reaches a maximum.
    """
    xp = x-np.mean(x)
    f = np.fft.fft(xp)
    f = np.array([np.real(v)**2+np.imag(v)**2 for v in f])
    pi = np.fft.ifft(f)

    denominator = np.sum(xp**2)
    if denominator != 0:
        acf = np.real(pi)[:x.size//2]/denominator
    else:
        acf = np.zeros_like(np.real(pi)[:x.size//2])  # or some other appropriate value
    
    # Exclude the zero-lag value by starting from 1
    # Add 1 because the argmax function returns a 0-based index
    dominant_period = np.argmax(acf[1:]) + 1
    strength = acf[dominant_period]
    
    return dominant_period, strength

# Function to compute the likelhihood of a kick drum
def estimate_kickiness(y, sr, threshold=0.75, hop_length=4096):
    # Compute the Short-Time Fourier Transform (STFT)
    D = librosa.stft(y, n_fft=8192)

    # Compute the spectrogram magnitude
    S_mag, _ = librosa.magphase(D)

    # Compute the Mel-frequency spectrogram
    mel_spec = librosa.feature.melspectrogram(S=S_mag, sr=sr)

    # Compute the onset envelope, targeting only the low-frequency range of the spectrum.
    onsets = librosa.onset.onset_strength(sr=sr, S=mel_spec, fmin=40, fmax=160, hop_length=hop_length)

    # Set a threshold for onset strength
    strong_onsets = onsets > threshold

    return strong_onsets.sum()

def attack_start(y, sr, t, lo_t, hi_t, hold=ONSET_HOLD):
    """
    Sample where the attack nearest t begins: backtrack from the window's peak to where
    the envelope falls below ONSET_RISE_FRACTION of floor→peak, then back to the zero
    crossing the attack starts from.

    The envelope is a trailing peak-hold (running max of |y| over `hold`), so the zero
    crossings of a low drum don't read as silence inside the hit — a short moving
    average stopped the backtrack a few cycles into the hit.
    """
    from scipy.ndimage import maximum_filter1d
    lo, hi = max(0, int(lo_t * sr)), min(len(y), int(hi_t * sr))
    if hi - lo < 4:
        return t
    size = max(1, int(sr * hold))
    # origin shifts the window to trail each sample; a centered one rises before the hit.
    env = maximum_filter1d(np.abs(y[lo:hi]), size=size, origin=(size - 1) // 2)
    peak = int(np.argmax(env))
    floor = float(env[:peak + 1].min())
    threshold = floor + ONSET_RISE_FRACTION * (float(env[peak]) - floor)
    j = peak
    while j > 0 and env[j - 1] > threshold:
        j -= 1
    s = lo + j
    limit = max(lo, s - int(sr * 0.005))
    sign = y[s] >= 0
    while s > limit and (y[s - 1] >= 0) == sign:
        s -= 1
    return max(0.0, s / sr - ONSET_PREROLL)

def refine_onsets(y, sr, onsets, bands=None):
    """
    Move each detector onset to the start of its attack at sample resolution.
    OnsetRate reports on an 11.6 ms frame grid and fires a little before or after
    the transient; slicing and loop braces want the point where the hit begins.
    Search windows are clamped between neighbouring onsets so one hit can't
    steal another's attack. `onsets` may hold (time, band) pairs; a band index
    refines against that band's filtered signal from `bands` instead of the full signal.
    """
    if len(onsets) == 0 or len(y) == 0:
        return []
    items = sorted((o if isinstance(o, tuple) else (float(o), None)) for o in onsets)
    refined = []
    for i, (t, band) in enumerate(items):
        lo_t = t - ONSET_SEARCH_BEFORE
        if refined:
            lo_t = max(lo_t, refined[-1] + 0.010)
        hi_t = t + ONSET_SEARCH_AFTER
        if i + 1 < len(items):
            hi_t = min(hi_t, (t + items[i + 1][0]) / 2)
        if band is None or bands is None:
            refined.append(attack_start(y, sr, t, lo_t, hi_t))
        else:
            signal, hold = bands[band]
            refined.append(attack_start(signal, sr, t, lo_t, hi_t, hold=hold))
    deduped = []
    for t in refined:
        if not deduped or t - deduped[-1] > 0.010:
            deduped.append(t)
    return deduped

def leveled_band_rise(y, sr, keep_bands=True):
    """
    Per-band leveled rise curves. Returns (rise[band, frame] in dB, floored
    level[band, frame] in dB, per-band (filtered signal, peak-hold s) for refinement).
    rise is how many dB the band's RMS climbs
    over ONSET_RISE_LAG starting at that frame, with each band floored
    ONSET_LEVEL_RANGE_DB below its own peak — a level-independent measure.
    """
    from scipy.signal import butter as butter_design, sosfiltfilt
    hop = max(1, int(sr * ONSET_HOP))
    win = 2 * hop
    lag = max(1, int(round(ONSET_RISE_LAG / ONSET_HOP)))
    min_len = max(win, 30)
    if len(y) < min_len:
        empty_rises = np.zeros((len(ONSET_BANDS), 1))
        empty_levels = np.full((len(ONSET_BANDS), 1), ONSET_ABS_FLOOR_DB)
        empty_bands = [(np.zeros(len(y), dtype=np.float32), hold) for _, _, hold in ONSET_BANDS] if keep_bands else None
        return empty_rises, empty_levels, empty_bands
    n_frames = max(1, (len(y) - win) // hop + 1)
    rises, levels = [], []
    bands = [] if keep_bands else None
    for lo_hz, hi_hz, hold in ONSET_BANDS:
        nyq = sr / 2
        if lo_hz >= nyq * 0.9:
            rises.append(np.zeros(n_frames))
            levels.append(np.full(n_frames, ONSET_ABS_FLOOR_DB))
            if keep_bands:
                bands.append((np.zeros(len(y), dtype=np.float32), hold))
            continue
        if hi_hz is None or hi_hz >= nyq * 0.95:
            sos = butter_design(4, lo_hz / nyq, btype='high', output='sos')
        else:
            sos = butter_design(4, [lo_hz / nyq, hi_hz / nyq], btype='band', output='sos')
        yb = sosfiltfilt(sos, y)
        sq = np.lib.stride_tricks.sliding_window_view(yb ** 2, win)[::hop][:n_frames]
        db = 10 * np.log10(sq.mean(axis=1) + 1e-12)
        db = np.maximum(db, max(db.max() - ONSET_LEVEL_RANGE_DB, ONSET_ABS_FLOOR_DB))
        rise = np.zeros(n_frames)
        if n_frames > lag:
            rise[:-lag] = db[lag:] - db[:-lag]
        rises.append(np.maximum(rise, 0.0))
        levels.append(db)
        if keep_bands:
            bands.append((yb.astype(np.float32), hold))
    return np.array(rises), np.array(levels), bands

def detect_onsets(y, sr, detector_onsets, density='MED', mode='standard'):
    """
    Thin OnsetRate's onsets by density and, in 'leveled' mode, add band-leveled
    rise peaks. Every candidate is scored by its strongest leveled band rise
    nearby; weak ones (drone wobble, reverb tails) drop out at sparser
    densities. 'leveled' also adds gentle swells OnsetRate never reported.
    """
    density = density.upper() if isinstance(density, str) and density.upper() in ONSET_DENSITIES else 'MED'
    min_rise, min_gap = ONSET_MIN_RISE_DB[density], ONSET_MIN_GAP[density]
    band_rise, band_gap = ONSET_BAND_MIN_RISE_DB[density], ONSET_BAND_MIN_GAP[density]
    rises, levels, bands = leveled_band_rise(y, sr, keep_bands=(mode == 'leveled'))
    combined = rises.max(axis=0)
    best_band = rises.argmax(axis=0)
    n = len(combined)
    reach = max(1, int(round(0.025 / ONSET_HOP)))
    lag = max(1, int(round(ONSET_RISE_LAG / ONSET_HOP)))
    hold = max(1, int(round(ONSET_SUSTAIN / ONSET_HOP)))

    def strength(t):
        f = int(round(t / ONSET_HOP))
        a, z = max(0, f - reach), min(n, f + reach + 1)
        return float(combined[a:z].max()) if z > a else 0.0

    def is_swell(f, b, v):
        top = min(n - 1, f + lag)
        held = levels[b, top:min(n, top + hold)]
        return (len(held) > 0 and held.min() >= levels[b, f] + 0.5 * v
                and levels[b, top] >= levels[:, top].max() - ONSET_BAND_RELEVANCE_DB)

    candidates = [(strength(t), float(t), None) for t in detector_onsets]  # (score, time, band)
    if mode == 'leveled':
        for f in range(1, n - 1):
            v = combined[f]
            if v >= band_rise and v >= combined[f - 1] and v > combined[f + 1] and is_swell(f, int(best_band[f]), v):
                candidates.append((float(v), f * ONSET_HOP, int(best_band[f])))

    kept = []
    # Detector onsets win ties at the same strength: they carry better timing on hard hits.
    for score, t, band in sorted(candidates, key=lambda c: (-c[0], c[2] is not None)):
        if score < min_rise:
            continue
        if any(abs(t - u) < (band_gap if band is not None and b is not None else min_gap)
               for _, u, b in kept):
            continue
        kept.append((score, t, band))
    return refine_onsets(y, sr, [(t, band) for _, t, band in kept], bands)

def detect_file_onsets(filepath, onset_density='MED', onset_mode='standard'):
    """Onset times exactly as analyze_file would store them, without the rest of the
    analysis or a sidecar — for the onset tuner's preview."""
    y_native, sr_native = librosa.load(filepath, sr=None, mono=True)
    y_native = np.nan_to_num(y_native, nan=0.0, posinf=0.0, neginf=0.0)
    if y_native.size == 0 or float(np.max(np.abs(y_native))) > MAX_ABS_SAMPLE:
        return []
    y_onset = y_native if sr_native == ONSET_RATE_SR else librosa.resample(
        y_native, orig_sr=sr_native, target_sr=ONSET_RATE_SR)
    raw_onsets, _ = OnsetRate()(e_array(y_onset))
    onsets = detect_onsets(y_native, sr_native, raw_onsets, density=onset_density, mode=onset_mode)
    return sorted({0.0 if t < 0.04 else round(float(t), 4) for t in onsets})

def calculate_swing(all_onsets, tempo):
    """
    Calculate swing metrics based on onset times and tempo.
    
    Args:
        onsets_by_band (dict): A dictionary containing onset times for different frequency bands.
        tempo (float): Estimated tempo of the audio in BPM.
        
    Returns:
        tuple: (swing_8th, strong_swing_8th, swing_16th, strong_swing_16th)
    """
    if len(all_onsets) == 0 or not np.isfinite(tempo) or tempo <= 0:
        return 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0

    weak_8th_count = 0
    weak_16th_count = 0

    offset_quarter_values = []

    # Calculate beat duration and grid intervals
    beat_duration = 60 / tempo
    quarter_note_duration = beat_duration
    eighth_note_duration = beat_duration / 2
    sixteenth_note_duration = beat_duration / 4

    # Calculate the end time of the grid based on the last onset
    end_time = all_onsets[-1] + beat_duration

    # Generate the grid of imaginary onsets
    grid_quarter = np.arange(0, end_time, quarter_note_duration)
    grid_8th = np.arange(0, end_time, eighth_note_duration)
    grid_16th = np.arange(0, end_time, sixteenth_note_duration)

    # Calculate offset for quarter notes
    for onset in all_onsets:
        # Find the nearest quarter note grid point
        nearest_quarter_idx = np.argmin(np.abs(grid_quarter - onset))
        nearest_quarter = grid_quarter[nearest_quarter_idx]

        # Calculate offset for quarter notes only if the onset is close to a quarter note position
        if abs(onset - nearest_quarter) < quarter_note_duration / GRID_OFFSET_DIVISOR:  # 32nd 
            offset_quarter = (onset - nearest_quarter) / quarter_note_duration
            offset_quarter_values.append(offset_quarter)

        #print(onset, nearest_quarter, abs(onset - nearest_quarter),quarter_note_duration / 8 )

    # Calculate average offset and standard deviation for quarter notes
    avg_offset_quarter = np.mean(offset_quarter_values) if offset_quarter_values else 0
    std_offset_quarter = np.std(offset_quarter_values) if offset_quarter_values else 0

    # Adjust the grid if the offset is consistent (low standard deviation)
    if std_offset_quarter < STD_DEV_QUARTER and abs(avg_offset_quarter) > 0.0001:  # Adjust the threshold as needed
        offset_adjustment = avg_offset_quarter * quarter_note_duration
        #print_colorfully("\tAdjusting grid based on consistent offset:", color='white', end='')
        print_colorfully(offset_adjustment, color='purple')
        grid_8th += offset_adjustment
        grid_16th += offset_adjustment

    # Calculate swing values relative to the adjusted grid
    swing_8th_values = []
    swing_16th_values = []

    for onset in all_onsets:
        # Find the nearest 8th note grid point
        nearest_8th_idx = np.argmin(np.abs(grid_8th - onset))
        nearest_8th = grid_8th[nearest_8th_idx]

        # Calculate swing for 8th notes on weak beats
        if nearest_8th_idx % 2 == 1:
            swing_8th = (onset - nearest_8th) / eighth_note_duration
            swing_8th_values.append(swing_8th)
            weak_8th_count += 1

        # Find the nearest 16th note grid point
        nearest_16th_idx = np.argmin(np.abs(grid_16th - onset))
        nearest_16th = grid_16th[nearest_16th_idx]

        # Calculate swing for 16th notes on weak beats
        if nearest_16th_idx % 2 == 1:
            swing_16th = (onset - nearest_16th) / sixteenth_note_duration
            swing_16th_values.append(swing_16th)
            weak_16th_count += 1

    # Calculate average swing values
    avg_swing_8th = np.mean(swing_8th_values) if swing_8th_values else 0
    avg_swing_16th = np.mean(swing_16th_values) if swing_16th_values else 0

    # Calculate standard deviation of swing values
    std_swing_8th = np.std(swing_8th_values) if swing_8th_values else 0
    std_swing_16th = np.std(swing_16th_values) if swing_16th_values else 0


    if avg_swing_8th < 0:
        print_colorfully('\tignoring negative swing value for 8th notes', color='gray')
        avg_swing_8th = 0
    if avg_swing_16th < 0:
        print_colorfully('\tignoring negative swing value for 16th notes', color='gray')
        avg_swing_16th = 0

    #print('\tswing 8th:', end='')
    print_colorfully(round(avg_swing_8th, 3),'\tstd:',round(std_swing_8th, 3), color='yellow')
    #print('\tswing 16th:', end='')
    print_colorfully(round(avg_swing_16th, 3),'\tstd:',round(std_swing_16th, 3), color='yellow')
    if std_offset_quarter < STD_DEV_QUARTER and avg_offset_quarter != 0:
        print_colorfully("\tavg_offset_quarter", avg_offset_quarter, "std_offset_quarter", std_offset_quarter, color='yellow')

    return avg_swing_8th, std_swing_8th, avg_offset_quarter, std_offset_quarter, avg_swing_16th, std_swing_16th, weak_8th_count, weak_16th_count


import re

def bpm_from_filename(s: str) -> float:
    bpm = 0.0
    # Extract clusters of numbers from the string
    a = re.findall(r'\d+', s)
    if not a:
        return bpm
    for f_str in a:
        f = float(f_str)
        if 48 < f < 210:
            bpm = f
            break
    return bpm



def analyze_file(filepath, bpm_override=None, onset_density='MED', onset_mode='standard', onset_times=None):
    print("--- RUNNING LATEST SCRIPT VERSION ---") # <--- ADD THIS LINE

    print(f'\nanalyze_file file: {filepath}')

    # Get the file creation date
    stat = os.stat(filepath)
    modified_date = time.ctime(stat.st_mtime) # mtime is the last modified time which is the best we can do on a linux server

    try:
        y, sr = librosa.load(filepath, mono=False)
    except Exception as e:
        print(f"\tError loading file {filepath}: {e}")
        return None

    # Some files arrive with non-finite samples (inf/NaN), which blow up
    # downstream features (e.g. tempogram: "Input must be finite", and
    # "overflow encountered in square"). Replace them with zeros up front.
    if not np.all(np.isfinite(y)):
        bad = int(np.count_nonzero(~np.isfinite(y)))
        print(f"\tWarning: {bad} non-finite sample(s) found; zeroing them.")
        y = np.nan_to_num(y, nan=0.0, posinf=0.0, neginf=0.0)

    # Other files are finite but wildly out of range -- e.g. an unstable
    # low-pass filter that rang up to ~1e29. librosa runs in float32, where
    # squaring such values overflows to inf, surfacing as "overflow encountered
    # in square" and then "Input must be finite". The isfinite check above
    # cannot catch these (they are finite, just enormous), so check the peak:
    # audio is nominally in [-1, 1], so a peak past MAX_ABS_SAMPLE means the
    # file is corrupt. Raise here; process_audio_file's except logs one clean
    # skip line, and we bail before librosa ever squares the bad samples.
    peak = float(np.max(np.abs(y))) if y.size else 0.0
    if peak > MAX_ABS_SAMPLE:
        n_bad = int(np.count_nonzero(np.abs(y) > MAX_ABS_SAMPLE))
        raise ValueError(
            f"out-of-range samples (peak {peak:.2e}, {n_bad} > {MAX_ABS_SAMPLE:g}); "
            f"likely corrupt float WAV (unstable filter?)"
        )

    # Getting the duration of the audio file
    duration = librosa.get_duration(y=y, sr=sr)
    print(f'\tDuration: {duration}')

    # Checking if the audio is mono, stereo or multi-channel
    if y.ndim == 1:
        print("\tThis is a mono signal.")
    elif y.ndim > 1:
        print(f"\tThis is a {y.shape[0]}-channel signal; downmixing to mono.")
        y = librosa.to_mono(y)

    if duration < 0.1:
        print("\tFile is too short for analysis. Using default values.")
        # Return a structure with empty or zeroed values consistent with the full analysis
        return {
            'file': filepath, 'modified_date': modified_date, 'duration': round(float(duration), sig_digits), 'adjusted_hop_size': 0,
            'adjusted_frame_size': 0, 'sample_rate': sr, 'onset_infos': [], 'pitch_salience': 0.0,
            'kickiness': 0.0, 'bpm_est': 0.0, 'rms': [], 'avg_swing_8th': 0.0, 'avg_swing_16th': 0.0,
            'std_swing_8th': 0.0, 'std_swing_16th': 0.0, 'avg_offset_quarter': 0.0, 'std_offset_quarter': 0.0,
            'weak_8th_count': 0, 'weak_16th_count': 0, 'avg_tempogram_ratio': [], 'spectral_centroids': [],
            'spectral_contrast': [], 'spectral_flatness': [], 'chroma': [], 'chroma_cens': [], 'chroma_smooth': [],
            'timbre_smooth': [], 'key_est': None,
            'cepstral_coefficients': [], 'onset_times': [], 'onset_density': onset_density,
            'onset_mode': onset_mode, 'analyzer': 'butter' if onset_times is None else 'butter+lite',
            'autocorrelation_periods': [],
            'autocorrelation_strengths': [], 'mfcc': [], 'spectral_rolloff': [], 'zero_crossing_rate': [],
            'hpcp': [], 'integrated_loudness_ebur128': 0.0
        }

    # Adjust frame sizes for short files
    frame_size = 2048  # Default frame size
    adjusted_frame_size = max(64, min(frame_size, int(sr * duration / 10)))
    adjusted_frame_size = 2**int(np.log2(adjusted_frame_size)) # coeerces to the nearest power of 2
    adjusted_hop_size = int(adjusted_frame_size / 2)


    # Analyzing tempo
    tempo = librosa.feature.tempo(y=y, sr=sr, max_tempo=220.0)
    tempogram = trunc(librosa.feature.tempogram(y=y, sr=sr), decs=sig_digits)
    tempogram_ratio = librosa.feature.tempogram_ratio(tg=tempogram, sr=sr)
    avg_tempogram_ratio = np.mean(np.array(tempogram_ratio), axis=1)

    avg_tempo = bpm_override or bpm_from_filename(os.path.basename(filepath)) or tempo.tolist()[0]

    print('a',end='')

    # Computing the RMS and spectral properties.
    print('\tComputing RMS and spectral properties',adjusted_frame_size, adjusted_hop_size)
    rms = trunc(librosa.feature.rms(y=y, frame_length=adjusted_frame_size, hop_length=adjusted_hop_size), decs=sig_digits)
    avg_rms = np.mean(np.array(rms), axis=1)[0]
    spectral_centroids = trunc(librosa.feature.spectral_centroid(y=y, sr=sr, n_fft=adjusted_frame_size, hop_length=adjusted_hop_size), decs=sig_digits)
    contrast_bands = min(6, max(1, int(np.floor(np.log2(max(2.0, (sr * 0.49) / 200.0))))))
    spectral_contrast = trunc(librosa.feature.spectral_contrast(y=y, sr=sr, n_fft=adjusted_frame_size, hop_length=adjusted_hop_size, n_bands=contrast_bands), decs=sig_digits)
    spectral_flatness = trunc(librosa.feature.spectral_flatness(y=y, n_fft=adjusted_frame_size, hop_length=adjusted_hop_size), decs=sig_digits)

    # Cepstrum analysis - useful for pitch tracking and harmonic analysis
    print('\tComputing cepstrum')
    D = librosa.stft(y, n_fft=adjusted_frame_size, hop_length=adjusted_hop_size)
    S_mag = np.abs(D)
    cepstral_features = []
    for frame in range(S_mag.shape[1]):
        spectrum = S_mag[:, frame]
        log_spectrum = np.log(spectrum + 1e-10)
        cepstrum = np.real(np.fft.ifft(log_spectrum))
        cepstrum = cepstrum[:len(cepstrum)//2]
        cepstral_features.append(cepstrum)
    cepstral_features = np.array(cepstral_features).T
    cepstral_coefficients = trunc(cepstral_features, decs=sig_digits)

    # Chroma feature extraction.
    chroma = trunc(librosa.feature.chroma_stft(y=y, sr=sr, n_fft=adjusted_frame_size, hop_length=adjusted_hop_size), decs=sig_digits)
    chroma_cens = trunc(librosa.feature.chroma_cens(y=y, sr=sr), decs=sig_digits)
    key_est = estimate_key_from_chroma(chroma_cens)

    # Onset detection. OnsetRate is hard-wired to 44.1 kHz input, so it gets its
    # own 44.1 kHz copy of the file (from the native-rate audio, keeping the
    # highs its HFC detector relies on); its times are then real seconds.
    # Supplied onset_times (the Lite + Butter engine) skip detection and are only
    # refined to the attack.
    try:
        y_native, sr_native = librosa.load(filepath, sr=None, mono=True)
        y_native = np.nan_to_num(y_native, nan=0.0, posinf=0.0, neginf=0.0)
        if onset_times is None:
            y_onset = y_native if sr_native == ONSET_RATE_SR else librosa.resample(
                y_native, orig_sr=sr_native, target_sr=ONSET_RATE_SR)
            onset_rate = OnsetRate()
            raw_onsets, onset_rate_value = onset_rate(e_array(y_onset))
    except Exception as e:
        print(f"\tError running OnsetRate: {e}")
        return None
    # Plain Python floats required: this essentia build rejects np.float32
    # lists for BeatsLoudness' beats parameter ("cannot convert ... VECTOR_REAL").
    if onset_times is None:
        detected = detect_onsets(y_native, sr_native, raw_onsets, density=onset_density, mode=onset_mode)
    else:
        detected = refine_onsets(y_native, sr_native, onset_times)
    corrected_onsets = [float(t) for t in detected]
    print(f'\tCorrected onsets: {np.around(corrected_onsets, 3)}')

    # Beats Loudness analysis
    beats_loudness_algo = BeatsLoudness(beatDuration=0.07, 
                                        beatWindowDuration=0.11, 
                                        frequencyBands=[60, 160, 1600, 9000], 
                                        sampleRate=sr,
                                        beats=corrected_onsets)
    loudness, loudness_band_ratio = beats_loudness_algo.compute(y)
    beat_loudness = list(loudness)
    beat_bands = [list(band) for band in loudness_band_ratio]
    max_band_powers = [max(band) for band in zip(*beat_bands)] if beat_bands else []
    onset_infos = []
    if len(corrected_onsets) != len(beat_loudness) or len(corrected_onsets) != len(beat_bands):
        print_colorfully("\tMismatch in list lengths: corrected_onsets, beat_loudness, beat_bands",len(corrected_onsets), len(beat_loudness), len(beat_bands), color='red')
    
    loudness_threshold_orig = 0.53
    max_band_power_threshold_orig = 0.25
    min_loudness_threshold = 0.10
    min_max_band_power_threshold = 0.05

    for onset, loudness_val, bands in zip(corrected_onsets, beat_loudness, beat_bands):
        if onset < 0.04: onset = 0  
        band_bools = [0] * len(bands)
        loudness_threshold = loudness_threshold_orig
        max_band_power_threshold = max_band_power_threshold_orig
        
        while not any(band_bools) and (loudness_threshold > min_loudness_threshold) and (max_band_power_threshold > min_max_band_power_threshold):
            band_bools = [int(band_loudness > loudness_val * loudness_threshold and band_loudness > max_band_power * max_band_power_threshold) 
                        for band_loudness, max_band_power in zip(bands, max_band_powers)]
            if not any(band_bools):
                loudness_threshold -= loudness_threshold * 0.15
                max_band_power_threshold -= max_band_power_threshold * 0.15

        ting = {'onset': round(onset, 4), 'loudness': round(loudness_val, 5), 'bands': bands, 'band_bools': band_bools}
        onset_infos.append(ting)

    print(f'\tOnset infos length: {len(onset_infos)}')
    for info in onset_infos:
        for key, value in info.items():
            if isinstance(value, np.ndarray): info[key] = value.tolist()
            elif isinstance(value, (np.float32, np.float64)): info[key] = round(float(value), sig_digits)
            elif key == 'bands': info[key] = [round(float(v), sig_digits) for v in value]

    all_onsets = np.array([onset_info['onset'] for onset_info in onset_infos])
    avg_swing_8th, std_swing_8th, avg_offset_quarter, std_offset_quarter, avg_swing_16th, std_swing_16th, weak_8th_count, weak_16th_count = calculate_swing(all_onsets, avg_tempo)
    kickiness = estimate_kickiness(y, sr)
    
    print_colorfully(avg_rms, color='yellow')
    pitch_salience_weighted_rms = (get_pitch_salience_weighted_rms(y, sr) / avg_rms) * 100 if avg_rms > 1e-12 else 0.0
    print('\tpitch_salience_weighted_rms', pitch_salience_weighted_rms)

    # Chroma filter, harmonic extraction, and smoothing (Pitch Glass).
    y_harm = librosa.effects.harmonic(y=y, margin=8)
    chroma_harm = librosa.feature.chroma_cqt(y=y_harm, sr=sr, hop_length=adjusted_hop_size)
    chroma_filter = np.minimum(chroma_harm, librosa.decompose.nn_filter(chroma_harm, aggregate=np.median, metric='cosine'))
    chroma_smooth = scipy.ndimage.median_filter(chroma_filter, size=(1, 9))
    hsl_list = chroma_to_list(chroma_smooth, sig_digits)
    print('\tchroma_harm', np.mean(chroma_harm))

    # Timbre Glass: SSP/lite-style band energy → hue, RMS → lightness (tracks drums).
    timbre_hsl = compute_timbre_smooth(y, sr, adjusted_hop_size, adjusted_frame_size, sig_digits)
    print('\ttimbre_smooth frames', len(timbre_hsl))

    # Autocorrelation
    autocorr_frame_size = adjusted_frame_size * 20
    autocorr_hop_size = adjusted_hop_size * 20 * 4
    if len(y) >= autocorr_frame_size:
        frames = librosa.util.frame(y, frame_length=autocorr_frame_size, hop_length=autocorr_hop_size)
        autocorr = [autocorrelation(frame) for frame in frames.T]
    else:
        autocorr = [(0,0.001)]  
    autocorr_periods = [int(v[0]) for v in autocorr]
    autocorr_strengths = [float(v[1]) for v in autocorr]

    # --- NEW ESSENTIA ANALYSES ---
    print("\tComputing new Essentia features...")
    y_essentia = e_array(y) # Convert to essentia's array type

    # 1. MFCC (Mel-Frequency Cepstral Coefficients) - Frame-based processing
    try:
        windowing = ess.Windowing(type='hann')
        spectrum = ess.Spectrum()
        mfcc_algo = ess.MFCC(
            inputSize=adjusted_frame_size // 2 + 1,
            sampleRate=float(sr),
            highFrequencyBound=min(11000.0, float(sr) / 2.0),
        )
        
        mfcc_frames = []
        for frame in ess.FrameGenerator(y_essentia, frameSize=adjusted_frame_size, hopSize=adjusted_hop_size):
            windowed_frame = windowing(frame)
            spectrum_frame = spectrum(windowed_frame)
            _, mfcc_frame = mfcc_algo(spectrum_frame)
            mfcc_frames.append(mfcc_frame)
        
        if mfcc_frames:
            mfccs = np.array(mfcc_frames).T  # Shape: (n_coeffs, n_frames)
        else:
            mfccs = np.zeros((13, 1))  # Default 13 MFCC coefficients
            
    except Exception as e:
        print(f"\tMFCC analysis failed: {e}, using zeros")
        mfccs = np.zeros((13, 1))
    
    # 2. Spectral Rolloff - Frame-based processing
    try:
        rolloff_algo = ess.RollOff(sampleRate=float(sr))
        rolloff_frames = []
        for frame in ess.FrameGenerator(y_essentia, frameSize=adjusted_frame_size, hopSize=adjusted_hop_size):
            windowed_frame = windowing(frame)
            spectrum_frame = spectrum(windowed_frame)
            rolloff_frame = rolloff_algo(spectrum_frame)
            rolloff_frames.append(rolloff_frame)
        
        if rolloff_frames:
            spectral_rolloff = np.array(rolloff_frames)
        else:
            spectral_rolloff = np.array([0.0])
            
    except Exception as e:
        print(f"\tSpectral rolloff analysis failed: {e}, using zeros")
        spectral_rolloff = np.array([0.0])

    # 3. Zero Crossing Rate - Frame-based processing
    try:
        zcr_algo = ess.ZeroCrossingRate()
        zcr_frames = []
        for frame in ess.FrameGenerator(y_essentia, frameSize=adjusted_frame_size, hopSize=adjusted_hop_size):
            zcr_frame = zcr_algo(frame)
            zcr_frames.append(zcr_frame)
        
        if zcr_frames:
            zero_crossing_rate = np.array(zcr_frames)
        else:
            zero_crossing_rate = np.array([0.0])
            
    except Exception as e:
        print(f"\tZero crossing rate analysis failed: {e}, using zeros")
        zero_crossing_rate = np.array([0.0])

    # 4. HPCP (Harmonic Pitch Class Profile) - For Essentia 2.1b6.dev1389
    try:
        # For this specific beta version, try the spectral peaks approach
        windowing = ess.Windowing(type='hann')
        spectrum = ess.Spectrum()
        spectral_peaks = ess.SpectralPeaks(
            orderBy="magnitude",
            magnitudeThreshold=0.00001,
            minFrequency=20,
            maxFrequency=min(3500.0, float(sr) / 2.0),
            maxPeaks=60,
            sampleRate=float(sr),
        )
        hpcp_algo = ess.HPCP(sampleRate=float(sr))
        
        frame_size = 2048
        hop_size = 1024
        hpcp_values = []
        
        for frame in ess.FrameGenerator(e_array(y_harm), frameSize=frame_size, hopSize=hop_size):
            windowed_frame = windowing(frame)
            spectrum_frame = spectrum(windowed_frame)
            frequencies, magnitudes = spectral_peaks(spectrum_frame)
            
            if len(frequencies) > 0:
                try:
                    hpcp_frame = hpcp_algo(frequencies, magnitudes)
                    hpcp_values.append(hpcp_frame)
                except Exception as inner_e:
                    # If 2-arg fails, try 1-arg (spectrum only)
                    try:
                        hpcp_frame = hpcp_algo(spectrum_frame)
                        hpcp_values.append(hpcp_frame)
                    except:
                        continue
        
        if hpcp_values:
            hpcp = np.mean(hpcp_values, axis=0)
            print(f"\tHPCP analysis completed with {len(hpcp_values)} frames")
        else:
            hpcp = np.zeros(12)  # Standard HPCP size
            print("\tHPCP analysis: no valid frames found")
        
    except Exception as e:
        print(f"\tHPCP analysis failed: {e}, using zeros")
        hpcp = np.zeros(12)

    # 5. EBU R 128 Loudness (Integrated/Average only)
    try:
        # LoudnessEBUR128 expects VECTOR_STEREOSAMPLE: a (n_samples, 2) float32
        # numpy array passed directly. Do NOT wrap in essentia.array (that yields
        # a MATRIX_REAL, which the algorithm refuses to convert).
        if y.ndim == 1:
            # Convert mono to stereo by duplicating the channel -> (n, 2)
            y_stereo = np.column_stack((y, y))
        else:
            # librosa.load(mono=False) returns (channels, n); we need (n, 2)
            y_stereo = y.T if y.shape[0] == 2 else y

        y_stereo = np.ascontiguousarray(y_stereo, dtype=np.float32)
        loudness_ebur_algo = ess.LoudnessEBUR128(sampleRate=float(sr))
        # Outputs: momentaryLoudness, shortTermLoudness, integratedLoudness, loudnessRange
        _, _, integrated_loudness, _ = loudness_ebur_algo(y_stereo)
        integrated_loudness = float(integrated_loudness)
        print(f"\tIntegrated Loudness (EBU R 128): {integrated_loudness:.{sig_digits}f} LUFS")
        
    except Exception as e:
        print(f"\tEBU R 128 Loudness analysis failed: {e}, using default value")
        integrated_loudness = -23.0  # Default LUFS value
    # --- END OF NEW ANALYSES ---

    # Formatting for output
    formatted_chroma = [[round(float(value), 2) for value in frame] for frame in zip(*chroma)]
    
    result = {
        'file': filepath,
        'modified_date': modified_date,
        'duration': round(float(duration), sig_digits),
        'adjusted_hop_size': adjusted_hop_size,
        'adjusted_frame_size': adjusted_frame_size,
        'sample_rate': sr,
        'onset_infos': onset_infos,
        'pitch_salience': round(float(pitch_salience_weighted_rms), sig_digits),
        'kickiness': round(float(kickiness), sig_digits),
        'bpm_est': round(bpm_override or float(tempo.tolist()[0]), sig_digits),
        'key_est': key_est,
        'rms': [round(float(v), sig_digits) for v in rms.tolist()[0]],
        'avg_swing_8th': round(float(avg_swing_8th), sig_digits),
        'avg_swing_16th': round(float(avg_swing_16th), sig_digits),
        'std_swing_8th': round(float(std_swing_8th), 6),
        'std_swing_16th': round(float(std_swing_16th), 6),
        'avg_offset_quarter': round(float(avg_offset_quarter), 6),
        'std_offset_quarter': round(float(std_offset_quarter), 6),
        'weak_8th_count': round(float(weak_8th_count), 6),
        'weak_16th_count': round(float(weak_16th_count), 6),
        'avg_tempogram_ratio': avg_tempogram_ratio.tolist(),
        'spectral_centroids': [round(float(v), sig_digits) for v in spectral_centroids.tolist()[0]],
        'spectral_contrast': [round(float(v), sig_digits) for v in spectral_contrast.tolist()[0]],
        'spectral_flatness': [round(float(v), sig_digits) for v in spectral_flatness.tolist()[0]],
        'chroma':  formatted_chroma,
        'chroma_cens': [[round(float(v), sig_digits) for v in frame] for frame in zip(*chroma_cens.tolist())],
        'chroma_smooth': hsl_list,
        'timbre_smooth': timbre_hsl,
        'cepstral_coefficients': [[round(float(v), sig_digits) for v in frame] for frame in cepstral_coefficients.tolist()],
        'onset_times': [round(float(v), sig_digits) for v in all_onsets.tolist()],
        'onset_density': onset_density,
        'onset_mode': onset_mode,
        'analyzer': 'butter' if onset_times is None else 'butter+lite',
        'autocorrelation_periods': autocorr_periods,
        'autocorrelation_strengths': autocorr_strengths,
        
        # New Feature Results
        'mfcc': [[round(float(v), sig_digits) for v in frame] for frame in mfccs.T.tolist()],
        'spectral_rolloff': [round(float(v), sig_digits) for v in spectral_rolloff.tolist()],
        'zero_crossing_rate': [round(float(v), sig_digits) for v in zero_crossing_rate.tolist()],
        'hpcp': [round(float(v), sig_digits) for v in hpcp.tolist()] if hpcp.ndim == 1 else [[round(float(v), sig_digits) for v in frame] for frame in hpcp.T.tolist()],
        'integrated_loudness_ebur128': round(float(integrated_loudness), sig_digits),
      }
    return result


def analyze_file_quick(filepath):
    """Quick analysis that only computes RMS."""
    print("--- RUNNING QUICK ANALYSIS ---")
    print(f'analyze_file_quick file: {filepath}')

    # Get the file creation date
    stat = os.stat(filepath)
    modified_date = time.ctime(stat.st_mtime)

    try:
        y, sr = librosa.load(filepath, mono=False)
    except Exception as e:
        print(f"\tError loading file {filepath}: {e}")
        return None

    # Some files arrive with non-finite samples (inf/NaN), which blow up
    # downstream features (e.g. tempogram: "Input must be finite", and
    # "overflow encountered in square"). Replace them with zeros up front.
    if not np.all(np.isfinite(y)):
        bad = int(np.count_nonzero(~np.isfinite(y)))
        print(f"\tWarning: {bad} non-finite sample(s) found; zeroing them.")
        y = np.nan_to_num(y, nan=0.0, posinf=0.0, neginf=0.0)

    # Other files are finite but wildly out of range -- e.g. an unstable
    # low-pass filter that rang up to ~1e29. librosa runs in float32, where
    # squaring such values overflows to inf, surfacing as "overflow encountered
    # in square" and then "Input must be finite". The isfinite check above
    # cannot catch these (they are finite, just enormous), so check the peak:
    # audio is nominally in [-1, 1], so a peak past MAX_ABS_SAMPLE means the
    # file is corrupt. Raise here; process_audio_file's except logs one clean
    # skip line, and we bail before librosa ever squares the bad samples.
    peak = float(np.max(np.abs(y))) if y.size else 0.0
    if peak > MAX_ABS_SAMPLE:
        n_bad = int(np.count_nonzero(np.abs(y) > MAX_ABS_SAMPLE))
        raise ValueError(
            f"out-of-range samples (peak {peak:.2e}, {n_bad} > {MAX_ABS_SAMPLE:g}); "
            f"likely corrupt float WAV (unstable filter?)"
        )

    # Getting the duration of the audio file
    duration = librosa.get_duration(y=y, sr=sr)
    print(f'\tDuration: {duration}')

    # Checking if the audio is mono, stereo or multi-channel
    if y.ndim == 1:
        print("\tThis is a mono signal.")
    elif y.ndim > 1:
        print(f"\tThis is a {y.shape[0]}-channel signal; downmixing to mono.")
        y = librosa.to_mono(y)

    if duration < 0.1:
        print("\tFile is too short for analysis. Using default values.")
        return {
            'file': filepath, 'modified_date': modified_date, 'duration': round(float(duration), sig_digits),
            'sample_rate': sr, 'rms': []
        }

    # Adjust frame sizes for short files
    frame_size = 2048
    adjusted_frame_size = max(64, min(frame_size, int(sr * duration / 10)))
    adjusted_frame_size = 2**int(np.log2(adjusted_frame_size))
    adjusted_hop_size = int(adjusted_frame_size / 2)

    # Computing the RMS
    print('\tComputing RMS', adjusted_frame_size, adjusted_hop_size)
    rms = trunc(librosa.feature.rms(y=y, frame_length=adjusted_frame_size, hop_length=adjusted_hop_size), decs=sig_digits)

    result = {
        'file': filepath,
        'modified_date': modified_date,
        'duration': round(float(duration), sig_digits),
        'sample_rate': sr,
        'rms': [round(float(v), sig_digits) for v in rms.tolist()[0]],
    }
    return result


def mono_to_stereo(y):
  """Converts a mono signal to stereo."""
  y_stereo = np.zeros((2, len(y)))
  y_stereo[0] = y
  y_stereo[1] = y
  return y_stereo

def get_loudness(y, sr):
  """Calculates the overall loudness of an audio file in dB."""
  loudness = Loudness()
  loudness_data = loudness(y)
  return loudness_data

def get_pitch_salience_weighted_rms(y, sr, window_size=512, hop_size=256):
  """Calculates the pitch salience weighted RMS on a frame-by-frame basis using a Hamming window."""
  window = ess.Windowing(type='hamming', size=window_size)
  spectrum = ess.Spectrum()
  pitch_salience = PitchSalience(sampleRate=float(sr))
  pitch_salience_weighted_rms = []
  print('\tlen(y)', len(y), hop_size, window_size)
  for i in range(0, len(y) - window_size, hop_size):
    frame = y[i:i + window_size]
    frame = window(frame)
    spec = spectrum(frame)
    pitch_salience_data = pitch_salience(spec)
    rms_val = np.sqrt(np.mean(frame**2))
    pitch_salience_weighted_rms.append(pitch_salience_data * rms_val)
  mean_pitch_salience_weighted_rms = np.mean(pitch_salience_weighted_rms) if pitch_salience_weighted_rms else 0
  print('\tmean_pitch_salience_weighted_rms',mean_pitch_salience_weighted_rms)
  return mean_pitch_salience_weighted_rms


_NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B']


def estimate_key_from_chroma(chroma_cens):
    """Dominant pitch-class from mean CENS; minor if the minor third outweighs the major."""
    if chroma_cens is None:
        return None
    arr = np.asarray(chroma_cens, dtype=float)
    if arr.ndim != 2 or arr.shape[0] < 12:
        return None
    profile = np.mean(arr[:12], axis=1)
    if float(np.sum(profile)) < 1e-9:
        return None
    root = int(np.argmax(profile))
    minor_third = float(profile[(root + 3) % 12])
    major_third = float(profile[(root + 4) % 12])
    name = _NOTE_NAMES[root]
    if minor_third > major_third * 1.05:
        return name + 'm'
    return name


# Converts chroma_smooth to a list of hsl tuples
def chroma_to_list(chroma_smooth, sig_digits):
    hsl_list = []
    swapped_chroma = list(zip(*chroma_smooth))
    for chroma_vector in swapped_chroma:
        strongest_bin_index = np.argmax(chroma_vector)
        delta = np.max(chroma_vector) - np.min(chroma_vector)
        saturation = delta
        lightness = np.max(chroma_vector)
        hue = strongest_bin_index * (360 / len(chroma_vector))
        hsl_tuple = [round(float(v), sig_digits) for v in [hue,saturation,lightness]]
        hsl_list.append(hsl_tuple)
    return hsl_list


def compute_timbre_smooth(y, sr, hop_length, frame_length, sig_digits):
    """Band-energy HSL series matching ButterLite / SSP Glass (tracks percussion)."""
    n_fft = max(256, int(frame_length) if frame_length else 2048)
    n_fft = 2 ** int(np.log2(n_fft))
    S = np.abs(librosa.stft(y, n_fft=n_fft, hop_length=hop_length))
    freqs = librosa.fft_frequencies(sr=sr, n_fft=n_fft)
    low = S[(freqs >= 1) & (freqs < 300)].sum(axis=0)
    mid = S[(freqs >= 300) & (freqs < 3000)].sum(axis=0)
    high = S[freqs >= 3000].sum(axis=0)
    rms = librosa.feature.rms(y=y, frame_length=n_fft, hop_length=hop_length)[0]
    n = min(len(low), len(mid), len(high), len(rms))
    hsl = []
    for i in range(n):
        e_sum = float(low[i] + mid[i] + high[i]) + 1e-9
        hue = (float(low[i]) * 30.0 + float(mid[i]) * 180.0 + float(high[i]) * 300.0) / e_sum
        spread = (max(float(low[i]), float(mid[i]), float(high[i])) -
                  min(float(low[i]), float(mid[i]), float(high[i]))) / e_sum
        sat = max(0.15, min(1.0, spread * 2.0))
        light = min(0.7, float(rms[i]) * 2.5 + 0.08)
        hsl.append([round(hue, 3), round(sat, 4), round(light, 4)])
    return hsl


def align_onsets(onsets_dict, tolerance_window):
    """Aligns close onsets across an arbitrary number of arrays of onsets."""
    aligned_onsets_dict = {}
    all_onsets = np.sort(np.concatenate(list(onsets_dict.values())))
    unique_aligned_onsets = []
    for onset in all_onsets:
        close_onsets_by_band = {band: onsets[np.abs(onsets - onset) <= tolerance_window] for band, onsets in onsets_dict.items()}
        close_onsets_all_bands = np.concatenate(list(close_onsets_by_band.values()))
        if len(close_onsets_all_bands) > 0:
            aligned_onset = np.mean(close_onsets_all_bands)
            unique_aligned_onsets.append(aligned_onset)
    unique_aligned_onsets = np.unique(np.array(unique_aligned_onsets))
    for band, onsets in onsets_dict.items():
        new_onsets = []
        for onset in onsets:
            aligned_onset = min(unique_aligned_onsets, key=lambda x: abs(x - onset), default=None)
            if aligned_onset is not None and abs(aligned_onset - onset) <= tolerance_window:
                new_onsets.append(aligned_onset)
            else:
                new_onsets.append(onset)
        aligned_onsets_dict[band] = np.array(new_onsets)
    return aligned_onsets_dict

def print_colorfully(*args, color='white', **kwargs):
    color_codes = {
        'red': '\033[91m', 'green': '\033[92m', 'yellow': '\033[93m',
        'blue': '\033[94m', 'magenta': '\033[95m', 'cyan': '\033[96m',
        'white': '\033[97m', 'gray': '\033[90m'
    }
    color_code = color_codes.get(color, '\033[97m')
    #print(f"{color_code}", end='')
    print(*args, **kwargs)
    #print("\033[0m", end='')

def process_wav_file(filename, filepath, yaml_filepath, n, bpm_override=None):
    print_colorfully(filepath, color='cyan')
    result = analyze_file(filepath, bpm_override)
    if result is not None:
        with open(yaml_filepath, 'w') as outfile:
            yaml.dump(result, outfile, Dumper=YAML_DUMPER)
    else:
        print_colorfully(f"Failed to analyze {filepath}", color='red')

def analyze_directory_or_file(path, bpm_override=None, quick=False, onset_density='MED', onset_mode='standard'):
    """Handles both directories and single files."""
    opts = dict(onset_density=onset_density, onset_mode=onset_mode)
    if os.path.isdir(path):
        n = 0
        for filename in sorted(os.listdir(path)):
            if filename.lower().endswith(('.wav', '.mp3', '.aif', '.aiff')):
                n += 1
                filepath = os.path.join(path, filename)
                yaml_filepath = filepath + '.yaml'
                if not os.path.exists(yaml_filepath):
                    process_audio_file(filepath, yaml_filepath, n, bpm_override, quick, **opts)
    elif os.path.isfile(path) and path.lower().endswith(('.wav', '.mp3', '.aif', '.aiff')):
        process_audio_file(path, path + '.yaml', None, bpm_override, quick, **opts)
    else:
        print_colorfully(f"Error: Path '{path}' is not a valid file or directory.", color='red')

def process_audio_file(filepath, yaml_filepath, n=None, bpm_override=None, quick=False,
                       onset_density='MED', onset_mode='standard', onset_times=None):
    """Processes a single audio file and saves analysis to YAML."""
    if n:
        print_colorfully(f"\n{n}\t", color='yellow', end='')
    print_colorfully(filepath, color='cyan')
    
    try:
        if quick:
            result = analyze_file_quick(filepath)
        else:
            result = analyze_file(filepath, bpm_override, onset_density=onset_density,
                                  onset_mode=onset_mode, onset_times=onset_times)
    except Exception as e:
        # Some files can't be analyzed (e.g. non-finite / overflowing samples
        # that break librosa mid-computation). Skip them with a warning rather
        # than aborting the whole batch.
        print_colorfully(f"\tWarning: skipping {filepath}: {type(e).__name__}: {e}", color='yellow')
        return False

    if result is not None:
        tmp_path = f"{yaml_filepath}.tmp.{os.getpid()}"
        try:
            with open(tmp_path, 'w') as outfile:
                yaml.dump(result, outfile, Dumper=YAML_DUMPER)
            os.replace(tmp_path, yaml_filepath)
            return True
        except Exception as e:
            print_colorfully(f"\tError saving YAML for {filepath}: {e}", color='red')
            try:
                if os.path.exists(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass
            return False
    else:
        print_colorfully(f"Failed to analyze {filepath}", color='red')
        return False


def main():
    parser = argparse.ArgumentParser(description='Analyze audio files.')
    parser.add_argument('path', type=str, help='Path to a directory or a single audio file')
    parser.add_argument('--bpm', type=float, help='Override the analyzed BPM value')
    parser.add_argument('--quick', action='store_true', help='Quick analysis: compute only RMS')
    parser.add_argument('--density', choices=ONSET_DENSITIES, default='MED',
                        help='Onset density: RELAX (sparse) … BUSY (dense)')
    parser.add_argument('--onset-mode', choices=('standard', 'leveled'), default='standard',
                        help="'leveled' adds band-leveled detection for gentle attacks (pads, swells)")
    args = parser.parse_args()
    analyze_directory_or_file(args.path, bpm_override=args.bpm, quick=args.quick,
                              onset_density=args.density, onset_mode=args.onset_mode)

if __name__ == '__main__':
    main()