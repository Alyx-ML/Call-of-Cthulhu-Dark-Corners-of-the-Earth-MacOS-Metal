// MTSR temporal super resolution between the Metal 3 work of the renderer (d3d9_mtsr.h).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <MTSR.h>
#include <optional>
#include <string>
#include <utility>
// rt32.h (rt_log, rt_fatal): not included, because its CPU register macros (cpu32.h) are not C++ (as in d3d9_nrd.mm)
extern "C" void rt_log(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
extern "C" void rt_fatal(const char* fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
#include "d3d9_mtsr.h"

namespace {

constexpr uint32_t kFrames = 3;            // MTSR frames in flight: one command allocator for each
constexpr uint64_t kWaitMs = 10000;        // the longest CPU wait for the GPU before the program stops
constexpr size_t kMaxInputs = 16;          // the textures of the renderer that the residency set can hold

const char* error_name(mtsr::Error e)
{
    switch (e)
    {
        case mtsr::Error::UnsupportedDevice: return "the GPU does not support Metal 4";
        case mtsr::Error::InvalidConfig: return "invalid configuration";
        case mtsr::Error::ShaderCompile: return "shader library";
        case mtsr::Error::PipelineCompile: return "pipeline creation";
        case mtsr::Error::ResourceAllocation: return "out of GPU memory";
    }
    return "unknown error";
}

struct State
{
    id<MTLDevice> dev = nil;
    id<MTL4CommandQueue> queue = nil;
    id<MTL4Compiler> compiler = nil;
    id<MTLSharedEvent> event = nil;        // cb signals odd values (Metal 3 work done), MTSR signals even values
    id<MTL4CommandAllocator> alloc[kFrames] = {};
    uint64_t alloc_done[kFrames] = {};     // the event value after the last frame that used the allocator
    id<MTLResidencySet> inputs = nil;      // the textures of the renderer that MTSR reads and writes
    // The textures in `inputs`. Metal 4 command buffers do not keep their textures: `tex` keeps each one until the GPU
    // completed the last frame that used it (`done`, an event value).
    struct Input { id<MTLTexture> tex = nil; uint64_t done = 0; };
    Input input[kMaxInputs] = {};
    size_t ninput = 0;
    std::optional<mtsr::Upscaler> tsr;
    uint32_t display_w = 0, display_h = 0;
    uint64_t value = 0;                    // the last event value used
    uint64_t frame = 0;

    // the GPU completed the work up to event value v
    void wait_value(uint64_t v, const char* why) const
    {
        if (v == 0 || event.signaledValue >= v) return;
        if (![event waitUntilSignaledValue:v timeoutMS:kWaitMs])
            rt_fatal("[d3d9] MTSR: the GPU did not complete the frame %s in %llu s", why, (unsigned long long)(kWaitMs / 1000));
    }

    ~State()
    {
        // the upscaler frees its textures at once: the GPU must not use them after that
        if (event && value && event.signaledValue < value) [event waitUntilSignaledValue:value timeoutMS:1000];
    }
};

State& state()
{
    static State s;
    return s;
}

void setup(State& s, id<MTLDevice> dev)
{
    if (s.dev == dev) return;
    if (s.dev) rt_fatal("[d3d9] MTSR: the Metal device changed");
    if (![dev supportsFamily:MTLGPUFamilyMetal4])
        rt_fatal("[d3d9] MTSR needs a GPU with Metal 4 (Apple M1 or later on macOS 26). Choose a MetalFX setting for Anti-Aliasing");
    NSError* err = nil;
    MTL4CommandQueueDescriptor* qd = [MTL4CommandQueueDescriptor new];
    qd.label = @"MTSR";
    s.queue = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
    if (!s.queue) rt_fatal("[d3d9] MTSR: Metal did not create a Metal 4 command queue: %s", err.localizedDescription.UTF8String);
    s.compiler = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
    if (!s.compiler) rt_fatal("[d3d9] MTSR: Metal did not create a Metal 4 compiler: %s", err.localizedDescription.UTF8String);
    s.event = [dev newSharedEvent];
    if (!s.event) rt_fatal("[d3d9] MTSR: Metal did not create a shared event");
    for (uint32_t i = 0; i < kFrames; i++)
    {
        s.alloc[i] = [dev newCommandAllocator];
        if (!s.alloc[i]) rt_fatal("[d3d9] MTSR: Metal did not create a command allocator");
    }
    MTLResidencySetDescriptor* rd = [MTLResidencySetDescriptor new];
    rd.label = @"MTSR inputs";
    rd.initialCapacity = 8;
    s.inputs = [dev newResidencySetWithDescriptor:rd error:&err];
    if (!s.inputs) rt_fatal("[d3d9] MTSR: Metal did not create a residency set: %s", err.localizedDescription.UTF8String);
    [s.queue addResidencySet:s.inputs];
    s.dev = dev;
}

// the upscaler for the display size of out (a new one after a change of the size)
void ensure_upscaler(State& s, id<MTLTexture> out)
{
    uint32_t w = (uint32_t)out.width, h = (uint32_t)out.height;
    if (s.tsr && s.display_w == w && s.display_h == h) return;
    s.wait_value(s.value, "before the upscaler is made again");
    s.tsr.reset();
    NSString* lib = [[NSBundle mainBundle] pathForResource:@"MTSR" ofType:@"metallib"];
    if (!lib) rt_fatal("[d3d9] MTSR: the app has no MTSR.metallib in Contents/Resources");
    mtsr::Config cfg;
    cfg.maxRenderWidth = w;                // render-size memory follows the size that is submitted
    cfg.maxRenderHeight = h;
    cfg.displayWidth = w;
    cfg.displayHeight = h;
    cfg.depthIsDepthFormat = false;        // the R32Float copy of the depth (d3d9_enhance.m taa_motion)
    cfg.reversedZ = false;                 // Direct3D 9: near at 0
    cfg.framesInFlight = kFrames;
    // The renderer applies the texture mip bias of the package's INTEGRATION.md (section 4) to the scene draws
    // (d3d9_metal.m taa_draw_offset). With that bias, section 4 sets this value to 0. The other values stay at
    // their defaults (section 1).
    cfg.tuning.sharpenStillGrowth = 0.0f;
    cfg.metallibPath = lib.fileSystemRepresentation;
    std::string log;
    auto made = mtsr::Upscaler::create(s.dev, s.compiler, cfg, &log);
    if (!made) rt_fatal("[d3d9] MTSR was not created for %ux%u (%s): %s", w, h, error_name(made.error()), log.c_str());
    s.tsr.emplace(std::move(*made));
    s.display_w = w;
    s.display_h = h;
    rt_log("[d3d9] MTSR for the display size %ux%u (shaders: %s)", w, h, lib.lastPathComponent.UTF8String);
}

// The textures of this frame in the residency set of the queue. A texture of an earlier frame leaves the set when
// the GPU completed the last frame that used it, so the set holds only textures in use (no CPU wait).
void make_resident(State& s, id<MTLTexture> const (&tex)[4])
{
    bool changed = false;
    const uint64_t completed = s.event.signaledValue;
    size_t keep = 0;
    for (size_t i = 0; i < s.ninput; i++)
    {
        bool used = false;
        for (id<MTLTexture> t : tex) used |= s.input[i].tex == t;
        if (!used && s.input[i].done <= completed)
        {
            [s.inputs removeAllocation:s.input[i].tex];
            changed = true;
            continue;
        }
        if (keep != i) s.input[keep] = s.input[i];
        keep++;
    }
    for (size_t i = keep; i < s.ninput; i++) s.input[i] = {};
    s.ninput = keep;
    for (id<MTLTexture> t : tex)
    {
        bool have = false;
        for (size_t i = 0; i < s.ninput; i++) have |= s.input[i].tex == t;
        if (have) continue;
        if (s.ninput == kMaxInputs)
            rt_fatal("[d3d9] MTSR: more than %zu textures of the renderer are in use on the GPU", kMaxInputs);
        s.input[s.ninput].tex = t;
        s.input[s.ninput].done = 0;
        s.ninput++;
        [s.inputs addAllocation:t];
        changed = true;
    }
    if (changed) [s.inputs commit];
}

} // namespace

extern "C" void d3d9_mtsr_jitter(uint32_t frame, uint32_t rw, uint32_t dw, float* x, float* y)
{
    mtsr::Jitter j = mtsr::Upscaler::jitter(frame, rw, dw);
    *x = j.x;
    *y = j.y;
}

extern "C" void d3d9_mtsr_render_size(int mode, uint32_t dw, uint32_t dh, uint32_t* rw, uint32_t* rh)
{
    mtsr::QualityMode q = mtsr::QualityMode::NativeAA;
    switch (mode)
    {
        case 1: q = mtsr::QualityMode::NativeAA; break;
        case 2: q = mtsr::QualityMode::Quality; break;
        case 3: q = mtsr::QualityMode::Balanced; break;
        case 4: q = mtsr::QualityMode::Performance; break;
        default: rt_fatal("[d3d9] MTSR: %d is not an anti-aliasing mode", mode);
    }
    mtsr::RenderSize r = mtsr::renderSize(q, dw, dh);
    *rw = r.width;
    *rh = r.height;
}

extern "C" void d3d9_mtsr_release(void)
{
    @autoreleasepool
    {
        State& s = state();
        if (!s.tsr) return;
        // the upscaler frees its textures at once: the GPU must not use them after that
        s.wait_value(s.value, "before MTSR is released");
        s.tsr.reset();
        s.display_w = s.display_h = 0;
        [s.inputs removeAllAllocations];
        [s.inputs commit];
        for (size_t i = 0; i < s.ninput; i++) s.input[i] = {};
        s.ninput = 0;
        rt_log("[d3d9] MTSR released (another Anti-Aliasing setting is in use)");
    }
}

extern "C" void d3d9_mtsr_encode(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> color, id<MTLTexture> depth,
                                 id<MTLTexture> motion, id<MTLTexture> out, float jx, float jy, float zn, float zf, int reset)
{
    @autoreleasepool
    {
        State& s = state();
        setup(s, dev);
        if (!(color.usage & MTLTextureUsageShaderRead) || !(out.usage & MTLTextureUsageShaderWrite))
            rt_fatal("[d3d9] MTSR: the scene texture cannot be read or the output texture cannot be written");
        if (color.width > out.width || color.height > out.height || depth.width < color.width || depth.height < color.height ||
            motion.width < color.width || motion.height < color.height)
            rt_fatal("[d3d9] MTSR: the scene (%lux%lu), its depth (%lux%lu), its motion (%lux%lu) and the output (%lux%lu) do not fit",
                     (unsigned long)color.width, (unsigned long)color.height, (unsigned long)depth.width,
                     (unsigned long)depth.height, (unsigned long)motion.width, (unsigned long)motion.height,
                     (unsigned long)out.width, (unsigned long)out.height);
        bool fresh = !s.tsr || s.display_w != out.width || s.display_h != out.height;
        ensure_upscaler(s, out);
        id<MTLTexture> const tex[4] = {color, depth, motion, out};
        make_resident(s, tex);

        uint32_t i = (uint32_t)(s.frame++ % kFrames);
        s.wait_value(s.alloc_done[i], "three frames back");
        [s.alloc[i] reset];
        id<MTL4CommandBuffer> c4 = [dev newCommandBuffer];
        if (!c4) rt_fatal("[d3d9] MTSR: Metal did not create a Metal 4 command buffer");
        [c4 beginCommandBufferWithAllocator:s.alloc[i]];
        c4.label = @"MTSR";
        mtsr::FrameInputs in;
        in.color = color;
        in.depth = depth;
        in.motion = motion;
        in.output = out;
        in.renderWidth = (uint32_t)color.width;
        in.renderHeight = (uint32_t)color.height;
        in.jitterX = jx;
        in.jitterY = jy;
        in.motionScaleX = 1.0f;            // the motion is in render pixels
        in.motionScaleY = 1.0f;
        in.cameraNear = zn;
        in.cameraFar = zf;
        in.preExposure = 1.0f;             // the scene of the game, before its post-processing, at its own brightness
        in.sharpness = 0.5f;
        in.reset = reset || fresh;
        s.tsr->encode(c4, in);
        [c4 endCommandBuffer];

        uint64_t ready = ++s.value, done = ++s.value;
        [cb encodeSignalEvent:s.event value:ready];
        [s.queue waitForEvent:s.event value:ready];
        MTL4CommitOptions* opt = [MTL4CommitOptions new];
        [opt addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
            if (fb.error) rt_log("[d3d9] MTSR: the GPU work failed: %s", fb.error.localizedDescription.UTF8String);
        }];
        [s.queue commit:&c4 count:1 options:opt];
        [s.queue signalEvent:s.event value:done];
        [cb encodeWaitForEvent:s.event value:done];
        s.alloc_done[i] = done;
        for (size_t k = 0; k < s.ninput; k++)
            for (id<MTLTexture> t : tex)
                if (s.input[k].tex == t) s.input[k].done = done;
        static bool logged = false;
        if (!logged)
        {
            rt_log("[d3d9] MTSR: first frame %lux%lu to %lux%lu (jitter %.3f %.3f, near %.3f, far %.1f, %llu bytes of GPU memory)",
                   (unsigned long)color.width, (unsigned long)color.height, (unsigned long)out.width,
                   (unsigned long)out.height, jx, jy, zn, zf, (unsigned long long)s.tsr->memoryFootprint());
            logged = true;
        }
    }
}
