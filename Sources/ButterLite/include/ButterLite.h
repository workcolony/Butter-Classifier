#pragma once

// SRDP-lite analysis, forked for Butter Classifier from serendipity-ssp
// core/LiteAnalysis.cpp @ 4d19f5e. Tuned separately from the SSP copy.
// HF-weighted spectral flux + envelope-rise onsets, interval-histogram BPM,
// ~15 ms feature series and a band-energy timbre_smooth (also mirrored as chroma_smooth).

#ifdef __cplusplus
extern "C" {
#endif

enum {
    BL_DENS_RELAX = 0,
    BL_DENS_LOOSE = 1,
    BL_DENS_MED = 2,
    BL_DENS_TIGHT = 3,
    BL_DENS_BUSY = 4,
};

typedef struct BLAnalysis {
    double duration;
    double bpm_est;          // 0 when too few onsets
    double hop_sec;
    int n_onsets;            // interior onsets plus a 0.0 anchor
    double *onsets;
    float *onset_loudness;   // 0..1, aligned with onsets
    int n_frames;
    float *rms;
    float *centroids;        // fraction of Nyquist
    float *flatness;
    float *rolloff;          // fraction of Nyquist
    float *contrast;         // RMS stand-in
    float *zcr;
    float *hue;              // degrees
    float *saturation;
    float *lightness;
} BLAnalysis;

/// Analyze interleaved float PCM. Returns 0 on success; free with bl_free.
int bl_analyze(const float *pcm, long frames, int channels, double sample_rate,
               int density, BLAnalysis *out);

/// Write a Butter-compatible analysis YAML (analyzer: srdp-lite). Returns 0 on success.
int bl_write_yaml(const char *path, const BLAnalysis *a, double sample_rate, int density);

void bl_free(BLAnalysis *a);

#ifdef __cplusplus
}
#endif
