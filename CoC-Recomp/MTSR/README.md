# MTSR — game integration package

**Porting a game? Read [INTEGRATION.md](INTEGRATION.md) first: it is the contract every port must follow.**

Temporal super resolution for Apple Silicon Macs on macOS 26+ with Metal 4 (needs a device in
`MTLGPUFamilyMetal4`). Intel Macs are not supported.
Built from the GitHub repo github.com/Alyx-ML/MTU (see the commit that last changed this folder). Includes thinHold wire retention,
stillKeep soft rectification on still views, edgeAniso on, autoExposure off.

```
MTSR/
  include/MTSR.h       public API (plain C++23; works from Objective-C++ and metal-cpp)
  lib/libMTSR.a        prebuilt, Apple Silicon (arm64), shaders embedded
  lib/MTSR.metallib    precompiled shaders: ship it in the app's Resources (or beside the
                       executable) and MTSR loads it itself, skipping the shader compile at startup
  src/MTSR.mm/.metal   source, if you prefer to compile it into your project
  build.sh             rebuilds lib/ from src/
  INTEGRATION.md       rules for game ports (jitter, inputs, frame order, sharpening)
```

Do not edit `src/` or `include/` here: they are copies. In the repo, `./package.sh` (at the root)
copies the current sources in and runs `build.sh`.

## 1. Add it to the game

**Prebuilt:** add `include/` to the header search path, link `lib/libMTSR.a` and the
frameworks `Foundation` and `Metal`. Deployment target macOS 26.0.

**From source:** add `src/MTSR.mm` to your target with `-std=c++23 -fobjc-arc` and
`include/` on the header path. `MTSR.metal` must stay next to the `.mm` (it is `#embed`-ed
at compile time); do **not** add the `.metal` to a Metal build phase.

## 2. Create once (and on resolution change)

```cpp
// Render size from the player's quality setting (same ratios as FSR and DLSS):
// NativeAA 1.0x, UltraQuality 1.3x, Quality 1.5x, Balanced 1.7x, Performance 2.0x, UltraPerformance 3.0x
auto [renderW, renderH] = mtsr::renderSize(mtsr::QualityMode::Quality, displayW, displayH);

mtsr::Config cfg;
cfg.maxRenderWidth  = renderW;   cfg.maxRenderHeight = renderH;   // upper bound; memory follows what you submit
cfg.displayWidth    = displayW;  cfg.displayHeight   = displayH;
cfg.reversedZ          = true;   // near plane at depth 1
cfg.depthIsDepthFormat = true;   // Depth32Float; false for an R32Float/R16Float copy
cfg.framesInFlight     = 3;      // >= frames you queue ahead
// cfg.metallibPath = "/path/to/MTSR.metallib";   // optional; empty finds a shipped MTSR.metallib itself

std::string log;
auto made = mtsr::Upscaler::create(device, compiler, cfg, &log);   // device: MTLDevice, compiler: MTL4Compiler
if (!made) { /* made.error(): UnsupportedDevice, InvalidConfig, ShaderCompile, ... ; see log */ }
mtsr::Upscaler tsr = std::move(*made);
```

Objective-C++ passes `id<MTLDevice>` etc. directly; metal-cpp passes `MTL::Device*` etc.

**Lifetime.** Metal 4 command buffers do not keep resources alive, and the destructor frees
MTSR's textures at once. Destroy (or replace) the `Upscaler` only after the GPU has finished every
command buffer it encoded into: wait on your frame fence or shared event first. This includes
recreating it for a new display size; until you do, `encode()` skips frames whose output is smaller
than the configured display size.

**Memory.** The render-resolution buffers are made on the first frame at exactly the size you
render, not at `maxRenderWidth/Height`, so passing the display size as the maximum costs nothing.
A larger render size later (a quality change, dynamic resolution) grows them once and restarts
the history; they never shrink.

