#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KephalCanvas KephalCanvas;
KephalCanvas *kephal_canvas_open(void *display, void *window, uint32_t width, uint32_t height, float scale);
bool kephal_canvas_slot_ready(KephalCanvas *);
void kephal_canvas_resize(KephalCanvas *, uint32_t width, uint32_t height, float scale);
void kephal_canvas_begin(KephalCanvas *);
void kephal_canvas_box(KephalCanvas *, uint32_t tag, float x, float y, float w, float h, float radius, const float color[4]);
bool kephal_canvas_present(KephalCanvas *, uint64_t now_ns, const float background[4]);
void kephal_canvas_close(KephalCanvas *);
bool kephal_page_new(KephalCanvas *, uint32_t *page);
void kephal_page_drop(KephalCanvas *, uint32_t page);
typedef struct {
    uint32_t x, y, w, h, dest_x, dest_y, stride;
} KephalPixelRegion;
typedef struct {
    uint32_t kind, tag, page, dirty;
    float bounds[4], source[4], radii[4], fill[4], edge[4], border;
} KephalDrawCommand;
void kephal_page_update_bgra(KephalCanvas *, uint32_t page, const KephalPixelRegion *, const uint8_t *source, uint8_t *scratch);
void kephal_page_draw(KephalCanvas *, uint32_t page, uint32_t tag, float x, float y, float w, float h);
void kephal_commands(KephalCanvas *, const KephalDrawCommand *, size_t count);
bool kephal_glyph_page(KephalCanvas *, bool colored, uint32_t *page);
void kephal_glyph_upload(KephalCanvas *, uint32_t page, uint32_t width, uint32_t height, uint32_t row, const uint8_t *bytes, size_t length);
bool kephal_canvas_continue(KephalCanvas *, uint64_t now_ns, const float background[4]);
typedef struct { uintptr_t buffer, offset, queue; } KephalFrameTransfer;
bool kephal_frame_reserve(KephalCanvas *, size_t bytes, const uint32_t *pages, size_t count, KephalFrameTransfer *);
bool kephal_frame_copy(KephalCanvas *, const KephalFrameTransfer *, uint32_t page, const KephalPixelRegion *);

typedef struct KephalVkRenderer KephalVkRenderer;
typedef struct {
    float rect[4], radii[4], inner[4], color[4], color2[4], border[4];
    float grad[4], uv[4], clip[4], clip_radii[4], params[4], transform0[4], transform1[4];
    float transform2[4];
} KephalVkInstance;
typedef struct { int32_t left, top, right, bottom; } KephalVkScissor;
typedef struct {
    int32_t origin[2], limit[2], shift[2], dir[2], down, radius;
    float sigma;
    int32_t mode;
} KephalVkPass;
typedef struct {
    KephalVkPass down, blur_h, blur_v;
    uint32_t width, height, has_blur;
} KephalVkBackdrop;
typedef struct { uint32_t x, y, w, h; } KephalVkUploadRect;
typedef struct {
    uint32_t start, count;
    KephalVkScissor scissor, bounds;
    uint64_t image, chroma, clip_mask, effect_id;
    uint32_t backdrop_index, classes, flags, uniform_offset, uniform_len;
    uint64_t shader_textures[4];
} KephalVkBatch;
typedef struct {
    uint32_t width, height;
    float clear_rgba[4];
    uint64_t mask_atlas, color_atlas;
    /* MyGo gpu.Instance, 14 consecutive float4s including the projective row. */
    const uint8_t *instances;
    uint32_t instance_count;
    const float *stops;
    uint32_t stop_float_count;
    const KephalVkBatch *batches;
    uint32_t batch_count;
    const KephalVkBackdrop *backdrops;
    uint32_t backdrop_count;
    const uint8_t *uniform_data;
    uint32_t uniform_data_len;
} KephalVkDrawList;
typedef struct {
    uint64_t gpu_ns;
    uint32_t draw_calls, instances, blur_passes, mode;
    uint8_t adapter_name[128];
} KephalVkFrameStats;
enum KephalVkFrameMode { KEPHAL_VK_WHOLE, KEPHAL_VK_PARTIAL, KEPHAL_VK_BACKDROP_MISS, KEPHAL_VK_BACKDROP_HIT };
enum KephalVkFormat { KEPHAL_VK_R8, KEPHAL_VK_RG8, KEPHAL_VK_RGBA8, KEPHAL_VK_BGRA8 };
enum KephalVkFlags { KEPHAL_VK_CONTINUOUS = 1, KEPHAL_VK_HOLE = 2, KEPHAL_VK_OPAQUE = 4, KEPHAL_VK_HAS_SHADER = 8 };

