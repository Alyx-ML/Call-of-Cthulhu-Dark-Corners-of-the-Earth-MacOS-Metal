// MTSR.mm — C++23 / Objective-C++ host side of the MTSR temporal upscaler (Metal 4 only).
//
// Build:  clang++ -std=c++23 -fobjc-arc -O2 -c MTSR.mm     (MTSR.metal must sit next
//         to this file: its source is #embed-ed below, so the module is two translation inputs
//         and zero bundle resources.)
//
// Hot-path cost model (encode(), per frame):
//   * 0 heap allocations, 0 Objective-C object creations, 0 texture copies.
//   * 1 store of a 384-byte constants block into a persistently mapped Shared buffer.
//   * ~20 argument-table writes (8-byte resource IDs) and 3 dispatches in ONE compute encoder.
//   * ~25 property reads to validate the inputs (a bad frame is skipped, never encoded).
//   Everything else (pipelines, tables, display textures, residency) is built once in create();
//   the render-resolution textures on the first frame, and again only if the render size grows.

#import "MTSR.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <simd/simd.h>

#include <algorithm>
#include <cmath>
#include <vector>
#include <array>
#include <cassert>
#include <cstddef>
#include <cstring>
#include <unistd.h>
#include <utility>

namespace mtsr {
namespace detail {

// ---- embedded shader source -----------------------------------------------------------------
// #embed pulls the MSL text into .rodata at compile time: no file I/O, no bundle lookup, and
// the shader can never drift out of sync with the constants layout this file assumes.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
constinit const char kShaderSource[] = {
#embed "MTSR.metal"
    , '\0'
};
#pragma clang diagnostic pop

// ---- constants block: must match `struct TSRConstants` in MTSR.metal --------------------
// simd_float2 has the same size/alignment as MSL float2, so the struct is memcpy-compatible
// with the shader's view and the compiler can emit it as a handful of NEON stores.
struct Constants
{
    simd_float2 renderSize, invRenderSize, prevRenderSize;
    simd_float2 displaySize, invDisplaySize, upscale;
    simd_float2 jitter, prevJitter, motionScale, depthLinear;
    float exposure, invExposure, exposureRatio, depthTolerance;
    float maxAccum, invMaxAccum, boxGamma, momentBlend;
    float varianceHold, reactiveScale, sharpness, historyValid;
    float kernelSharp, kernelSoft, clipDistrust, motionAccum;
    float kernelRamp, divergenceFloor, invChangeTolerance, invStretchTolerance;
    float invParallaxTolerance, historySharpness, kernelBox, accumFalloff;
    float rangeSlack, rangeHold, stillAccum, invStillAccum, stillWiden, moveHold;
    float phaseSlot, phaseMatch, phaseTolerance, unsettledAccum, phaseLive, moveBlend, moveVarHold, missedRatio;
    float lightTolerance, lightSlack;
    float edgeAniso, edgeFloor;
    float thinHold, stillKeep;
    float sharpenMoving, sharpenStill, sharpenNoise, sharpenLuma;
    simd_float2 motionFix;
    float sharpenBlur, kernelBoxStill;
    float thinMotion, edgeSmooth, sharpenEdge, edgeSmoothTexture;
    float edgeCoverage, edgeHistory, edgeFresh, ghostReject;
    float thinGuard, ringLimit;
    float reactiveRest;
    float phaseSlices;
    simd_float2 phaseBlock;
    float phaseCols;
    float outputMax;
    float phaseDist;      // render px between this frame's jitter and the compared slice's (0: the same)
    float phaseRead;      // the slice compared with (phaseSlot, written this frame, unless no exact match)
    simd_float2 phaseOrgCount, phaseOrgRead, phaseOrgWrite;   // first texel of the counter / compared / written slice
};
static_assert(sizeof(Constants) == 384 && alignof(Constants) == 8);
static_assert(offsetof(Constants, phaseOrgCount) == 360 && offsetof(Constants, phaseOrgRead) == 368
              && offsetof(Constants, phaseOrgWrite) == 376);
static_assert(offsetof(Constants, outputMax) == 348);
static_assert(offsetof(Constants, phaseSlices) == 332 && offsetof(Constants, phaseBlock) == 336
              && offsetof(Constants, phaseCols) == 344);
static_assert(offsetof(Constants, thinGuard) == 320 && offsetof(Constants, ringLimit) == 324);
static_assert(offsetof(Constants, reactiveRest) == 328);
static_assert(offsetof(Constants, motionFix) == 272 && offsetof(Constants, sharpenBlur) == 280
              && offsetof(Constants, kernelBoxStill) == 284 && offsetof(Constants, thinMotion) == 288
              && offsetof(Constants, edgeSmooth) == 292 && offsetof(Constants, sharpenEdge) == 296
              && offsetof(Constants, edgeSmoothTexture) == 300 && offsetof(Constants, edgeCoverage) == 304
              && offsetof(Constants, edgeHistory) == 308 && offsetof(Constants, edgeFresh) == 312
              && offsetof(Constants, ghostReject) == 316);
static_assert(offsetof(Constants, depthLinear) == 72 && offsetof(Constants, exposure) == 80);
static_assert(offsetof(Constants, kernelSharp) == 128);

// Slots are padded to 512 bytes so each in-flight frame's constants sit on their own cache
// lines and at an alignment every GPU address consumer accepts.
inline constexpr std::size_t kConstantsStride = 512;
// Largest jitter offset (render px) between frames the change test compares (v41).
inline constexpr float kNearJitter = 0.35f;
static_assert(sizeof(Constants) <= kConstantsStride);

// ---- jitter table, generated at compile time ------------------------------------------------
constexpr float halton(std::uint32_t index, std::uint32_t base) noexcept
{
    float f = 1.0f, r = 0.0f;
    for (; index > 0; index /= base) { f /= static_cast<float>(base); r += f * static_cast<float>(index % base); }
    return r;
}
// At most as many phases as the same-jitter store has slices (Impl::kMaxPhaseSlots): with a longer
// sequence a jitter offset returns after its slice was reused, no block is ever proven static,
// and above ~3.5x the change test was silently off. 96 phases still give every output pixel six
// samples per cycle at 4x.
inline constexpr std::size_t kJitterTableSize = 96;
inline constexpr auto kJitterTable = [] {
    std::array<Jitter, kJitterTableSize> t{};
    for (std::uint32_t i = 0; i < kJitterTableSize; ++i)
        t[i] = { halton(i + 1, 2) - 0.5f, halton(i + 1, 3) - 0.5f };
    return t;
}();

enum Fn : NSUInteger { kFnDepthIsDepth, kFnDepthIsColor, kFnHasReactive, kFnReversedZ, kFnResolveWritesOutput, kFnAutoExposure,
                       kFnJitteredMotion, kFnExposureTexture, kFnSmoothOnly, kFnMotionDisplayRes, kFnSharpenTGW, kFnSharpenTGH,
                       // Tuning gates (shader v45), in the shader's order.
                       kFnPhaseOn, kFnLightOn, kFnBoxOn, kFnBoxStillOn, kFnAnisoOn,
                       kFnEdgeFreshOn, kFnThinAlways, kFnEdgeDirAlways, kFnSharpenLumaOn };
static_assert(kFnSharpenTGW == 10 && kFnPhaseOn == 12 && kFnSharpenLumaOn == 20);

// Settings that only switch a block of the shaders on or off and never change after create(): the
// pipelines are compiled with them as constants. Each test is written on the value encodeInto()
// puts in the constants block, so the two cannot disagree (encodeInto() asserts it).
struct Gates
{
    bool phase, light, box, boxStill, aniso, coverage, edgeHistory, edgeFresh,
         sharpenEdge, sharpenLuma, thinHold, thinMotion, stillKeep;
    bool operator==(const Gates&) const = default;
};
static Gates gatesOf(const Constants& c) noexcept
{
    return { c.phaseTolerance > 0.0f, c.lightTolerance > 0.0f, c.kernelBox > 0.0f, c.kernelBoxStill > 0.0f,
             c.edgeAniso > 0.0f, c.edgeCoverage > 0.0f, c.edgeHistory > 0.0f,
             c.edgeFresh > 0.0f, c.sharpenEdge > 0.0f,
             c.sharpenLuma > 0.0f, c.thinHold > 0.0f, c.thinMotion > 0.0f, c.stillKeep > 0.0f };
}

// The quality modes keep the ratios games expect (FSR / DLSS).
static_assert(renderSize(QualityMode::Quality, 3840, 2160).width == 2560 && renderSize(QualityMode::Quality, 3840, 2160).height == 1440);
static_assert(renderSize(QualityMode::Performance, 3840, 2160).width == 1920 && renderSize(QualityMode::UltraPerformance, 3840, 2160).height == 720);
static_assert(renderSize(QualityMode::NativeAA, 1, 1).width == 1 && renderSize(QualityMode::UltraPerformance, 2, 2).width == 1);

} // namespace detail

// ---------------------------------------------------------------------------------------------

struct Upscaler::Impl
{
    Config cfg;
    bool   post = false;   // pass 3 runs: for sharpening, or for edge smoothing alone (Config::sharpen off)

    id<MTLComputePipelineState> psoAnalyze, psoResolve, psoSharpen;
    id<MTL4ArgumentTable>       tblAnalyze, tblResolve, tblSharpen;