**Precompiled shaders.** Ship `lib/MTSR.metallib` in the app's Resources folder (or next to the
executable) and leave `metallibPath` empty: MTSR finds and loads it, skipping the shader compile at
startup. It must come from the same MTSR version; a stale or unreadable copy is logged and ignored,
and the built-in shaders are compiled instead. An explicit `metallibPath` is strict: `create()` fails
with `Error::ShaderCompile` (and a log line) if it is stale. Copy the new metallib whenever you update MTSR.

## 3. Every frame

**Before rendering** — jitter the projection:

```cpp
mtsr::Jitter j   = mtsr::Upscaler::jitter(frameIndex, renderW, displayW);
mtsr::Jitter off = mtsr::Upscaler::projectionOffset(j, renderW, renderH);
// projection = translate(off.x, off.y, 0) * projection     (i.e. clip.xy += off * clip.w)
```

Use the jittered projection for the scene only — not for UI, and not when computing motion
vectors (motion must be **unjittered**).

**After rendering the scene, before post-processing and UI:**

```cpp
mtsr::FrameInputs in;
in.color  = sceneColor;    // scene-linear HDR, render resolution (before tonemap/bloom/UI)
in.depth  = sceneDepth;    // render resolution
in.motion = motionVectors; // RG, render resolution, unjittered
in.output = upscaled;      // display resolution, usage ShaderWrite (e.g. RGBA16Float)
in.renderWidth  = renderW; in.renderHeight = renderH;   // can change per frame (dynamic res)
in.jitterX = j.x;          in.jitterY = j.y;
in.motionScaleX = renderW; in.motionScaleY = renderH;   // if motion is in UV units (see below)
in.cameraNear  = zNear;    in.cameraFar = zFar;          // zFar 0 = infinite far plane
in.preExposure = exposure; // the value your tonemapper multiplies scene colour by
in.sharpness   = 0.5f;     // 0..1
in.reset       = cameraCut;   // true on cuts/teleports/loading: drops history
tsr.encode(commandBuffer, in); // MTL4CommandBuffer; one compute encoder, barriers included
```

Then run tonemap, bloom and UI at display resolution on `upscaled`.

## Conventions that matter (most integration bugs are here)

| Input | Expected |
|---|---|
| Motion | `texel * motionScale` = offset **in render pixels from current position to last frame's position**. UV-delta vectors: scale = (renderW, renderH). Vectors pointing previous→current: negate the scale. Vectors computed with the jittered projections: set `cfg.jitteredMotion = true` and MTSR removes the jitter (otherwise a still image shimmers: −7 dB in our bench). |
| Jitter | Render pixels, x right, y **down**. MetalFX's `jitterOffsetX/Y` is the negation of this. |
| Depth | Reversed-Z by default; set `reversedZ = false` otherwise. |
| Colour | Linear HDR, pre-tonemap. Pass a correct `preExposure`. Brightness is kept exactly up to 60000 after exposure (colour × preExposure); brighter pixels are clipped there. NaN, Inf and negative pixels are treated as black. If your engine has none or it is unreliable, set `cfg.autoExposure = true` (it costs ~1.3 dB on dark scenes when exposure is correct). If your exposure lives on the GPU (eye adaptation), set `cfg.exposureTexture = true` and pass the 1x1 texture as `in.exposure` instead of reading it back: MTSR follows it a few frames late in half-stop steps, which never changes output brightness. |
| Reactive mask | Optional (`cfg.reactiveMask = true`, `in.reactive`): R8/R16, 1 = ignore history. Use it for particles, transparencies and animated textures without motion vectors. |

## Residency and synchronisation

- Your input/output textures must be in one of **your** residency sets and alive until the command
  buffer completes.
- MTSR's own textures are in `tsr.residencySet()`. By default it attaches that set to every
  command buffer; for less overhead add it to your `MTL4CommandQueue` once and set
  `cfg.attachResidencySet = false`.
- `encode()` emits queue barriers around itself. If your frame graph already does, set
  `cfg.queueBarriers = false`. `encodeInto(encoder, in)` appends to an encoder you already have
  open; then barriers and residency are yours.

