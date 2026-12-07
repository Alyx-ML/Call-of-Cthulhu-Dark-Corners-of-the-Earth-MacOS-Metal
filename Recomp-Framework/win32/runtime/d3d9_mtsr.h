// MTSR temporal super resolution (MTSR_DIR, the MTSR package of the game project) for the Anti-Aliasing settings
// MTSR Native, Quality, Balanced and Performance (rt_enh.h aa). d3d9_enhance.m calls it.
//
// MTSR records into Metal 4 command buffers; the renderer records into Metal 3 command buffers. d3d9_mtsr_encode puts
// the MTSR passes between the Metal 3 work that cb has so far and the work that comes after, with one shared event:
// cb signals value n, a Metal 4 command queue waits for n, runs MTSR and signals n + 1, and cb waits for n + 1 before
// its next command. The CPU does not wait in the frame. It waits only before it reuses the command allocator of the
// frame three frames back, and before it replaces or releases the upscaler (a new output size, another setting).
//
// The rules of the MTSR package (MTSR_DIR/INTEGRATION.md) apply to the caller: the scene size comes from
// d3d9_mtsr_render_size, the sub-pixel offset from d3d9_mtsr_jitter, and the texture mip bias of the scene draws is
// log2(render width / display width).
#pragma once
#ifdef __OBJC__
#import <Metal/Metal.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// The MTSR sub-pixel offset of frame `frame` in render pixels (x right, y down: pixel (i, j) is shaded at its center
// + (x, y)), for the render width rw and the display width dw.
void d3d9_mtsr_jitter(uint32_t frame, uint32_t rw, uint32_t dw, float *x, float *y);
// The MTSR render size (rw x rh) for the display size dw x dh and the anti-aliasing mode (rt_enh.h RT_ENH_AA_MODE:
// 1 native, 2 Quality, 3 Balanced, 4 Performance), from mtsr::renderSize.
void d3d9_mtsr_render_size(int mode, uint32_t dw, uint32_t dh, uint32_t *rw, uint32_t *rh);
// Releases the upscaler and its GPU memory (another Anti-Aliasing setting is in use). It waits until the GPU
// completed the MTSR frames. The next d3d9_mtsr_encode makes the upscaler again.
void d3d9_mtsr_release(void);
// MTSR of color (render size) into out (display size, usage ShaderWrite), between the Metal 3 work of cb before and
// after this call. depth: R32Float, the depth of the scene in 0..1 (near at 0); motion: RG16Float, the movement in
// render pixels (y down) from each pixel to its position in the last frame, without the sub-pixel offsets. jx, jy: the
// offset of d3d9_mtsr_jitter of this frame. zn, zf: the near and far planes of the camera (zf 0: infinite).
// reset: the history starts again. Errors stop the program with a message (rt_fatal).
void d3d9_mtsr_encode(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> color, id<MTLTexture> depth,
                      id<MTLTexture> motion, id<MTLTexture> out, float jx, float jy, float zn, float zf, int reset);
#ifdef __cplusplus
}
#endif
#endif