    // Ping-ponged state. Index = frame parity; "previous" is always the other one, so advancing
    // a frame is a single increment: nothing is copied, cleared or swapped.
    id<MTLTexture> momA[2];      // RGB10A2 render res: YCoCg mean (chroma biased)
    id<MTLTexture> momB[2];      // RGB10A2 render res: 2 * YCoCg sigma
    id<MTLTexture> depth[2];     // RG16F render res: own and 3x3-nearest linear view depth
    id<MTLTexture> motion[2];    // RG16F render res: dilated motion (UV)
    id<MTLTexture> edge;         // RG8Snorm render res, this frame only: edge orientation (double angle)
    id<MTLTexture> history[2];   // RGBA16F display res: exposed linear RGB, accumulated weight
    id<MTLTexture> aux;          // RGBA8 render res, this frame only: validity, 2 * sigma now, receded, unsettled
    // R8 array at quarter render res: one slice per jitter phase holding each 4x4 block's colour
    // signature as last rendered with that jitter offset, plus one slice of per-block counters.
    id<MTLTexture> phase;
    MTLResourceID  idPhase;
    // R16F, one texel per 8x8 analysis tile: lighting gain since the previous frame.
    id<MTLTexture> gain;
    MTLResourceID  idGain;
    static constexpr std::uint32_t kMaxPhaseSlots = 96;   // the counter runs to 2 * slots + 1 and must fit 8 bits
    std::uint32_t  slotCount = 0, slotNext = 0, slotFrame[kMaxPhaseSlots] = {};
    std::uint32_t  phaseCols = 1, phaseBlockW = 0, phaseBlockH = 0;   // tPhase layout: slices per row, one slice's size
    simd_float2    slotJitter[kMaxPhaseSlots] = {};
    bool           slotUsed[kMaxPhaseSlots] = {};
    std::uint32_t  lastPhaseMatch = 0;   // frame of the last same-jitter match
    std::uint32_t  slotResetFrame = 0;   // frame of the last slot reset
    bool           everMatched    = false;
    bool           phaseLiveNow   = false;   // the last encoded frame's phaseLive (Upscaler::changeTestLive)

    id<MTLBuffer>       constants;      // Shared storage, framesInFlight * 256 bytes, mapped once
    // Auto exposure: one float per in-flight frame, the GPU's sum of log2 luminance for that frame
    // (with Config::exposureTexture: the engine's exposure as the GPU read it).
    // Read back framesInFlight frames later (by then that frame has finished), when its slot is reused.
    id<MTLBuffer>       logLuma;
    float*              logLumaCPU = nullptr;
    std::vector<std::uint32_t> logLumaCount;    // per ring slot: pixels that frame summed (render size can change); 1 for an exposure texture
    float               autoLog2 = 0.0f;         // current auto exposure, log2, on a half-stop grid
    bool                autoKnown = false;
    id<MTLResidencySet> residency;
    // Frame-done stamps: the CPU writes frame + 1 into stamps[ring], the frame's last command
    // copies it to done (after a dispatch barrier). done then holds the latest finished frame + 1,
    // so encode() can wait for frame N - framesInFlight however far ahead the caller runs.
    id<MTLBuffer>       stamps, done;
    std::uint32_t*      stampsCPU = nullptr;
    const volatile std::uint32_t* doneCPU = nullptr;

    // Resource IDs / addresses are immutable for a resource's lifetime, so they are fetched
    // once here instead of through objc_msgSend every frame.
    MTLResourceID idMomA[2], idMomB[2], idHistory[2], idMotion[2], idDepth[2], idAux, idEdge;
    MTLGPUAddress constantsAddress = 0;
    std::byte*    constantsCPU     = nullptr;

    MTLSize       threadgroup{};
    MTLSize       threadgroupSharpen{};   // pass 3's own group size (see create())
    detail::Gates gates{};                // what the pipelines were compiled with
    std::uint64_t footprint = 0, displayFootprint = 0;

    // Render-resolution textures are sized to the largest render size the title has actually
    // submitted (exactly on the first frame, one later growth rounded up to 64 px, never above
    // Config::maxRender*), not to Config::maxRender*
    // up front: a title that passes its display size as the maximum but renders at half of it
    // holds a quarter of the memory. Allocated on the first frame, grown when a larger size
    // arrives (one history restart), never shrunk. A second growth means the size is moving
    // (dynamic resolution) and goes straight to Config::maxRender*: at most two restarts ever.
    id<MTLDevice> device;
    std::uint32_t renderAllocW = 0, renderAllocH = 0;
    std::uint32_t renderGrowths = 0;    // allocations after the first
    // Textures a resize replaced. They stay alive and resident until the GPU can no longer be
    // using them (framesInFlight frames later), then leave the residency set.
    struct Retired { std::uint32_t frame; std::vector<id<MTLTexture>> textures; };
    std::vector<Retired> retired;

    bool sizeRenderTargets(std::uint32_t w, std::uint32_t h);
    bool growPhaseStore(std::uint32_t slots);
    id<MTLTexture> makePhaseStore(std::uint32_t slots, std::uint32_t bw, std::uint32_t bh, std::uint32_t& cols) const;
    // Slices the same-jitter store needs at a render width: every phase of Upscaler::jitter().
    static std::uint32_t phaseSlotsFor(std::uint32_t displayWidth, std::uint32_t renderWidth) noexcept
    {
        const float ratio = static_cast<float>(displayWidth) / static_cast<float>(std::max(renderWidth, 1u));
        return std::clamp(static_cast<std::uint32_t>(std::ceil(8.0f * ratio * ratio - 1.0e-3f)), 8u, kMaxPhaseSlots);
    }
    void releaseRetired();

    // Temporal state carried on the CPU.
    std::uint32_t frame       = 0;
    bool          haveHistory = false;
    simd_float2   prevJitter{}, prevRenderSize{};
    float         prevExposure = 1.0f;
    float         depthScale   = 1.0f;   // view depth unit (see depthLinear), held while history is valid
    static_assert(detail::kJitterTableSize <= kMaxPhaseSlots,
                  "every phase of Upscaler::jitter() needs its own slice of the same-jitter store");

