#ifndef BEATMATCH_RB_H
#define BEATMATCH_RB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 1 when the vendored library starts the R3 engine. */
int bm_rubberband_available(void);

/* "R3" when OptionEngineFiner is active, otherwise a short reason. */
const char *bm_rubberband_engine(void);

/*
 * Offline Rubber Band R3, same options as
 * `rubberband -q -3 --centre-focus -M map -t ratio`.
 * Returns 0 and malloc'd float buffers the caller frees with bm_rubberband_free.
 * Returns non-zero and writes a message into error.
 */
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
    size_t error_cap);

/*
 * Same as bm_rubberband_stretch, but polls should_cancel(cancel_ctx) between
 * 1024-frame blocks (study, process and drain). When it returns non-zero the
 * stretch stops and returns BM_RUBBERBAND_CANCELLED with no output.
 */
#define BM_RUBBERBAND_CANCELLED 8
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
    void *cancel_ctx);

void bm_rubberband_free(void *pointer);

/* Real-time stereo Rubber Band R3 stretcher (2 channels). */
typedef struct bm_rb_rt bm_rb_rt_t;

bm_rb_rt_t *rb_rt_create(double sample_rate, size_t max_process_size);
void rb_rt_destroy(bm_rb_rt_t *handle);
void rb_rt_reset(bm_rb_rt_t *handle);
void rb_rt_set_time_ratio(bm_rb_rt_t *handle, double time_ratio);
void rb_rt_process(bm_rb_rt_t *handle, const float *left, const float *right, size_t frames, int final_block);
int rb_rt_available(bm_rb_rt_t *handle);
size_t rb_rt_retrieve(bm_rb_rt_t *handle, float *left, float *right, size_t frames);

/* Lock-free 64-bit acquire/release atomics for SPSC audio ring buffers. */
int64_t bm_atomic_load_i64(const int64_t *ptr);
void bm_atomic_store_i64(int64_t *ptr, int64_t value);

#ifdef __cplusplus
}
#endif

#endif
