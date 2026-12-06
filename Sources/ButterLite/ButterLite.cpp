#include "ButterLite.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

constexpr int kFft = 512;
constexpr int kBins = kFft / 2;
constexpr int kNumDens = 5;
const char *kDensLabel[kNumDens] = {"RELAX", "LOOSE", "MED", "TIGHT", "BUSY"};

void fftRadix2(float *re, float *im, int n) {
    for (int i = 1, j = 0; i < n; ++i) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) { std::swap(re[i], re[j]); std::swap(im[i], im[j]); }
    }
    for (int len = 2; len <= n; len <<= 1) {
        const float ang = -2.f * (float)M_PI / (float)len;
        const float wr = std::cos(ang), wi = std::sin(ang);
        const int half = len >> 1;
        for (int i = 0; i < n; i += len) {
            float cr = 1.f, ci = 0.f;
            for (int k = 0; k < half; ++k) {
                const float ur = re[i + k], ui = im[i + k];
                const float vr = re[i + k + half] * cr - im[i + k + half] * ci;
                const float vi = re[i + k + half] * ci + im[i + k + half] * cr;
                re[i + k] = ur + vr;        im[i + k] = ui + vi;
                re[i + k + half] = ur - vr; im[i + k + half] = ui - vi;
                const float ncr = cr * wr - ci * wi;
                ci = cr * wi + ci * wr; cr = ncr;
            }
        }
    }
}

float medianOf(std::vector<float> v) {
    if (v.empty()) return 0.f;
    const size_t m = v.size() / 2;
    std::nth_element(v.begin(), v.begin() + (long)m, v.end());
    return v[m];
}

double clampBpm(double bpm) {
    if (!std::isfinite(bpm) || bpm <= 0) return 0;
    while (bpm < 70.0) bpm *= 2.0;
    while (bpm > 180.0) bpm *= 0.5;
    return std::min(std::max(bpm, 60.0), 200.0);
}

template <typename T>
T *copyOut(const std::vector<T> &v) {
    if (v.empty()) return nullptr;
    T *p = (T *)std::malloc(v.size() * sizeof(T));
    if (!p) return nullptr;
    std::memcpy(p, v.data(), v.size() * sizeof(T));
    return p;
}

} // namespace