## Tuning

`cfg.tuning` holds every quality knob, documented in `MTSR.h`. Defaults were tuned on three
synthetic scenes and Bistro; start with them. Worth knowing:
- Per-frame noise (dithered shadows, stochastic effects) can be mistaken for change: raise
  `tuning.phaseTolerance`. The still-or-changed answer is worked out per 4x4 block of render
  pixels and blended smoothly between neighbouring blocks, so content right on the tolerance
  (slowly drifting clouds, haze) fades between the two looks instead of forming squares.
- Sharpening is AMD's RCAS limiter (no halos at any strength) with these defaults:
  - blur-matched: each pixel is sharpened in proportion to the blur its reconstruction left
    (fresh and moving pixels more, most at high upscale factors); still areas get 0.6 of the
    maximum at `sharpness` 0.5 and 2x before the growth below (`tuning.sharpenStill = 1.2`);
  - still strength grows past 1.5x, because the game picks texture mip levels for the coarser
    render pixel: 1.33x at 2x (Performance), 2x at 3x, unchanged at Quality and above
    (`tuning.sharpenStillGrowth = 1`; 0 turns it off);
  - brightness only, applied as a ratio, so hue and saturation are kept exactly and saturated or
    bright surfaces get their full strength (`tuning.sharpenLuma = 0` sharpens each channel);
  - a 0.99 ceiling, so a highlight can never be pushed into a blinding pixel;
  - noise guard on (`tuning.sharpenNoise = 0.5`, as RCAS's denoise): lone outlier pixels are
    sharpened less, so grain and rocky textures do not turn gritty. 0 turns it off.
  `tuning.sharpenBlur = 0` gives the same strength everywhere.
- Object outlines are smoothed: where a pixel sits on one clear, contrasted edge of an object
  (a depth step: an outline, a wire, a railing), it is averaged with the image along the edge,
  never across it, with nearer pixels counting most. The average reaches half a stair each way (1 to 4 pixels, up to 8 on long, shallow, clear outlines such as roof lines and wires), so long, shallow
  stair steps become even slopes, and dotted wires and twigs join into lines; it stops at
  corners. Painted lines (seams, rims, text) get a gentle share of it: one thinner than a
  render pixel comes out dotted at Performance mode, and this joins the dots (reaching 2 pixels
  each way, enough for dots one render pixel apart) without softening the line across. On every clear edge or line, sharpening works across it only, so it stays
  crisp without its steps or dots being picked out. Strength grows with the upscale
  factor: half at 1x, three quarters at 1.5x, full from 2x (`tuning.edgeSmooth = 0.6`,
  `tuning.edgeSmoothNative = 0.5`, `tuning.sharpenEdge = 1`, `tuning.edgeSmoothTexture = 0.35`
  for painted lines). It runs in the sharpen pass, which also runs for it with `cfg.sharpen` off
  (no sharpening then; about 0.15 ms at 720p, no extra memory).
- Object outlines are rebuilt where the stair steps start, in the main pass. Each frame's
  samples of an edge are each wholly on one side, which shows the render grid's steps whenever
  history is short (motion, newly revealed pixels). On an outline between two colours, the frame's
  value is rebuilt from a straight edge through the four samples around the pixel, each side's
  colour weighted by how much of the pixel lies on it. And the history check there always allows
  both sides' colours, so a smooth edge built up over many frames is not stepped again each
  frame. Works without sharpening (`tuning.edgeCoverage = 1`, `tuning.edgeHistory = 1`; 0 turns
  each off). While a pixel's history is short (always in motion, and on newly revealed pixels)
  the same rebuild also runs on every other clear edge between two colours: creases where two
  faces of an object meet, hard painted edges. It fades out as history builds, so a settled
  still image is left as it was (`tuning.edgeFresh = 1`; 0 = object outlines only).
- Still views keep detail the frame's samples missed (wires, railings) instead of clipping it
  away, but only where there is such detail and only for near misses, so faint smoke drifting
  over a flat sky does not leave squares of stale smoke (`tuning.stillKeep = 1`).
- Ghosts are dropped quickly: a history far outside what this frame shows here (more than twice
  the clip range away and more than 2% of brightness off) is something that left without motion
  vectors, such as smoke, a muzzle flash or a moving shadow. Instead of being clipped and kept
  at half its weight, it is replaced by this frame's samples at once, so it does not smear for
  several frames. Proven-still pixels keep their protection (`tuning.ghostReject = 1`; 0 turns
  it off).
- Performance mode only (2x upscale and up; Balanced, Quality and native are unchanged):
  - Thin wires in motion: beside thin geometry (wires, cables, railings) ghost dropping and the
    straight-edge rebuild are switched off, so a wire thinner than a render pixel is not broken
    into dots (`tuning.thinEdgeGuard = 1`; 0 = as before).
  - Fewer white rings: a quarter of a sharpened pixel's excess over the brightest of itself and
    its four neighbours is removed, so sky beside a dark dot or wire is pushed less bright. The
    dark side of an edge is sharpened as before (`tuning.sharpenRingLimit = 0.25`; 0 = as before).
    The full limit (1) removed the bright half of every sharpened edge and softened the image.
- Reactive mask and still views: the mask no longer shortens the history of a proven-still pixel,
  so a light glow or glass that sits still under a still camera builds a smooth image instead of
  showing the render grid as a fine pattern. Effects that animate in place, and everything while
  the camera moves, keep the mask in full (`tuning.reactiveAtRest = 0`; 1 = as before).
- NativeAA sharpening: at 1x MTSR now applies half of `sharpness` instead of a fifth
  (`tuning.nativeSharpenAA = 0.5`). It fades back to the old ramp by 1.3x, so every upscaling
  mode is unchanged. At 0.2, NativeAA came out softer than MetalFX's native mode in Bloodlines.
- Sharper NativeAA: at native, `Upscaler::jitter()` now uses a half-pixel pattern (±0.25) instead of a
  whole-pixel one (±0.5), as MetalFX and FSR do at 1x. A whole pixel's pattern settled to an image averaged
  over a full pixel, visibly softer. Upscaling modes are unchanged. Ports that use their own
  jitter should match it (see INTEGRATION.md).
- Less memory, same image: the change-test store is one texture instead of one padded layer per
  jitter phase (1056 KB to 512 KB at 720p from 360p; about 24.3 MB to 23.8 MB in all).
- Motion keeps more detail: history is re-fetched each frame with a sharper cubic held within the
  four texels around the fetch point (no ringing), so a moving surface loses less per frame and
  can carry a little more history (`tuning.historySharpness = 0.75`, `tuning.motionAccum = 2`;
  0.6 and 1.5 give the previous behaviour).
- Still scenes keep finer real detail: once a pixel is proven still (a full jitter cycle on an
  exact history), its samples are gathered from the output pixel itself instead of a footprint
  that widens with the upscale factor (`tuning.stillFootprint = 0.5`). It fades in as the camera
  settles and skips thin geometry (wires, fences), so it adds little shimmer. 0 turns it off.
- Thin geometry holds together in motion: beside wires, railings and cables that this frame's
  samples missed, history is kept as long as on a still view instead of ~2 frames, so they do not
  break into dashes while the camera turns. Where the frame shows the edge itself (the wire moved),
  the normal motion limit applies, so it does not trail (`tuning.thinMotion = 1`; 0 turns it off).
- `tsr.memoryFootprint()` reports the GPU memory held.

## Known limits

- Wires and cables thinner than a render pixel could break into dots while the camera panned,
  most at 3x; `tuning.thinMotion` (v10) addresses this and has not yet been checked in a game.
- Edge smoothing as of v14 and painted-line smoothing (v17) were checked in a game; outline
  rebuilding (v15), the rebuild on all edges in motion and ghost dropping (v19) have not yet been
  checked on their own.
- Not yet verified in a shipped game, only in the benchmark scenes.
