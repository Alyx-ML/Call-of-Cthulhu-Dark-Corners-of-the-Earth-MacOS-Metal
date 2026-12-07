// MTSR.metal — temporal super resolution kernels (Metal Shading Language 4).
//
// Two mandatory compute passes and one optional pass:
//
//   tsr_analyze  @ render res   depth/motion dilation, disocclusion, temporally filtered
//                                colour moments (the clip box), all in one kernel.
//   tsr_resolve  @ display res  jitter-aware upsample + history reprojection + variance clip
//                                + normalised accumulation. 12 texture fetches per pixel.
//   tsr_sharpen  @ display res  optional contrast-limited sharpen, 5 fetches per pixel.
//
// Conventions (all shared with MTSR.h):
//   * Jitter j (render px): pixel (i,j) of the colour input was shaded at centre + j.
//   * Motion m (UV after scaling): the surface at scene position p was at p + m last frame.
//     Motion is NOT jittered.
//   * Render-resolution textures are addressed in *pixel* coordinates (coord::pixel samplers)
//     so dynamic resolution needs no UV rescaling: only the content size changes.
//   * Colour maths runs in `half` (Apple GPUs execute 16-bit float ops in narrower registers);
//     positions and depth stay `float`.

#include <metal_stdlib>
using namespace metal;

// Mirrored byte-for-byte by mtsr::detail::Constants in MTSR.mm (static_assert'ed there).
struct TSRConstants
{
    float2 renderSize;      // current render content size (px)
    float2 invRenderSize;
    float2 prevRenderSize;  // previous frame's render content size (dynamic resolution)
    float2 displaySize;
    float2 invDisplaySize;
    float2 upscale;         // displaySize / renderSize
    float2 jitter;          // render px
    float2 prevJitter;      // render px (previous frame's lattice)
    float2 motionScale;     // motion texel * motionScale = UV offset towards previous frame
    float2 depthLinear;     // 1 / viewZ = depth * x + y

    float  exposure;        // pre-exposure applied before the reversible tonemap
    float  invExposure;
    float  exposureRatio;   // exposure / previous exposure
    float  depthTolerance;  // relative view-depth separation that counts as an occluder

    float  maxAccum;        // cap on accumulated sample weight N
    float  invMaxAccum;
    float  boxGamma;        // clip box half-extent in standard deviations
    float  momentBlend;     // weight of this frame's moments in the temporal moment filter

    float  varianceHold;    // per-frame decay of the held clip-box variance
    float  reactiveScale;
    float  sharpness;       // 0..1
    float  historyValid;    // 0 on reset, else 1

    float  kernelSharp;     // 1/(2 sigma^2), sigma in output px, converged history
    float  kernelSoft;      // 1/(2 sigma^2), no history
    float  clipDistrust;    // how strongly a clipped history loses accumulated weight
    float  motionAccum;     // cap on N when the history fetch lands half-way between texels

    float  kernelRamp;      // 1 / (accumulated weight at which the kernel is fully sharp)
    float  divergenceFloor; // minimum history trust where dilated and own motion disagree
    float  invChangeTolerance; // 1 / (mean shift^2 over neighbourhood variance that halves trust)
    float  invStretchTolerance; // 1 / (reprojection stretch, output px per render px, still trusted)
    float  invParallaxTolerance; // 1 / (relative motion, render px, at which disocclusion is fully strict)
    float  historySharpness;     // Keys cubic parameter for the history fetch (0.5 = Catmull-Rom)
    float  kernelBox;            // half-width (output px) of the converged reconstruction footprint
    float  accumFalloff;         // exponent of the fetch-offset -> history-cap curve
    float  rangeSlack;           // history may leave this frame's 2x2 sample range by this many local sigmas (< 0: off)
    float  rangeHold;            // ... plus this share of the remembered box extent, where nothing nearer has left
    float  stillAccum;           // weight cap where the history fetch is texel-exact (nothing moves)
    float  invStillAccum;
    float  stillWiden;           // clip-box widening on settled still pixels
    float  moveHold;            // share of rangeHold kept where the history fetch is not texel-exact
    float  phaseSlot;           // slice of tPhase that this frame's jitter offset owns
    float  phaseMatch;          // 1: that slice holds a frame taken with this same jitter, at most one cycle ago
    float  phaseTolerance;      // block-signature difference that counts as a content change (0: off)
    float  unsettledAccum;      // weight cap where content changed without motion vectors
    float  phaseLive;           // 1: same-jitter frames are being found, so the change test can prove blocks static
    float  moveBlend;           // momentBlend where the pixel is not at rest and proven static
    float  moveVarHold;         // varianceHold there
    float  missedRatio;         // remembered range is kept in motion where sigma now < remembered sigma / this (0: everywhere)
    float  lightTolerance;      // per-frame lighting gain below this is left to ordinary accumulation (0: off)
    float  lightSlack;          // ... plus this many times the part of the change that is not a uniform gain
    float  edgeAniso;           // how far the reconstruction kernel narrows across / widens along local edges (0: round)
    float  edgeFloor;           // squared luma gradient below which an edge's orientation is not trusted
    float  thinHold;            // share of the remembered range kept in motion beside recently seen depth edges (0: off)
    float  stillKeep;           // share of unclipped history kept on proven-static, settled pixels (0: off)
    float  sharpenMoving;       // sharpening gain on pixels with little history
    float  sharpenStill;        // sharpening gain on settled pixels (maxAccum or more)
    float  sharpenNoise;        // how much a lone outlier pixel backs sharpening off (0: off)
    float  sharpenLuma;         // 1: sharpen brightness only
    float2 motionFix;           // added to every raw motion texel: removes the jitter from jittered vectors
    float  sharpenBlur;         // how far sharpening strength follows the pixel's reconstruction blur (0..1)
    float  kernelBoxStill;      // converged box half-width (output px) on proven-still pixels; 0 = off
    float  thinMotion;          // share of maxAccum a missed thin feature keeps in motion (0: motion cap)
    float  edgeSmooth;          // share of a 3-tap average along a clear edge (0: off)
    float  sharpenEdge;         // on clear edges, sharpen across the edge only (0: normal ring)
    float  edgeSmoothTexture;   // share of edge smoothing / edge sharpening off object outlines
    float  edgeCoverage;        // on object outlines, share of this frame's value rebuilt from a straight edge
    float  edgeHistory;         // on object outlines, share by which the clip box always spans both sides
    float  edgeFresh;           // straight-edge rebuild on any clear two-tone edge while history is short
    float  ghostReject;         // history this far outside the clip box is dropped, not just clipped
    float  thinGuard;           // beside thin geometry: share of ghostReject and the edge rebuild switched off (0 below 2x)
    float  ringLimit;           // share of a sharpened pixel's excess over its brightest neighbour removed (0 below 2x)
    float  reactiveRest;        // share of the reactive mask that still applies on proven-still pixels
    float  phaseSlices;         // jitter-phase slices in tPhase; the counter slice follows them
    float2 phaseBlock;          // one slice's size in blocks (where the next slice starts)
    float  phaseCols;           // slices per row of tPhase
    float  outputMax;           // largest value the output texture's format holds
    float  phaseDist;           // render px between this frame's jitter and the compared slice's (v41)
    float  phaseRead;           // the slice compared with (v41; phaseSlot is the one written)
    // First texel in tPhase of the counter slice, the compared slice and the written slice (v45:
    // worked out once by the host; each pixel used to divide and take a remainder for them).
    float2 phaseOrgCount;
    float2 phaseOrgRead;
    float2 phaseOrgWrite;
};

// tPhase holds its slices side by side in one 2D texture, phaseCols to a row: as separate array
// layers each slice was padded to a power of two, twice the memory at 360p (v26). Same texels.
// Slice s starts at texel ((s % phaseCols) * phaseBlock.x, (s / phaseCols) * phaseBlock.y): the
// host passes that origin for the three slices a frame touches (phaseOrg*).

constant bool kDepthIsDepthFormat  [[function_constant(0)]];
constant bool kDepthIsColorFormat  [[function_constant(1)]];
constant bool kHasReactive         [[function_constant(2)]];
constant bool kReversedZ           [[function_constant(3)]];
constant bool kResolveWritesOutput [[function_constant(4)]];
constant bool kAutoExposure        [[function_constant(5)]];
constant bool kJitteredMotion      [[function_constant(6)]];
constant bool kExposureTexture     [[function_constant(7)]];
// Pass 3 with sharpening off (v30): the resolve already wrote the output, so pass 3 only rewrites
// the pixels that edge smoothing changes.
constant bool kSmoothOnly          [[function_constant(8)]];
// Motion texture at display resolution: read the texel under each render pixel's centre.
constant bool kMotionDisplayRes    [[function_constant(9)]];
// Pass 3's threadgroup size, known when its pipeline is built (v45): the host dispatches exactly
// this, and the shared tile's layout becomes constant arithmetic.
constant uint kSharpenTGW          [[function_constant(10)]];
constant uint kSharpenTGH          [[function_constant(11)]];
// Tuning gates (v45). Each is a setting that is fixed for an Upscaler's lifetime and only switches
// a block on or off; as constants the off side is not compiled at all and the on side has no test.
// The host sets each from the same value it puts in TSRConstants every frame.
constant bool kPhaseOn             [[function_constant(12)]];   // phaseTolerance > 0
constant bool kLightOn             [[function_constant(13)]];   // lightTolerance > 0
constant bool kBoxOn               [[function_constant(14)]];   // kernelBox > 0
constant bool kBoxStillOn          [[function_constant(15)]];   // kernelBoxStill > 0
constant bool kAnisoOn             [[function_constant(16)]];   // edgeAniso > 0
constant bool kEdgeFreshOn         [[function_constant(17)]];   // edgeFresh > 0
constant bool kThinAlways          [[function_constant(18)]];   // thinHold, thinMotion, kernelBoxStill or stillKeep > 0
constant bool kEdgeDirAlways       [[function_constant(19)]];   // edgeAniso, edgeCoverage, edgeHistory or sharpenEdge > 0
constant bool kSharpenLumaOn       [[function_constant(20)]];   // sharpenLuma > 0
// rangeSlack, edgeCoverage, edgeHistory, sharpenEdge and sharpenNoise stay run-time tests: as
// constants the arithmetic around them compiles to different last bits (output hashes changed).
// invStretchTolerance and reactiveRest stay too:
// the bench has no scene that exercises them, so nothing could show their bits unchanged.
constant bool kExposureReadback    = kAutoExposure || kExposureTexture;

