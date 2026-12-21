#include "BeatmatchRB.h"

#include "rubberband/RubberBandStretcher.h"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace {

void set_error(char *error, size_t cap, const char *message) {
    if (error == nullptr || cap == 0) return;
    std::snprintf(error, cap, "%s", message);
}

using RB = RubberBand::RubberBandStretcher;

RB::Options r3_options() {
    // Same R3 path as `rubberband -3 --centre-focus` offline: finer engine,
    // channels together, standard window, pitch unchanged. R2-only flags are
    // left unset. ThreadingNever matches the single-file NO_THREADING build.
    return RB::OptionEngineFiner | RB::OptionChannelsTogether | RB::OptionThreadingNever;
}

}  // namespace

int bm_rubberband_available(void) {
    return std::strcmp(bm_rubberband_engine(), "R3") == 0 ? 1 : 0;
}

const char *bm_rubberband_engine(void) {
    try {
        RB stretcher(48000, 1, r3_options(), 1.0, 1.0);
        if (stretcher.getEngineVersion() >= 3) return "R3";
        return "not-R3";
    } catch (...) {
        return "unavailable";
    }
}

void bm_rubberband_free(void *pointer) {
    std::free(pointer);
}

int bm_rubberband_stretch(
    const float *left,
    const float *right,
    size_t frames,
    double sample_rate,
    const int64_t *map_in,
    const int64_t *map_out,
    size_t map_count,
    double overall_ratio,
    float **out_left,
    float **out_right,
    size_t *out_frames,
    char *error,
    size_t error_cap) {
    return bm_rubberband_stretch_cancellable(left, right, frames, sample_rate, map_in, map_out,
                                             map_count, overall_ratio, out_left, out_right,
                                             out_frames, error, error_cap, nullptr, nullptr);
}

int bm_rubberband_stretch_cancellable(
    const float *left,
    const float *right,
    size_t frames,
    double sample_rate,
    const int64_t *map_in,
    const int64_t *map_out,
    size_t map_count,
    double overall_ratio,
    float **out_left,
    float **out_right,
    size_t *out_frames,
    char *error,
    size_t error_cap,
    int (*should_cancel)(void *cancel_ctx),
    void *cancel_ctx) {
    auto cancelled = [&]() -> bool {
        return should_cancel != nullptr && should_cancel(cancel_ctx) != 0;
    };
    if (out_left) *out_left = nullptr;
    if (out_right) *out_right = nullptr;
    if (out_frames) *out_frames = 0;
    if (left == nullptr || right == nullptr || frames == 0 || out_left == nullptr || out_right == nullptr || out_frames == nullptr) {
        set_error(error, error_cap, "Rubber Band was given no audio.");
        return 2;
    }
    if (!(overall_ratio > 0.0) || sample_rate < 1000.0) {
        set_error(error, error_cap, "Rubber Band needs a positive time ratio and a real sample rate.");
        return 2;
    }
    try {
        RB stretcher(static_cast<size_t>(sample_rate + 0.5), 2, r3_options(), overall_ratio, 1.0);
        if (stretcher.getEngineVersion() < 3) {
            set_error(error, error_cap,
                      "The vendored Rubber Band library did not start the R3 engine.");
            return 3;
        }
        stretcher.setExpectedInputDuration(frames);
        const size_t block = 1024;
        // v4 forbids setMaxProcessSize after study(). Set it first.
        stretcher.setMaxProcessSize(block);

        size_t studied = 0;
        while (studied < frames) {
            if (cancelled()) { set_error(error, error_cap, "Cancelled."); return BM_RUBBERBAND_CANCELLED; }
            size_t count = std::min(block, frames - studied);
            bool final = studied + count == frames;
            const float *channels[2] = {left + studied, right + studied};
            stretcher.study(channels, count, final);
            studied += count;
        }

        if (map_in != nullptr && map_out != nullptr && map_count > 0) {
            std::map<size_t, size_t> keyframes;
            for (size_t i = 0; i < map_count; ++i) {
                if (map_in[i] < 0 || map_out[i] < 0) {
                    set_error(error, error_cap, "The time map has a negative frame.");
                    return 4;
                }
                keyframes[static_cast<size_t>(map_in[i])] = static_cast<size_t>(map_out[i]);
            }
            // After study, before process. v4 allows the map until the first process().
            stretcher.setKeyFrameMap(keyframes);
        }

        std::vector<float> leftOut;
        std::vector<float> rightOut;
        leftOut.reserve(static_cast<size_t>(frames * overall_ratio) + block);
        rightOut.reserve(leftOut.capacity());
        int toDrop = static_cast<int>(stretcher.getStartDelay());
        std::vector<float> fetchL(block), fetchR(block);

        auto pull = [&](int available) {
            while (available > 0) {
                size_t ask = static_cast<size_t>(available);
                if (ask > block) ask = block;
                float *buffers[2] = {fetchL.data(), fetchR.data()};
                size_t got = stretcher.retrieve(buffers, ask);
                size_t start = 0;
                if (toDrop > 0) {
                    size_t drop = std::min(got, static_cast<size_t>(toDrop));
                    toDrop -= static_cast<int>(drop);
                    start = drop;
                }
                for (size_t i = start; i < got; ++i) {
                    leftOut.push_back(fetchL[i]);
                    rightOut.push_back(fetchR[i]);
                }
                available -= static_cast<int>(got);
                if (got == 0) break;
            }
        };

        size_t processed = 0;
        while (processed < frames) {
            if (cancelled()) { set_error(error, error_cap, "Cancelled."); return BM_RUBBERBAND_CANCELLED; }
            size_t count = std::min(block, frames - processed);
            bool final = processed + count == frames;
            const float *channels[2] = {left + processed, right + processed};
            stretcher.process(channels, count, final);
            processed += count;
            int available = stretcher.available();
            if (available > 0) pull(available);
        }
        for (int spins = 0; spins < 10000; ++spins) {
            if (cancelled()) { set_error(error, error_cap, "Cancelled."); return BM_RUBBERBAND_CANCELLED; }
            int available = stretcher.available();
            if (available < 0) break;
            if (available == 0) break;
            pull(available);
        }
        if (leftOut.empty()) {
            set_error(error, error_cap, "Rubber Band returned no audio.");
            return 5;
        }
        float *outL = static_cast<float *>(std::malloc(leftOut.size() * sizeof(float)));
        float *outR = static_cast<float *>(std::malloc(rightOut.size() * sizeof(float)));
        if (outL == nullptr || outR == nullptr) {
            std::free(outL);
            std::free(outR);
            set_error(error, error_cap, "Out of memory allocating the stretched loop.");
            return 6;
        }
        std::memcpy(outL, leftOut.data(), leftOut.size() * sizeof(float));
        std::memcpy(outR, rightOut.data(), rightOut.size() * sizeof(float));
        *out_left = outL;
        *out_right = outR;
        *out_frames = leftOut.size();
        set_error(error, error_cap, "");
        return 0;
    } catch (const std::exception &ex) {
        set_error(error, error_cap, ex.what());
        return 7;
    } catch (...) {
        set_error(error, error_cap, "Rubber Band threw an unknown error.");
        return 7;
    }
}