/* Serialize calls on the rendering thread. All input pointers are borrowed for the call. */
KephalVkRenderer *kephal_vk_open(void *display, void *window, uint32_t width, uint32_t height, float scale);
KephalVkRenderer *kephal_vk_open_headless(uint32_t width, uint32_t height);
void kephal_vk_close(KephalVkRenderer *);
bool kephal_vk_resize(KephalVkRenderer *, uint32_t width, uint32_t height, float scale);
bool kephal_vk_slot_ready(KephalVkRenderer *);
/* Nonblocking. gpu_ns is zero until the last submitted frame finishes. */
uint64_t kephal_vk_gpu_time_ns(KephalVkRenderer *);
/* Offscreen timing probes wait for the submitted frame's timestamps. */
uint64_t kephal_vk_wait_gpu_time_ns(KephalVkRenderer *);
bool kephal_vk_is_software(KephalVkRenderer *);
void kephal_vk_stats(KephalVkRenderer *, KephalVkFrameStats *out);
bool kephal_vk_begin_frame(KephalVkRenderer *);
void kephal_vk_abandon_frame(KephalVkRenderer *);
/* During a frame, pass handle=0 to create, or an existing handle to update.
   pixels points at the first texel of rect. Unwritten texels start transparent. */
uint64_t kephal_vk_upload_image(KephalVkRenderer *, uint64_t handle, uint32_t width, uint32_t height, uint32_t format,
                               const KephalVkUploadRect *rect, const uint8_t *pixels, size_t length, size_t stride);
bool kephal_vk_destroy_image(KephalVkRenderer *, uint64_t handle);
bool kephal_vk_has_image(KephalVkRenderer *, uint64_t handle);
/* Returned blur handles are borrowed for the current frame. */
uint64_t kephal_vk_blur_image(KephalVkRenderer *, uint64_t image, const KephalVkBackdrop *backdrop);
/* Effect IDs are immutable and nonzero. kind=0 custom SPIR-V, 1 glass, 2 blur. */
bool kephal_vk_register_effect(KephalVkRenderer *, uint64_t id, uint32_t builtin_kind, const uint8_t *spirv, size_t length);
uint64_t kephal_vk_draw_canvas(KephalVkRenderer *, uint64_t canvas_id, const KephalVkDrawList *list);
/* Whole/partial draw prefix. Miss caches prefix; hit ignores prefix. Suffix begins
   after the last backdrop reader. Following a failed submission, begin a whole/miss. */
bool kephal_vk_submit_frame(KephalVkRenderer *, uint32_t mode, const KephalVkDrawList *prefix, const KephalVkDrawList *suffix,
                            const KephalVkScissor *dirty_rects, uint32_t count, uint32_t present);
/* Synchronous diagnostic readback after submit. Rows are top-down, premultiplied BGRA. */
bool kephal_vk_readback(KephalVkRenderer *, uint8_t *bgra, size_t length, size_t stride);
/* The last submit recorded successfully but the swapchain had no free image. */
bool kephal_vk_present_deferred(KephalVkRenderer *);
/* During a frame, release textures/canvases unused for more than max_idle_frames. */
bool kephal_vk_sweep(KephalVkRenderer *, uint64_t max_idle_frames);
#ifdef __APPLE__
void *kephal_layer_create(void *backing);
void kephal_layer_size(void *layer, unsigned width, unsigned height);
void kephal_layer_close(void *layer);
#endif
#ifdef __cplusplus
}
#endif