// constexpr samplers: no sampler objects, no sampler bindings, no argument-table slots.
constexpr sampler sPxLinear (coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler sPxNearest(coord::pixel, address::clamp_to_edge, filter::nearest);

// ---------------------------------------------------------------------------------------------
// Colour helpers
// ---------------------------------------------------------------------------------------------

static inline half max3(half3 v) { return max(v.x, max(v.y, v.z)); }

// Reversible tonemap (max-channel Reinhard). Bounds HDR to [0,1) so one firefly cannot own a
// clip box or an accumulation, and is exactly invertible for the final write.
// (The tonemap itself runs in float: see the float colour path below.)
static inline half3 yCoCgToRgb(half3 y)
{
    return half3(y.x + y.y - y.z, y.x + y.z, y.x - y.y - y.z);
}

// Scene-linear HDR -> tonemapped YCoCg, the space every statistic and blend lives in.
// NaN tests by bit pattern. The library is built with fast math, which lets the compiler assume
// no NaN exists and fold isnan() (and NaN-aware min/max/clamp) away; the exponent/mantissa test
// on the raw bits cannot be folded. Renderers do emit the odd NaN pixel (a 0/0 in a BRDF, a
// degenerate normal), and a NaN that reaches the history would stay there until the next reset.
static inline bool  isNaNBits(float v)  { return (as_type<uint>(v) & 0x7FFFFFFFu) > 0x7F800000u; }

static inline bool4 isNaNBits(float4 v) { return (as_type<uint4>(v) & uint4(0x7FFFFFFFu)) > uint4(0x7F800000u); }
static inline bool3 isNaNBits(float3 v) { return (as_type<uint3>(v) & uint3(0x7FFFFFFFu)) > uint3(0x7F800000u); }
// NaN or +-Inf. Depth and motion have no meaningful infinite value: an infinite motion vector
// would turn into NaN a few steps later (Inf - Inf, fract(Inf)).
static inline bool  isNonFiniteBits(float v)  { return (as_type<uint>(v) & 0x7FFFFFFFu) >= 0x7F800000u; }
static inline bool2 isNonFiniteBits(float2 v) { return (as_type<uint2>(v) & uint2(0x7FFFFFFFu)) >= uint2(0x7F800000u); }

// ---- float colour path ---------------------------------------------------------------------
// The values that are accumulated (this frame's samples, the history, the output) go through
// float. After the tonemap, half has a step of 1/2048 just below white, so in half 1000 and 2000
// times display white are the same number, and the inverse multiplies that step back up: a flat
// 100 came out up to 27% too bright, 1000 up to 2x, everything above ~2048 clipped. The clip-box
// statistics stay half: they only bound the history, with slack far wider than that step.
constant float kMaxExposed = 60000.0f;          // brightest exposed colour kept: fits half storage
static inline float  max3(float3 v)               { return max(v.x, max(v.y, v.z)); }
// One scalar reciprocal, then multiplies: written as a float3 / float division these compile to
// three float divides, which cost ~0.1 ms at 4K (they run ~13 times per output pixel).
static inline float3 tonemapF(float3 c)           { return c * (1.0f / (1.0f + max3(c))); }
static inline float3 tonemapInverseF(float3 t)    { return t * (1.0f / max(1.0f - max3(t), 1.0f / (1.0f + kMaxExposed))); }
static inline float3 rgbToYCoCgF(float3 c)
{
    return float3( 0.25f * c.r + 0.5f * c.g + 0.25f * c.b,
                   0.5f  * c.r              - 0.5f  * c.b,
                  -0.25f * c.r + 0.5f * c.g - 0.25f * c.b);
}
static inline float3 yCoCgToRgbF(float3 y) { return float3(y.x + y.y - y.z, y.x + y.z, y.x - y.y - y.z); }

// Scene-linear HDR -> exposed linear. In float, because a physically based engine's exposure
// (1e-5 in sunlight) is below half's normal range, and the product is clamped, not the raw
// value, so the exposure decides what counts as bright.
// The input is read as float, not half (v29): a 32-bit float colour texture in physical units
// holds values above half's 65504 (sunlight at 100000 with an exposure of 1e-5), and read as half
// they were infinite before the exposure could scale them. A half texture reads the same as before.
static inline float3 exposeColor(float3 c, float exposure)
{
    const float3 e = select(c, float3(0.0f), isNaNBits(c));           // NaN -> black
    return min(max(e, 0.0f) * exposure, kMaxExposed);                  // +inf -> the brightest kept
}
// Exposed linear -> tonemapped YCoCg, the space every statistic and blend lives in.
static inline float3 encodeColorF(float3 c, float exposure) { return rgbToYCoCgF(tonemapF(exposeColor(c, exposure))); }
static inline half3  encodeColor(float3 c, float exposure)  { return half3(encodeColorF(c, exposure)); }
// Final write: undo the tonemap and the exposure in float, and stay finite in the target
// (outputMax: 65504 for a half target, no limit for a 32-bit float one; v29). For a half target
// the value is rounded to half here, as it always was: left to the texture write, the rounding
// is the GPU's own and the last digit of the output differs.
static inline float4 outputColor(float3 t, float invExposure, float outputMax)
{
    float3 c = min(tonemapInverseF(t) * invExposure, outputMax);
    if (outputMax <= 65504.0f) c = float3(half3(c));
    return float4(c, 1.0f);
}

// Render-resolution statistics are stored in 10-bit unorm (half the bytes of half-float, and
// they cannot hold a NaN): the mean with its two signed chroma channels biased so that grey is
// exact, sigma (at most 0.5 in tonemapped space) doubled to use the whole range.
constant half kChromaBias = 512.0h / 1023.0h;
static inline half3 packMean(half3 m)    { return half3(m.x, m.y + kChromaBias, m.z + kChromaBias); }
static inline half3 unpackMean(half3 t)  { return half3(t.x, t.y - kChromaBias, t.z - kChromaBias); }
// Rounded down, so a sigma that is decaying can always take its next step.
static inline half3 packSigma(half3 s)   { return saturate(2.0h * s - (0.5h / 1023.0h)); }
static inline half3 unpackSigma(half3 t) { return 0.5h * t; }

static inline float linearViewZ(float d, float2 k)
{
    return min(1.0f / max(d * k.x + k.y, 1.0e-6f), 60000.0f);   // 60000 fits in half
}

// ---------------------------------------------------------------------------------------------
// Pass 1 — analysis at render resolution.
//
// FSR 3.1 spreads this work over PrepareInputs, two SPD pyramids, ShadingChange,
// PrepareReactivity and LumaInstability (six passes, a scattered atomic depth write, 22 internal
// textures). Here it is one kernel, gather-based, with no atomics and no pyramids:
//
//   * Depth dilation uses 4 gathers (16 texels in 4 fetches) instead of 9 loads.
//   * Disocclusion is a *backward* test against last frame's linear depth (1 gather)
//     rather than a forward scatter with InterlockedMin, which serialises on Apple GPUs.
//   * The clip box is a pair of YCoCg moments that are themselves temporally filtered on the
//     jittered render lattice. Mean shift between frames is folded into the variance, so a
//     neighbourhood that flickers under jitter (thin features, sub-pixel detail) automatically
//     widens its own box. That one term replaces FSR's lock + luma-instability + shading-change
//     machinery.
// ---------------------------------------------------------------------------------------------

#define MTSR_TG   8                    // tsr_analyze threadgroup side; the host dispatches exactly this
#define MTSR_TILE (MTSR_TG + 2)              // tile plus a one-texel border
#define MTSR_BLK  4                            // side of a change-test block; divides MTSR_TG
// Dot patterns (v34): a block whose neighbouring pixels differ about as much as any two in it.
constexpr constant float kDotLo = 0.4f, kDotHi = 0.8f;  // neighbour-difference ratio: edge below, dots above
constexpr constant float kDotNoise = 2.0f;              // change-test allowance, in block spreads / sqrt(16)
constexpr constant float kDotWiden = 0.6f;              // extra clip-box variance share on dot patterns

// A change-test block's state from its counter (see the change test in tsr_analyze; S = slices,
// T = S + 1 the settled value): 1 changed (above T, by how much), 0.5 not proven, 0 proven static.
// Proven needs the test live (a repeating jitter): without one nothing is ever proven (v43; it used
// to count as proven, so whatever moved without motion vectors kept its old colours).
static inline half blockFlag(float cnt, float S, float phaseLive)
{
    const float T = S + 1.0f;
    return cnt > T ? half(0.5f + 0.5f * (cnt - T) / S) : ((cnt < T || phaseLive < 0.5f) ? 0.5h : 0.0h);
}

kernel void tsr_analyze(
    texture2d<float, access::read>   tColor     [[texture(0)]],
    depth2d<float,   access::sample> tDepthZ    [[texture(1), function_constant(kDepthIsDepthFormat)]],
    texture2d<float, access::sample> tDepthF    [[texture(2), function_constant(kDepthIsColorFormat)]],
    texture2d<float, access::read>   tMotion    [[texture(3)]],
    texture2d<half,  access::read>   tReactive  [[texture(4), function_constant(kHasReactive)]],
    texture2d<half,  access::sample> tPrevMean   [[texture(5)]],    // RGB10A2: YCoCg mean
    texture2d<half,  access::sample> tPrevSigma  [[texture(6)]],    // RGB10A2: 2 * YCoCg sigma
    texture2d<half,  access::sample> tPrevDepth  [[texture(7)]],    // RG16F: own, 3x3-nearest view depth
    texture2d<half,  access::sample> tPrevMotion [[texture(8)]],    // RG16F: dilated motion (UV)
    texture2d<half,  access::write>  tOutMean    [[texture(9)]],
    texture2d<half,  access::write>  tOutSigma   [[texture(10)]],
    texture2d<half,  access::write>  tOutDepth   [[texture(11)]],
    texture2d<half,  access::write>  tOutMotion  [[texture(12)]],
    texture2d<half,  access::write>  tOutAux     [[texture(13)]],   // RGBA8: validity, 2 * sigma now, receded, outline
    texture2d<half,  access::read_write> tPhase [[texture(14)]],   // R8: block signature per jitter phase; last slice: counter
    texture2d<half,  access::write>  tOutGain    [[texture(15)]],   // R16F, one texel per 8x8 tile: lighting gain since last frame
    texture2d<half,  access::write>  tOutEdge    [[texture(16)]],   // RG8Snorm: edge orientation (double angle), this frame only
    texture2d<float, access::read>   tExposure   [[texture(17), function_constant(kExposureTexture)]],  // 1x1: the engine's exposure
    constant TSRConstants&           C          [[buffer(0)]],
    // Auto exposure: sum of log2 luminance, this frame. Exposure texture: its value, this frame.
    device atomic_float*             tLogLuma   [[buffer(1), function_constant(kExposureReadback)]],
    ushort2                          gid        [[thread_position_in_grid]],
    ushort2                          lid        [[thread_position_in_threadgroup]],
    ushort                           simdLane   [[thread_index_in_simdgroup]],
    ushort                           simdGroup  [[simdgroup_index_in_threadgroup]])
{
    const int2   ip    = int2(gid);
    const int2   ipMax = int2(C.renderSize) - 1;
    const float2 pc    = float2(gid) + 0.5f;

    // ---- tile cache ---------------------------------------------------------------------------
    // Every pixel needs its 3x3 of colour, depth and motion, so neighbouring pixels ask for the
    // same texels up to nine times over, and each colour is tonemapped again every time. The
    // threadgroup instead loads its tile plus a one-texel border once (100 texels for 64
    // pixels) into threadgroup memory, which lives on-chip, and every 3x3 below is served from
    // there: 1.6 colour fetches and encodes per pixel instead of 9, no depth gathers, no
    // dependent motion fetch. The host must dispatch whole MTSR_TG x MTSR_TG groups.
    threadgroup half3  tgC[MTSR_TILE * MTSR_TILE];   // tonemapped YCoCg
    threadgroup float  tgZ[MTSR_TILE * MTSR_TILE];   // linear view depth (converted once per texel, v32)
    threadgroup float2 tgM[MTSR_TILE * MTSR_TILE];   // motion as a UV offset (scaled, clamped)
    {
        const int2 org = ip - int2(lid) - 1;             // texel held in slot 0
        const float ex0 = C.exposure;
        // 64 threads, 100 slots: each loads its own slot, the first 36 a second one.
        for (uint i = uint(lid.y) * MTSR_TG + lid.x; i < MTSR_TILE * MTSR_TILE; i += MTSR_TG * MTSR_TG)
        {
            const uint2 t = uint2(clamp(org + int2(i % MTSR_TILE, i / MTSR_TILE), int2(0), ipMax));
            tgC[i] = encodeColor(tColor.read(t).rgb, ex0);
            float z; if (kDepthIsDepthFormat) z = tDepthZ.read(t); else z = tDepthF.read(t).r;
            const uint2 tm = kMotionDisplayRes
                ? min(uint2((float2(t) + 0.5f) * C.displaySize * C.invRenderSize), uint2(C.displaySize) - 1u)
                : t;
            const float2 m = tMotion.read(tm).xy;
            // NaN or infinite depth reads as the far plane (0 reversed, 1 standard: a bad pixel read as
            // the near plane would win the 3x3 dilation and hand its motion to its neighbours), bad
            // motion as none: both only cost that pixel's history, instead of spreading NaN through
            // the dilation and the stored state.
            tgZ[i] = linearViewZ(isNonFiniteBits(z) ? (kReversedZ ? 0.0f : 1.0f) : z, C.depthLinear);
            float2 mT = select(m, float2(0.0f), isNonFiniteBits(m));
            if (kJitteredMotion) mT += C.motionFix;
            // Kept as a UV offset and held to four screens (v28). An engine's vector for geometry
            // that crossed the camera plane can be finite but huge (1e30): stored in the half
            // motion texture it became infinite, and the bilinear read in tsr_resolve then gave
            // Inf or NaN. Anything past one screen is off screen anyway.
            tgM[i] = clamp(mT * C.motionScale, float2(-4.0f), float2(4.0f));
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // ---- content change without motion vectors (animated textures, particles) -----------------
    // Depth and motion cannot see it, and under jitter a frame-to-frame colour test cannot tell
    // it from fine static detail. But a frame taken with the same jitter offset samples every
    // surface at the same sub-pixel position, so a static block reproduces its signature (mean
    // tonemapped colour of 4x4 render pixels) exactly, however fine its detail. One thread per
    // block compares against the slice written one jitter cycle ago and keeps a counter:
    //   below S (number of slices): frames this block has been motionless, still filling slices
    //   S: settled.  Above S: changed, by up to S in proportion to how far the tolerance was
    //   exceeded; counts down two per frame once the change stops.
    threadgroup half tgU[(MTSR_TG / MTSR_BLK) * (MTSR_TG / MTSR_BLK)];
    threadgroup half tgDot[(MTSR_TG / MTSR_BLK) * (MTSR_TG / MTSR_BLK)];
    const uint blk = (uint(lid.y) / MTSR_BLK) * (MTSR_TG / MTSR_BLK) + uint(lid.x) / MTSR_BLK;
    if (all((lid & ushort2(MTSR_BLK - 1)) == ushort2(0)))
    {
        half flag = 0.0h, dotBlk = 0.0h;
        if (kPhaseOn && all(ip <= ipMax))
        {
            float sig = 0.0f, sig2 = 0.0f, mv2 = 0.0f, nd2 = 0.0f;
            float row[MTSR_BLK];
            for (int j = 0; j < MTSR_BLK; ++j)
                for (int i = 0; i < MTSR_BLK; ++i)
                {
                    const int s = (int(lid.y) + 1 + j) * MTSR_TILE + int(lid.x) + 1 + i;
                    const float v = dot(float3(tgC[s]), float3(1.0f, 0.3f, -0.4f));   // = 0.5 r + 0.3 g + 0.2 b: every primary counts, no two alike
                    sig += v; sig2 += v * v;
                    if (i > 0) nd2 += (v - row[i - 1]) * (v - row[i - 1]);
                    if (j > 0) nd2 += (v - row[i]) * (v - row[i]);
                    row[i] = v;
                    const float2 m = tgM[s] * C.displaySize;      // output px per frame
                    mv2 = max(mv2, dot(m, m));
                }
            sig *= 1.0f / float(MTSR_BLK * MTSR_BLK);
            // Dithered content (hair, foliage, see-through surfaces drawn as a dot pattern that
            // shifts every frame) changes the block mean by about the block's own spread over the
            // square root of its pixel count. That much is noise, not a change. Only where the
            // block looks like dots: neighbouring pixels as unlike as any two in the block (ratio
            // about 1 for scattered dots, 1/3 or less across a solid edge, which keeps the full test).
            const float var    = max(sig2 * (1.0f / float(MTSR_BLK * MTSR_BLK)) - sig * sig, 0.0f);
            const float npair  = float(2 * MTSR_BLK * (MTSR_BLK - 1));
            const float dotty  = smoothstep(kDotLo, kDotHi, nd2 / (npair * 2.0f * var + 1.0e-6f));
            // Compared with a slice of a nearby jitter (long sequences, v41): a static block's mean then
            // moves by up to the offset times its gradient, which is allowed for (8x: aliased detail moves it more than a gradient does).
            const float tol    = C.phaseTolerance + kDotNoise * dotty * sqrt(var) * (1.0f / float(MTSR_BLK))
                               + 8.0f * C.phaseDist * sqrt(nd2 / npair);
            dotBlk = half(dotty);
            sig = saturate(sig);
            const uint2 bp = uint2(ip) / uint(MTSR_BLK);
            const uint  nS = uint(C.phaseSlices);
            const float S  = float(nS);
            // Same dead zone as tsr_resolve (0.01 output px): motion-vector rounding residue in a
            // static frame must not keep a block from ever being proven.
            const bool  still = mv2 < 1.0e-4f && C.historyValid > 0.5f && C.exposureRatio == 1.0f
                             && all(C.prevRenderSize == C.renderSize);
            // Counter: below S, still frames counted (S of them fill every slice); S, every slice
            // filled but nothing compared yet; T = S + 1, compared and unchanged; above T, changed.
            // Counting to S used to mean "proven" on its own (v29): the frame the count reached S
            // made no comparison, so a block was called static one frame before anything had
            // been checked, and a change on exactly that frame went unseen for a whole cycle.
            const float T = S + 1.0f;
            float cnt = rint(float(tPhase.read(uint2(C.phaseOrgCount) + bp).r) * 255.0f);
            if (!still)        cnt = 0.0f;
            else if (cnt < S)  cnt += 1.0f;
            else if (C.phaseMatch > 0.5f)
            {
                const float was = float(tPhase.read(uint2(C.phaseOrgRead) + bp).r);
                // 0 at the tolerance, 1 at twice it: a marginal exceedance (per-frame render noise)
                // costs a little, only a clear change gets the full response and the full hold.
                const float ex = saturate(abs(sig - was) / tol - 1.0f);
                cnt = max(max(cnt - 2.0f, T), T + ceil(S * ex));
            }
            else if (cnt > T && C.phaseLive < 0.5f) cnt = T;   // test no longer live: nothing would ever clear the flag
            tPhase.write(half4(half(sig)), uint2(C.phaseOrgWrite) + bp);
            tPhase.write(half4(half(cnt * (1.0f / 255.0f))), uint2(C.phaseOrgCount) + bp);
            flag = blockFlag(cnt, S, C.phaseLive);
        }
        tgU[blk] = flag;
        tgDot[blk] = dotBlk;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);     // every thread reaches this and the next two: they precede the return
    const half unsettled = tgU[blk];
    const half dotty     = tgDot[blk];
    const bool inside = all(ip <= ipMax);                // edge groups are dispatched whole; they leave after the last barrier
    const int tc = (int(lid.y) + 1) * MTSR_TILE + int(lid.x) + 1;      // this pixel's slot
    #define MTSR_AT(ox, oy) (tc + (oy) * MTSR_TILE + (ox))

    // ---- depth dilation: nearest depth in the 3x3, and which texel owns it -------------------
    // On linear view depth nearest is smallest for both depth conventions.
    const float dOwn = tgZ[tc];
    float best = dOwn;  int2 off = int2(0, 0);
    float worst = best;
    #define MTSR_NEAR(ox, oy) { float k = tgZ[MTSR_AT(ox, oy)]; worst = max(worst, k); if (k < best) { best = k; off = int2(ox, oy); } }
    MTSR_NEAR(-1, -1) MTSR_NEAR( 0, -1) MTSR_NEAR( 1, -1)
    MTSR_NEAR(-1,  0)                     MTSR_NEAR( 1,  0)
    MTSR_NEAR(-1,  1) MTSR_NEAR( 0,  1) MTSR_NEAR( 1,  1)
    #undef MTSR_NEAR
    // ---- motion: dilated for the history fetch, the pixel's own for everything on this lattice --
    // Dilated (nearest-surface) motion keeps silhouettes crisp when pass 2 reprojects the
    // display-resolution history. The disocclusion test and the moment filter instead follow
    // the surface this pixel actually shows: testing with dilated depth rejects a 3-pixel band
    // of perfectly good history around every thin object.
    const float2 mvOwn  = tgM[tc];
    const float zOwn  = dOwn;
    const float zNear = best;
    const float zFar  = worst;
    // Only borrow a neighbour's motion across a real depth edge. On a continuous slanted surface
    // (a floor under an orbiting camera) the "nearest" neighbour is always the same one, so its
    // motion differs from this pixel's by one texel of the motion gradient: a small error, but
    // with the same sign every frame, and the accumulated history drifts by it each frame.
    const bool  edge   = zNear < zOwn * (1.0f - C.depthTolerance);
    const float2 mvNear = edge ? tgM[MTSR_AT(off.x, off.y)] : mvOwn;

    // ---- where was this surface on last frame's (differently jittered) render lattice? -------
    // Each lattice is registered with its own jitter; only the output history (pass 2) uses the
    // raw unjittered motion. Mixing the two is what makes a static image shimmer.
    const float2 prevUV = (pc + C.jitter) * C.invRenderSize + mvOwn;
    const float2 prevPx = clamp(prevUV * C.prevRenderSize - C.prevJitter,
                                float2(0.5f), C.prevRenderSize - 0.5f);
    const bool   onScreen = all(prevUV > 0.0f) && all(prevUV < 1.0f);

    // ---- disocclusion: was something clearly nearer here last frame? -------------------------
    const float4 pz = float4(tPrevDepth.gather(sPxNearest, prevPx, int2(0), component::x));
    const float2 pf = fract(prevPx - 0.5f);
    const float4 pw = float4((1.0f - pf.x) * pf.y, pf.x * pf.y, pf.x * (1.0f - pf.y), (1.0f - pf.x) * (1.0f - pf.y));
    // One-sided: only "previous is nearer" rejects, so dollying towards a wall never trips it,
    // and a thin feature that last frame's jitter missed is not mistaken for a new surface.
    const float4 sameSurface = step(float4(zOwn * (1.0f - C.depthTolerance)), pz);
    // A nearer surface last frame only means "disoccluded" if that surface moved differently
    // from this one (parallax, or an object leaving). If whatever was here moved with this
    // pixel (static scene, pure camera rotation), nothing can have been uncovered: a nearer
    // texel in the footprint is just the other half of a fence, a leaf edge or a wire seen
    // through a different jitter, and rejecting it stops exactly the finest detail converging.
    const float2 mvWas  = float2(tPrevMotion.sample(sPxNearest, prevPx).xy);
    const float  strict = saturate(length((mvWas - mvOwn) * C.renderSize) * C.invParallaxTolerance);
    half valid = half(mix(1.0f, dot(pw, sameSurface), strict));
    valid = onScreen ? valid * half(C.historyValid) : 0.0h;
    // Receded: the share of last frame's footprint in which something nearer than this pixel
    // was within a pixel (last frame's 3x3-nearest depth). Unlike the test above this needs no
    // motion, so it also sees a surface that left while its motion vectors claimed it stood
    // still (a first-person weapon drawn with zero motion, an object the engine gave no
    // velocity). It is also true beside every static silhouette, so it must not discard
    // history. It only makes pass 2 stop trusting its remembered clip box here and hold the
    // history to the samples around the output pixel. For any edge longer than a render pixel
    // those samples straddle the edge whenever it crosses the output pixel, so a correct
    // history passes untouched and only the departed surface's colour is removed.
    const float4 pzNear    = float4(tPrevDepth.gather(sPxNearest, prevPx, int2(0), component::y));
    const float4 wasNearer = 1.0f - step(float4(zOwn * (1.0f - C.depthTolerance)), pzNear);
    const float  wasNear   = onScreen ? dot(pw, wasNearer) * C.historyValid : 0.0f;
    // That flag is also on, permanently, beside every standing silhouette, wire and leaf, and
    // re-clamping those each frame makes them flicker and erases what is thinner than a pixel.
    // What tells the two apart is time: a surface that has just left raises the flag where it
    // was off; a standing edge has had it on for as long as it has stood. So count (2 bits, in
    // the sigma texture's spare alpha): up while flagged, down while this pixel itself shows
    // the near side of an edge (its jitter hit the wire, or something covers it again), cleared
    // away from any edge. The clamp acts only while the count is low.
    const half4  pS        = tPrevSigma.sample(sPxLinear, prevPx);
    // Read per texel, not bilinearly: under jitter the footprint slides onto the foreground
    // pixel (count 0 by design) and a filtered count beside a standing edge would never
    // settle. Average only the texels that showed this surface with the flag on; where the
    // nearer surface has gone from this frame's 3x3 the filtered value is used as before.
    const float4 pCount    = float4(tPrevSigma.gather(sPxNearest, prevPx, int2(0), component::w));
    const float4 heldW     = pw * sameSurface * wasNearer;
    const float  heldSum   = heldW.x + heldW.y + heldW.z + heldW.w;
    const float  countWas  = (edge && heldSum > 1.0e-4f) ? dot(heldW, pCount) / heldSum : float(pS.a);
    const half   stoodWas  = onScreen ? half(countWas * C.historyValid) : 0.0h;
    const bool   nearSide  = zFar > zOwn * (1.0f + C.depthTolerance);
    const half   stoodStep = wasNear > 0.5f ? (1.0h / 3.0h) : (nearSide ? (-1.0h / 3.0h) : 0.0h);
    const half   stood     = (wasNear > 0.0f || edge || nearSide) ? saturate(stoodWas + stoodStep) : 0.0h;
    const half   receded   = half(wasNear) * (1.0h - step(0.5h, stoodWas));
    // Thin geometry nearby, remembered for three frames (2 bits, in the mean texture's spare
    // alpha): 1 where this pixel shows a depth ridge, a surface nearer than both neighbours on
    // one axis (a wire, a railing bar, a cable: on any plane, however slanted, one neighbour is
    // nearer), otherwise last frame's largest value around the same surface minus a third (the
    // max also widens the mark by a texel each frame, onto the wall the wire crosses). A wire
    // thinner than a render pixel is missed by most frames' samples, often several in a row,
    // and then nothing in this frame says it is there; pass 2 uses this to keep the remembered
    // clip range in motion, which carries the wire through those frames. Content that changes
    // on a surface (an animated screen, a particle without depth) never raises it.
    half thin = 0.0h;
    // Worked out whenever anything in pass 2 reads it, not only for thinHold (v29): with thinHold
    // at 0 it stayed 0, which also switched off thinMotion, thinGuard, the still footprint's
    // thin-geometry skip and stillKeep's detail test.
    if (kThinAlways || C.thinGuard > 0.0f)
    {
        const float zr = zOwn * (1.0f + C.depthTolerance);
        #define MTSR_FAR(ox, oy) (tgZ[MTSR_AT(ox, oy)] > zr)
        const bool ridge = (MTSR_FAR(-1, 0) && MTSR_FAR(1, 0)) || (MTSR_FAR(0, -1) && MTSR_FAR(0, 1))
                        || (MTSR_FAR(-1, -1) && MTSR_FAR(1, 1)) || (MTSR_FAR(1, -1) && MTSR_FAR(-1, 1));
        #undef MTSR_FAR
        half4 pThin = tPrevMean.gather(sPxNearest, prevPx, int2(0), component::w);
        // On the content's last column or row the gather's far texels lie outside the content.
        // In a texture larger than the content (dynamic resolution, a grown allocation) those are
        // stale or never written, and a max takes them at full value. Left out, the result is what
        // a texture of exactly the content size gives (v28). Gather order: (0,1) (1,1) (1,0) (0,0).
        const bool2 pEnd = prevPx >= C.prevRenderSize - 0.5f;
        pThin = select(pThin, half4(0.0h), bool4(pEnd.y, pEnd.x || pEnd.y, pEnd.x, false));
        const half  thinWas = onScreen ? max(max(pThin.x, pThin.y), max(pThin.z, pThin.w)) * half(C.historyValid) : 0.0h;
        thin = ridge ? 1.0h : max(thinWas - (1.0h / 3.0h), 0.0h);
    }
    // Motion divergence: on the background side of a silhouette the history is fetched with the
    // foreground's (dilated) motion. If the two surfaces slide past each other by more than
    // about a pixel per frame, that fetch returns different background content, so stop
    // trusting it fully. The floor matters: the same pixels also carry the history of thin
    // foreground features (a wire narrower than a render pixel lives almost entirely in its
    // neighbours' dilated motion), and zero trust there turns the wire into dots.
    const float2 dmv = (mvNear - mvOwn) * C.displaySize;
    valid *= half(max(saturate(1.5f - 0.5f * length(dmv)), C.divergenceFloor));
    // Reprojection stretch: how much the motion changes from this pixel to its neighbours *on
    // the same surface*. Ordinary camera motion changes it by a few hundredths of a pixel; an
    // unflagged camera jump or a fast zoom changes it by a large fraction of one, which means
    // the history is being magnified or sheared and no longer holds the detail this pixel
    // needs (reusing it shows torn, blocky copies of the old view). Neighbours across a depth
    // edge are skipped, so silhouettes and thin features are unaffected.
    if (valid > 0.0h && C.invStretchTolerance > 0.0f)
    {
        const float4 zn = float4(tgZ[MTSR_AT(-1, 0)], tgZ[MTSR_AT(1, 0)], tgZ[MTSR_AT(0, -1)], tgZ[MTSR_AT(0, 1)]);
        const float4 same = step(abs(zn - zOwn), float4(zOwn * 0.1f));
        const float2 mL = tgM[MTSR_AT(-1, 0)], mR = tgM[MTSR_AT(1, 0)];
        const float2 mU = tgM[MTSR_AT(0, -1)], mD = tgM[MTSR_AT(0, 1)];
        const float2 k  = C.displaySize;
        const float2 m0 = mvOwn * C.displaySize;
        const float4 d  = float4(length(mL * k - m0), length(mR * k - m0),
                                 length(mU * k - m0), length(mD * k - m0)) * same;
        const float stretch = max(max(d.x, d.y), max(d.z, d.w));
        valid *= half(saturate(2.0f - stretch * C.invStretchTolerance));
    }

    // ---- 3x3 colour moments in tonemapped YCoCg ---------------------------------------------
    // Accumulate deviations from the centre sample, not raw values: E[x^2]-E[x]^2 in half
    // cancels catastrophically on flat bright regions; sum((x-c)^2) does not.
    const half3 sC = tgC[tc];
    half3 d1 = 0.0h, d2 = 0.0h;
    for (int j = -1; j <= 1; ++j)
        for (int i = -1; i <= 1; ++i) { const half3 d = tgC[MTSR_AT(i, j)] - sC; d1 += d; d2 += d * d; }
    d1 *= (1.0h / 9.0h);
    half3 mean = sC + d1;
    half3 var  = max(d2 * (1.0h / 9.0h) - d1 * d1, 0.0h);
    // This frame's own spread (luma, chroma), before any temporal filtering: pass 2 uses it as
    // the slack around the samples it reads, so it must not remember colours that have left.
    const half sigmaNow = sqrt(max3(var));

    // ---- local edge orientation (for pass 2's reconstruction kernel) --------------------------
    // Structure tensor of the luma gradient over the four 2x2 quads of the 3x3. Its orientation
    // is kept in double-angle form, (Jxx - Jyy, 2 Jxy) / trace = anisotropy * (cos 2t, sin 2t)
    // with t the gradient direction: no trigonometry, the sign ambiguity of a gradient (either
    // side of a wire) cancels, and it interpolates linearly, so pass 2 can sample it bilinearly.
    // Also read by the outline rebuild and clip box (pass 2) and by edge smoothing (pass 3), so
    // it is worked out whenever any of them is on, not only for edgeAniso (v29).
    float2 edgeDir = 0.0f;
    if (kEdgeDirAlways || C.edgeSmooth > 0.0f)
    {
        float3 J = 0.0f;
        for (int j = -1; j <= 0; ++j)
            for (int i = -1; i <= 0; ++i)
            {
                const float a = float(tgC[MTSR_AT(i, j)].x),     b = float(tgC[MTSR_AT(i + 1, j)].x);
                const float c = float(tgC[MTSR_AT(i, j + 1)].x), d = float(tgC[MTSR_AT(i + 1, j + 1)].x);
                const float gx = 0.5f * (b + d - a - c), gy = 0.5f * (c + d - a - b);
                J += float3(gx * gx, gx * gy, gy * gy);
            }
        edgeDir = float2(J.x - J.z, 2.0f * J.y) / (J.x + J.z + C.edgeFloor);
    }

    // ---- temporal moment filter --------------------------------------------------------------
    half3 pA = unpackMean(tPrevMean.sample(sPxLinear, prevPx).xyz);
    half3 pB = unpackSigma(pS.xyz);
    pB *= rsqrt(1.0h + half(kDotWiden) * dotty);     // undo last frame's dot widening (below), so it never compounds
    // ---- lighting that changed without motion vectors (a moving light, a flickering lamp) ------
    // Geometry and texture are where the motion vectors say, only brighter or darker, so the
    // history is right once it is multiplied by the same gain. A gain is smooth in space while
    // jitter aliasing is not, so it is estimated per 8x8 tile: the ratio of this frame's summed
    // linear luminance to the reprojected previous one. What tells a gain from anything else is
    // the fit: under a pure gain every pixel changes by the same factor and nothing is left
    // over; a thin line caught by this jitter and missed by the last changes a few pixels a lot,
    // and the residual is as large as the change. The gain is used only by as much as it
    // exceeds that residual, so a static image under jitter gets exactly 1.
    // Detail near the sampling limit is the exception: it turns a whole tile brighter or darker
    // with the jitter, uniformly, and in one frame nothing tells that from a light. So
    // motionless pixels take part only where the same-jitter test above has flagged a change;
    // until then a still image is left exactly alone.
    // The fit is the squared residual, which needs only sums of products: a single pass.
    // Summed per SIMD group in hardware, then the group's two partial sums combined (v32): one
    // barrier and 48 bytes of threadgroup memory instead of two barriers, 1.7 KB and serial loops.
    threadgroup float4 tgRa[MTSR_TG * MTSR_TG / 32];
    threadgroup float2 tgRb[MTSR_TG * MTSR_TG / 32];
    const uint li = uint(lid.y) * MTSR_TG + lid.x;
    {
        const float yN = min(float(mean.x), 0.9f), yP = min(float(pA.x), 0.9f);
        const float lN = yN / (1.0f - yN), lP = yP / (1.0f - yP);
        const bool  use = inside && valid > 0.5h && kLightOn && C.exposureRatio == 1.0f
                       && (dot(mvOwn * C.displaySize, mvOwn * C.displaySize) >= 1.0e-4f || unsettled > 0.5h);
        const float4 la = simd_sum(use ? float4(lN, lP, lN * lN, lN * lP) : float4(0.0f));
        const float2 lb = simd_sum(use ? float2(lP * lP, 1.0f) : float2(0.0f));
        if (simdLane == 0) { tgRa[simdGroup] = la; tgRb[simdGroup] = lb; }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float gain = 1.0f;
    {
        float4 a = 0.0f; float2 b = 0.0f;
        for (uint i = 0u; i < MTSR_TG * MTSR_TG / 32; ++i) { a += tgRa[i]; b += tgRb[i]; }
        const float n = b.y;
        if (n >= 48.0f)                                  // a tile that is partly disoccluded or off-screen proves nothing
        {
            const float e   = n * (1.0f / 128.0f);       // darkness floor: sensor-level values prove nothing
            const float gr  = (a.x + e) / (a.y + e);
            const float res = sqrt(max(a.z - 2.0f * gr * a.w + gr * gr * b.x, 0.0f) * n);   // rms residual of the fit, times n
            const float thr = C.lightTolerance + C.lightSlack * res / (a.x + e);
            const float d   = max(gr, 1.0f / gr) - 1.0f;
            gain = mix(1.0f, clamp(gr, 0.5f, 2.0f), smoothstep(thr, 2.0f * thr, d));
        }
        if (li == 0u) tOutGain.write(half4(half(gain)), uint2(gid) / uint(MTSR_TG));
    }
    const float relight = C.exposureRatio * gain;
    // ---- automatic exposure: this frame's average brightness, measured for the host --------------
    // The working space (tonemap, 10-bit statistics, fixed thresholds) is placed by the exposure.
    // A game that passes none, or a wrong one, leaves a dark scene crushed near zero or a bright
    // one squeezed against white. With auto exposure on, every pixel adds the log2 of its raw
    // luminance; the host reads the sum a few frames later and picks the exposure. One add per
    // SIMD group: the sum is order-independent, so it needs no barrier.
    if (kAutoExposure)
    {
        float l = 0.0f;
        if (inside)
        {
            const float3 rgb = float3(tColor.read(gid).rgb);
            const float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
            // One NaN pixel would make the whole frame's sum NaN (the host then keeps the old exposure).
            l = isNaNBits(y) ? 0.0f : log2(clamp(y, 1.0f / 65536.0f, 65504.0f));
        }
        const float sum = simd_sum(l);
        if (simdLane == 0) atomic_fetch_add_explicit(tLogLuma, sum, memory_order_relaxed);
    }
    // Exposure texture: hand the engine's exposure to the host, which places the working space
    // from it a few frames later (as for auto exposure, and with the same half-stop steps).
    if (kExposureTexture && all(gid == ushort2(0)))
        atomic_store_explicit(tLogLuma, tExposure.read(uint2(0)).r, memory_order_relaxed);
    if (!inside) return;
    if (relight != 1.0f)
    {
        // Re-express last frame's statistics under this frame's exposure and lighting.
        // In float, held to the brightest value kept, as tsr_resolve does (v28): in half the
        // inverse (up to 2048) times a gain above 32 overflowed to infinity and the tonemap then
        // returned Inf / Inf = NaN; a gain above 65504 was itself infinite, and 0 x Inf is NaN.
        const float3 rgbOld = max(float3(yCoCgToRgb(pA)), 0.0f);
        const half3  yNew   = half3(rgbToYCoCgF(tonemapF(min(tonemapInverseF(rgbOld) * relight, kMaxExposed))));
        pB *= (yNew.x + 1.0e-3h) / (pA.x + 1.0e-3h);
        pA  = yNew;
    }
    // ---- content change: is the mean shift explainable by the neighbourhood's own contrast? ---
    // Jitter moves a 3x3 window's mean by at most a fraction of the contrast inside it, so
    // shift^2 / variance stays below ~1 for any sub-pixel flicker (a thin wire: 0.5). A new
    // surface (an unflagged camera jump, a disocclusion the one-sided depth test cannot see, a
    // light switching on) shifts the mean by far more than either frame's variance explains.
    // Without this the mean-shift term below would widen the clip box around exactly the stale
    // history that should be thrown away, and it would take ~10 frames to decay.
    if (valid > 0.0h)
    {
        const half3 dm0 = mean - pA;
        const half3 v0  = var + pB * pB + half3(1.0h / 1024.0h, 1.0h / 4096.0h, 1.0h / 4096.0h);
        const half  t   = max3(dm0 * dm0 / v0);
        valid *= saturate(2.0h - t * half(C.invChangeTolerance));
    }
    if (valid > 0.0h)   // select, never multiply: a reset must not propagate stale NaNs
    {
        const half  keep = valid * (1.0h - receded) * (1.0h - saturate(2.0h * unsettled - 1.0h));   // the box forgets what has left or changed
        // The box needs no longer a memory than the history it clips. At rest that is a whole
        // jitter cycle; in motion (history fetch not texel-exact, same measure as tsr_resolve) or
        // where the block is not proven static, history is a few frames, and a long-remembered
        // box would only keep colours that have left: animated textures, particle trails.
        const float2 hfA   = 1.0f - abs(2.0f * fract(mvNear * C.displaySize) - 1.0f);
        const float  offA  = saturate((max(hfA.x, hfA.y) - 0.02f) * (1.0f / 0.98f));
        const half   restA = half(saturate(1.0f - 32.0f * offA)) * (1.0h - saturate(2.0h * unsettled));
        const half  beta = mix(1.0h, mix(half(C.moveBlend), half(C.momentBlend), restA), keep);
        const half3 dm   = mean - pA;
        const half3 pVar = pB * pB;
        // Variance of the two-frame mixture: within-frame terms + between-frame mean shift.
        half3 mixed = beta * var + (1.0h - beta) * pVar + beta * (1.0h - beta) * dm * dm;
        // Boxes open instantly but close slowly, so a feature that only some jitter phases hit
        // is still inside the box on the phases that miss it.
        mixed = max(mixed, pVar * mix(half(C.moveVarHold), half(C.varianceHold), restA) * keep);
        var   = mixed;
        mean  = mix(pA, mean, beta);
    }

    // ---- reactive mask: engine-flagged pixels (particles, alpha) forfeit history weight ------
    // Not where the pixel is proven still (reactiveRest, v25): the mask is there because a
    // see-through effect has no motion vectors or depth of its own, which only matters while it
    // or the camera moves. A light glow or a pane of glass that sits still under a still camera
    // (texel-exact history fetch, and its block matched its same-jitter frame for a whole jitter
    // cycle) would otherwise never hold more than a few frames, and the render grid shows through
    // it as a fine pattern. Anything that animates in place fails the block test and keeps the
    // mask in full.
    if (kHasReactive)
    {
        half rk = tReactive.read(gid).r * half(C.reactiveScale);
        if (C.reactiveRest < 1.0f && kPhaseOn && C.phaseLive > 0.5f)
        {
            const float2 hfR   = 1.0f - abs(2.0f * fract(mvNear * C.displaySize) - 1.0f);
            const float  offR  = saturate((max(hfR.x, hfR.y) - 0.02f) * (1.0f / 0.98f));
            const half   restR = half(saturate(1.0f - 32.0f * offR)) * (1.0h - saturate(2.0h * unsettled));
            rk *= mix(1.0h, half(C.reactiveRest), restR);
        }
        valid *= saturate(1.0h - rk);
    }

    tOutMean.write(half4(packMean(mean), thin), gid);
    // Dot patterns: a wider clip box, so the history keeps averaging the dots into strands
    // instead of being pulled back to this frame's few dots.
    var *= 1.0h + half(kDotWiden) * dotty;
    tOutSigma.write(half4(packSigma(sqrt(var)), stood), gid);
    tOutDepth.write(half4(half(zOwn), half(zNear), 0.0h, 0.0h), gid);
    tOutMotion.write(half4(half2(mvNear), 0.0h, 0.0h), gid);
    tOutEdge.write(half4(half2(edgeDir), 0.0h, 0.0h), gid);
    // Object outline: a depth step within this pixel's 3x3, on either side of it. Pass 3 smooths
    // stair steps there at full strength (painted lines are already filtered by the mip maps).
    tOutAux.write(half4(valid, 2.0h * sigmaNow, receded, (edge || nearSide) ? 1.0h : 0.0h), gid);
    #undef MTSR_AT
}

// ---------------------------------------------------------------------------------------------
// Pass 2 — resolve at display resolution.
//
// Fetch budget per output pixel: 1 motion + 2 moments + 4 colour + 5 history = 12
// (FSR 3.1 accumulate: ~31). Everything expensive was hoisted to render resolution, where at
// 2x upscaling there are 4x fewer pixels to pay for it.
// ---------------------------------------------------------------------------------------------

// Keys-cubic history fetch (Catmull-Rom or sharper) in 5 bilinear taps (corner taps dropped,
// weights renormalised), deringed to the central 2x2.
// Uses coord::pixel so the address maths never touches 1/size. The history is stored as exposed
// linear colour (half keeps ~0.05% everywhere up to kMaxExposed); each tap is tonemapped before
// the cubic weights apply, so their negative lobes act on bounded values and cannot ring around
// a highlight. Returns tonemapped RGB (float) and the accumulated weight.
// `low` gets the history's low frequencies (the plain mean of the five taps, about three pixels
// wide) for the split clip in the resolve; on a texel-exact fetch it is the texel itself.
// v35 constants.
constexpr constant float kSlowLo = 0.5f, kSlowHi = 2.0f;  // output px per frame: slow movement (idle sway) up to here
constexpr constant float kEdgeBox = 0.5f;                 // converged footprint: narrower across a clear edge, longer along it
constexpr constant float kHistDetail = 0.1f;              // detail a history re-sample keeps back, at half a texel off-grid
constexpr constant float kStairCalm = 0.8f;               // v37: sharpening left out on a smoothed outline
// v38 constants.
constexpr constant float kRecon     = 0.75f;              // settled pixels: sample-level sharpening (box minus bilinear)
constexpr constant float kPostKeep  = 1.0f;               // settled pixels: share of the post-sharpen kept on top (v39: all of it)
constexpr constant float kFlatAccum = 64.0f;              // settled flat areas: history cap (noise averages out)
// v46 constants.
constexpr constant float kFreshDir  = 1.0f;               // short history: share of the edge-directed 12-tap upsample
constexpr constant float kFreshLong = 1.5f;               // its footprint along a clear edge: 1 + this x anisotropy longer
// v41: Lanczos-2 (radius 2) for the settled-pixel rebuild in tsr_resolve, x in output pixels.
static inline float lanczos2(float x)
{
    const float a = abs(x);
    if (a >= 2.0f) return 0.0f;
    if (a < 1.0e-4f) return 1.0f;
    return 2.0f * sinpi(a) * sinpi(0.5f * a) / (M_PI_F * M_PI_F * a * a);
}

static inline float4 sampleHistory(texture2d<half, access::sample> t, float2 p, float c, thread float3& low)
{
    const float2 c1 = floor(p - 0.5f) + 0.5f;
    const float2 f  = p - c1;
    // A fetch exactly on a texel centre (a still view, where the motion is exactly zero) returns
    // that texel: with f = 0 the centre weight below is exactly 1, every other weight exactly 0,
    // and the deringing clamp holds a value already inside its range. One read instead of eight
    // fetches, same bits (v23).
    if (all(f == 0.0f))
    {
        const int2  cmE = int2(t.get_width(), t.get_height()) - 1;
        const half4 tE  = t.read(uint2(clamp(int2(floor(c1 - 0.5f)), int2(0), cmE)));
        low = tonemapF(float3(tE.rgb));
        return float4(low, float(tE.a));
    }
    // Keys cubic (B = 0): c = 0.5 is Catmull-Rom, larger is sharper.
    const float2 w0 = -c * f * (1.0f - f) * (1.0f - f);
    const float2 w1 = 1.0f + f * f * ((c - 3.0f) + (2.0f - c) * f);
    const float2 w2 = f * (c + f * ((3.0f - 2.0f * c) - (2.0f - c) * f));
    const float2 w3 = c * f * f * (f - 1.0f);
    const float2 w12 = w1 + w2;
    const float2 c0  = c1 - 1.0f;
    const float2 c3  = c1 + 2.0f;
    const float2 c12 = c1 + w2 / w12;

    // The centre tap carries most of the weight, so it is filtered in tonemapped space by hand
    // (four texel reads): a hardware bilinear fetch would blend the linear colours, and at an edge
    // between a bright and a dark surface that average tonemaps far brighter than the tonemapped
    // average the history was built from, which shows as soft, haloed edges in motion.
    const float2 cb = c12 - 0.5f;
    const float2 cf = cb - floor(cb);
    const int2   cm = int2(t.get_width(), t.get_height()) - 1;
    const int2   ci = int2(floor(cb));
    #define MTSR_TEX(ox, oy) t.read(uint2(clamp(ci + int2(ox, oy), int2(0), cm)))
    const half4  t00 = MTSR_TEX(0, 0), t10 = MTSR_TEX(1, 0), t01 = MTSR_TEX(0, 1), t11 = MTSR_TEX(1, 1);
    #undef MTSR_TEX
    const float3 a00 = tonemapF(float3(t00.rgb)), a10 = tonemapF(float3(t10.rgb));
    const float3 a01 = tonemapF(float3(t01.rgb)), a11 = tonemapF(float3(t11.rgb));
    const float3 cTop = mix(a00, a10, cf.x);
    const float3 cBot = mix(a01, a11, cf.x);
    const float4 centre = float4(mix(cTop, cBot, cf.y),
                                 mix(mix(float(t00.a), float(t10.a), cf.x), mix(float(t01.a), float(t11.a), cf.x), cf.y));
    const float wc = w12.x * w12.y, wn = w12.x * w0.y, ws = w12.x * w3.y;
    const float ww = w0.x * w12.y,  we = w3.x * w12.y;
    const float3 tn = tonemapF(float3(t.sample(sPxLinear, float2(c12.x, c0.y )).rgb));
    const float3 ts = tonemapF(float3(t.sample(sPxLinear, float2(c12.x, c3.y )).rgb));
    const float3 tw = tonemapF(float3(t.sample(sPxLinear, float2(c0.x,  c12.y)).rgb));
    const float3 te = tonemapF(float3(t.sample(sPxLinear, float2(c3.x,  c12.y)).rgb));
    float3 rgb = centre.rgb * wc + tn * wn + ts * ws + tw * ww + te * we;
    rgb *= 1.0f / (wc + wn + ws + ww + we);
    low = (centre.rgb + tn + ts + tw + te) * 0.2f;
    // An off-grid re-sample softens the history a little every frame, and in slow movement that adds
    // up over many frames. Give back a little of the detail above the five-tap mean, in proportion to
    // how far off-grid the fetch lands (v35); the deringing clamp below keeps it from overshooting.
    {
        const float2 hfB = 1.0f - abs(2.0f * f - 1.0f);
        rgb = low + (rgb - low) * (1.0f + kHistDetail * max(hfB.x, hfB.y));
    }
    // Deringing, as FSR's history fetch does: the result is held within the four texels around
    // the fetch point. A sharper cubic loses less detail per fetch (it only acts in motion: on a
    // texel-exact fetch every cubic returns the texel itself), but its negative lobes overshoot
    // at edges, and re-fetched every frame that overshoot would build into ringing. The clamp
    // removes the overshoot and keeps the sharpness.
    rgb = clamp(rgb, min(min(a00, a10), min(a01, a11)), max(max(a00, a10), max(a01, a11)));
    // Accumulated weight comes from the positive (bilinear) tap only: negative lobes on a
    // confidence value are meaningless.
    return float4(rgb, centre.a);
}

kernel void tsr_resolve(
    texture2d<float, access::read>   tColor      [[texture(0)]],
    texture2d<half,  access::sample> tMean       [[texture(1)]],
    texture2d<half,  access::sample> tSigma      [[texture(2)]],
    texture2d<float, access::sample> tMotion     [[texture(3)]],
    texture2d<half,  access::sample> tAux        [[texture(4)]],
    texture2d<half,  access::sample> tHistoryIn  [[texture(5)]],
    texture2d<half,  access::write>  tHistoryOut [[texture(6)]],
    texture2d<float, access::write>  tOutput     [[texture(7), function_constant(kResolveWritesOutput)]],
    texture2d<half,  access::sample> tGain       [[texture(8)]],    // R16F: per-tile lighting gain from pass 1
    texture2d<float, access::sample> tEdge       [[texture(9)]],    // RG8Snorm: edge orientation from pass 1
    texture2d<half,  access::sample> tPhase      [[texture(10)]],   // R8: change-test counters (last slice), from pass 1
    texture2d<half,  access::read>   tDepth      [[texture(11)]],   // RG16F: linear view depth (own, 3x3 nearest), from pass 1
    constant TSRConstants&           C           [[buffer(0)]],
    ushort2                          gid         [[thread_position_in_grid]])
{
    // Launched in whole threadgroups (the pipeline promises Metal a multiple of the SIMD width),
    // so threads past the image edge exit here.
    if (any(float2(gid) >= C.displaySize)) return;
    const float2 uv = (float2(gid) + 0.5f) * C.invDisplaySize;          // scene position
    // The same scene position on this frame's jittered render lattice (pixel coordinates).
    const float2 pr = clamp(uv * C.renderSize - C.jitter, float2(0.5f), C.renderSize - 0.5f);

    const half4  X  = tAux.sample(sPxLinear, pr);       // validity, 2 * sigma now, receded
    const half4  mS = tMean.sample(sPxLinear, pr);      // xyz packed mean, w thin geometry nearby
    const half4  A  = half4(unpackMean(mS.xyz), X.x);   // xyz mean, w validity
    const half3  B  = unpackSigma(tSigma.sample(sPxLinear, pr).xyz);
    // Bilinear: within a surface the motion field is smooth, and a per-render-pixel constant
    // would misplace the history by up to half a pixel of its gradient (rotating objects,
    // perspective). Across a silhouette the stored motion is already dilated, so the blend
    // only spans the one-texel seam between the two motions.
    const float2 mv  = tMotion.sample(sPxLinear, pr).xy;

    // ---- this frame's 2x2 input samples around the output pixel ---------------------------------
    const float2 q  = pr - 0.5f;
    const float2 qb = floor(q);
    const float2 qf = q - qb;
    const int2   i0 = int2(qb);
    const int2   iMax = int2(C.renderSize) - 1;
    const float  ex = C.exposure;
    // Float for the blend (see the float colour path), half copies for the range test.
    const float3 f00 = encodeColorF(tColor.read(uint2(clamp(i0,              int2(0), iMax))).rgb, ex);
    const float3 f10 = encodeColorF(tColor.read(uint2(clamp(i0 + int2(1, 0), int2(0), iMax))).rgb, ex);
    const float3 f01 = encodeColorF(tColor.read(uint2(clamp(i0 + int2(0, 1), int2(0), iMax))).rgb, ex);
    const float3 f11 = encodeColorF(tColor.read(uint2(clamp(i0 + int2(1, 1), int2(0), iMax))).rgb, ex);
    const half3  c00 = half3(f00), c10 = half3(f10), c01 = half3(f01), c11 = half3(f11);

    // ---- history ------------------------------------------------------------------------------
    const float2 hUV = uv + mv;
    // Fetched only where it can count: off screen, or with no validity (a disocclusion, a reset),
    // the history weight below is exactly zero whatever the fetch returns (v22).
    const bool   hIn = all(hUV > 0.0f) && all(hUV < 1.0f);
    float4 h = 0.0f;
    float3 hLow = 0.0f;
    // The fetch position in history pixels, built from the pixel number: (x + 0.5) / W * W does not
    // round back to x + 0.5 in float for most widths, so a still pixel computed through hUV missed
    // the texel-exact fast path in sampleHistory about a third of the time at 1280x720.
    const float2 hp  = float2(gid) + 0.5f + mv * C.displaySize;
    if (hIn && A.w > 0.0h) h = sampleHistory(tHistoryIn, hp, C.historySharpness, hLow);
    // Lighting gain since last frame, smooth across tiles (tile centres are texel centres).
    const float relight = C.exposureRatio * (kLightOn
        ? float(tGain.sample(sPxLinear, min(pr * (1.0f / MTSR_TG), ceil(C.renderSize * (1.0f / MTSR_TG)) - 0.5f)).r) : 1.0f);
    if (relight != 1.0f)
    {
        // In float: a slowly adapting exposure has a ratio within a half's rounding of 1.
        h.rgb = tonemapF(min(tonemapInverseF(h.rgb) * relight, kMaxExposed));
        hLow  = tonemapF(min(tonemapInverseF(hLow) * relight, kMaxExposed));
    }
    // A NaN that got into the history anyway (a bad frame before these guards, a driver hiccup) is
    // dropped here instead of being re-accumulated forever: that pixel restarts from this frame.
    const bool   hOn = hIn && !any(isNaNBits(h));
    // Every reprojection is a resample, and a resample that lands between texels low-passes the
    // history; a long accumulation then compounds that blur frame after frame. The loss depends
    // only on the *fractional* part of the fetch position (0 on a texel centre: static camera or
    // whole-pixel motion; 1 half-way between texels), so cap the accumulated weight by it:
    // long, clean integration where the fetch is exact, short memory where it is lossy.
    const float2 hf   = 1.0f - abs(2.0f * fract(hp - 0.5f) - 1.0f);
    // The curve is concave (exponent < 1): even a small sub-texel offset already costs most of
    // the allowance, because the loss compounds every frame the motion continues. The 0.02
    // dead zone keeps float rounding in a static frame from registering as motion.
    const float  off  = saturate((max(hf.x, hf.y) - 0.02f) * (1.0f / 0.98f));
    // Where the fetch lands exactly on a history texel nothing is resampled, so nothing blurs
    // and the cap can be higher: maxAccum holds less than one jitter cycle, and a converged
    // still image otherwise keeps cycling with the jitter. The motion curve is unchanged.
    // Block state: 0 where the block is proven static, 0.5 where it is not yet (or never can be:
    // something in it moves), 1 where its content changed without motion vectors. Only
    // proven-static pixels get what a still image earns: the higher cap here and the remembered
    // range below. Blended between the four nearest block centres rather than taken per block:
    // where content sits on the test's tolerance (slowly drifting clouds, haze) neighbouring
    // blocks land on different sides of it, and a per-block answer gives each a different history
    // length, which shows as a patchwork of squares. Blended, the answer changes over a block's
    // width instead. Read after pass 1 has written every counter, so it is deterministic.
    half unsettled = 0.0h;
    if (kPhaseOn)
    {
        const float  S   = C.phaseSlices;
        const int2   nb  = int2(ceil(C.renderSize * (1.0f / MTSR_BLK))) - 1;    // last block with content
        const float2 b   = pr * (1.0f / MTSR_BLK) - 0.5f;                       // block-centre space
        const float2 bf  = floor(b);
        const float2 f   = b - bf;
        const int2   i0  = clamp(int2(bf), int2(0), nb), i1 = clamp(int2(bf) + 1, int2(0), nb);
        const uint2  oC  = uint2(C.phaseOrgCount);                             // counter slice's first texel
        // The four counters in one gather where none needs clamping (every pixel but the content
        // edge); the same raw texels either way. Gather order: (0,1) (1,1) (1,0) (0,0).
        half4 k4;
        if (all(bf >= 0.0f) && all(int2(bf) + 1 <= nb))
            // Addressed in texels at the corner the four share (v45; was normalised: two size queries and a divide).
            k4 = tPhase.gather(sPxNearest, C.phaseOrgCount + bf + 1.0f);
        else
            k4 = half4(tPhase.read(oC + uint2(i0.x, i1.y)).r, tPhase.read(oC + uint2(i1.x, i1.y)).r,
                       tPhase.read(oC + uint2(i1.x, i0.y)).r, tPhase.read(oC + uint2(i0.x, i0.y)).r);
        #define MTSR_BF(v) float(blockFlag(rint(float(v) * 255.0f), S, C.phaseLive))
        const float  u   = mix(mix(MTSR_BF(k4.w), MTSR_BF(k4.z), f.x),
                               mix(MTSR_BF(k4.x), MTSR_BF(k4.y), f.x), f.y);
        #undef MTSR_BF
        unsettled = half(u);
    }
    const half   changed = saturate(2.0h * unsettled - 1.0h);
    // Memory is trusted only where the change test can show a change (v44). Without a repeating
    // jitter (Dawn of War IV's 1024 steps) nothing tells a missed wire from a surface that moved
    // away without motion vectors, and keeping the remembered range, the thin-geometry guard or the
    // longer thin-feature cap there kept every asteroid's old colours as a streak. Such games get
    // the strict, this-frame clip MetalFX uses; games whose jitter repeats are unchanged.
    const half   memOK   = (C.phaseLive > 0.5f || !kPhaseOn) ? 1.0h : 0.0h;
    const float  atRest  = saturate(1.0f - 32.0f * off) * float(1.0h - saturate(2.0h * unsettled));
    // Thin geometry seen near here in the last few frames (pass 1): wires, fences, railings.
    half4 tW = tMean.gather(sPxNearest, pr, int2(0), component::w);
    // Texels past the content's last column or row are left out, as in pass 1 (v28).
    const bool2 tEnd = pr >= C.renderSize - 0.5f;
    tW = select(tW, half4(0.0h), bool4(tEnd.y, tEnd.x || tEnd.y, tEnd.x, false));
    const half  thin = saturate(1.5h * max(max(tW.x, tW.y), max(tW.z, tW.w)));
    // How much flatter this frame's samples are than the remembered box: 1 where they missed
    // something thinner than the render grid, 0 where the frame shows as much structure.
    const half  flat = saturate(1.5h - 0.75h * X.y / (max3(B) + (1.0h / 256.0h)));
    // In motion the cap is short because every resample blurs the history. Beside thin geometry
    // the samples missed, that short memory is what breaks a wire into dashes while the camera
    // turns, so there the cap rises towards maxAccum. Where the frame shows the edge (flat = 0:
    // the feature moved, or this is not a miss) the normal cap stays, so nothing trails.
    const float motionCap = mix(C.motionAccum, C.maxAccum, float(thin * flat * memOK) * C.thinMotion);
    // A texel-exact fetch (off = 0: a still view) has pow(0, falloff) = 0: no pow there (v22).
    const float  offK = (off > 0.0f || C.accumFalloff <= 0.0f) ? pow(off, C.accumFalloff) : 0.0f;
    // Flat settled areas (v38) average over kFlatAccum frames instead of stillAccum: leftover
    // grain from reflections, shadows and AO averages out. Detail and thin geometry keep stillAccum.
    const float  flatK    = (1.0f - smoothstep(0.015f, 0.04f, float(max3(B)))) * float(1.0h - thin);
    const float  stillCap = mix(C.stillAccum, max(kFlatAccum, C.stillAccum), flatK);
    const half   nCap = half(mix(C.maxAccum, motionCap, offK)
                           + (stillCap - C.maxAccum) * atRest);
    // Where content changed without motion vectors, history is kept short until it settles.
    const half   nLim = min(nCap, mix(half(stillCap), half(C.unsettledAccum), changed));
    half nPrev = hOn ? min(half(h.a) * half(C.stillAccum), nLim) * A.w : 0.0h;
    // Settled still share (v38): from maxAccum to stillAccum of clean weight on a proven-still pixel.
    const float stillR = saturate((float(nPrev) - C.maxAccum) / max(C.stillAccum - C.maxAccum, 1.0f)) * atRest;
    // Straight-edge share: object outlines always; any other clear edge by how short its history
    // is (1 fresh, 0 from maxAccum on: a settled still pixel has built the smooth edge itself).
    const float fresh = saturate(1.0f - float(nPrev) * C.invMaxAccum);

    // ---- object outlines (Tuning::edgeCoverage, edgeHistory) ------------------------------------
    // Where the 2x2 shows one object outline (pass 1's depth-step mask, a clear orientation at
    // render resolution) between two colours, two things change. Point samples of an edge are
    // all one side or the other, so a short history (motion, fresh pixels) shows the render
    // grid's stair steps; here this frame's value is rebuilt instead from a straight edge
    // through the 2x2: the bilinear brightness gives the edge's position and normal, and the
    // output pixel takes each side's colour by how much of it lies on that side. And the clip
    // box (rectification, below) always spans both sides' colours, so the smooth edge the
    // history has built up is not pulled back towards this frame's stepped samples each frame.
    // Any clear two-tone edge gets the rebuild while its history is short (edgeFresh, v19): creases
    // and hard painted edges show the same steps in motion and on newly revealed pixels. edgeAll
    // is that edge measure; edgeK is it on object outlines, which keep the rebuild and the wider
    // clip box at every history length.
    float  edgeK = 0.0f, edgeAll = 0.0f;
    bool   covOK = false;
    float3 curEdge = 0.0f;
    // Off object outlines the rebuild only counts while history is short (fresh > 0), so a settled
    // pixel there skips all of it (v22: placed after the history weight for that; same values).
    const bool  wantOutline = (C.edgeCoverage > 0.0f || C.edgeHistory > 0.0f) && (X.w > 0.0h || (kEdgeFreshOn && fresh > 0.0f));
    // (The kernel ramp, used by the footprint below; here because it decides the read that follows.)
    const float ramp = saturate(float(nPrev) * C.kernelRamp);
    // Edge orientation (double angle, x anisotropy): read only where the outline rebuild or the
    // edge-aligned footprint (ramp < 1) can use it. A settled pixel off outlines uses neither (v23).
    const float2 eDir = (wantOutline || (kAnisoOn && ramp < 1.0f) || kEdgeBox > 0.0f) ? tEdge.sample(sPxLinear, pr).xy : float2(0.0f);
    // The cheap factors are tested first: where any is zero, so is edgeAll.
    const float edgeAnisoLen = length(eDir);
    if (wantOutline && edgeAnisoLen > 0.4f)
    {
        const float4 y4 = float4(f00.x, f10.x, f01.x, f11.x);
        const float  lo = min(min(y4.x, y4.y), min(y4.z, y4.w));
        const float  hi = max(max(y4.x, y4.y), max(y4.z, y4.w));
        const float  r  = hi - lo;
        const float  rel = r / (hi + 0.02f);
        if (rel > 0.08f)
        {
            // Two-tone: every sample near one side or the other (an edge, not a gradient or texture).
            const float4 p    = (y4 - lo) / r;
            const float  tone = saturate(1.0f - 3.0f * dot(min(p, 1.0f - p), float4(0.25f)));
            edgeAll = tone * smoothstep(0.4f, 0.8f, edgeAnisoLen) * smoothstep(0.08f, 0.2f, rel);
            edgeK   = saturate(float(X.w)) * edgeAll;
            const float gx = edgeAll > 0.0f ? mix(y4.y - y4.x, y4.w - y4.z, qf.y) : 0.0f;   // bilinear gradient, per render px
            const float gy = edgeAll > 0.0f ? mix(y4.z - y4.x, y4.w - y4.y, qf.x) : 0.0f;
            const float g  = length(float2(gx, gy));
            if (edgeAll > 0.0f && C.edgeCoverage > 0.0f && g > 1.0e-4f)
            {
                const float2 nrm = float2(gx, gy) / g;
                const float  lc  = mix(mix(y4.x, y4.y, qf.x), mix(y4.z, y4.w, qf.x), qf.y);
                // The output pixel's width across the edge, in render px.
                const float  wn  = abs(nrm.x) / C.upscale.x + abs(nrm.y) / C.upscale.y;
                const float  cov = saturate(0.5f + (lc - 0.5f * (lo + hi)) / (g * wn));
                const float4 sh  = step(0.5f, p);                       // which side each sample is on
                const float  nh  = sh.x + sh.y + sh.z + sh.w;           // 1..3: lo and hi are both present
                const float3 cHi = (f00 * sh.x + f10 * sh.y + f01 * sh.z + f11 * sh.w) / nh;
                const float3 cLo = (f00 * (1.0f - sh.x) + f10 * (1.0f - sh.y) + f01 * (1.0f - sh.z) + f11 * (1.0f - sh.w)) / (4.0f - nh);
                curEdge = mix(cLo, cHi, cov);
                covOK   = true;
            }
        }
    }
    // Depth-exact outlines (v41): on an object outline, which of the four samples belong to the
    // nearer object is read from depth, not colour, so the straight-edge rebuild also works where
    // the two sides are similar in colour or textured (the colour test above skips those). The
    // edge runs through the 2x2 where the near/far share crosses one half, as above for brightness.
    if (wantOutline && X.w > 0.0h)
    {
        #define MTSR_Z(ox, oy) min(float(tDepth.read(uint2(clamp(i0 + int2(ox, oy), int2(0), iMax))).x), 60000.0f)
        const float4 z4 = float4(MTSR_Z(0, 0), MTSR_Z(1, 0), MTSR_Z(0, 1), MTSR_Z(1, 1));
        #undef MTSR_Z
        const float zLo = min(min(z4.x, z4.y), min(z4.z, z4.w));
        const float zHi = max(max(z4.x, z4.y), max(z4.z, z4.w));
        const float rel = (zHi - zLo) / max(zHi, 1.0e-6f);
        if (rel > C.depthTolerance)
        {
            const float conf = smoothstep(C.depthTolerance, 2.0f * C.depthTolerance, rel);
            const float4 p   = (zHi - z4) / (zHi - zLo);          // 1 nearest, 0 farthest
            const float  gx  = mix(p.y - p.x, p.w - p.z, qf.y);
            const float  gy  = mix(p.z - p.x, p.w - p.y, qf.x);
            const float  g   = length(float2(gx, gy));
            edgeK   = max(edgeK, saturate(float(X.w)) * conf);
            edgeAll = max(edgeAll, conf);
            if (C.edgeCoverage > 0.0f && g > 1.0e-4f)
            {
                const float2 nrm = float2(gx, gy) / g;
                const float  lc  = mix(mix(p.x, p.y, qf.x), mix(p.z, p.w, qf.x), qf.y);
                const float  wn  = abs(nrm.x) / C.upscale.x + abs(nrm.y) / C.upscale.y;
                const float  cov = saturate(0.5f + (lc - 0.5f) / (g * wn));
                const float4 sh  = step(0.5f, p);                  // near side; zLo and zHi both present
                const float  nh  = sh.x + sh.y + sh.z + sh.w;
                const float3 cN  = (f00 * sh.x + f10 * sh.y + f01 * sh.z + f11 * sh.w) / nh;
                const float3 cF  = (f00 * (1.0f - sh.x) + f10 * (1.0f - sh.y) + f01 * (1.0f - sh.z) + f11 * (1.0f - sh.w)) / (4.0f - nh);
                curEdge = mix(cF, cN, cov);
                covOK   = true;
            }
        }
    }

    // Not beside thin geometry in Performance mode (thinGuard, v24): a wire thinner than a render
    // pixel is not one edge between two sides, and the rebuild turns each sample that hits it into
    // a hard-edged blob.
    const float thinFree = 1.0f - C.thinGuard * float(thin * memOK);
    const float covK  = covOK ? C.edgeCoverage * max(edgeK, edgeAll * fresh * C.edgeFresh) * thinFree : 0.0f;

    // ---- this frame's contribution: the 2x2 input samples around the output pixel -------------
    // A Gaussian in *output* pixels, centred on the output pixel, evaluated at the true jittered
    // sample positions. With no history it is wide (a smooth upscale of one frame); as history
    // accumulates it narrows to ~0.45 px so each sample only lands where it was actually taken
    // and the accumulated image converges to a supersampled one.
    float kk = mix(C.kernelSoft, C.kernelSharp, ramp);
    const float2 dx = float2(qf.x, 1.0f - qf.x) * C.upscale.x;         // distances in output px
    const float2 dy = float2(qf.y, 1.0f - qf.y) * C.upscale.y;
    // v40: at ramp 1 the box below replaces the Gaussian entirely (mix by 1), so its four exps,
    // worked out on most of a settled screen and then dropped, are skipped there.
    const bool  boxOnly = kBoxOn && ramp >= 1.0f;
    float2 wx = boxOnly ? float2(0.0f) : exp(-kk * dx * dx);
    float2 wy = boxOnly ? float2(0.0f) : exp(-kk * dy * dy);
    // Once history exists the footprint turns from a Gaussian into a (soft-edged) box: a
    // supersampled reference averages the samples that fall inside the output pixel, weighted
    // equally, and a Gaussian both blurs across pixel borders and under-weights samples near
    // them. The box is the output pixel at native resolution and grows a little with the
    // upscale factor, where samples inside a single output pixel are too rare to rely on.
    float4 wAB = 0.0f; bool useAB = false;
    if (kBoxOn)
    {
        // Proven-still pixels narrow it back to the output pixel itself (kernelBoxStill). Such a
        // pixel has seen the whole jitter cycle on a texel-exact history, so enough samples land
        // inside it, and the wider box would only blend its neighbours' detail in. The narrowing
        // grows with the history from maxAccum to stillAccum, so detail fades in as the camera
        // stops instead of popping.
        float box = C.kernelBox;
        if (kBoxStillOn)
        {
            // v38: thin geometry too (grates, cables, rungs): the settled cycle has enough samples.
            box = mix(box, C.kernelBoxStill, stillR);
        }
        const float2 gx0 = wx, gy0 = wy;
        wx = mix(wx, saturate((box + 0.125f - dx) * 4.0f), ramp);
        wy = mix(wy, saturate((box + 0.125f - dy) * 4.0f), ramp);
        // Edge-aligned box on converged pixels: narrower across a clear edge, longer along it, so a
        // sample from the other side of the edge drops out and one further along it counts.
        const float eLen = length(eDir);
        const float aK   = kEdgeBox * ramp * smoothstep(0.4f, 0.8f, eLen);
        if (aK > 0.0f)
        {
            const float  c2 = eDir.x / eLen;
            const float  cs = sqrt(saturate(0.5f + 0.5f * c2)), sn = (eDir.y < 0.0f ? -1.0f : 1.0f) * sqrt(saturate(0.5f - 0.5f * c2));
            const float2 sx = float2(-qf.x, 1.0f - qf.x) * C.upscale.x, sy = float2(-qf.y, 1.0f - qf.y) * C.upscale.y;
            const float  bn = box * (1.0f - 0.5f * aK), bt = box * (1.0f + aK);
            #define MTSR_AW(X, Y) (saturate((bn + 0.125f - abs((X) * cs + (Y) * sn)) * 4.0f) * saturate((bt + 0.125f - abs((Y) * cs - (X) * sn)) * 4.0f))
            const float4 wa = float4(MTSR_AW(sx.x, sy.x), MTSR_AW(sx.y, sy.x), MTSR_AW(sx.x, sy.y), MTSR_AW(sx.y, sy.y));
            #undef MTSR_AW
            const float4 wg = float4(gx0.x * gy0.x, gx0.y * gy0.x, gx0.x * gy0.y, gx0.y * gy0.y);
            const float4 ws = float4(wx.x * wy.x, wx.y * wy.x, wx.x * wy.y, wx.y * wy.y);
            const float4 wn = mix(ws, mix(wg, wa, ramp), min(aK / max(ramp, 1.0e-4f), 1.0f));
            // Only if some sample still counts; otherwise the separable weights stand.
            if (wn.x + wn.y + wn.z + wn.w > 1.0e-3f) { wAB = wn; useAB = true; }
        }
    }
    half   w00 = half(wx.x * wy.x), w10 = half(wx.y * wy.x);
    half   w01 = half(wx.x * wy.y), w11 = half(wx.y * wy.y);
    if (useAB) { w00 = half(wAB.x); w10 = half(wAB.y); w01 = half(wAB.z); w11 = half(wAB.w); }
    // Edge-aligned footprint: where the neighbourhood has a clear orientation, stretch the
    // Gaussian along the edge and squeeze it across, so a sample on the other side of an edge
    // counts less and one further along the same edge counts more. With n the gradient
    // direction, d_n^2 - d_t^2 = (dx^2 - dy^2) cos 2t + 2 dx dy sin 2t, so the quadratic form
    // needs only the stored double-angle vector. Applied to the Gaussian part only: the box a
    // converged pixel uses is already the output pixel itself.
    // At ramp = 1 (history at kernelRampWeight or more: most pixels) the strength g is exactly 0
    // and every factor exp(0) = 1, so the four exps are skipped there (v22).
    if (kAnisoOn && ramp < 1.0f)
    {
        const float  g  = kk * C.edgeAniso * (1.0f - ramp);
        const float2 e  = eDir;
        const float2 sx = float2(-qf.x, 1.0f - qf.x) * C.upscale.x;    // signed offsets, output px
        const float2 sy = float2(-qf.y, 1.0f - qf.y) * C.upscale.y;
        // The exponent is positive for a sample along the edge, and far along it (the far corner at
        // 4x) the factor passed half's 65504 while that sample's own weight had shrunk to zero:
        // 0 x Inf = NaN, a black pixel on diagonal edges. Held to e^9, which no weight that still
        // counts ever reaches (at 3x and below the exponent stays under 8), and four of which
        // still sum inside half (v29).
        #define MTSR_ANISO(dxs, dys) exp(min(-g * (((dxs) * (dxs) - (dys) * (dys)) * e.x + 2.0f * (dxs) * (dys) * e.y), 9.0f))
        w00 *= half(MTSR_ANISO(sx.x, sy.x)); w10 *= half(MTSR_ANISO(sx.y, sy.x));
        w01 *= half(MTSR_ANISO(sx.x, sy.y)); w11 *= half(MTSR_ANISO(sx.y, sy.y));
        #undef MTSR_ANISO
    }
    const half   wSum = w00 + w10 + w01 + w11;
    // Normalised by the float sum of the very weights used: near white a 0.1% mismatch (a half
    // sum) moves the tonemapped value by 0.1%, which the inverse turns into 2x at 1000x white.
    const float  wSumF = float(w00) + float(w10) + float(w01) + float(w11);
    float3 curS = (f00 * float(w00) + f10 * float(w10) + f01 * float(w01) + f11 * float(w11)) / max(wSumF, 1.0e-4f);
    // Glints (v31): averaged tonemapped, one bright sample among dark ones is squashed to a dull
    // grey, so a small highlight loses most of its energy. Where one of the four is bright, the
    // same weights are applied in linear light instead, which keeps the highlight's brightness.
    const float yHi = max(max(f00.x, f10.x), max(f01.x, f11.x));
    if (yHi > 0.65f)
    {
        #define MTSR_LIN(f) tonemapInverseF(yCoCgToRgbF(f))
        const float3 lin = (MTSR_LIN(f00) * float(w00) + MTSR_LIN(f10) * float(w10)
                          + MTSR_LIN(f01) * float(w01) + MTSR_LIN(f11) * float(w11)) / max(wSumF, 1.0e-4f);
        #undef MTSR_LIN
        curS = mix(curS, rgbToYCoCgF(tonemapF(lin)), smoothstep(0.65f, 0.75f, yHi));
    }
    // Fresh pixels (v46): with little or no history (newly revealed areas, a camera cut, the first
    // frames) the soft Gaussian over the 2x2 above is all the output has, and it shows the render
    // grid blurred. There, this frame's value comes instead from a Lanczos-2 over the 12 render
    // samples around the output pixel (the 4x4 without its corners), stretched along a clear edge
    // (pass 1's orientation) so an edge is interpolated along its length, not across it. Samples
    // on another surface than the one nearest the output pixel (view depth off by more than
    // depthTolerance) are left out, so background colour does not bleed into a foreground edge.
    // Held to the 2x2's range: the negative lobes cannot ring. Fades out as the kernel ramps up.
    const float dirK = kFreshDir * (1.0f - ramp);
    if (dirK > 0.0f && wSumF > 1.0e-3f)
    {
        float2 nD = float2(1.0f, 0.0f);         // across the edge (the gradient direction)
        float  an = 0.0f;
        if (edgeAnisoLen > 1.0e-3f)
        {
            const float c2 = eDir.x / edgeAnisoLen;
            nD = float2(sqrt(saturate(0.5f + 0.5f * c2)), (eDir.y < 0.0f ? -1.0f : 1.0f) * sqrt(saturate(0.5f - 0.5f * c2)));
            an = saturate(edgeAnisoLen);
        }
        const float  sT   = 1.0f / (1.0f + kFreshLong * an);
        const int2   iN   = i0 + int2(qf >= 0.5f);                         // the sample nearest the output pixel
        const float  zRef = min(float(tDepth.read(uint2(clamp(iN, int2(0), iMax))).x), 60000.0f);
        const float  tol  = C.depthTolerance;
        float3 numD = 0.0f; float denD = 0.0f;
        for (int oy = -1; oy <= 2; ++oy)
            for (int ox = -1; ox <= 2; ++ox)
            {
                if ((ox == -1 || ox == 2) && (oy == -1 || oy == 2)) continue;
                const int2   it = clamp(i0 + int2(ox, oy), int2(0), iMax);
                const float2 d  = float2(i0 + int2(ox, oy)) + 0.5f - pr;  // render px
                const float  dn = dot(d, nD), dt = (d.y * nD.x - d.x * nD.y) * sT;
                float w = lanczos2(sqrt(dn * dn + dt * dt));
                if (w == 0.0f) continue;
                const float z = min(float(tDepth.read(uint2(it)).x), 60000.0f);
                w *= 1.0f - smoothstep(tol, 2.0f * tol, abs(z - zRef) / max(max(z, zRef), 1.0e-6f));
                if (w == 0.0f) continue;
                const bool   in2 = ox >= 0 && ox <= 1 && oy >= 0 && oy <= 1;
                const float3 c   = in2 ? (oy == 0 ? (ox == 0 ? f00 : f10) : (ox == 0 ? f01 : f11))
                                       : encodeColorF(tColor.read(uint2(it)).rgb, ex);
                numD += w * c; denD += w;
            }
        // Too little positive weight (only far, negative-lobe taps on the same surface) keeps the Gaussian.
        if (denD > 0.25f)
        {
            const float3 lo4 = min(min(f00, f10), min(f01, f11)), hi4 = max(max(f00, f10), max(f01, f11));
            curS = mix(curS, clamp(numD / denD, lo4, hi4), dirK);
        }
    }
    // Sharp reconstruction (v38): on settled still pixels this frame's value is pushed away from a
    // bilinear blend of the same four samples (box minus tent: a negative lobe at the sample level),
    // held to the samples' own range so nothing overshoots. Over the jitter cycle this converges to
    // a sharper supersampled image built from real sub-pixel samples, not boosted contrast.
    if (stillR > 0.0f && wSumF > 1.0e-3f)
    {
        const float4 wb   = float4((1.0f - qf.x) * (1.0f - qf.y), qf.x * (1.0f - qf.y), (1.0f - qf.x) * qf.y, qf.x * qf.y);
        const float3 wide = f00 * wb.x + f10 * wb.y + f01 * wb.z + f11 * wb.w;
        const float3 lo4  = min(min(f00, f10), min(f01, f11)), hi4 = max(max(f00, f10), max(f01, f11));
        curS = clamp(curS + kRecon * stillR * (curS - wide), lo4, hi4);
    }
    const float3 cur  = covK > 0.0f ? mix(curS, curEdge, covK) : curS;     // object outline: straight-edge value
    const half   wCur = min(wSum, 1.0h);          // one frame is worth at most one sample
    // Sharper rebuild on settled pixels (v41): a Lanczos-2 filter in output pixels over the 3x3 render
    // samples around the nearest one, with its small negative lobe. It is added to the history as a
    // weighted sum (sum w c and sum w, below), so over the jitter cycle a still pixel converges to
    // the Lanczos-filtered supersampled image instead of the box-filtered one: finer detail, no
    // sharpening halo. Only on long histories, where one frame's sum (which can be near zero when no
    // sample lies close) cannot move the result much.
    float3 numL = 0.0f; float denL = 0.0f;
    if (stillR > 0.0f)
    {
        if (all(C.upscale >= 2.0f))
        {
            // v45: from 2x up, every tap outside the 2x2 around the output pixel lies a render pixel
            // or more away, which is 2 output pixels or more, where Lanczos-2 is exactly zero. Only
            // those four count: 4 reads and encodes instead of 9, 6 weights instead of 12. (Read and
            // encoded here again, in this form: reusing the values above changes the last bit.)
            const float3 r00 = tColor.read(uint2(clamp(i0,              int2(0), iMax))).rgb;
            const float3 r10 = tColor.read(uint2(clamp(i0 + int2(1, 0), int2(0), iMax))).rgb;
            const float3 r01 = tColor.read(uint2(clamp(i0 + int2(0, 1), int2(0), iMax))).rgb;
            const float3 r11 = tColor.read(uint2(clamp(i0 + int2(1, 1), int2(0), iMax))).rgb;
            for (int jy = 0; jy <= 1; ++jy)
            {
                const float ly = lanczos2((float(i0.y + jy) + 0.5f - pr.y) * C.upscale.y);
                if (ly == 0.0f) continue;
                for (int jx = 0; jx <= 1; ++jx)
                {
                    const float w = ly * lanczos2((float(i0.x + jx) + 0.5f - pr.x) * C.upscale.x);
                    if (w == 0.0f) continue;
                    numL += w * encodeColorF(jy == 0 ? (jx == 0 ? r00 : r10) : (jx == 0 ? r01 : r11), ex);
                    denL += w;
                }
            }
        }
        else
        {
            // Below 2x any of the 3x3 can count. v45: the nine texels are read up front, not one by
            // one behind each weight's zero test, so the weighting below is plain arithmetic.
            const int2 ic = int2(floor(pr));
            float3 r9[9];
            for (int oy = -1; oy <= 1; ++oy)
                for (int ox = -1; ox <= 1; ++ox)
                    r9[(oy + 1) * 3 + ox + 1] = tColor.read(uint2(clamp(ic + int2(ox, oy), int2(0), iMax))).rgb;
            for (int oy = -1; oy <= 1; ++oy)
            {
                const float ly = lanczos2((float(ic.y + oy) + 0.5f - pr.y) * C.upscale.y);
                if (ly == 0.0f) continue;
                for (int ox = -1; ox <= 1; ++ox)
                {
                    const float w = ly * lanczos2((float(ic.x + ox) + 0.5f - pr.x) * C.upscale.x);
                    if (w == 0.0f) continue;
                    numL += w * encodeColorF(r9[(oy + 1) * 3 + ox + 1], ex);
                    denL += w;
                }
            }
        }
    }

    // ---- rectification: clip history towards the box centre (variance clipping) ---------------
    // Skipped where the history has no weight (newly revealed, off screen, reset): it only shapes
    // the history value and its weight, and the blend below then uses neither (v23).
    float3 hy = 0.0f;
    if (nPrev > 0.0h)
    {
    hy = rgbToYCoCgF(h.rgb);
    half3 ctr = A.xyz;
    half3 ext = B * half(C.boxGamma) + (1.0h / 512.0h);
    // Settled: more clean weight than any moving pixel can hold (so the fetch is texel-exact
    // and has been for a while) and nothing receded. The box of such a pixel still wobbles
    // with the jitter phase, and between the phases that hit a thin feature it closes on the
    // converged history. Widen it there; in motion the weight cap keeps this at exactly zero.
    const half settled = saturate(nPrev * half(C.invMaxAccum) - 1.0h) * (1.0h - X.z);
    ext *= 1.0h + half(C.stillWiden) * settled;
    // The box above is filtered over time, which is what lets a feature that only some jitter
    // phases hit stay in the image. It also means the box remembers: when something moves
    // without telling the motion vectors (a first-person weapon, an animated texture, a
    // particle), its old colour stays "allowed" where it used to be for several frames, and
    // the history keeps it: a ghost. So the remembered box is never allowed to reach beyond
    // what this frame actually shows here: the range of the four samples around this output
    // pixel. Where nothing nearer was around last frame (receded = 0) that range is widened by
    // this frame's 3x3 spread and by the remembered box, which is what keeps detail finer than
    // the render grid; where something was, the four samples alone decide.
    if (C.rangeSlack >= 0.0f)
    {
        const half  open = 1.0h - X.z;
        const half3 sLo  = min(min(c00, c10), min(c01, c11));
        const half3 sHi  = max(max(c00, c10), max(c01, c11));
        // The remembered share of the slack is measured from the box centre, not from the
        // samples: where a pattern finer than the render grid makes this frame's samples all
        // land on one phase, the centre lies outside their range, and slack measured from the
        // samples would cut the box on the far side and clip correct history every frame.
        // With rangeHold = 1 the remembered box is therefore untouched wherever nothing receded.
        const half3 off0 = abs(ctr - clamp(ctr, sLo, sHi));
        // The remembered share protects detail that has converged under a texel-exact fetch.
        // In motion the history is short and resampled, and the remembered box only keeps
        // colours that have left (animated textures, particles), so it is not granted there.
        // ... except where this frame's neighbourhood is much flatter than the box remembers: then
        // the samples missed something thinner than the render grid (a wire, a glint) and only the
        // memory can keep it. Where this frame shows as much structure as the box holds (a moved
        // edge, a texture), the frame itself says which colours are still there.
        const half  missed = saturate(1.0h - half(C.missedRatio) * 0.5h * X.y / (max3(B) + (1.0h / 256.0h)));
        // ... and beside thin geometry seen in the last few frames (pass 1, `thin` above), where the
        // samples miss a wire for several frames running and the frame itself cannot say it is there.
        // Only as far as this frame's samples are flatter than the remembered box (they missed
        // the wire): a thin object that really moved still shows its edge here and keeps the
        // strict hold, so its old position does not trail.
        // (`flat`, computed above with the weight cap.)
        const half  thinK = thin * flat * half(C.thinHold);
        // Slow movement (an idle sway, a drifting camera) keeps the remembered range too: anything that
        // left without motion vectors can only trail by as far as things move, under a pixel here.
        const half  slowK = half(1.0f - smoothstep(kSlowLo, kSlowHi, length(mv * C.displaySize)));
        // memOK (v44): no remembered range at all where the change test cannot work.
        const half  hold = half(C.rangeHold) * mix(max(max(max(half(C.moveHold), slowK), missed), thinK), 1.0h, half(atRest)) * (1.0h - changed) * memOK;
        const half3 sl   = (0.5h * X.y * half(C.rangeSlack) + (ext + off0) * hold) * open + (1.0h / 512.0h);
        const half3 rLo = sLo - sl;
        const half3 rHi = sHi + sl;
        const half3 bLo = clamp(ctr - ext, rLo, rHi);
        const half3 bHi = clamp(ctr + ext, rLo, rHi);
        ctr = 0.5h * (bLo + bHi);
        ext = 0.5h * (bHi - bLo) + (1.0h / 1024.0h);
    }
    // On an object outline the box always spans both sides' colours (see edgeK above): a history
    // that has converged on a smooth edge is a mix of exactly those two, and clipping it towards
    // this frame's stepped samples is what re-steps it, most in motion. Not where content
    // changed without motion vectors: there the strict box is what removes the old colour.
    if (edgeK > 0.0f && C.edgeHistory > 0.0f)
    {
        const half  eh  = half(edgeK * C.edgeHistory) * (1.0h - changed);
        const half3 sLo = min(min(c00, c10), min(c01, c11));
        const half3 sHi = max(max(c00, c10), max(c01, c11));
        const half3 lo  = mix(ctr - ext, min(ctr - ext, sLo), eh);
        const half3 hi  = mix(ctr + ext, max(ctr + ext, sHi), eh);
        ctr = 0.5h * (lo + hi);
        ext = 0.5h * (hi - lo) + (1.0h / 1024.0h);
    }
    // Split clip (v31): only the history's low frequencies are tested against the box. The fine
    // detail on top (cubic minus the five-tap mean) is what motion resampling keeps re-deriving
    // and the box, filtered over this frame's coarse samples, cannot judge; it is added back in
    // full while the low part was inside or near the box, and fades out from 1 to 2.5 box widths.
    const float3 hyLow = rgbToYCoCgF(hLow);
    const float3 hDet  = hy - hyLow;
    const float3 dlt = hyLow - float3(ctr);
    const half   m   = half(min(max3(abs(dlt) / float3(ext)), 65504.0f));
    if (m > 1.0h)
    {
        // Still views keep part of the unclipped history (stillKeep): proven static (atRest:
        // texel-exact fetch, and the block matched its same-jitter frame, so nothing in it
        // moves) with at least maxAccum of clean weight, so a fresh or changed pixel is still
        // clipped in full. The 'receded' flag is not used here: a wire thinner than a render
        // pixel drops in and out of the depth samples, which raises it all along the wire.
        // Only where there is fine detail to protect (a remembered box wider than a flat area's,
        // or thin geometry nearby), and only for near misses (up to 4 box widths, none from 8):
        // faint smoke drifting across a flat sky trips the per-block change test in some blocks
        // and not others, and an unconditional keep held its old image in the blocks judged still,
        // which showed as squares of stale smoke (v20).
        const half detail = max(smoothstep(0.01h, 0.03h, max3(B)), thin);
        const half near   = saturate(2.0h - 0.25h * m);
        const half keep = half(C.stillKeep) * half(atRest) * saturate(nPrev * half(C.invMaxAccum)) * detail * near;
        const float detK = 1.0f - smoothstep(1.0f, 2.5f, float(m));
        hy = mix(float3(ctr) + dlt / float(m) + hDet * detK, hy, float(keep));
        // A history that needed clipping is evidence of a mismatch: forget part of its weight
        // so the kernel widens and the pixel re-converges instead of trailing a ghost.
        // A history far outside the box (more than twice its width, and more than 2% brightness
        // off, so a flat area's tiny box is not reset by noise) is not a near miss but something
        // that left without motion vectors (smoke, a flash, a moving shadow): it forfeits the rest
        // of its weight too, fully at four box widths, and this frame's samples take over at once
        // instead of a smear fading over several frames (ghostReject, v19).
        // Not beside thin geometry in Performance mode (thinGuard, v24): on a frame whose samples
        // missed a wire, the wire's own history is this far from the sky around it.
        const float ghost = C.ghostReject * saturate(0.5f * (float(m) - 2.0f)) * saturate(50.0f * max3(abs(dlt)) - 1.0f) * thinFree;
        const half  drop  = half(mix(C.clipDistrust, 1.0f, ghost));
        nPrev *= max(1.0h - drop * (1.0h - 1.0h / m) * (1.0h - keep), 0.0h);
    }
    }

    // ---- normalised accumulation: out = (history * N + current * w) / (N + w) -----------------
    float3 outY = cur;
    half   n    = wCur;
    if (nPrev > 0.0h)
    {
        // The Lanczos share: settled still pixels, off object outlines (they keep the straight edge),
        // and only while the history (after any clip above) is still long.
        const float sL  = stillR * (1.0f - covK) * saturate(2.0f * float(nPrev) * C.invMaxAccum - 1.0f);
        const float num0 = float(wCur);
        const float den = max(mix(num0, denL, sL), -0.25f * float(nPrev));
        const float3 num = mix(cur * num0, numL, sL);
        n    = half(float(nPrev) + den);
        outY = (hy * float(nPrev) + num) / (float(nPrev) + den);   // same weights, float sum
        n    = min(n, nLim);
    }
    const float3 outT = saturate(yCoCgToRgbF(outY));   // tonemapped RGB
    // Stored as exposed linear colour (see sampleHistory).
    tHistoryOut.write(half4(half3(min(tonemapInverseF(outT), kMaxExposed)), n * half(C.invStillAccum)), gid);
    if (kResolveWritesOutput)   // sharpening off: one pass writes history and final output
        tOutput.write(outputColor(outT, C.invExposure, C.outputMax), gid);
}

// ---------------------------------------------------------------------------------------------
// Pass 3 (optional) — contrast-limited sharpen, history -> output.
//
// A negative-lobe cross filter whose lobe is limited per pixel so the result can never leave
// the local min/max (the limiter idea is from AMD's RCAS). It reads the history we just wrote
// and writes the engine's output texture, so it doubles as the "copy to output" and costs no
// extra intermediate target.
// ---------------------------------------------------------------------------------------------

// The 3x3 neighbourhood's value at d on its ring (one component of d is +-1, the other in
// [-1, 1]): linear between the axis neighbour on that side and the diagonal beside it.
static inline float3 ringAt(float2 d, float3 n, float3 s, float3 w, float3 e,
                            float3 nw, float3 ne, float3 sw, float3 se)
{
    if (abs(d.x) >= abs(d.y))
    {
        const float3 ax = d.x > 0.0f ? e : w;
        const float3 dg = d.x > 0.0f ? (d.y > 0.0f ? se : ne) : (d.y > 0.0f ? sw : nw);
        return mix(ax, dg, abs(d.y));
    }
    const float3 ax = d.y > 0.0f ? s : n;
    const float3 dg = d.y > 0.0f ? (d.x > 0.0f ? se : sw) : (d.x > 0.0f ? ne : nw);
    return mix(ax, dg, abs(d.x));
}

// v40: the sharpen pass's history taps, tonemapped, from the threadgroup's shared tile where the
// tap lies inside it (the group plus a one-pixel border), else read directly. Same values either way.
#define MTSR_SHARP_TG_MAX 16
static inline float3 sharpenTap(threadgroup const packed_float3* tile, bool on, int tw, int2 lt,
                                texture2d<half, access::sample> t, int2 ip, int2 iMax, int2 o)
{
    if (on && all(abs(o) <= 1)) return float3(tile[(lt.y + o.y) * tw + lt.x + o.x]);
    return tonemapF(float3(t.read(uint2(clamp(ip + o, int2(0), iMax))).rgb));
}

kernel void tsr_sharpen(
    texture2d<half,  access::sample> tHistory [[texture(0)]],
    texture2d<float, access::write>  tOutput  [[texture(1)]],
    texture2d<half,  access::sample> tAux     [[texture(2)]],   // RGBA8 render res: w = object outline (pass 1)
    texture2d<float, access::sample> tEdge    [[texture(3)]],   // RG8Snorm render res: edge orientation (pass 1)
    constant TSRConstants&         C        [[buffer(0)]],
    ushort2                        gid      [[thread_position_in_grid]],
    ushort2                        lid      [[thread_position_in_threadgroup]])
{
    const int2 ip   = int2(gid);
    const int2 iMax = int2(C.displaySize) - 1;
    // History is exposed linear; the limiter works on tonemapped values, in float (see the float
    // colour path: in half every highlight would read as the same value).
    // v40: each history pixel of the group and its one-pixel border is read and tonemapped once,
    // into threadgroup memory, instead of once per tap (5 to 9 times, more along edges). Every
    // thread of the group loads, so the size test comes after the barrier.
    threadgroup packed_float3 tile[(MTSR_SHARP_TG_MAX + 2) * (MTSR_SHARP_TG_MAX + 2)];
    const ushort2 tgs = ushort2(kSharpenTGW, kSharpenTGH);
    const bool tileOn = kSharpenTGW <= MTSR_SHARP_TG_MAX && kSharpenTGH <= MTSR_SHARP_TG_MAX;
    const int  tw     = int(tgs.x) + 2;
    const int2 lt     = int2(lid) + 1;
    // v45: each thread loads its own texel (and keeps its weight from that one read, which used to
    // be a second read of the same texel); the border ring is shared out by thread number.
    half aH = 0.0h;
    if (tileOn)
    {
        const int2  org = ip - int2(lid) - 1;
        // clamp(ip), not gid: threads past the display edge still fill their slot.
        const half4 own = tHistory.read(uint2(clamp(ip, int2(0), iMax)));
        aH = own.a;
        tile[lt.y * tw + lt.x] = packed_float3(tonemapF(float3(own.rgb)));
        // Ring slots in order: top row, bottom row, left column, right column.
        const int th = int(tgs.y), nB = 2 * tw + 2 * th, nThr = int(tgs.x) * th;
        for (int b = int(lid.y) * int(tgs.x) + int(lid.x); b < nB; b += nThr)
        {
            const int  r  = b - 2 * tw;
            const int2 bt = b < tw ? int2(b, 0) : r < 0 ? int2(b - tw, th + 1)
                          : r < th ? int2(0, r + 1) : int2(tw - 1, r - th + 1);
            tile[bt.y * tw + bt.x] = packed_float3(tonemapF(float3(tHistory.read(uint2(clamp(org + bt, int2(0), iMax))).rgb)));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (any(float2(gid) >= C.displaySize)) return;      // whole threadgroups, as tsr_resolve
    if (!tileOn) aH = tHistory.read(gid).a;             // groups larger than 16 on a side
    #define MTSR_TAP(o) sharpenTap(tile, tileOn, tw, lt, tHistory, ip, iMax, (o))
    float3 c = MTSR_TAP(int2(0));
    float3 n = MTSR_TAP(int2( 0, -1)), s = MTSR_TAP(int2( 0, 1));
    float3 w = MTSR_TAP(int2(-1,  0)), e = MTSR_TAP(int2( 1, 0));
    const float3 kY = float3(0.25f, 0.5f, 0.25f);

    // ---- edge smoothing (Tuning::edgeSmooth, edgeSmoothNative, edgeSmoothTexture, sharpenEdge) --
    // Where the 3x3 holds one clear, contrasted edge, average the pixel with the image along the
    // edge (a stair step becomes a slope, a dotted wire a line) and let the limiter below sharpen
    // across the edge only (the cross-shaped ring would pick the steps out again). Texture is
    // left alone: its gradients point every way, so the structure tensor of the four 2x2 cells
    // has low coherence. Full smoothing only on object outlines (a depth step, pass 1), where
    // stair steps come from; painted lines (letters, texture) are already filtered by the mip
    // maps and get edgeSmoothTexture of it. Across-only sharpening applies on every clear line.
    // C.edgeSmooth already includes the upscale growth.
    // Brightness of the five taps (tonemapped values, so a highlight weighs no more than it looks).
    // Worked out once; only the edge path below, where it changes the taps, works it out again.
    float yc = dot(c, kY), yn = dot(n, kY), ys = dot(s, kY), yw = dot(w, kY), ye = dot(e, kY);
    // v40: where the five taps differ by less than the output can show (each channel's spread under
    // 1/16384 of its own value, scaled down further towards white, where the inverse tonemap
    // stretches it), neither the smoothing (it needs contrast) nor the limiter (at most 3x the
    // spread) can change the pixel: it is written as it is.
    {
        const float3 lo3 = min(min(min(n, s), min(w, e)), c), hi3 = max(max(max(n, s), max(w, e)), c);
        if (all(hi3 - lo3 <= c * ((1.0f / 16384.0f) * (1.0f - max3(c)))))
        {
            if (!kSmoothOnly) tOutput.write(outputColor(c, C.invExposure, C.outputMax), gid);
            return;
        }
    }
    bool smoothed = false;
    float stairCalm = 0.0f;   // v37: share of the sharpening an along-edge smoothed pixel gives up
    if (C.sharpenEdge > 0.0f || C.edgeSmooth > 0.0f)
    {
        const float y0 = yc, yN = yn, yS = ys, yW = yw, yE = ye;
        const float hi5 = max(max(max(yN, yS), max(yW, yE)), y0);
        const float lo5 = min(min(min(yN, yS), min(yW, yE)), y0);
        // The same scene position on the render lattice, as tsr_resolve reads it.
        const float2 pr = clamp((float2(gid) + 0.5f) * C.invDisplaySize * C.renderSize - C.jitter,
                                float2(0.5f), C.renderSize - 0.5f);
        // Object outline share (pass 1's aux.w), or -1 where the five taps are too flat to hold an edge.
        // With sharpenEdge on, the tensor below runs whatever the share is and only a clear line
        // (edge > 0) uses it, so it is read there instead of on every contrasted pixel (v22).
        const bool  contrast = hi5 - lo5 > 0.08f * (hi5 + 0.02f);
        const bool  lazy     = C.sharpenEdge > 0.0f;
        const float2 eRender = tEdge.sample(sPxLinear, pr).xy;
        float outline = contrast ? float(tAux.sample(sPxLinear, pr).w) : -1.0f;
        // Smoothing along the line: full on outlines, edgeSmoothTexture on painted lines. Sharpening
        // across the line: every clear line (v17). Thin painted lines narrower than a render pixel
        // (seams, rims) come out as beads one render pixel apart, and the cross-shaped ring, two of
        // whose taps lie along the line, picked each bead out.
        if (contrast && (lazy || C.edgeSmooth * mix(C.edgeSmoothTexture, 1.0f, outline) > 0.0f))
        {
            const float3 nw = MTSR_TAP(int2(-1, -1)), ne = MTSR_TAP(int2(1, -1));
            const float3 sw = MTSR_TAP(int2(-1,  1)), se = MTSR_TAP(int2(1,  1));
            const float yNW = dot(nw, kY), yNE = dot(ne, kY), ySW = dot(sw, kY), ySE = dot(se, kY);
            // Structure tensor of the four cells (corners: top-left, top-right, bottom-left,
            // bottom-right; y grows downwards, as the taps do).
            float jxx = 0.0f, jyy = 0.0f, jxy = 0.0f;
            #define MTSR_CELL(tl, tr, bl, br) { const float gx = 0.5f * ((tr) - (tl) + (br) - (bl)); \
                                                const float gy = 0.5f * ((bl) - (tl) + (br) - (tr)); \
                                                jxx += gx * gx; jyy += gy * gy; jxy += gx * gy; }
            MTSR_CELL(yNW, yN, yW, y0) MTSR_CELL(yN, yNE, y0, yE) MTSR_CELL(yW, y0, ySW, yS) MTSR_CELL(y0, yE, yS, ySE)
            #undef MTSR_CELL
            const float  tr  = jxx + jyy + 1.0e-8f;
            const float2 v3  = float2(jxx - jyy, 2.0f * jxy) / tr;      // anisotropy x (cos 2t, sin 2t)
            const float  coh = length(v3);                               // 1: every gradient along one axis
            const float  hi  = max(hi5, max(max(yNW, yNE), max(ySW, ySE)));
            const float  lo  = min(lo5, min(min(yNW, yNE), min(ySW, ySE)));
            const float  edge = smoothstep(0.45f, 0.85f, coh) * smoothstep(0.12f, 0.35f, (hi - lo) / (hi + 0.02f));
            if (edge > 0.0f)
            {
                // Direction: this 3x3's tensor plus pass 1's at render resolution, whose window is
                // the upscale factor wider and so steadier on shallow edges. Both are double-angle
                // vectors, so they add; the edge runs across the gradient direction.
                float2 v = v3 + eRender;
                v = v / max(length(v), 1.0e-6f);
                const float2 nd = float2(sqrt(saturate(0.5f + 0.5f * v.x)), copysign(sqrt(saturate(0.5f - 0.5f * v.x)), v.y));
                const float2 td = float2(-nd.y, nd.x);
                // Across: the two sides of the edge, on the 3x3 ring.
                const float2 nr = nd / max(abs(nd.x), abs(nd.y));
                const float3 pA = ringAt(nr, n, s, w, e, nw, ne, sw, se);
                const float3 pB = ringAt(-nr, n, s, w, e, nw, ne, sw, se);
                // Along: one pixel per step on the edge's major axis. A shallow edge's stairs are
                // about 1/slope pixels long, and an average over one stair is a slope, so reach
                // half a stair each way (1 to 4 pixels). Nearer taps weigh more (a tent): a far tap
                // lands a little off the edge whenever the direction is a little off, and equal
                // weights blurred outlines (v13). A tap whose brightness is not between the two
                // sides (with this pixel) has left the edge (a corner, other content): stop.
                const float smoothShare = mix(C.edgeSmoothTexture, 1.0f, outline);
                const float sm = C.edgeSmooth * smoothShare * edge;
                if (sm > 0.0f)
                {
                    const float2 ta    = td / max(abs(td.x), abs(td.y));
                    // Painted lines have no render-grid stairs, only beads one render pixel (2 output
                    // pixels at 2x) apart, which 2 taps each way join: half the reads (v18).
                    // Long, shallow outlines (a roof line, a wire, the horizon) have stairs up to 16
                    // pixels long; reaching half of one (8 pixels) turns them into an even slope, as
                    // SMAA's long-edge search does (v21). Only where the edge is certain (edge > 0.75):
                    // a far tap lands off the edge when the direction is a little off.
                    const float  rMax  = outline >= 0.5f ? (edge > 0.75f ? 8.0f : 4.0f) : 2.0f;
                    const int    reach = int(clamp(rint(0.5f / max(min(abs(ta.x), abs(ta.y)), 0.0625f)), 1.0f, rMax));
                    const float  yA = dot(pA, kY), yB = dot(pB, kY);
                    const float  bLo = min(min(yA, yB), y0), bHi = max(max(yA, yB), y0);
                    const float  margin = 0.25f * (bHi - bLo) + 0.01f;
                    // A tap sits on a texel centre along the edge's major axis (ta is +-1 there) and
                    // between two texels along the other. The two are tonemapped first and blended
                    // after (v29): a bilinear fetch blends them in linear light, where one very
                    // bright texel (a lamp, the sun's edge) outweighs its neighbour whatever the
                    // weights, and the smoothing drew a bright fringe along the outline.
                    const int2  minorStep = abs(td.x) >= abs(td.y) ? int2(0, 1) : int2(1, 0);
                    const float tent = 1.0f / float(reach + 1);
                    float3 sum = c;
                    float  cnt = 1.0f;
                    for (int side = -1; side <= 1; side += 2)
                        for (int k = 1; k <= reach; ++k)
                        {
                            const float2 q  = float2(gid) + float(side * k) * ta;        // in texel indices
                            const int2   q0 = int2(floor(q));
                            const float  fr = dot(q - float2(q0), float2(minorStep));
                            // Both texels are fetched whether or not the second counts (v45): a fetch
                            // behind a per-pixel test costs more than the fetch itself.
                            const float3 t0 = MTSR_TAP(q0 - ip);
                            const float3 t1 = MTSR_TAP(q0 + minorStep - ip);
                            const float3 t  = fr > 0.0f ? mix(t0, t1, fr) : t0;
                            const float  yt = dot(t, kY);
                            if (yt < bLo - margin || yt > bHi + margin) break;
                            const float wt = 1.0f - float(k) * tent;
                            sum += t * wt;
                            cnt += wt;
                        }
                    c = mix(c, sum / cnt, sm);
                    smoothed = true;
                    stairCalm = kStairCalm * smoothShare * edge;
                }
                const float m = C.sharpenEdge * edge;
                if (m > 0.0f)
                {
                    n = mix(n, pA, m); w = mix(w, pA, m);
                    s = mix(s, pB, m); e = mix(e, pB, m);
                }
                yc = dot(c, kY); yn = dot(n, kY); ys = dot(s, kY); yw = dot(w, kY); ye = dot(e, kY);
            }
        }
    }
    #undef MTSR_TAP
    // Sharpening off: sharpness is 0, so the limiter below would hand c back unchanged. Pixels the
    // smoothing left alone keep the resolve's output (written from float, before the half history).
    if (kSmoothOnly)
    {
        if (smoothed) tOutput.write(outputColor(c, C.invExposure, C.outputMax), gid);
        return;
    }

    // Ceiling for the result. In this space 1 is infinitely bright, so a result that reached it
    // would come back as a blinding pixel (a firefly for any bloom that runs after us); the
    // limiter solves against this ceiling instead, and no channel is pushed past it.
    constexpr float kCeil = 0.99f;
    // Strength follows the blur this pixel carries. Its history weight after this frame says
    // how settled it is (Tuning::sharpenMoving/Still, from a moving pixel's cap to maxAccum), and
    // the same weight gives the reconstruction Gaussian the resolve used for it: wide with no
    // history, narrowing to sharpSigma as history builds (the resolve's own ramp, on the weight
    // before this frame). Undoing a Gaussian takes sharpening in proportion to its variance, so
    // the gain scales by variance(now) / variance(settled) = kernelSharp / kernel(now): 1 on
    // settled pixels, (softSigma x upscale / sharpSigma)^2 on fresh ones. The limiter caps it.
    const float nAcc   = float(aH) * C.stillAccum;
    const float lo     = C.motionAccum + 1.0f;
    const float settle = saturate((nAcc - lo) / max(C.maxAccum - lo, 1.0f));
    const float ramp   = saturate(max(nAcc - 1.0f, 0.0f) * C.kernelRamp);
    const float blur   = C.kernelSharp / max(mix(C.kernelSoft, C.kernelSharp, ramp), 1.0e-6f);
    float gain = C.sharpness * mix(C.sharpenMoving, C.sharpenStill, settle) * mix(1.0f, blur, C.sharpenBlur);
    if (C.sharpenNoise > 0.0f)
    {
        // A pixel brighter or darker than all four neighbours by most of their range is a spike
        // (noise, a stray sample), not an edge: an edge has neighbours on both sides of it.
        const float range = max(max(max(yn, ys), max(yw, ye)), yc) - min(min(min(yn, ys), min(yw, ye)), yc);
        const float spike = saturate(abs(0.25f * (yn + ys + yw + ye) - yc) / max(range, 1.0e-4f));
        gain *= 1.0f - C.sharpenNoise * spike;
    }
    // v37: sharpening across a smoothed outline pushes each pixel's coverage back towards one side
    // or the other, which rebuilds the stairs the smoothing just evened out. There it holds back.
    gain *= 1.0f - stairCalm;
    // v38: settled pixels already carry the resolve's sample-level sharpening; keep a light touch here.
    gain *= mix(1.0f, kPostKeep, saturate((nAcc - C.maxAccum) / max(C.stillAccum - C.maxAccum, 1.0f)));
    gain = min(gain, 1.0f);

    // Limiter (AMD's RCAS): the largest negative lobe that keeps the result between 0 and the
    // ceiling, solved from the ring's min/max; then capped at 0.1875 and scaled by the strength.
    // The ceiling divisor is held below zero (v28): with every neighbour above the ceiling it
    // turned positive, and at one brightness exactly zero under a zero numerator (0 / 0).
    float3 outT;
    if (kSharpenLumaOn)
    {
        // Brightness only. The limiter works on brightness too, not on whichever colour channel
        // is nearest its end of the range, so saturated and bright surfaces get their full
        // strength. The change is applied as a ratio: all three channels scale together, which
        // keeps hue and saturation exactly (the tonemap is a per-pixel scale as well, so this
        // holds in linear light too).
        const float mn = min(min(yn, ys), min(yw, ye));
        const float mx = max(max(yn, ys), max(yw, ye));
        const float hitMin = min(mn, yc) / (4.0f * mx + 1.0e-4f);
        const float hitMax = (kCeil - min(max(mx, yc), kCeil)) / min(4.0f * mn - 4.0f * kCeil - 1.0e-4f, -1.0e-4f);
        const float lobe   = max(-0.1875f, min(max(-hitMin, hitMax), 0.0f)) * gain;
        float yS           = (lobe * (yn + ys + yw + ye) + yc) / (4.0f * lobe + 1.0f);
        // Performance mode (ringLimit, v24): no brighter than the brightest of the five taps. The
        // limiter above only stops at the ceiling, and sky beside a dark dot or thin wire came out
        // 30-40% brighter: a white ring. The dark side is untouched.
        if (C.ringLimit > 0.0f) yS -= C.ringLimit * max(yS - max(mx, yc), 0.0f);
        // Black stays black; no channel is pushed past the ceiling (one already above it is not darkened).
        const float ratio  = yc > 1.0e-5f ? min(max(yS, 0.0f) / yc, max(kCeil / max(max3(c), 1.0e-5f), 1.0f)) : 1.0f;
        outT = c * ratio;
    }
    else
    {
        const float3 mn = min(min(n, s), min(w, e));
        const float3 mx = max(max(n, s), max(w, e));
        const float3 hitMin = min(mn, c) / (4.0f * mx + 1.0e-4f);
        const float3 hitMax = (kCeil - min(max(mx, c), kCeil)) / min(4.0f * mn - 4.0f * kCeil - 1.0e-4f, -1.0e-4f);
        const float  lobe   = max(-0.1875f, min(max3(max(-hitMin, hitMax)), 0.0f)) * gain;
        outT = clamp((lobe * (n + s + w + e) + c) / (4.0f * lobe + 1.0f), 0.0f, max(float3(kCeil), c));
        if (C.ringLimit > 0.0f) outT -= C.ringLimit * max(outT - max(mx, c), 0.0f);    // as above, per channel
    }

    tOutput.write(outputColor(outT, C.invExposure, C.outputMax), gid);
}

// ---------------------------------------------------------------------------------------------
// Version stamp for precompiled libraries (Config::metallibPath). The host looks for the kernel
// named below, reading the name from its own embedded copy of this file, and rejects a metallib
// that lacks it. Bump the number whenever TSRConstants, a binding or a function constant changes.
// v2: history stored as exposed linear colour (float colour path).
// v3: sharpening tuning added to TSRConstants.
// v4: jittered motion vectors (motionFix) and exposure texture (analyze texture 17).
// v5: blur-matched sharpening (sharpenBlur).
// v6: renamed from Helios to MTSR.
// v7: sharpen limiter on brightness, applied as a ratio, under a 0.99 ceiling (a shipped v6
//     metallib would sharpen the old way, so it is refused and the embedded source used).
// v8: narrower converged footprint on proven-still pixels (kernelBoxStill).
// v9: deringed, sharper history fetch in motion (historySharpness 0.75, motionAccum 2).
// ---------------------------------------------------------------------------------------------
// v10: missed thin geometry keeps a longer history in motion (thinMotion).
// v11: edge smoothing along clear edges and across-edge sharpening there (edgeSmooth, sharpenEdge).
// v12: the resolve blends the change-test block state between block centres (phase store bound at 10).
// v13: edge smoothing reaches along shallow edges, full strength on object outlines only (aux.w,
//      sharpen textures 2-3), edgeSmoothTexture added.
// v14: tent weights along the edge, outline mask at its own width, edgeSmooth 0.6 (v13 softened outlines).
// v15: object outlines in the resolve: straight-edge coverage for this frame's value (edgeCoverage)
//      and a clip box spanning both sides (edgeHistory).
// v16: same output, cheaper: one gather for the block counters (phase store now sampled), early
//      zero tests on outlines, brightness worked out once in the sharpen pass.
// v17: across-line sharpening on every clear line, painted ones too; painted lines get a gentle
//      share of the along-line smoothing (edgeSmoothTexture 0.35), so thin seams are not beaded.
// v18: edge orientation stored as RG8Snorm (was RG16F); painted lines reach 2 pixels along, not 4.
// v19: straight-edge rebuild on any clear two-tone edge while history is short (edgeFresh);
//      history far outside the clip box is dropped, not just clipped (ghostReject).
// v20: still-view keep only where there is detail to protect and for near misses (no stale-smoke squares).
// v21: edge smoothing reaches up to 8 pixels along long, shallow, clear outlines (was 4).
// v22: same output, cheaper: no history fetch where its weight is zero, no pow on a texel-exact
//      fetch, no edge-footprint exps at full ramp, the outline rebuild skipped on settled pixels
//      off outlines, the outline share read only on clear lines in the sharpen pass.
// v23: same output, cheaper: a history fetch exactly on a texel centre reads that one texel (was
//      eight fetches), the edge orientation is read only where it is used, and the clip-box work
//      is skipped where the history has no weight.
// v24: Performance mode only (2x and up): beside thin geometry ghostReject and the edge rebuild
//      are off (thinGuard); a sharpened pixel is no brighter than its brightest neighbour (ringLimit).
// v25: the reactive mask does not shorten the history of proven-still pixels (reactiveRest): no
//      render-grid pattern in still light glows and glass.
// v26: same output, less memory: the change-test store is one 2D texture with its slices side by
//      side (was an array whose slices were each padded to a power of two: 1056 -> 512 KB at 360p).
// v27: robustness, same image on clean input: NaN/Inf depth reads as the far plane in either
//      depth convention and Inf motion as none; resolve and sharpen run in whole threadgroups (the
//      pipelines promise Metal a multiple of the SIMD width); a still pixel's history fetch is
//      built from the pixel number, so it always takes the one-read path.
// v28: robustness: motion kept as a clamped UV offset (a huge finite vector became Inf in the
//      half motion texture), the thin-geometry gathers leave out texels past the content edge,
//      the sharpen limiter's divisor cannot reach zero: same bits as v27 on the bench. Pass 1's
//      exposure / lighting rescale in float (half overflowed to NaN on a jump above 32x): this
//      one changes the last digits wherever lighting or exposure changes between frames (bench
//      fingerprint differs from v27, every score the same to the digits printed).
// v29: second outside audit. Same bits as v28 on the bench: the edge-aligned footprint's factor
//      is capped (0 x Inf = NaN on diagonal edges at 4x), pass 1 works out thin geometry and edge
//      direction whenever any setting reads them, colour is read and the output written as float
//      (32-bit float textures above 65504), constants gain outputMax in the tail padding.
//      Changes the image: a change-test block is proven only after a comparison has passed (one
//      frame later), and edge smoothing blends tonemapped texels (no bright fringe on outlines).
// v30: edge smoothing also runs with Config::sharpen off (pass 3 in kSmoothOnly mode, writing only
//      the pixels it smooths over the resolve's output). Sharpening-on output is unchanged.
// v33: (sharpening changes, reverted in v36).
// v34: dot patterns (dithered hair, foliage, see-through surfaces) are no longer taken for
//      animated content by the still-image change test, and get a wider clip box, so the dots
//      average into strands. Changes the image only on still, high-frequency blocks.
// v35: slow movement keeps the remembered clip range and gets a little detail back on every history
//      re-sample; converged pixels use an edge-aligned footprint.
// v40: cheaper, same image: sharpen taps from a shared tonemapped tile, flat pixels pass straight
//      through the sharpen pass, settled box-only pixels skip the Gaussian's exps.
// v39: full post-sharpen on settled pixels again (kPostKeep 1), on top of v38's reconstruction.
// v38: settled pixels: sample-level sharpening in the resolve (kRecon) with a lighter post-sharpen (kPostKeep),
//      flat areas average over kFlatAccum frames, thin geometry uses the narrow settled footprint.
// v37: outlines the sharpen pass smooths along are no longer sharpened back into stairs (kStairCalm).
// v36: sharpening is v32's again (the v33 perceptual / flat-area / five-tap cap and 1.5x step are
//      gone), default sharpenMoving 1 and sharpenStill 1.2 as in v32: the v33 look was too soft.
// v45: cheaper, same image (every bench fingerprint identical to v44 over 31 configurations):
//      settled pixels read their Lanczos texels up front (four at 2x and above), the sharpen
//      pass fills its tile with one read per thread, has its own threadgroup size (8x16) and
//      fetches both edge-walk texels straight-line, the frame-count texture is addressed by a
//      precomputed origin, and tuning switches that are fixed for the upscaler's lifetime are
//      function constants. Constants grow to 384 bytes (three phase origins).
// v46: fresh pixels (short history) take this frame's value from an edge-directed Lanczos-2 over
//      the 12 render samples around the output pixel, leaving out samples on another surface
//      (view depth), instead of the soft Gaussian over the 2x2. Settled pixels are unchanged.
kernel void mtsr_abi_46() {}