/* --- Real-time stereo Rubber Band R3 bridge --- */

struct bm_rb_rt {
    RubberBand::RubberBandStretcher *stretcher;
};

bm_rb_rt_t *rb_rt_create(double sample_rate, size_t max_process_size) {
    if (sample_rate < 1000.0) return nullptr;
    try {
        const RB::Options opts =
            RB::OptionProcessRealTime |
            RB::OptionEngineFiner |
            RB::OptionTransientsCrisp |
            RB::OptionPhaseLaminar |
            RB::OptionPitchHighQuality |
            RB::OptionChannelsTogether |
            RB::OptionThreadingNever;
        auto *s = new RB(static_cast<size_t>(sample_rate + 0.5), 2, opts, 1.0, 1.0);
        if (s->getEngineVersion() < 3) {
            delete s;
            return nullptr;
        }
        const size_t blockCap = max_process_size > 0 ? max_process_size : 1024;
        s->setMaxProcessSize(blockCap);
        auto *h = new bm_rb_rt();
        h->stretcher = s;
        return h;
    } catch (...) {
        return nullptr;
    }
}

void rb_rt_destroy(bm_rb_rt_t *handle) {
    if (!handle) return;
    delete handle->stretcher;
    delete handle;
}

void rb_rt_reset(bm_rb_rt_t *handle) {
    if (!handle || !handle->stretcher) return;
    handle->stretcher->reset();
}

void rb_rt_set_time_ratio(bm_rb_rt_t *handle, double time_ratio) {
    if (!handle || !handle->stretcher) return;
    if (!(time_ratio > 0.1 && time_ratio < 10.0)) return;
    handle->stretcher->setTimeRatio(time_ratio);
}

void rb_rt_process(bm_rb_rt_t *handle, const float *left, const float *right, size_t frames, int final_block) {
    if (!handle || !handle->stretcher || !left || !right || frames == 0) return;
    const float *inPtrs[2] = { left, right };
    handle->stretcher->process(inPtrs, frames, final_block != 0);
}

int rb_rt_available(bm_rb_rt_t *handle) {
    if (!handle || !handle->stretcher) return 0;
    return handle->stretcher->available();
}

size_t rb_rt_retrieve(bm_rb_rt_t *handle, float *left, float *right, size_t frames) {
    if (!handle || !handle->stretcher || !left || !right || frames == 0) return 0;
    float *outPtrs[2] = { left, right };
    return handle->stretcher->retrieve(outPtrs, frames);
}

int64_t bm_atomic_load_i64(const int64_t *ptr) {
    return reinterpret_cast<const std::atomic<int64_t> *>(ptr)->load(std::memory_order_acquire);
}

void bm_atomic_store_i64(int64_t *ptr, int64_t value) {
    reinterpret_cast<std::atomic<int64_t> *>(ptr)->store(value, std::memory_order_release);
}
