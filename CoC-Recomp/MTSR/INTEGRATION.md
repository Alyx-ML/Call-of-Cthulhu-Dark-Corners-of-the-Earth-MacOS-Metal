# MTSR — rules for game ports

Read this before hooking MTSR into a game. `README.md` explains the API. This file is the
contract: what every port must pass, in what order, and what it must **not** do on its own.
A port that follows it gets the image MTSR was tuned for. A port that improvises (its own jitter,
its own sharpening, effects in the wrong place) gets a softer or noisier image, and that
then looks like an MTSR problem.

If something here does not fit your engine, don't work around it in the port. Ask the MTSR
owner for a change to MTSR itself.

## 1. Never change MTSR inside the port

- Copy the whole `Builds/MTSR` package as it is. Don't edit `include/`, `src/` or `lib/`.
- Ship the `lib/MTSR.metallib` from the same package. A metallib from another version is
  refused, and the shaders are compiled at startup instead.
- Leave `cfg.tuning` at its defaults. Per-game tuning splits MTSR into versions nobody has
  tested. If a game needs a different value, ask for it to become a supported setting.
  The one exception: `sharpenStillGrowth = 0` once the port applies the mip bias (section 4).
- Metal 4 only: `MTL4CommandBuffer`, `MTL4Compiler`, `MTLGPUFamilyMetal4`. There is no Metal 3 path.

## 2. Render size and quality modes

- Get the render size from `mtsr::renderSize(mode, displayW, displayH)`. The modes are NativeAA
  1.0x, UltraQuality 1.3x, Quality 1.5x, Balanced 1.7x, Performance 2.0x and UltraPerformance 3.0x.
- NativeAA is the DLAA-style mode: render at display size, and MTSR only anti-aliases.
- `in.renderWidth/Height` must be the size you actually rendered this frame.

## 3. Jitter: use MTSR's, unchanged

```cpp
mtsr::Jitter j   = mtsr::Upscaler::jitter(frameIndex, renderW, displayW);
mtsr::Jitter off = mtsr::Upscaler::projectionOffset(j, renderW, renderH);
// scene projection: clip.xy += off * clip.w
in.jitterX = j.x;  in.jitterY = j.y;   // the same j, not negated
```

- Don't write your own Halton sequence, span, scale or phase count. `jitter()` already picks
  the sequence length for each upscale factor (8 phases at native, 32 at 2x, 72 at 3x).
- Its size is set for you too: a half-pixel pattern (±0.25) at NativeAA (as MetalFX and FSR use at 1x,
  so native stays sharp), a whole-pixel pattern (±0.5) in every upscaling mode. Don't scale it.
- Jitter only the scene projection: not the UI, and not the matrices used for motion vectors.
- Pass the jitter of the frame being upscaled, the one whose projection drew this colour and depth.
- Units are render pixels, x right, y down. MetalFX's `jitterOffsetX/Y` is the negation.
  If the port shares one jitter between upscalers, convert it for MetalFX, not for MTSR.

## 4. Texture mip bias

The game picks texture mip levels for the render pixel, which is coarser than the output pixel,
so every texture arrives blurred by the upscale factor. MTSR cannot bring back detail the game
never sampled. Bias the scene's texture sampling so it picks mips for the output size instead:

```cpp
float mipBias = std::log2(float(renderW) / float(displayW));  // 0 at NativeAA, -1 at 2x, -1.58 at 3x
samplerDesc.lodBias = mipBias;                                 // MTLSamplerDescriptor (macOS 26)
// or in the shader: tex.sample(s, uv, bias(mipBias)); D3D ports: MipLODBias
```

- Only the scene's material textures (albedo, normal, roughness, detail maps). Not the UI,
  post-processing, shadow maps, lookup tables, or render targets read back in screen space.
- Don't add an extra -1 on top, as some other upscalers suggest: it makes fine textures shimmer
  in motion, where MTSR keeps only a short history.
- Rebuild the samplers when the render size changes (mode switch, resize).
- With the bias in place, set `cfg.tuning.sharpenStillGrowth = 0`, the one tuning exception to
  section 1. That setting sharpens settled pixels harder to make up for the missing bias, and
  with both the result turns gritty.
- Check one shot with the camera moving as well as a still one: fine, high-contrast textures
  (grates, chain-link, corrugated metal) must not shimmer.

## 5. Inputs