extern "C" int bl_analyze(const float *pcm, long frames, int channels, double sr,
                          int density, BLAnalysis *out) {
    if (!out) return 1;
    std::memset(out, 0, sizeof(*out));
    if (!pcm || frames <= 0 || channels < 1 || !std::isfinite(sr) || sr < 1000.0 || sr > 1e7) return 1;
    const int dens = std::min(std::max(density, 0), kNumDens - 1);

    // Density → threshold / refractory / prominence / weak-prune.
    static const float kMadMul[kNumDens]   = {4.5f, 3.8f, 3.2f, 2.5f, 1.9f};
    static const float kRefSec[kNumDens]   = {0.18f, 0.14f, 0.11f, 0.08f, 0.055f};
    static const float kProm[kNumDens]     = {1.35f, 1.28f, 1.20f, 1.12f, 1.04f};
    static const float kKeepFrac[kNumDens] = {0.32f, 0.26f, 0.20f, 0.12f, 0.05f};

    const int hop = std::max(1, (int)std::lround(sr * 0.015));
    const int nFrames = std::max(1, (int)((frames - kFft) / hop) + 1);
    const double hopSec = (double)hop / sr;
    const double duration = (double)frames / sr;

    std::vector<float> win(kFft);
    for (int i = 0; i < kFft; ++i)
        win[i] = 0.5f * (1.f - std::cos(2.f * (float)M_PI * (float)i / (float)(kFft - 1)));

    std::vector<float> rmsV(nFrames), centV(nFrames), flatV(nFrames), rollV(nFrames),
        zcrV(nFrames), contV(nFrames), hV(nFrames), sV(nFrames), lV(nFrames);
    std::vector<float> flux(nFrames, 0.f), envFlux(nFrames, 0.f), prevMag(kBins, 0.f);
    std::vector<float> re(kFft), im(kFft);
    float prevRms = 0.f;

    auto sample = [&](long i) -> float {
        if (i < 0 || i >= frames) return 0.f;
        float s = 0.f;
        for (int c = 0; c < channels; ++c) {
            float v = pcm[i * channels + c];
            if (!std::isfinite(v) || std::fabs(v) > 1000.f) v = 0.f;
            s += v;
        }
        return s / (float)channels;
    };

    for (int f = 0; f < nFrames; ++f) {
        const long i0 = (long)f * hop;
        float sumSq = 0.f;
        int zc = 0;
        float prev = sample(i0);
        float low = 0.f, mid = 0.f, high = 0.f;
        for (int i = 0; i < kFft; ++i) {
            float v = sample(i0 + i);
            sumSq += v * v;
            if ((v >= 0.f) != (prev >= 0.f)) ++zc;
            prev = v;
            re[i] = v * win[i];
            im[i] = 0.f;
        }
        fftRadix2(re.data(), im.data(), kFft);

        float magSum = 0.f, magLog = 0.f, wCent = 0.f, wSum = 0.f, fluxAcc = 0.f;
        const float nyq = (float)(sr * 0.5);
        // HF-weighted flux: ignore the lowest bins so sustained oscillators don't fire.
        const int bLo = std::max(1, (int)std::lround(400.0 * (double)kFft / sr));
        for (int b = 1; b < kBins; ++b) {
            float mag = std::sqrt(re[b] * re[b] + im[b] * im[b]);
            magSum += mag;
            magLog += std::log(std::max(mag, 1e-12f));
            float freq = (float)b * (float)sr / (float)kFft;
            wCent += mag * freq;
            wSum += mag;
            if (b >= bLo) {
                float w = (float)b / (float)kBins;
                float d = mag - prevMag[b];
                if (d > 0.f) fluxAcc += d * w;
            }
            prevMag[b] = mag;
            if (freq < 300.f) low += mag;
            else if (freq < 3000.f) mid += mag;
            else high += mag;
        }
        const float rollTarget = magSum * 0.85f;
        float rollAcc = 0.f, rollHz = nyq;
        for (int b = 1; b < kBins; ++b) {
            rollAcc += prevMag[b];
            if (rollAcc >= rollTarget) { rollHz = (float)b * (float)sr / (float)kFft; break; }
        }

        const float rms = std::sqrt(sumSq / (float)kFft);
        rmsV[f] = rms;
        zcrV[f] = (float)zc / (float)kFft;
        centV[f] = wSum > 1e-9f ? std::min(std::max(wCent / wSum / nyq, 0.f), 1.f) : 0.f;
        rollV[f] = std::min(std::max(rollHz / nyq, 0.f), 1.f);
        const float arith = magSum / (float)std::max(1, kBins - 1);
        const float geo = std::exp(magLog / (float)std::max(1, kBins - 1));
        flatV[f] = arith > 1e-12f ? std::min(std::max(geo / arith, 0.f), 1.f) : 0.f;
        contV[f] = rms;
        envFlux[f] = std::max(0.f, rms - prevRms);
        prevRms = rms;
        flux[f] = fluxAcc;

        // Band energy → hue, spread → saturation, RMS → lightness.
        const float eSum = low + mid + high + 1e-9f;
        hV[f] = (low * 30.f + mid * 180.f + high * 300.f) / eSum;
        const float sat = std::min(1.f, (std::max({low, mid, high}) - std::min({low, mid, high})) / eSum * 2.f);
        sV[f] = std::max(0.15f, sat);
        lV[f] = std::min(0.7f, rms * 2.5f + 0.08f);
    }

    auto normSeries = [](std::vector<float> &s) {
        float mx = 1e-9f;
        for (float v : s) mx = std::max(mx, v);
        for (float &v : s) v /= mx;
    };
    normSeries(flux);
    normSeries(envFlux);
    for (size_t i = 0; i < flux.size(); ++i) flux[i] = 0.55f * flux[i] + 0.45f * envFlux[i];

    std::vector<float> fluxPos;
    for (float v : flux) if (std::isfinite(v) && v > 0.f) fluxPos.push_back(v);
    const float med = medianOf(fluxPos);
    std::vector<float> absDev;
    for (float v : fluxPos) absDev.push_back(std::fabs(v - med));
    float mad = medianOf(absDev);
    if (mad < 1e-9f) mad = med * 0.1f + 1e-6f;
    const float thresh = med + kMadMul[dens] * mad;

    const int refHop = std::max(1, (int)std::lround(kRefSec[dens] / hopSec));
    const float prom = kProm[dens];
    float fluxMax = 1e-6f;
    for (float v : flux) fluxMax = std::max(fluxMax, v);

    struct Cand { double t; float loud; int f; };
    std::vector<Cand> raw;
    for (int f = 2; f < nFrames - 2; ++f) {
        const float v = flux[f];
        if (v < thresh) continue;
        if (v < 0.5f * (flux[f - 1] + flux[f + 1]) * prom) continue;
        if (!(v >= flux[f - 1] && v > flux[f + 1])) continue;
        const double t = (double)f * hopSec;
        if (t > 0.04 && t < duration - 0.04) raw.push_back({t, std::min(1.f, v / fluxMax), f});
    }
    // Strongest-first + refractory: weak early ticks must not block real hits.
    std::sort(raw.begin(), raw.end(), [](const Cand &a, const Cand &b) { return a.loud > b.loud; });
    std::vector<Cand> cands;
    std::vector<char> taken(nFrames, 0);
    for (auto &c : raw) {
        bool near = false;
        for (int d = -refHop; d <= refHop && !near; ++d) {
            const int j = c.f + d;
            near = j >= 0 && j < nFrames && taken[j];
        }
        if (near) continue;
        taken[c.f] = 1;
        cands.push_back(c);
    }
    std::sort(cands.begin(), cands.end(), [](const Cand &a, const Cand &b) { return a.t < b.t; });

    if (cands.size() > 2 && dens < BL_DENS_BUSY) {
        float peak = 0.f;
        for (auto &c : cands) peak = std::max(peak, c.loud);
        std::vector<Cand> kept;
        for (auto &c : cands) if (c.loud >= peak * kKeepFrac[dens]) kept.push_back(c);
        if (kept.size() >= 2) cands.swap(kept);
    }

    // Butter keeps a 0.0 anchor like the Python analyzer, but no end-of-file anchor.
    std::vector<double> onsets{0.0};
    std::vector<float> loud{0.f};
    for (auto &c : cands) { onsets.push_back(c.t); loud.push_back(c.loud); }

    double bpm = 0.0;
    std::vector<double> ivals;
    for (size_t i = 2; i < onsets.size(); ++i) {
        const double dt = onsets[i] - onsets[i - 1];
        if (dt > 0.15 && dt < 2.0) ivals.push_back(dt);
    }
    if (ivals.size() >= 2) {
        const int nBin = 48;
        std::vector<float> hist(nBin, 0.f);
        auto bpmToBin = [&](double b) {
            const int bin = (int)std::lround((b - 60.0) / 120.0 * (nBin - 1));
            return std::min(std::max(bin, 0), nBin - 1);
        };
        for (double dt : ivals) {
            double b = 60.0 / dt;
            while (b < 60.0) b *= 2.0;
            while (b > 180.0) b *= 0.5;
            hist[bpmToBin(b)] += 1.f;
            if (b * 0.5 >= 60.0) hist[bpmToBin(b * 0.5)] += 0.25f;
            if (b * 2.0 <= 180.0) hist[bpmToBin(b * 2.0)] += 0.25f;
        }
        int best = 0;
        for (int b = 1; b < nBin; ++b) if (hist[b] > hist[best]) best = b;
        bpm = clampBpm(60.0 + 120.0 * (double)best / (double)(nBin - 1));
    }

    out->duration = duration;
    out->bpm_est = bpm;
    out->hop_sec = hopSec;
    out->n_onsets = (int)onsets.size();
    out->onsets = copyOut(onsets);
    out->onset_loudness = copyOut(loud);
    out->n_frames = nFrames;
    out->rms = copyOut(rmsV);
    out->centroids = copyOut(centV);
    out->flatness = copyOut(flatV);
    out->rolloff = copyOut(rollV);
    out->contrast = copyOut(contV);
    out->zcr = copyOut(zcrV);
    out->hue = copyOut(hV);
    out->saturation = copyOut(sV);
    out->lightness = copyOut(lV);
    if ((!onsets.empty() && (!out->onsets || !out->onset_loudness)) ||
        (nFrames > 0 && (!out->rms || !out->centroids || !out->flatness || !out->rolloff ||
                         !out->contrast || !out->zcr || !out->hue || !out->saturation ||
                         !out->lightness))) {
        bl_free(out);
        return 1;
    }
    return 0;
}