    // Ends the residency request made in create(). Here, not in ~Upscaler: move-assigning over an
    // Upscaler destroys its Impl without running that destructor, and the request was never ended.
    bool residencyRequested = false;
    ~Impl() { if (residency && residencyRequested) [residency endResidency]; }
};

Upscaler::Upscaler(std::unique_ptr<Impl> impl) noexcept : impl_(std::move(impl)) {}
Upscaler::Upscaler(Upscaler&&) noexcept            = default;
Upscaler& Upscaler::operator=(Upscaler&&) noexcept = default;
Upscaler::~Upscaler() = default;

// A moved-from Upscaler has no Impl: every entry point below treats it as empty, never crashes.
ResidencySetRef Upscaler::residencySet() const noexcept { return impl_ ? ResidencySetRef(impl_->residency) : ResidencySetRef(); }
std::uint64_t   Upscaler::memoryFootprint() const noexcept { return impl_ ? impl_->footprint : 0; }
bool            Upscaler::changeTestLive() const noexcept { return impl_ && impl_->haveHistory && impl_->phaseLiveNow; }

// Share of FrameInputs::sharpness applied at a given upscale factor. The ramp runs from
// nativeSharpen at 1x to all of it at 2x. NativeAA (1x) gets nativeSharpenAA instead, fading back
// to the ramp by 1.3x, so every upscaling mode (1.3x and up) is exactly as before.
static float sharpenShare(const Tuning& tune, float upscale) noexcept
{
    const float ramp   = tune.nativeSharpen + (1.0f - tune.nativeSharpen) * (upscale - 1.0f);
    const float native = tune.nativeSharpenAA * std::clamp((1.3f - upscale) / 0.3f, 0.0f, 1.0f);
    return std::clamp(std::max(ramp, native), 0.0f, 1.0f);
}

Jitter Upscaler::jitter(std::uint32_t frameIndex, std::uint32_t renderWidth, std::uint32_t displayWidth) noexcept
{
    // 8 phases per unit of area ratio (the usual TAAU rule): 8 at native, 32 at 2x, 72 at 3x.
    const float ratio  = static_cast<float>(displayWidth) / static_cast<float>(std::max(renderWidth, 1u));
    const auto  phases = std::clamp(static_cast<std::uint32_t>(8.0f * ratio * ratio), 8u,
                                    static_cast<std::uint32_t>(detail::kJitterTableSize));
    const Jitter j = detail::kJitterTable[frameIndex % phases];
    // NativeAA (no upscale): half a pixel, as MetalFX and FSR use at 1x. A whole pixel's pattern
    // settles to the image averaged over a full pixel, which is visibly softer at native. Every
    // upscaling mode keeps the whole pixel, which it needs to cover each output pixel.
    return ratio <= 1.0f ? Jitter{ 0.5f * j.x, 0.5f * j.y } : j;
}

// ---------------------------------------------------------------------------------------------
// Creation
// ---------------------------------------------------------------------------------------------

namespace {

void appendLog(std::string* log, NSString* what, NSError* error)
{
    if (!log) return;
    log->append(what.UTF8String);
    if (error) { log->append(": "); log->append(error.localizedDescription.UTF8String); }
    log->push_back('\n');
}

id<MTLTexture> makeTexture(id<MTLDevice> device, MTLPixelFormat format, std::uint32_t w, std::uint32_t h, NSString* label)
{
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;   // GPU-only: never mapped, never synchronised
    id<MTLTexture> t = [device newTextureWithDescriptor:d];
    t.label = label;
    return t;
}

id<MTLComputePipelineState> makePipeline(id<MTL4Compiler> compiler, id<MTLLibrary> library, NSString* name,
                                         MTLFunctionConstantValues* constants, bool tgIsSimdMultiple, NSError** error)
{
    MTL4LibraryFunctionDescriptor* fn = [MTL4LibraryFunctionDescriptor new];
    fn.library = library;
    fn.name    = name;

    // Function-constant specialisation: depth convention, depth texture type, the reactive
    // fetch and the "resolve writes output" store are compiled in or out, not branched on.
    MTL4SpecializedFunctionDescriptor* specialized = [MTL4SpecializedFunctionDescriptor new];
    specialized.functionDescriptor = fn;
    specialized.constantValues     = constants;

    MTL4ComputePipelineDescriptor* d = [MTL4ComputePipelineDescriptor new];
    d.label                     = name;
    d.computeFunctionDescriptor = specialized;
    // Promise that threadgroups are whole SIMD groups so the compiler can drop the
    // partial-group handling from the kernel prologue.
    d.threadGroupSizeIsMultipleOfThreadExecutionWidth = tgIsSimdMultiple;
    return [compiler newComputePipelineStateWithDescriptor:d compilerTaskOptions:nil error:error];
}

// Release-build input validation (the asserts only fire in debug builds). Binding a nil texture
// or one smaller than the grid the passes cover makes the GPU read or write outside it, which is
// undefined: a GPU fault, garbage, or a corrupted neighbour resource. A frame that fails is
// skipped and the history is dropped, so the next good frame starts clean.
bool texAtLeast(TextureRef ref, std::uint32_t w, std::uint32_t h)
{
    // A plain 2D texture only: the kernels declare texture2d / depth2d, and binding a multisampled
    // or array texture to those is as undefined as binding none.
    const id<MTLTexture> t = ref.as<id<MTLTexture>>();
    return t && t.textureType == MTLTextureType2D && t.width >= w && t.height >= h;
}

// ... that the passes may read. MTLTextureUsageUnknown (0) allows every use, so only a texture
// whose stated usage leaves ShaderRead out fails (a depth attachment made with RenderTarget alone).
bool texReadable(TextureRef ref, std::uint32_t w, std::uint32_t h)
{
    if (!texAtLeast(ref, w, h)) return false;
    const MTLTextureUsage usage = ref.as<id<MTLTexture>>().usage;
    return usage == MTLTextureUsageUnknown || (usage & MTLTextureUsageShaderRead) != 0;
}

bool isDepthFormat(MTLPixelFormat format)
{
    return format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth16Unorm ||
           format == MTLPixelFormatDepth32Float_Stencil8 || format == MTLPixelFormatDepth24Unorm_Stencil8;
}

bool inputsUsable(const Config& cfg, const FrameInputs& in)
{
    if (in.renderWidth == 0 || in.renderHeight == 0 ||
        in.renderWidth > cfg.maxRenderWidth || in.renderHeight > cfg.maxRenderHeight)
        return false;
    if (!texReadable(in.color, in.renderWidth, in.renderHeight) ||
        !texReadable(in.depth, in.renderWidth, in.renderHeight) ||
        !(cfg.motionAtDisplayRes ? texReadable(in.motion, cfg.displayWidth, cfg.displayHeight)
                                 : texReadable(in.motion, in.renderWidth, in.renderHeight)) ||
        !texAtLeast(in.output, cfg.displayWidth, cfg.displayHeight))
        return false;
    // The analysis kernel is compiled for one kind of depth texture (Config::depthIsDepthFormat):
    // a depth format read through the colour slot, or the reverse, is undefined too.
    if (isDepthFormat(in.depth.as<id<MTLTexture>>().pixelFormat) != cfg.depthIsDepthFormat)
        return false;
    if (cfg.reactiveMask && !texReadable(in.reactive, in.renderWidth, in.renderHeight))
        return false;
    if (cfg.exposureTexture && !texReadable(in.exposure, 1, 1))
        return false;
    return (in.output.as<id<MTLTexture>>().usage & MTLTextureUsageShaderWrite) != 0;
}

// Non-finite or out-of-range numbers from the engine are replaced, so one bad value cannot turn
// the constants (and from there every pixel and the whole history) into NaN.
float finiteOr(float v, float fallback) { return std::isfinite(v) ? v : fallback; }

// Run once in create(): every setting finite and in a range the shader can use. A NaN falls back
// to the default; an out-of-range value is clamped (e.g. historySharpness of 4 or more makes the
// history filter's weights sum to zero, a negative boxGamma closes the clip box). The defaults
// pass through unchanged. Settings that are already clamped per frame only get the NaN guard.
Tuning sanitizeTuning(Tuning t)
{
    const Tuning d{};
    #define MTSR_FIX(name, lo, hi) t.name = std::clamp(finiteOr(t.name, d.name), lo, hi)
    MTSR_FIX(maxAccum,          1.0f,    4096.0f);
    MTSR_FIX(stillAccum,        1.0f,    4096.0f);
    MTSR_FIX(stillWiden,        0.0f,    8.0f);
    MTSR_FIX(boxGamma,          0.05f,   16.0f);
    MTSR_FIX(momentBlend,       0.0f,    1.0f);
    MTSR_FIX(varianceHold,      0.0f,    1.0f);
    MTSR_FIX(depthTolerance,    0.0f,    0.99f);
    MTSR_FIX(clipDistrust,      0.0f,    1.0f);
    MTSR_FIX(sharpSigma,        0.05f,   8.0f);
    MTSR_FIX(softSigma,         0.05f,   8.0f);
    MTSR_FIX(motionAccum,       0.0f,    4096.0f);
    MTSR_FIX(accumFalloff,      0.01f,   8.0f);
    MTSR_FIX(kernelRampWeight,  1.0e-3f, 4096.0f);
    MTSR_FIX(divergenceFloor,   0.0f,    1.0f);
    MTSR_FIX(changeTolerance,   0.0f,    1.0e4f);
    MTSR_FIX(stretchTolerance,  0.0f,    1.0e4f);
    MTSR_FIX(parallaxTolerance, 1.0e-3f, 1.0e4f);
    MTSR_FIX(historySharpness,  0.0f,    3.0f);
    MTSR_FIX(footprint,         0.0f,    8.0f);
    MTSR_FIX(footprintGrowth,   0.0f,    8.0f);
    MTSR_FIX(stillFootprint,    0.0f,    8.0f);
    MTSR_FIX(nativeSharpen,     0.0f,    1.0f);
    MTSR_FIX(nativeSharpenAA,   0.0f,    1.0f);
    MTSR_FIX(rangeSlack,        -1.0f,   64.0f);   // negative turns the range test off
    MTSR_FIX(rangeHold,         0.0f,    64.0f);
    MTSR_FIX(moveHold,          0.0f,    1.0f);
    MTSR_FIX(moveBlend,         0.0f,    1.0f);
    MTSR_FIX(moveVarHold,       0.0f,    1.0f);
    MTSR_FIX(missedRatio,       0.0f,    64.0f);
    MTSR_FIX(unsettledAccum,    0.0f,    4096.0f);
    MTSR_FIX(phaseTolerance,    0.0f,    1.0f);
    MTSR_FIX(lightTolerance,    0.0f,    1.0e4f);
    MTSR_FIX(lightSlack,        0.0f,    1.0e4f);
    MTSR_FIX(edgeAniso,         0.0f,    0.95f);
    MTSR_FIX(edgeFloor,         1.0e-8f, 1.0f);
    MTSR_FIX(thinHold,          0.0f,    1.0f);
    MTSR_FIX(stillKeep,         0.0f,    1.0f);
    MTSR_FIX(autoExposureKey,   1.0e-4f, 1.0e4f);
    #undef MTSR_FIX
    return t;
}

// The gates for a (sanitised) tuning: the sign of each value exactly as encodeInto() derives it.
// The upscale factor scales some of those values but never changes whether they are zero
// (kernelBox grows from footprint, which is positive or off; render size never exceeds display).
detail::Gates tuningGates(const Tuning& tune)
{
    const auto on = [](float v) { return std::clamp(finiteOr(v, 0.0f), 0.0f, 1.0f) > 0.0f; };
    detail::Gates g{};
    g.phase        = tune.phaseTolerance > 0.0f;
    g.light        = std::max(tune.lightTolerance, 0.0f) > 0.0f;
    g.box          = tune.footprint > 0.0f;
    g.boxStill     = g.box && tune.stillFootprint > 0.0f;
    g.aniso        = std::clamp(tune.edgeAniso, 0.0f, 0.95f) > 0.0f;
    g.coverage     = on(tune.edgeCoverage);
    g.edgeHistory  = on(tune.edgeHistory);
    g.edgeFresh    = on(tune.edgeFresh);
    g.sharpenEdge  = on(tune.sharpenEdge);
    g.sharpenLuma  = finiteOr(tune.sharpenLuma, 0.0f) > 0.5f;
    g.thinHold     = std::clamp(tune.thinHold, 0.0f, 1.0f) > 0.0f;
    g.thinMotion   = on(tune.thinMotion);
    g.stillKeep    = std::clamp(tune.stillKeep, 0.0f, 1.0f) > 0.0f;
    return g;
}

id<MTL4ArgumentTable> makeTable(id<MTLDevice> device, NSUInteger textures, NSString* label, NSError** error,
                                NSUInteger buffers = 1)
{
    MTL4ArgumentTableDescriptor* d = [MTL4ArgumentTableDescriptor new];
    d.maxBufferBindCount       = buffers;
    d.maxTextureBindCount      = textures;
    d.maxSamplerStateBindCount = 0;       // all samplers are constexpr in the shader
    d.initializeBindings       = YES;     // optional (specialised-out) slots stay null
    d.label                    = label;
    return [device newArgumentTableWithDescriptor:d error:error];
}

} // namespace

// ---- render-resolution textures, sized on demand ------------------------------------------------
// 14 textures (FSR 3.1: 22): 38 bytes per render pixel (mean 2x4, sigma 2x4, depth 2x4,
// motion 2x4, edge orientation 2, aux 4) plus the phase store (one byte per 4x4 block per
// jitter phase, all phases in one 2D texture: ~2 bytes per render pixel at 2x, ~5 at 3x). Only what a format must hold decides
// its size: statistics fit 10-bit unorm, depth and motion need half precision, masks need 8 bits
// and no history (one texture, not a ping-pong pair).
bool Upscaler::Impl::sizeRenderTargets(std::uint32_t w, std::uint32_t h)
{
    if (w <= renderAllocW && h <= renderAllocH) return true;
    // The first allocation is exact: a fixed render size (most titles) holds no spare memory.
    // One later growth is a settings change (a quality mode): it rounds up to 64 px.
    // A second growth means the size is moving (dynamic resolution): every growth restarts the
    // history of the whole picture and allocates 12 textures inside the frame, and a size
    // creeping upward did that at each 64 px step. So that one goes straight to the configured
    // maximum, and nothing is reallocated after it.
    const bool first  = renderAllocW == 0;
    const bool moving = renderGrowths >= 1;
    const auto grow   = [first, moving](std::uint32_t want, std::uint32_t have, std::uint32_t cap) {
        return first ? want : moving ? cap : std::min(std::max(have, (want + 63u) & ~63u), cap);
    };
    const std::uint32_t nw = grow(w, renderAllocW, cfg.maxRenderWidth);
    const std::uint32_t nh = grow(h, renderAllocH, cfg.maxRenderHeight);

    id<MTLTexture> nMomA[2], nMomB[2], nDepth[2], nMotion[2];
    for (int i = 0; i < 2; ++i)
    {
        nMomA[i]   = makeTexture(device, MTLPixelFormatRGB10A2Unorm, nw, nh, @"MTSR.mean");
        nMomB[i]   = makeTexture(device, MTLPixelFormatRGB10A2Unorm, nw, nh, @"MTSR.sigma");
        nDepth[i]  = makeTexture(device, MTLPixelFormatRG16Float, nw, nh, @"MTSR.depth");
        nMotion[i] = makeTexture(device, MTLPixelFormatRG16Float, nw, nh, @"MTSR.motion");
    }
    id<MTLTexture> nAux  = makeTexture(device, MTLPixelFormatRGBA8Unorm, nw, nh, @"MTSR.aux");
    // Only the motion is read back next frame; the edge orientation is used by this frame's
    // resolve alone, so it needs one texture, not a ping-pong pair (4 MB less at 1080p render).
    // A direction and an anisotropy in [-1, 1]: 8 bits (under half a degree) are enough (v18; RG16F before).
    id<MTLTexture> nEdge = makeTexture(device, MTLPixelFormatRG8Snorm, nw, nh, @"MTSR.edge");
    id<MTLTexture> nGain = makeTexture(device, MTLPixelFormatR16Float, (nw + 7) / 8, (nh + 7) / 8, @"MTSR.gain");
    // One slice per jitter phase of Upscaler::jitter() at the render width submitted (w, not the
    // rounded-up nw: a wider allocation has a smaller ratio, so fewer phases than the content
    // needs), and never fewer than a smaller size seen before needed (see growPhaseStore).
    // With the change test off (Tuning::phaseTolerance 0) neither kernel touches the store, so it
    // is one slice of one block: the binding stays valid and the memory (4 MB at 1080p) is not held.
    const bool phaseOn = cfg.tuning.phaseTolerance > 0.0f;
    const std::uint32_t nSlots = phaseOn ? std::max(slotCount, phaseSlotsFor(cfg.displayWidth, w)) : 1u;
    const std::uint32_t bw = phaseOn ? (nw + 3) / 4 : 1u, bh = phaseOn ? (nh + 3) / 4 : 1u;
    std::uint32_t nCols = 0;
    id<MTLTexture> nPhase = makePhaseStore(nSlots, bw, bh, nCols);   // nil if no layout fits

    std::vector<id<MTLTexture>> fresh{ nMomA[0], nMomA[1], nMomB[0], nMomB[1], nDepth[0], nDepth[1],
                                       nMotion[0], nMotion[1], nAux, nEdge, nGain, nPhase };
    if (std::ranges::any_of(fresh, [](id<MTLTexture> t) { return t == nil; }))
        return false;   // keep what we had; the frame is skipped

    if (renderAllocW != 0)
        retired.push_back({ frame, { momA[0], momA[1], momB[0], momB[1], depth[0], depth[1],
                                     motion[0], motion[1], aux, edge, gain, phase } });
    for (int i = 0; i < 2; ++i)
    {
        momA[i] = nMomA[i];  momB[i] = nMomB[i];  depth[i] = nDepth[i];  motion[i] = nMotion[i];
        idMomA[i] = momA[i].gpuResourceID;  idMomB[i] = momB[i].gpuResourceID;
        idDepth[i] = depth[i].gpuResourceID;  idMotion[i] = motion[i].gpuResourceID;
    }
    aux = nAux;  edge = nEdge;  gain = nGain;  phase = nPhase;
    idAux = aux.gpuResourceID;  idEdge = edge.gpuResourceID;  idGain = gain.gpuResourceID;  idPhase = phase.gpuResourceID;

    footprint = displayFootprint;
    for (id<MTLTexture> t : fresh) { [residency addAllocation:t]; footprint += t.allocatedSize; }
    [residency commit];

    if (!first) ++renderGrowths;
    renderAllocW = nw;
    renderAllocH = nh;
    // The new textures hold nothing yet: restart history and the same-jitter store.
    slotCount   = nSlots;
    phaseCols   = nCols;  phaseBlockW = bw;  phaseBlockH = bh;
    slotNext    = 0;
    haveHistory = false;
    return true;
}

// The same-jitter store: `slots` slices of bw x bh blocks plus the counter slice, side by side in
// one 2D texture, as many to a row as makes it smallest: array layers are each padded to a power
// of two (1056 KB at 360p, 512 KB this way; v26). Returns nil if no layout fits or it cannot be made.
id<MTLTexture> Upscaler::Impl::makePhaseStore(std::uint32_t slots, std::uint32_t bw, std::uint32_t bh, std::uint32_t& cols) const
{
    const std::uint32_t nAll = slots + 1;
    MTLTextureDescriptor* pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:1 height:1 mipmapped:NO];   // sized below
    pd.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    pd.storageMode = MTLStorageModePrivate;
    std::uint32_t nCols = 0;
    NSUInteger    best  = 0;
    for (std::uint32_t c = 1; c <= nAll; ++c)
    {
        const std::uint32_t rows = (nAll + c - 1) / c;
        if (static_cast<std::uint64_t>(bw) * c > 16384 || static_cast<std::uint64_t>(bh) * rows > 16384) continue;
        pd.width  = bw * c;
        pd.height = bh * rows;
        const NSUInteger size = [device heapTextureSizeAndAlignWithDescriptor:pd].size;
        if (nCols == 0 || size < best) { nCols = c; best = size; }
    }
    if (nCols == 0) return nil;
    pd.width  = bw * nCols;
    pd.height = bh * ((nAll + nCols - 1) / nCols);
    id<MTLTexture> t = [device newTextureWithDescriptor:pd];
    t.label = @"MTSR.phase";
    if (t) cols = nCols;
    return t;
}