| Input | Must be |
|---|---|
| Colour | The scene **before** tonemapping, at render size. Preferably linear HDR. Pass the exposure your tonemapper multiplies by as `in.preExposure`. If the engine's exposure lives on the GPU, use `cfg.exposureTexture`. |
| Depth | Same frame and jitter as the colour. Set `cfg.reversedZ` (true if the near plane is at depth 1) and `cfg.depthIsDepthFormat` (Depth32Float, or an R32F/R16F copy) to match. Pass real `cameraNear`; `cameraFar = 0` means infinite. |
| Motion | **Unjittered**, in render pixels after `motionScale`, pointing from where a surface is **now** to where it **was** last frame. UV deltas: scale = (renderW, renderH); vectors pointing the other way: negate the scale. If the engine only has jittered vectors, set `cfg.jitteredMotion = true` instead of fixing them by hand. Moving and skinned objects need their own motion, not just the camera's. |
| Reactive mask | Optional (`cfg.reactiveMask`). Only blended, see-through effects with no motion vectors (smoke, sparks, glows, glass): 1 = don't trust history there. Never mark opaque geometry or the whole screen. |
| Output | Display size, `ShaderWrite` usage (RGBA16Float works). |

## 6. Where MTSR goes in the frame

1. Scene, lighting, shadows, ambient occlusion, reflections, fog, transparencies.
2. **MTSR** (`encode()` or `encodeInto()`).
3. At display size, on MTSR's output: tonemap, bloom, lens glare, depth of field, motion blur,
   film grain, vignette, chromatic aberration, UI.

Effects that are meant to be smoothed over time (dithered shadows, noisy reflections) go
before MTSR. Lens and camera effects go after it. If the engine bakes some of them in before
the upscaler and moving them is impossible, write that down in the port's notes so image
comparisons are read correctly.

## 7. Sharpening: one control, owned by MTSR

- Pass the player's sharpness as `in.sharpness` (0..1, default 0.5). MTSR scales it per mode
  itself: half of it at NativeAA, 44% at UltraQuality (1.3x), rising to all of it from 2x.
- Don't add sharpening after MTSR (CAS, RCAS, unsharp mask). MTSR's limiter is tuned on its
  own output, and a second pass doubles it. If the port has a sharpening pass for other
  upscalers, skip it when MTSR is active.
- Don't raise `in.sharpness` or the tuning to win a comparison. It oversharpens every other game.

## 8. History resets

Set `in.reset = true` on camera cuts, teleports, loading screens, menus that freeze the scene,
and the first frame after any change to render size or display size. Don't set it every frame,
or on ordinary fast camera turns.

## 9. Frames, lifetime and residency

- `cfg.framesInFlight` must be at least the number of frames you queue ahead.
- Destroy or recreate the `Upscaler` only after the GPU has finished every command buffer it
  encoded into. Recreate it when the display size changes.
- Input and output textures belong to your residency set and must stay alive until the command
  buffer completes. MTSR's own textures are in `tsr.residencySet()`.
- Encode MTSR on the same `MTL4CommandQueue` as the scene. Don't give it its own queue unless the
  engine leaves no other choice; then synchronise with an `MTLEvent`.

## 10. Fair comparisons with MetalFX and FSR

When the port also offers other upscalers, give them all the same conditions:
- the same render size, the same colour, depth and motion, and the same effects before the upscaler;
- each upscaler's own jitter helper and default jitter, with no extra per-upscaler scaling;
- the same texture mip bias (section 4) while any upscaler is active;
- no sharpening that only some of them get, or the same amount for all.

Note any difference that remains in the port's notes.

## 11. Checklist before you report a quality problem

- [ ] Package copied unchanged, metallib from the same version, `tuning` at defaults
      (except `sharpenStillGrowth = 0` with the mip bias).
- [ ] Scene textures sampled with mip bias `log2(renderW / displayW)`; UI and post-processing without.
- [ ] Render size from `mtsr::renderSize`, and the real size passed each frame.
- [ ] Jitter from `Upscaler::jitter()` and `projectionOffset()`, the same `j` passed to MTSR.
- [ ] Motion unjittered, current to previous, in render pixels; moving objects included.
- [ ] Depth flags and near/far match the engine.
- [ ] Colour is before tonemap; `preExposure` is the tonemapper's exposure.
- [ ] Bloom, glare, depth of field, motion blur, grain and UI are after MTSR.
- [ ] Only MTSR's sharpening; no extra pass after it.
- [ ] Reactive mask only on blended effects.
- [ ] `reset` on cuts and loads only.
- [ ] A still camera settles to a clean image within one jitter cycle (at 60 fps: about 0.15 s at
      native, 0.5 s at 2x, 1.2 s at 3x). If it doesn't, check the jitter and motion first.