extern "C" int bl_write_yaml(const char *path, const BLAnalysis *a, double sr, int density) {
    if (!path || !a) return 1;
    static std::atomic<unsigned long long> tmpSeq{0};
    const std::string tmpPath = std::string(path) + ".tmp." + std::to_string((long)getpid()) + "." +
                                std::to_string(tmpSeq.fetch_add(1));
    FILE *f = std::fopen(tmpPath.c_str(), "w");
    if (!f) return 1;
    const int dens = std::min(std::max(density, 0), kNumDens - 1);
    const int srInt = (int)std::lround(sr);
    const double nyq = sr * 0.5;

    std::fprintf(f, "# srdp-lite analysis (Butter-compatible subset)\n");
    std::fprintf(f, "analyzer: srdp-lite\n");
    std::fprintf(f, "onset_mode: lite\n");
    std::fprintf(f, "onset_density: %s\n", kDensLabel[dens]);
    std::fprintf(f, "duration: %.6f\n", a->duration);
    if (a->bpm_est > 0) std::fprintf(f, "bpm_est: %.3f\n", a->bpm_est);
    std::fprintf(f, "sample_rate: %d\n", srInt);
    std::fprintf(f, "adjusted_hop_size: %ld\n", std::lround(a->hop_sec * sr));

    auto list = [&](const char *key, const float *v, int n, double scale) {
        if (!v || n <= 0) return;
        std::fprintf(f, "%s:\n", key);
        for (int i = 0; i < n; ++i) std::fprintf(f, "- %.6f\n", (double)v[i] * scale);
    };
    if (a->onsets && a->n_onsets > 0) {
        std::fprintf(f, "onset_times:\n");
        for (int i = 0; i < a->n_onsets; ++i) std::fprintf(f, "- %.6f\n", a->onsets[i]);
        std::fprintf(f, "onset_infos:\n");
        for (int i = 0; i < a->n_onsets; ++i)
            std::fprintf(f, "- onset: %.6f\n  loudness: %.6f\n", a->onsets[i],
                         a->onset_loudness ? (double)a->onset_loudness[i] : 0.0);
    }
    list("rms", a->rms, a->n_frames, 1.0);
    list("spectral_centroids", a->centroids, a->n_frames, nyq);
    list("spectral_flatness", a->flatness, a->n_frames, 1.0);
    list("spectral_rolloff", a->rolloff, a->n_frames, nyq);
    list("spectral_contrast", a->contrast, a->n_frames, 1.0);
    list("zero_crossing_rate", a->zcr, a->n_frames, 1.0);
    // Lite's band-energy series is Timbre Glass. Also mirror to chroma_smooth so older
    // Glass views still tint; Pitch Glass falls back to Timbre when chroma is flat/empty.
    if (a->hue && a->saturation && a->lightness) {
        auto writeHSL = [&](const char *key) {
            std::fprintf(f, "%s:\n", key);
            for (int i = 0; i < a->n_frames; ++i)
                std::fprintf(f, "- [%.3f, %.4f, %.4f]\n", (double)a->hue[i],
                             (double)a->saturation[i], (double)a->lightness[i]);
        };
        writeHSL("timbre_smooth");
        writeHSL("chroma_smooth");
    }
    const bool writeOk = std::ferror(f) == 0;
    const bool closeOk = std::fclose(f) == 0;
    if (!(writeOk && closeOk)) {
        std::remove(tmpPath.c_str());
        return 1;
    }
    if (std::rename(tmpPath.c_str(), path) != 0) {
        std::remove(tmpPath.c_str());
        return 1;
    }
    return 0;
}

extern "C" void bl_free(BLAnalysis *a) {
    if (!a) return;
    void *ptrs[] = {a->onsets, a->onset_loudness, a->rms, a->centroids, a->flatness, a->rolloff,
                    a->contrast, a->zcr, a->hue, a->saturation, a->lightness};
    for (void *p : ptrs) std::free(p);
    std::memset(a, 0, sizeof(*a));
}
