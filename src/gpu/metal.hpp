#pragma once
// The offscreen Metal device behind the guest's D3D11 calls.
//
// Everything is keyed by the guest address of the D3D11 object (texture,
// buffer, sampler). src/recomp/d3d11.cpp keeps the CPU copies and calls in here
// whenever the guest writes data (a create with initial data, UpdateSubresource,
// Unmap) and for every clear and draw. A write after a draw that used the old
// contents gets a new Metal object, so draws already encoded keep what they
// saw: the D3D11 behaviour for constant buffers rewritten between draws.
//
// Shaders are the translated MSL in $DCUSA_SHADERS/msl (tools/shaderprep),
// looked up by compile request key. With a layer attached (set_layer), Present
// draws the back buffer into it; otherwise the device is offscreen and the back
// buffer is read back only for the frames DCUSA_FRAME writes.
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace dcusa::gpu {

// DCUSA_METAL=1, a Metal device, and a shader folder. Checked once.
bool enabled();

struct TextureDesc {
    std::uint32_t width = 0, height = 0, mips = 1, array = 1;
    std::uint32_t format = 0;  // DXGI_FORMAT
    std::uint32_t bind = 0;    // D3D11_BIND_*: 0x8 shader resource, 0x20 render target, 0x40 depth stencil
    std::uint32_t misc = 0;    // D3D11_RESOURCE_MISC_*: 0x1 generate mips, 0x4 texture cube
    bool initial = false;      // created with initial data for every subresource (all its mip levels)
    std::uint32_t samples = 1; // DXGI_SAMPLE_DESC.Count: MSAA render targets (DCUSA_MSAA)
};
void create_texture(std::uint32_t id, const TextureDesc& desc);
// Mip 0 of slice 0, rows `row_pitch` bytes apart (block rows for BCn).
void upload_texture(std::uint32_t id, const std::uint8_t* bytes, std::size_t size, std::uint32_t row_pitch);
// One subresource of an array or cube texture: `slice` (the face of a cube),
// mip level `mip`, rows `row_pitch` bytes apart.
void upload_texture_sub(std::uint32_t id, std::uint32_t slice, std::uint32_t mip, const std::uint8_t* bytes, std::size_t size,
                        std::uint32_t row_pitch);
// Part of level 0, slice 0: the texels (x, y) to (x + w, y + h) (a multiple of
// 4 for BC formats, except at the right and bottom edges), rows `row_pitch`
// bytes apart. The rest of the texture keeps what it had.
void upload_texture_region(std::uint32_t id, std::uint32_t x, std::uint32_t y, std::uint32_t w, std::uint32_t h,
                           const std::uint8_t* bytes, std::size_t size, std::uint32_t row_pitch);
void generate_mips(std::uint32_t id);

void upload_buffer(std::uint32_t id, const std::uint8_t* bytes, std::size_t size);

// The buffer ring (d3d11.cpp): guest memory the GPU reads in place. Metal wraps
// it in one buffer (page-aligned base and size, from the caller's thread, before
// the first use_guest_bytes); false where the backend cannot (Vulkan), and the
// caller keeps copying.
bool set_guest_ring(void* base, std::size_t bytes);
// A buffer's bytes are now `bytes`, inside the ring, read where they are (no
// copy). The caller leaves them unchanged until frames_completed() has passed
// the present being recorded.
void use_guest_bytes(std::uint32_t id, const std::uint8_t* bytes, std::size_t size);
// How many presents' command buffers have completed (frames numbered from 0, as
// frame_gpu_times counts them). Any thread.
std::uint64_t frames_completed();

// D3D11_SAMPLER_DESC, as the guest passed it.
struct SamplerDesc {
    std::uint32_t filter = 0, address[3] = {1, 1, 1};
    float mip_bias = 0;
    std::uint32_t max_aniso = 1, compare = 0;
    float border[4] = {};
    float min_lod = 0, max_lod = 3.402823466e+38f;
};
void create_sampler(std::uint32_t id, const SamplerDesc& desc);

struct BlendTarget {
    bool enable = false;
    std::uint32_t src = 2, dst = 1, op = 1, src_alpha = 2, dst_alpha = 1, op_alpha = 1;  // D3D11_BLEND / _OP
    std::uint32_t write_mask = 0xF;                                                     // D3D11 R1 G2 B4 A8
};
struct DepthDesc {
    bool enable = true, write = true;
    std::uint32_t func = 2;  // D3D11_COMPARISON_LESS
};
struct RasterDesc {
    std::uint32_t cull = 3;  // D3D11_CULL_BACK
    bool front_ccw = false, scissor = false;
};

struct VertexElement {
    std::string semantic;
    std::uint32_t index = 0, format = 0, slot = 0, offset = 0;
    bool instance = false;
    std::uint32_t step = 0;
};

constexpr unsigned kTargets = 8, kSlots = 16, kBuffers = 14, kStreams = 8;

// Everything a draw reads. Resource fields are guest object addresses (0 = none).
struct DrawState {
    std::uint64_t vs = 0, ps = 0;  // compile request keys
    // The input layout: a stored copy that is never freed (InputLayout objects
    // are few), so a draw copies a pointer, and its serial keys the pipeline.
    const std::vector<VertexElement>* layout = nullptr;
    std::uint32_t layout_serial = 0;
    std::uint32_t vb[kStreams]{}, stride[kStreams]{}, voff[kStreams]{};
    std::uint32_t ib = 0, ib_format = 0, ib_off = 0, topology = 4;
    std::uint32_t vs_cb[kBuffers]{}, ps_cb[kBuffers]{};
    std::uint32_t vs_srv[kSlots]{}, ps_srv[kSlots]{};  // the textures behind the views
    // The views' mip ranges: first level, and how many (0: the rest).
    std::uint8_t vs_srv_mip[kSlots]{}, ps_srv_mip[kSlots]{}, vs_srv_mips[kSlots]{}, ps_srv_mips[kSlots]{};
    std::uint32_t vs_samp[kSlots]{}, ps_samp[kSlots]{};
    std::uint32_t rtv[kTargets]{};  // render target textures
    std::uint8_t rtv_mip[kTargets]{};  // the level each render target view writes
    std::uint8_t rtv_slice[kTargets]{};  // and the array slice (a cube map's face)
    std::uint32_t dsv = 0;          // depth texture
    float viewport[6] = {0, 0, 1920, 1080, 0, 1};
    int scissor[4] = {0, 0, 1920, 1080};
    BlendTarget blend[kTargets];
    bool alpha_to_coverage = false;  // D3D11_BLEND_DESC.AlphaToCoverageEnable: foliage cut-outs
    float blend_factor[4] = {1, 1, 1, 1};
    DepthDesc depth;
    RasterDesc raster;
};

// The guest object went away: drop its texture, buffer or sampler.
void destroy(std::uint32_t id);

void clear_target(std::uint32_t texture, std::uint32_t mip, std::uint32_t slice, const float rgba[4]);
void clear_depth(std::uint32_t texture, float depth, std::uint8_t stencil, std::uint32_t flags);
void draw_indexed(const DrawState& s, std::uint32_t count, std::uint32_t start, std::int32_t base);
void draw(const DrawState& s, std::uint32_t count, std::uint32_t start);

// Commits the frame without waiting for it (at most two frames stay queued).
void submit();
// The render thread's waits so far (DCUSA_RT_LOG): on the GPU to free a frame,
// and for a drawable.
void rt_waits(double* gpu_ms, double* drawable_ms);

// The shader warm-up: before the game's first draw, every translated shader
// is compiled (on all cores, in the background) and the pipelines listed in
// `lists` are built (one describe() line each: the shader keys and the
// descriptor), so a scene's first frames do not wait for the compiler.
// Pipelines built later during the run are appended to `record` (also one of
// the lists, so the next start builds them too). DCUSA_WARMUP=0: no warm-up,
// recording only. warmup_progress is true once it has finished (or never
// started); done of total counts shaders and pipelines.
void warmup_start(const std::vector<std::string>& lists, const std::string& record);
bool warmup_progress(unsigned* done, unsigned* total);

// A CAMetalLayer (as void*, so C++ callers need no Objective-C) that show()
// draws into; nullptr detaches it.
void set_layer(void* ca_metal_layer);
// Post-process anti-aliasing (FXAA) of `texture` (the back buffer) in place,
// before show / read back. The game's own MSAA is not emulated.
void antialias(std::uint32_t texture);
// Draws `texture` (the back buffer) into the layer's next drawable, scaled to
// fit with black bars, and presents it with the frame. Call before submit().
void show(std::uint32_t texture);
// A texture drawn over every shown frame, lower left (0: none). Set from any
// thread; the texture is created and uploaded through the queue as usual.
void set_overlay(std::uint32_t texture);

// Commits the frame, waits, and copies `texture` (an RGBA8 or BGRA8 target) out
// as RGBA8 rows. False when it has no Metal texture.
bool read_rgba8(std::uint32_t texture, std::vector<std::uint8_t>* out, std::uint32_t* width, std::uint32_t* height);

// Debug: reads back every colour render target and prints how many texels are
// non-zero (DCUSA_METAL_SCAN=<present number> in d3d11.cpp).
void scan_targets();
void set_trace(bool on);

struct Stats {
    unsigned draws = 0, skipped = 0, pipelines = 0, pipeline_failures = 0, textures = 0, uploads = 0, clears = 0;
    unsigned frames = 0;
    std::string last_problem;
    // GPU execution time of committed command buffers (GPUEndTime -
    // GPUStartTime), summed, and how many completed: the frame-rate profile.
    double gpu_seconds = 0;
    unsigned gpu_buffers = 0;
};
const Stats& stats();
// DCUSA_MEM: Metal memory by kind, one line (MB).
std::string memory_report();
// GPU time of every command buffer completed so far, in microseconds
// (GPUEndTime - GPUStartTime). D3D11 timestamp queries read it.
std::uint64_t gpu_busy_us();
// The GPU start and end (us) of present `frame`'s command buffer (presents
// counted from 0), once it has completed; false until then.
bool frame_gpu_times(std::uint64_t frame, std::uint64_t* start_us, std::uint64_t* end_us);

}  // namespace dcusa::gpu