// A render size smaller than any before needs no new render-resolution textures, but its jitter
// sequence is longer (72 phases at 3x, 32 at 2x). With fewer slices than phases a jitter offset
// only comes back after its slice was reused: no block is ever proven still and the change test
// is off without any sign of it. So the store alone is replaced by a larger one (it is small);
// the old one is retired like a resized texture. The caller restarts the test.
bool Upscaler::Impl::growPhaseStore(std::uint32_t slots)
{
    std::uint32_t cols = 0;
    id<MTLTexture> fresh = makePhaseStore(slots, phaseBlockW, phaseBlockH, cols);
    if (!fresh) return false;   // keep the old store: the test stays off, nothing else changes
    retired.push_back({ frame, { phase } });
    footprint = footprint + fresh.allocatedSize - phase.allocatedSize;
    phase     = fresh;
    idPhase   = fresh.gpuResourceID;
    [residency addAllocation:fresh];
    [residency commit];
    slotCount = slots;
    phaseCols = cols;
    slotNext  = 0;
    return true;
}

void Upscaler::Impl::releaseRetired()
{
    // Frame N's encode can only start once frame N - framesInFlight has finished (the same rule
    // the constants ring and the exposure readback rely on), so textures last used before frame
    // `r.frame` are idle from frame r.frame + framesInFlight.
    bool changed = false;
    while (!retired.empty() && frame - retired.front().frame >= cfg.framesInFlight)
    {
        for (id<MTLTexture> t : retired.front().textures) [residency removeAllocation:t];
        retired.erase(retired.begin());
        changed = true;
    }
    if (changed) [residency commit];
}

