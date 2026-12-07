#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

typedef struct AkivliCanvas AkivliCanvas;
AkivliCanvas *akivli_canvas_open(void *display, void *window, uint32_t width, uint32_t height, float scale);
void akivli_canvas_resize(AkivliCanvas *, uint32_t width, uint32_t height, float scale);
void akivli_canvas_begin(AkivliCanvas *);
void akivli_canvas_box(AkivliCanvas *, uint32_t tag, float x, float y, float w, float h, float radius, const float color[4]);
bool akivli_canvas_present(AkivliCanvas *, uint64_t now_ns, const float background[4]);
void akivli_canvas_close(AkivliCanvas *);
bool akivli_page_new(AkivliCanvas *, uint32_t *page);
void akivli_page_drop(AkivliCanvas *, uint32_t page);
typedef struct {
    uint32_t x, y, w, h, dest_x, dest_y, stride;
} AkivliPixelRegion;
typedef struct {
    uint32_t kind, tag, page, dirty;
    float bounds[4], source[4], radii[4], fill[4], edge[4], border;
} AkivliDrawCommand;
void akivli_page_update_bgra(AkivliCanvas *, uint32_t page, const AkivliPixelRegion *, const uint8_t *source, uint8_t *scratch);
void akivli_page_draw(AkivliCanvas *, uint32_t page, uint32_t tag, float x, float y, float w, float h);
void akivli_commands(AkivliCanvas *, const AkivliDrawCommand *, size_t count);
bool akivli_glyph_page(AkivliCanvas *, bool colored, uint32_t *page);
void akivli_glyph_upload(AkivliCanvas *, uint32_t page, uint32_t width, uint32_t height, uint32_t row, const uint8_t *bytes, size_t length);
bool akivli_canvas_continue(AkivliCanvas *, uint64_t now_ns, const float background[4]);
typedef struct { uintptr_t buffer, offset, queue; } AkivliFrameTransfer;
bool akivli_frame_reserve(AkivliCanvas *, size_t bytes, const uint32_t *pages, size_t count, AkivliFrameTransfer *);
bool akivli_frame_copy(AkivliCanvas *, const AkivliFrameTransfer *, uint32_t page, const AkivliPixelRegion *);