std::expected<Upscaler, Error>
Upscaler::create(DeviceRef deviceRef, CompilerRef compilerRef, const Config& cfg, std::string* log)
{
    const id<MTLDevice>    device   = deviceRef.as<id<MTLDevice>>();
    const id<MTL4Compiler> compiler = compilerRef.as<id<MTL4Compiler>>();
    if (!device || !compiler || ![device supportsFamily:MTLGPUFamilyMetal4])
        return std::unexpected(Error::UnsupportedDevice);
    if (cfg.maxRenderWidth == 0 || cfg.maxRenderHeight == 0 || cfg.displayWidth == 0 || cfg.displayHeight == 0 ||
        cfg.maxRenderWidth > cfg.displayWidth || cfg.maxRenderHeight > cfg.displayHeight || cfg.framesInFlight == 0)
        return std::unexpected(Error::InvalidConfig);

    auto impl = std::make_unique<Impl>();
    Impl& s = *impl;
    s.cfg   = cfg;
    s.cfg.tuning = sanitizeTuning(cfg.tuning);
    // Edge smoothing lives in pass 3, so it keeps the pass with sharpening off (kSmoothOnly: the
    // resolve writes the output and pass 3 rewrites only the pixels it smooths).
    s.post  = cfg.sharpen || s.cfg.tuning.edgeSmooth > 0.0f;

    NSError* error = nil;

    // ---- library -----------------------------------------------------------------------------
    // A precompiled library must come from the same MTSR.metal as the embedded copy: the
    // constants layout is shared, and a stale one would draw garbage, not fail. The shader
    // carries a version-stamped empty kernel; find its name in the embedded source.
    const char* stamp = std::strstr(detail::kShaderSource, "kernel void mtsr_abi_");
    const std::string want = stamp ? std::string(stamp + 12, std::strcspn(stamp + 12, "( ")) : std::string();
    const auto current = [&want](id<MTLLibrary> lib) {
        return !want.empty() && [lib.functionNames containsObject:@(want.c_str())];
    };

    id<MTLLibrary> library = nil;
    if (!cfg.metallibPath.empty())
    {
        NSURL* url = [NSURL fileURLWithPath:@(cfg.metallibPath.c_str())];
        library    = [device newLibraryWithURL:url error:&error];
        if (!library) { appendLog(log, @"MTSR: shader library", error); return std::unexpected(Error::ShaderCompile); }
        if (!current(library))
        {
            appendLog(log, [NSString stringWithFormat:@"MTSR: %s is not built from this MTSR.metal (no %s): rebuild it",
                                                      cfg.metallibPath.c_str(), want.c_str()], nil);
            return std::unexpected(Error::ShaderCompile);
        }
    }
    else
    {
        // No path given: use the prebuilt MTSR.metallib if the title ships one, in its bundle's
        // Resources or next to its executable. Loading it skips compiling the shaders from source
        // at startup. One that fails to load or is from another version is ignored (logged) and
        // the embedded source is compiled instead, so a stale copy can never break a title.
        NSBundle* app  = NSBundle.mainBundle;
        NSString* path = [app pathForResource:@"MTSR" ofType:@"metallib"];
        if (!path)
        {
            NSString* beside = [app.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"MTSR.metallib"];
            if (beside && [NSFileManager.defaultManager fileExistsAtPath:beside]) path = beside;
        }
        if (path)
        {
            library = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
            if (!library || !current(library))
            {
                appendLog(log, [NSString stringWithFormat:@"MTSR: ignoring %@ (%s), compiling the embedded shaders",
                                                          path, library ? "built from another MTSR version" : "does not load"], error);
                library = nil;
                error   = nil;
            }
        }
    }
    if (!library)
    {
        MTLCompileOptions* options = [MTLCompileOptions new];
        options.languageVersion    = MTLLanguageVersion4_0;
        options.mathMode           = MTLMathModeFast;
        MTL4LibraryDescriptor* ld  = [MTL4LibraryDescriptor new];
        ld.name    = @"MTSR";
        ld.source  = @(detail::kShaderSource);
        ld.options = options;
        library    = [compiler newLibraryWithDescriptor:ld error:&error];
    }
    if (!library) { appendLog(log, @"MTSR: shader library", error); return std::unexpected(Error::ShaderCompile); }

    // ---- threadgroup size ---------------------------------------------------------------------
    // Apple GPUs run compute in SIMD groups of 32 threads (threadExecutionWidth). Measured with
    // bench/ on an M4 Pro at 1080p -> 4K (all three passes, median GPU ms):
    //     8x8 1.748   16x8 1.762   16x16 1.744   32x8 1.745   32x16 1.746   32x32 1.748
    //     8x4 2.038   4x4  2.039   32x1  2.132
    // i.e. anything that is at least two full SIMD groups and not a thin strip performs the
    // same; a single group (32 threads) or a 1-pixel-tall strip costs 17-22%. 8x8 is the
    // smallest size on the plateau, so it also wastes the fewest threads on partial edge groups.
    s.threadgroup = MTLSizeMake(cfg.threadgroupWidth ? cfg.threadgroupWidth : 8,
                                cfg.threadgroupHeight ? cfg.threadgroupHeight : 8, 1);
    const bool tgSimd = (s.threadgroup.width * s.threadgroup.height) % 32 == 0;
    // Pass 3 fills a shared tile with a one-texel border, so a taller group reads fewer border
    // texels per pixel (v45). 8 wide keeps each SIMD group an 8x4 block. An explicit Config size is
    // used as given. Same kernel either way: the output does not depend on the group size.
    s.threadgroupSharpen = (cfg.threadgroupWidth || cfg.threadgroupHeight) ? s.threadgroup : MTLSizeMake(8, 16, 1);

    // ---- pipelines ----------------------------------------------------------------------------
    MTLFunctionConstantValues* fc = [MTLFunctionConstantValues new];
    const auto setFlag = [fc](detail::Fn index, bool value) {
        [fc setConstantValue:&value type:MTLDataTypeBool atIndex:std::to_underlying(index)];
    };
    setFlag(detail::kFnDepthIsDepth,         cfg.depthIsDepthFormat);
    setFlag(detail::kFnDepthIsColor,         !cfg.depthIsDepthFormat);
    setFlag(detail::kFnHasReactive,          cfg.reactiveMask);
    setFlag(detail::kFnReversedZ,            cfg.reversedZ);
    setFlag(detail::kFnResolveWritesOutput,  !cfg.sharpen);
    setFlag(detail::kFnAutoExposure,         cfg.autoExposure && !cfg.exposureTexture);
    setFlag(detail::kFnJitteredMotion,       cfg.jitteredMotion);
    setFlag(detail::kFnExposureTexture,      cfg.exposureTexture);
    setFlag(detail::kFnSmoothOnly,           !cfg.sharpen);
    setFlag(detail::kFnMotionDisplayRes,     cfg.motionAtDisplayRes);
    // Tuning gates: blocks a setting switches off are not compiled, the rest carry no test.
    const detail::Gates g = s.gates = tuningGates(s.cfg.tuning);
    setFlag(detail::kFnPhaseOn,        g.phase);
    setFlag(detail::kFnLightOn,        g.light);
    setFlag(detail::kFnBoxOn,          g.box);
    setFlag(detail::kFnBoxStillOn,     g.boxStill);
    setFlag(detail::kFnAnisoOn,        g.aniso);
    setFlag(detail::kFnEdgeFreshOn,    g.edgeFresh);
    setFlag(detail::kFnThinAlways,     g.thinHold || g.thinMotion || g.boxStill || g.stillKeep);
    setFlag(detail::kFnEdgeDirAlways,  g.aniso || g.coverage || g.edgeHistory || g.sharpenEdge);
    setFlag(detail::kFnSharpenLumaOn,  g.sharpenLuma);
    // Pass 3 is compiled for its threadgroup size (its shared tile's layout is then constant).
    const auto setSharpenGroup = [fc](MTLSize tg) {
        const std::uint32_t w = static_cast<std::uint32_t>(tg.width), h = static_cast<std::uint32_t>(tg.height);
        [fc setConstantValue:&w type:MTLDataTypeUInt atIndex:std::to_underlying(detail::kFnSharpenTGW)];
        [fc setConstantValue:&h type:MTLDataTypeUInt atIndex:std::to_underlying(detail::kFnSharpenTGH)];
    };
    setSharpenGroup(s.threadgroupSharpen);

    s.psoAnalyze = makePipeline(compiler, library, @"tsr_analyze", fc, true, &error);
    if (s.psoAnalyze) s.psoResolve = makePipeline(compiler, library, @"tsr_resolve", fc, tgSimd, &error);
    if (s.psoResolve && s.post) s.psoSharpen = makePipeline(compiler, library, @"tsr_sharpen", fc, tgSimd, &error);
    if (!s.psoAnalyze || !s.psoResolve || (s.post && !s.psoSharpen))
    {
        appendLog(log, @"MTSR: pipeline", error);
        return std::unexpected(Error::PipelineCompile);
    }

    const NSUInteger tgThreads = s.threadgroup.width * s.threadgroup.height;
    if (s.psoSharpen && s.threadgroupSharpen.width * s.threadgroupSharpen.height > s.psoSharpen.maxTotalThreadsPerThreadgroup)
    {
        s.threadgroupSharpen = s.threadgroup;   // refused: pass 2's size, and the pipeline rebuilt for it
        setSharpenGroup(s.threadgroupSharpen);
        s.psoSharpen = makePipeline(compiler, library, @"tsr_sharpen", fc, tgSimd, &error);
        if (!s.psoSharpen) { appendLog(log, @"MTSR: pipeline", error); return std::unexpected(Error::PipelineCompile); }
    }
    if (tgThreads > s.psoResolve.maxTotalThreadsPerThreadgroup ||
        (s.psoSharpen && tgThreads > s.psoSharpen.maxTotalThreadsPerThreadgroup))
    {
        appendLog(log, @"MTSR: threadgroup size exceeds maxTotalThreadsPerThreadgroup", nil);
        return std::unexpected(Error::InvalidConfig);
    }

    // ---- argument tables (one per pass, sized exactly) ----------------------------------------
    s.tblAnalyze = makeTable(device, 18, @"MTSR.analyze", &error, 2);
    s.tblResolve = makeTable(device, 12, @"MTSR.resolve", &error);
    s.tblSharpen = makeTable(device, 4,  @"MTSR.sharpen", &error);

    // ---- textures -----------------------------------------------------------------------------
    // 16 bytes per display pixel here; the render-resolution textures (see sizeRenderTargets)
    // are made on the first frame, at the size the title actually renders.
    // The display-resolution history stays half-float. A dithered 10-bit sqrt history was
    // built and measured: 48 MB less at 1080p -> 4K and no faster, but 3-4x coarser above
    // display white, where the reversible tonemap magnifies each step (17% at 100x white).
    s.device = device;
    for (int i = 0; i < 2; ++i)
        s.history[i] = makeTexture(device, MTLPixelFormatRGBA16Float, cfg.displayWidth, cfg.displayHeight, @"MTSR.history");

    s.constants = [device newBufferWithLength:detail::kConstantsStride * cfg.framesInFlight
                                      options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
    s.constants.label = @"MTSR.constants";
    s.stamps = [device newBufferWithLength:sizeof(std::uint32_t) * cfg.framesInFlight
                                   options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
    s.done   = [device newBufferWithLength:sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
    s.stamps.label = @"MTSR.stamps";
    s.done.label   = @"MTSR.done";
    if (cfg.autoExposure || cfg.exposureTexture)
    {
        s.logLumaCount.assign(cfg.framesInFlight, 0u);
        s.logLuma = [device newBufferWithLength:sizeof(float) * cfg.framesInFlight options:MTLResourceStorageModeShared];
        s.logLuma.label = @"MTSR.logLuma";
        if (!s.logLuma) { appendLog(log, @"MTSR: resource allocation", nil); return std::unexpected(Error::ResourceAllocation); }
        s.logLumaCPU = static_cast<float*>(s.logLuma.contents);
        std::fill_n(s.logLumaCPU, cfg.framesInFlight, 0.0f);
    }

    MTLResidencySetDescriptor* rd = [MTLResidencySetDescriptor new];
    rd.label           = @"MTSR";
    // 2 histories, constants, stamps, done, logLuma, then 12 render-resolution textures (twice that briefly
    // while a resize's old set waits to be released).
    rd.initialCapacity = 18;
    s.residency        = [device newResidencySetWithDescriptor:rd error:&error];

    if (!s.tblAnalyze || !s.tblResolve || !s.tblSharpen || !s.constants || !s.stamps || !s.done || !s.residency ||
        !s.history[0] || !s.history[1])
    {
        appendLog(log, @"MTSR: resource allocation", error);
        return std::unexpected(Error::ResourceAllocation);
    }

    for (int i = 0; i < 2; ++i)
    {
        [s.residency addAllocation:s.history[i]];
        s.idHistory[i] = s.history[i].gpuResourceID;
        s.footprint   += s.history[i].allocatedSize;
    }
    s.displayFootprint = s.footprint;
    [s.residency addAllocation:s.constants];
    [s.residency addAllocation:s.stamps];
    [s.residency addAllocation:s.done];
    s.stampsCPU = static_cast<std::uint32_t*>(s.stamps.contents);
    s.doneCPU   = static_cast<const volatile std::uint32_t*>(s.done.contents);
    *static_cast<std::uint32_t*>(s.done.contents) = 0;
    if (s.logLuma) [s.residency addAllocation:s.logLuma];
    [s.residency commit];
    [s.residency requestResidency];   // page in now, not on the first frame
    s.residencyRequested = true;
    s.constantsAddress = s.constants.gpuAddress;
    s.constantsCPU     = static_cast<std::byte*>(s.constants.contents);

    return Upscaler(std::move(impl));
}

// ---------------------------------------------------------------------------------------------
// Per-frame encoding
// ---------------------------------------------------------------------------------------------

bool Upscaler::encode(CommandBufferRef commandBufferRef, const FrameInputs& in)
{
    if (!impl_ || !commandBufferRef) return false;
    Impl& s = *impl_;
    // Checked here too, so a bad frame opens no encoder at all (encodeInto checks again).
    if (!inputsUsable(s.cfg, in)) { assert(!"MTSR: unusable FrameInputs"); s.haveHistory = false; return false; }
    const id<MTL4CommandBuffer> commandBuffer = commandBufferRef.as<id<MTL4CommandBuffer>>();
    if (s.cfg.attachResidencySet) [commandBuffer useResidencySet:s.residency];

    id<MTL4ComputeCommandEncoder> enc = [commandBuffer computeCommandEncoder];
    // Named so the Metal Performance HUD's "Top Labeled Encoders" lists MTSR with its GPU time.
    enc.label = @"MTSR";
    if (s.cfg.queueBarriers)
    {
        // Consumer barrier: wait for whatever rendered colour/depth/motion earlier on this queue
        // (and for last frame's history writes, which are also Dispatch-stage work).
        [enc barrierAfterQueueStages:MTLStageFragment | MTLStageDispatch | MTLStageBlit
                        beforeStages:MTLStageDispatch
                   visibilityOptions:MTL4VisibilityOptionDevice];
    }
    const bool encoded = encodeInto(enc, in);
    if (s.cfg.queueBarriers)
    {
        // Producer barrier: later passes that read the output (or overwrite the inputs) wait for
        // our dispatches. Vertex work is left free: it touches neither, so the next frame's
        // geometry and tiling run alongside the upscale instead of queuing behind it.
        [enc barrierAfterStages:MTLStageDispatch
              beforeQueueStages:MTLStageFragment | MTLStageDispatch | MTLStageBlit
              visibilityOptions:MTL4VisibilityOptionDevice];
    }
    [enc endEncoding];
    return encoded;
}

bool Upscaler::encodeInto(ComputeEncoderRef encoderRef, const FrameInputs& in)
{
    if (!impl_ || !encoderRef) return false;
    Impl& s = *impl_;
    const id<MTL4ComputeCommandEncoder> enc = encoderRef.as<id<MTL4ComputeCommandEncoder>>();
    // Handles are unretained; these locals only live for the argument-table writes below.
    const auto resourceID = [](TextureRef t) { return t.as<id<MTLTexture>>().gpuResourceID; };
    // Missing or undersized textures, or a render size outside the configured maximum: skip the
    // frame (nothing is encoded, the output is left as it was) and restart history on the next
    // good one. Debug builds stop here so the integration bug is seen.
    if (!inputsUsable(s.cfg, in)) { assert(!"MTSR: unusable FrameInputs"); s.haveHistory = false; return false; }
    // Frame N reuses frame N - framesInFlight's constants slot, exposure readback and retired
    // textures: wait for that frame to finish. A caller running further ahead (nothing upstream
    // throttles it) waits here; one whose GPU never catches up within half a second skips.
    if (s.frame >= s.cfg.framesInFlight)
    {
        const std::uint32_t need = s.frame - s.cfg.framesInFlight + 1;
        const auto finished = [&] { return static_cast<std::int32_t>(*s.doneCPU - need) >= 0; };
        for (int i = 0; i < 5000 && !finished(); ++i) usleep(100);
        if (!finished()) { s.haveHistory = false; return false; }
    }
    // Render-resolution textures: made on the first frame, grown if this render size is larger
    // than any before (that restarts history), and old ones released once the GPU is done.
    s.releaseRetired();
    if (!s.sizeRenderTargets(in.renderWidth, in.renderHeight)) { s.haveHistory = false; return false; }
    // ... and the same-jitter store grown if this render size has more jitter phases than it holds.
    if (const std::uint32_t need = Impl::phaseSlotsFor(s.cfg.displayWidth, in.renderWidth);
        s.cfg.tuning.phaseTolerance > 0.0f && need > s.slotCount && s.growPhaseStore(need))
    {
        // The new store's counters are undefined until the shader zeroes them, which it does on a
        // frame whose render size differs from the last one's or that has no history. A growth
        // always falls on such a frame (the size before had fewer phases); if it ever does not,
        // drop the history so that it does.
        if (s.prevRenderSize.x == static_cast<float>(in.renderWidth) && s.prevRenderSize.y == static_cast<float>(in.renderHeight))
            s.haveHistory = false;
    }

    const std::uint32_t cur  = s.frame & 1u;
    const std::uint32_t prev = cur ^ 1u;

    // ---- constants: built in registers with simd, written with one copy -----------------------
    const simd_float2 renderPx    = simd_make_float2(static_cast<float>(in.renderWidth), static_cast<float>(in.renderHeight));
    const simd_float2 displaySize = simd_make_float2(static_cast<float>(s.cfg.displayWidth), static_cast<float>(s.cfg.displayHeight));
    // Jitter is a sub-pixel offset: anything non-finite or beyond one render pixel is an engine bug.
    const simd_float2 jitter      = simd_make_float2(std::clamp(finiteOr(in.jitterX, 0.0f), -1.0f, 1.0f),
                                                     std::clamp(finiteOr(in.jitterY, 0.0f), -1.0f, 1.0f));
    const bool        valid       = s.haveHistory && !in.reset;
    const simd_float2 upscale     = displaySize / renderPx;
    const Tuning& tune = s.cfg.tuning;

    // ---- exposure -------------------------------------------------------------------------------
    // The exposure only places MTSR's working space (output is divided by the same value), so
    // with auto exposure it is measured, not trusted: the log-average luminance of the frame that
    // last used this ring slot. It moves in half-stop steps, only once the scene has drifted
    // three quarters of a stop away, because each change re-expresses the history and restarts
    // the still-image test: a value that crept every frame would keep both from settling.
    const std::uint32_t ring = s.frame % s.cfg.framesInFlight;
    // (std::max would pass a NaN straight through, so the finite check comes first.)
    float exposure = std::clamp(finiteOr(in.preExposure, 1.0f), 1.0e-6f, 1.0e6f);
    if (s.logLuma)
    {
        if (s.logLumaCount[ring] > 0)
        {
            float want;
            if (s.cfg.exposureTexture)
            {
                // The engine's own exposure, as the GPU read it; 0 if that frame never ran.
                // ±19.5 stops is the widest half-stop step inside preExposure's 1e-6..1e6 range.
                const float v = s.logLumaCPU[ring];
                want = std::isfinite(v) && v > 0.0f ? std::clamp(std::log2(v), -19.5f, 19.5f) : NAN;
            }
            else
            {
                const float avg = s.logLumaCPU[ring] / static_cast<float>(s.logLumaCount[ring]);
                want = std::clamp(std::log2(std::max(tune.autoExposureKey, 1.0e-4f)) - avg, -24.0f, 24.0f);
            }
            if (std::isfinite(want) && (!s.autoKnown || std::fabs(want - s.autoLog2) > 0.75f))
            {
                s.autoLog2  = std::round(want * 2.0f) * 0.5f;
                s.autoKnown = true;
            }
        }
        if (s.autoKnown) exposure = std::exp2(s.autoLog2);
        s.logLumaCPU[ring]   = 0.0f;                                // this frame's sum starts here
        s.logLumaCount[ring] = s.cfg.exposureTexture ? 1u : in.renderWidth * in.renderHeight;
    }
    // An engine exposure that drifts by a hair every frame (CPU eye adaptation) would restart the
    // change test every frame: hold it until it moves 1/8 stop. Output brightness is unaffected.
    if (valid && std::fabs(std::log2(exposure / s.prevExposure)) < 0.125f) exposure = s.prevExposure;

    // Jittered motion vectors: a surface at unjittered position p is drawn at p - jitter, so the
    // engine's vector carries this frame's jitter minus the last one's. Removed in raw texel
    // units (the shader adds motionFix before scaling), so the vectors' own scale is kept.
    // motionScale gives render pixels, or display pixels for display-resolution motion.
    const simd_float2 motionPx = s.cfg.motionAtDisplayRes
        ? simd_make_float2(static_cast<float>(s.cfg.displayWidth), static_cast<float>(s.cfg.displayHeight)) : renderPx;
    const simd_float2 motionScale = simd_make_float2(finiteOr(in.motionScaleX, 0.0f), finiteOr(in.motionScaleY, 0.0f)) / motionPx;
    simd_float2 motionFix = 0.0f;
    if (s.cfg.jitteredMotion && valid)
    {
        const simd_float2 fixUV = s.prevJitter / s.prevRenderSize - jitter / renderPx;
        // A non-finite result (e.g. from a subnormal scale) becomes 0 so it can't poison the history.
        motionFix = simd_make_float2(finiteOr(motionScale.x != 0.0f ? fixUV.x / motionScale.x : 0.0f, 0.0f),
                                     finiteOr(motionScale.y != 0.0f ? fixUV.y / motionScale.y : 0.0f, 0.0f));
    }

    // 1/viewZ = depth * A + B for the four projection conventions.
    // A near plane of 0 (or NaN) would put 1/0 into every depth; a non-finite far plane is infinite.
    const float n = std::max(finiteOr(in.cameraNear, 0.1f), 1.0e-6f), f = finiteOr(in.cameraFar, 0.0f);
    simd_float2 depthLinear;
    if (f > n) depthLinear = s.cfg.reversedZ ? simd_make_float2((f - n) / (f * n), 1.0f / f)
                                              : simd_make_float2(-(f - n) / (f * n), 1.0f / n);
    else       depthLinear = s.cfg.reversedZ ? simd_make_float2(1.0f / n, 0.0f)
                                              : simd_make_float2(-1.0f / n, 1.0f / n);
    // View depth in units of the near plane (when it is 1 or more): every depth test is a ratio, but
    // the value is capped at 60000 to fit half storage, which in an engine with large world units
    // (near = 10 in centimetres) merged everything past ~600 m into one depth. Latched on reset
    // frames so a near plane that changes mid-shot doesn't rescale this frame against the stored one.
    if (!valid) s.depthScale = std::max(n, 1.0f);
    depthLinear *= s.depthScale;

    // ---- which slice of the phase store this frame's jitter owns ------------------------------
    // Matched by value, so any repeating jitter sequence works, not only Upscaler::jitter().
    // The shader calls no block motionless on a frame whose exposure or render size differs from
    // the last one, so those reset the store as a history reset does.
    if (!valid || !simd_equal(renderPx, s.prevRenderSize) || exposure != s.prevExposure)
    {
        s.slotResetFrame = s.frame;
        s.slotNext = 0;
        std::fill(std::begin(s.slotUsed), std::end(s.slotUsed), false);
        s.everMatched = false;
    }
    int phaseSlot = -1;
    float phaseDist = 0.0f;
    for (std::uint32_t i = 0; i < s.slotCount; ++i)
        if (s.slotUsed[i] && simd_distance(s.slotJitter[i], jitter) < 1.0e-5f) { phaseSlot = static_cast<int>(i); break; }
    // A jitter sequence longer than the store (Halton 1024 and the like) never repeats within it, and
    // without a comparison every block used to count as static: whatever moved or changed there then
    // kept its old colours for the whole still-image history (trails behind moving objects, smoke as
    // a blob). Such frames are compared with the recent slice of the nearest jitter instead; the
    // shader widens the tolerance by how far that offset can move the block's mean (v41).
    // The new frame still gets a slice of its own (below), so a repeating sequence fills the store
    // and finds its exact matches as before; only the comparison uses the nearby slice.
    int readSlot = phaseSlot;
    if (phaseSlot < 0)
    {
        float best = detail::kNearJitter;
        for (std::uint32_t i = 0; i < s.slotCount; ++i)
            if (s.slotUsed[i] && s.frame - s.slotFrame[i] <= s.slotCount)
                if (const float d = simd_distance(s.slotJitter[i], jitter); d < best) { best = d; readSlot = static_cast<int>(i); }
        if (readSlot >= 0) phaseDist = best;
    }
    // A slice older than one cycle may predate a block's motionless run: rewrite it, do not compare.
    const bool phaseMatch = readSlot >= 0 && s.frame - s.slotFrame[readSlot] <= s.slotCount;
    // Only an exact repeat can prove a block static: a nearby-jitter slice is compared with a
    // tolerance wide enough for the jitter's own effect, and a 4x4 mean of textured content sliding
    // across the screen (asteroids drifting in a menu) stays inside it, so such a comparison can
    // only show a change. v43: nearest matches no longer make the test live.
    if (phaseMatch && phaseDist == 0.0f) { s.lastPhaseMatch = s.frame; s.everMatched = true; }
    // Live: the jitter sequence repeats within the store, so blocks can be proven static. With a
    // random or very long sequence, or a render size that keeps changing, it never is, and no
    // pixel then gets the still-image treatment (v43: it used to get it everywhere, which kept
    // the old colours of anything moving without motion vectors).
    // Also not before a whole store's worth of frames and one more since the last reset: that is
    // when a block that stayed motionless has had its first comparison and reaches "settled" (one
    // frame later since shader v29), so nothing reads as unproven just from the reset.
    const bool phaseLive = s.everMatched && s.frame - s.lastPhaseMatch <= s.slotCount
                        && s.frame - s.slotResetFrame > s.slotCount;
    s.phaseLiveNow = phaseLive && tune.phaseTolerance > 0.0f;
    if (phaseSlot < 0) { phaseSlot = static_cast<int>(s.slotNext); s.slotNext = (s.slotNext + 1) % s.slotCount; }
    s.slotJitter[phaseSlot] = jitter;  s.slotUsed[phaseSlot] = true;  s.slotFrame[phaseSlot] = s.frame;
    // Floors on the values the shader divides by or squares into a reciprocal: a tuning of 0 must
    // not become an infinite kernel or weight.
    const float maxAccum   = std::max(tune.maxAccum, 1.0f);
    const float sharpSigma = std::max(tune.sharpSigma, 0.05f);
    const float softSigma  = std::max(tune.softSigma, 0.05f) * simd_reduce_max(upscale);   // render px -> output px
    // 0 up to Balanced (1.7x), 1 from Performance (2x): thinEdgeGuard and sharpenRingLimit.
    const float performanceShare = std::clamp((simd_reduce_max(upscale) - 1.75f) / 0.2f, 0.0f, 1.0f);

    // The converged footprint, and its narrower still-view one: never wider than the normal box,
    // and not below a quarter pixel unless the box itself is (std::clamp with a low bound above
    // the high one, footprint < 0.25, is undefined and aborts in hardened builds).
    const float kernelBox = tune.footprint > 0.0f
                          ? tune.footprint + tune.footprintGrowth * (simd_reduce_max(upscale) - 1.0f) : 0.0f;
    const float kernelBoxStill = kernelBox > 0.0f && tune.stillFootprint > 0.0f
                               ? std::min(std::max(tune.stillFootprint, 0.25f), kernelBox) : 0.0f;
    // The output is clamped to what its format holds: half's largest value, or none for 32-bit float.
    const MTLPixelFormat outFormat = in.output.as<id<MTLTexture>>().pixelFormat;
    const float outputMax = (outFormat == MTLPixelFormatRGBA32Float || outFormat == MTLPixelFormatRG32Float ||
                             outFormat == MTLPixelFormatR32Float) ? 3.0e38f : 65504.0f;

    // Where a slice starts in the phase store (the integers the shader used to derive per pixel).
    const auto phaseOrg = [&s](std::uint32_t slice) {
        return simd_make_float2(static_cast<float>((slice % s.phaseCols) * s.phaseBlockW),
                                static_cast<float>((slice / s.phaseCols) * s.phaseBlockH));
    };
    const detail::Constants c{
        .renderSize      = renderPx,
        .invRenderSize   = simd_recip(renderPx),
        .prevRenderSize  = valid ? s.prevRenderSize : renderPx,
        .displaySize     = displaySize,
        .invDisplaySize  = simd_recip(displaySize),
        .upscale         = upscale,
        .jitter          = jitter,
        .prevJitter      = valid ? s.prevJitter : jitter,
        .motionScale     = motionScale,
        .depthLinear     = depthLinear,
        .exposure        = exposure,
        .invExposure     = 1.0f / exposure,
        .exposureRatio   = valid ? exposure / s.prevExposure : 1.0f,
        .depthTolerance  = tune.depthTolerance,
        .maxAccum        = maxAccum,
        .invMaxAccum     = 1.0f / maxAccum,
        .boxGamma        = tune.boxGamma,
        .momentBlend     = tune.momentBlend,
        .varianceHold    = tune.varianceHold,
        .reactiveScale   = 1.0f,
        .sharpness       = !s.cfg.sharpen ? 0.0f : std::clamp(finiteOr(in.sharpness, 0.0f), 0.0f, 1.0f)
                         * sharpenShare(tune, simd_reduce_max(upscale)),
        .historyValid    = valid ? 1.0f : 0.0f,
        .kernelSharp     = 1.0f / (2.0f * sharpSigma * sharpSigma),
        .kernelSoft      = 1.0f / (2.0f * softSigma * softSigma),
        .clipDistrust    = tune.clipDistrust,
        // Native resolution needs history least in motion (the frame itself is full res), so
        // the cap shrinks to 2/3 of its value there and reaches it at 2x.
        .motionAccum     = std::min(tune.motionAccum * std::clamp((1.0f + simd_reduce_max(upscale)) / 3.0f, 2.0f / 3.0f, 1.0f),
                                    maxAccum),
        .kernelRamp      = 1.0f / std::max(tune.kernelRampWeight, 1.0e-3f),
        .divergenceFloor = tune.divergenceFloor,
        .invChangeTolerance = tune.changeTolerance > 0.0f ? 1.0f / tune.changeTolerance : 0.0f,
        .invStretchTolerance = tune.stretchTolerance > 0.0f ? 1.0f / tune.stretchTolerance : 0.0f,
        .invParallaxTolerance = 1.0f / std::max(tune.parallaxTolerance, 1.0e-3f),
        .historySharpness = tune.historySharpness,
        .kernelBox       = kernelBox,
        .accumFalloff    = std::max(tune.accumFalloff, 1.0e-2f),
        .rangeSlack      = tune.rangeSlack,
        .rangeHold       = tune.rangeHold,
        .stillAccum      = std::max(tune.stillAccum, maxAccum),
        .invStillAccum   = 1.0f / std::max(tune.stillAccum, maxAccum),
        .stillWiden      = tune.stillWiden,
        .moveHold        = tune.moveHold,
        .phaseSlot       = static_cast<float>(phaseSlot),
        .phaseMatch      = phaseMatch ? 1.0f : 0.0f,
        // The signature is stored in 8 bits: a static block differs from its stored copy by up to ~0.6/255.
        .phaseTolerance  = tune.phaseTolerance > 0.0f ? std::max(tune.phaseTolerance, 1.0f / 255.0f) : 0.0f,
        .unsettledAccum  = tune.unsettledAccum,
        .phaseLive       = s.phaseLiveNow ? 1.0f : 0.0f,
        .moveBlend       = std::max(tune.moveBlend, tune.momentBlend),
        .moveVarHold     = std::min(tune.moveVarHold, tune.varianceHold),
        .missedRatio     = tune.missedRatio,
        .lightTolerance  = std::max(tune.lightTolerance, 0.0f),
        .lightSlack      = std::max(tune.lightSlack, 0.0f),
        .edgeAniso       = std::clamp(tune.edgeAniso, 0.0f, 0.95f),
        .edgeFloor       = std::max(tune.edgeFloor, 1.0e-8f),
        .thinHold        = std::clamp(tune.thinHold, 0.0f, 1.0f),
        .stillKeep       = std::clamp(tune.stillKeep, 0.0f, 1.0f),
        .sharpenMoving   = std::clamp(finiteOr(tune.sharpenMoving, 1.0f), 0.0f, 8.0f),
        // Above 1.5x the game samples its textures (mip level) for an ever coarser render pixel, so
        // settled pixels carry more texture blur: still strength grows in proportion past 1.5x
        // (1.33x at 2x, 2x at 3x, always within the limiter).
        .sharpenStill    = std::clamp(finiteOr(tune.sharpenStill, 1.0f), 0.0f, 8.0f)
                         * (1.0f + std::clamp(finiteOr(tune.sharpenStillGrowth, 0.0f), 0.0f, 4.0f)
                                 * std::max(simd_reduce_max(upscale) / 1.5f - 1.0f, 0.0f)),
        .sharpenNoise    = std::clamp(finiteOr(tune.sharpenNoise, 0.0f), 0.0f, 1.0f),
        .sharpenLuma     = finiteOr(tune.sharpenLuma, 0.0f) > 0.5f ? 1.0f : 0.0f,
        .motionFix       = motionFix,
        .sharpenBlur     = std::clamp(finiteOr(tune.sharpenBlur, 0.0f), 0.0f, 1.0f),
        .kernelBoxStill  = kernelBoxStill,
        .thinMotion      = std::clamp(finiteOr(tune.thinMotion, 0.0f), 0.0f, 1.0f),
        // Stair steps grow with the upscale factor: edgeSmoothNative of the strength at 1x, all of it from 2x.
        .edgeSmooth      = std::clamp(finiteOr(tune.edgeSmooth, 0.0f), 0.0f, 1.0f)
                         * std::clamp(finiteOr(tune.edgeSmoothNative, 1.0f) + (1.0f - finiteOr(tune.edgeSmoothNative, 1.0f)) * (simd_reduce_max(upscale) - 1.0f), 0.0f, 1.0f),
        .sharpenEdge     = std::clamp(finiteOr(tune.sharpenEdge, 0.0f), 0.0f, 1.0f),
        .edgeSmoothTexture = std::clamp(finiteOr(tune.edgeSmoothTexture, 0.35f), 0.0f, 1.0f),
        .edgeCoverage    = std::clamp(finiteOr(tune.edgeCoverage, 0.0f), 0.0f, 1.0f),
        .edgeHistory     = std::clamp(finiteOr(tune.edgeHistory, 0.0f), 0.0f, 1.0f),
        .edgeFresh       = std::clamp(finiteOr(tune.edgeFresh, 0.0f), 0.0f, 1.0f),
        .ghostReject     = std::clamp(finiteOr(tune.ghostReject, 0.0f), 0.0f, 1.0f),
        // Performance mode only: nothing below 1.75x, in full from 1.95x.
        .thinGuard       = std::clamp(finiteOr(tune.thinEdgeGuard, 0.0f), 0.0f, 1.0f) * performanceShare,
        .ringLimit       = std::clamp(finiteOr(tune.sharpenRingLimit, 0.0f), 0.0f, 1.0f) * performanceShare,
        .reactiveRest    = std::clamp(finiteOr(tune.reactiveAtRest, 1.0f), 0.0f, 1.0f),
        .phaseSlices     = static_cast<float>(s.slotCount),
        .phaseBlock      = simd_make_float2(static_cast<float>(s.phaseBlockW), static_cast<float>(s.phaseBlockH)),
        .phaseCols       = static_cast<float>(s.phaseCols),
        .outputMax       = outputMax,
        .phaseDist       = phaseDist,
        .phaseRead       = static_cast<float>(readSlot >= 0 ? readSlot : phaseSlot),
        .phaseOrgCount   = phaseOrg(s.slotCount),
        .phaseOrgRead    = phaseOrg(static_cast<std::uint32_t>(readSlot >= 0 ? readSlot : phaseSlot)),
        .phaseOrgWrite   = phaseOrg(static_cast<std::uint32_t>(phaseSlot)),
    };
    assert(detail::gatesOf(c) == s.gates && "MTSR: a tuning gate differs from what the pipelines were compiled with");
    // Ring of per-frame slots: the GPU may still be reading frame N-1's block, so each in-flight
    // frame gets its own. The buffer is write-combined and we only ever write it.
    const std::size_t slot = (s.frame % s.cfg.framesInFlight) * detail::kConstantsStride;
    std::memcpy(s.constantsCPU + slot, &c, sizeof c);
    const MTLGPUAddress constants = s.constantsAddress + slot;

    const MTLSize renderGrid  = MTLSizeMake(in.renderWidth, in.renderHeight, 1);
    const MTLSize displayGrid = MTLSizeMake(s.cfg.displayWidth, s.cfg.displayHeight, 1);
    // Whole threadgroups: the resolve and sharpen pipelines tell Metal every threadgroup is a
    // multiple of the SIMD width, which partial edge groups from dispatchThreads would break at
    // display sizes not divisible by the group size. The shaders skip threads past the edge.
    const MTLSize displayGroups = MTLSizeMake((displayGrid.width + s.threadgroup.width - 1) / s.threadgroup.width,
                                              (displayGrid.height + s.threadgroup.height - 1) / s.threadgroup.height, 1);
    const MTLResourceID idColor = resourceID(in.color);

    [enc pushDebugGroup:@"MTSR"];

    // ---- pass 1: analyse (render res) ---------------------------------------------------------
    id<MTL4ArgumentTable> t = s.tblAnalyze;
    [t setAddress:constants atIndex:0];
    [t setTexture:idColor atIndex:0];
    [t setTexture:resourceID(in.depth) atIndex:(s.cfg.depthIsDepthFormat ? 1 : 2)];
    [t setTexture:resourceID(in.motion) atIndex:3];
    if (s.cfg.reactiveMask) [t setTexture:resourceID(in.reactive) atIndex:4];
    [t setTexture:s.idMomA[prev]   atIndex:5];
    [t setTexture:s.idMomB[prev]   atIndex:6];
    [t setTexture:s.idDepth[prev]  atIndex:7];
    [t setTexture:s.idMotion[prev] atIndex:8];
    [t setTexture:s.idMomA[cur]    atIndex:9];
    [t setTexture:s.idMomB[cur]    atIndex:10];
    [t setTexture:s.idDepth[cur]   atIndex:11];
    [t setTexture:s.idMotion[cur]  atIndex:12];
    [t setTexture:s.idAux          atIndex:13];
    [t setTexture:s.idPhase        atIndex:14];
    [t setTexture:s.idGain         atIndex:15];
    [t setTexture:s.idEdge         atIndex:16];
    if (s.cfg.exposureTexture) [t setTexture:resourceID(in.exposure) atIndex:17];
    if (s.logLuma) [t setAddress:s.logLuma.gpuAddress + ring * sizeof(float) atIndex:1];
    [enc setComputePipelineState:s.psoAnalyze];
    [enc setArgumentTable:t];
    // The analysis shares its inputs through threadgroup memory (see the tile cache in the
    // shader), so it runs in whole 8x8 groups; threads past the content edge return early.
    [enc dispatchThreadgroups:MTLSizeMake((renderGrid.width + 7) / 8, (renderGrid.height + 7) / 8, 1)
        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

    // Intra-pass barrier instead of a new encoder: the resolve reads what the analysis wrote.
    [enc barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch
                 visibilityOptions:MTL4VisibilityOptionDevice];

    // ---- pass 2: resolve (display res) --------------------------------------------------------
    t = s.tblResolve;
    [t setAddress:constants atIndex:0];
    [t setTexture:idColor           atIndex:0];
    [t setTexture:s.idMomA[cur]     atIndex:1];
    [t setTexture:s.idMomB[cur]     atIndex:2];
    [t setTexture:s.idMotion[cur]   atIndex:3];
    [t setTexture:s.idAux           atIndex:4];
    [t setTexture:s.idHistory[prev] atIndex:5];
    [t setTexture:s.idHistory[cur]  atIndex:6];
    [t setTexture:s.idGain          atIndex:8];
    [t setTexture:s.idEdge          atIndex:9];
    [t setTexture:s.idPhase         atIndex:10];
    [t setTexture:s.idDepth[cur]    atIndex:11];
    if (!s.cfg.sharpen) [t setTexture:resourceID(in.output) atIndex:7];
    [enc setComputePipelineState:s.psoResolve];
    [enc setArgumentTable:t];
    [enc dispatchThreadgroups:displayGroups threadsPerThreadgroup:s.threadgroup];

    // ---- pass 3: sharpen and edge smoothing (display res, optional) ---------------------------
    if (s.post)
    {
        [enc barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
        t = s.tblSharpen;
        [t setAddress:constants atIndex:0];
        [t setTexture:s.idHistory[cur]          atIndex:0];
        [t setTexture:resourceID(in.output)   atIndex:1];
        [t setTexture:s.idAux                 atIndex:2];
        [t setTexture:s.idEdge                atIndex:3];
        [enc setComputePipelineState:s.psoSharpen];
        [enc setArgumentTable:t];
        [enc dispatchThreadgroups:MTLSizeMake((displayGrid.width + s.threadgroupSharpen.width - 1) / s.threadgroupSharpen.width,
                                              (displayGrid.height + s.threadgroupSharpen.height - 1) / s.threadgroupSharpen.height, 1)
            threadsPerThreadgroup:s.threadgroupSharpen];
    }

    // ---- frame done stamp: written once every pass above has finished ---------------------------
    s.stampsCPU[ring] = s.frame + 1;
    [enc barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit
                 visibilityOptions:MTL4VisibilityOptionNone];
    [enc copyFromBuffer:s.stamps sourceOffset:sizeof(std::uint32_t) * ring
               toBuffer:s.done destinationOffset:0 size:sizeof(std::uint32_t)];

    [enc popDebugGroup];

    // ---- advance temporal state ---------------------------------------------------------------
    s.prevJitter     = jitter;
    s.prevRenderSize = renderPx;
    s.prevExposure   = exposure;
    s.haveHistory    = true;
    ++s.frame;
    return true;
}

} // namespace mtsr
