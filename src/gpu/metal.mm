#include "gpu/metal.hpp"
#include "gpu/bc_decode.hpp"
#include "gpu/metal_direct.hpp"
#include "runtime/hitch.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <execinfo.h>
#include "../../third_party/meshoptimizer/src/meshoptimizer.h"
#include <map>
#import <QuartzCore/CAMetalLayer.h>
#include <TargetConditionals.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <atomic>
#include <chrono>
#include <deque>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <thread>
#include <unordered_set>
#include <sstream>
#include <unordered_map>

namespace dcusa::gpu {
namespace {

// Metal buffer indices: constant buffers keep their b# slot (0-13), vertex
// streams follow.
constexpr NSUInteger kStreamBase = 16;
constexpr NSUInteger kArenaSize = 8u << 20;  // upload arena; larger uploads get a buffer of their own

struct Texture {
    id<MTLTexture> tex = nil;
    TextureDesc desc;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    bool depth = false;
    bool shadow = false;  // drawn into with no colour target, square, at most 1024 (shadow_skipped)
    bool cube = false;  // a cube map (D3D11_RESOURCE_MISC_TEXTURECUBE): six faces per element
    // A BC texture on a GPU without BC sampling: held decoded (gpu/bc_decode),
    // each upload decoded on the way in.
    bool bc_decoded = false;
    // Top mip levels left out (DCUSA_TEXTURE_LIMIT): the Metal texture's level 0
    // is the game's level `skip`.
    std::uint32_t skip = 0;
    // A GPU blit copying the smaller levels into a new `tex` (upload_texture,
    // "mip carry-over") may not have run yet: CPU writes to those levels would
    // land first and be overwritten by it, so they go through the GPU too.
    bool carried = false;
    // MSAA (DCUSA_MSAA): the multisampled surface passes render into; `tex` is
    // its resolve, which everything that reads the texture sees.
    id<MTLTexture> ms = nil;
    // The multisampled surface's samples are kept past a pass only once
    // something has needed them: a pass that loads them or a shader that
    // reads texture2d_ms (ms_store). Until then a pass resolves and drops them.
    bool ms_needed = false;
    bool ms_dropped = false;  // its last pass resolved without keeping the samples
    std::uint32_t samples = 1;
    // A depth texture the shaders read as Texture2D: an R32Float copy, taken
    // again after each pass or clear that may have changed the depth.
    std::uint64_t written = 0, copied = ~0ull;
    id<MTLTexture> as_color = nil;
    // Views over a mip range of `tex` (key: first level << 8 | count), made when
    // a shader resource view does not start at level 0 or stops early.
    id<MTLTexture> views_of = nil;
    std::unordered_map<std::uint32_t, id<MTLTexture>> views;
    // Clears not encoded yet (deferred_clears): one bit per colour mip, and
    // the depth / stencil clear flags (1 depth, 2 stencil).
    std::uint32_t clear_mips = 0;
    float clear_rgba[16][4] = {};
    std::uint32_t clear_ds = 0;
    float clear_depth = 0;
    std::uint8_t clear_stencil = 0;
    id<MTLBuffer> depth_staging = nil;  // depth_as_color's, reused
};

struct Program {
    id<MTLFunction> fn = nil;
    std::string source;                    // as compiled
    std::vector<std::uint32_t> locations;  // a fragment function's user(locnN) inputs
    bool trimmed_from = false;             // a vertex function cut to a fragment function's inputs
    struct Input {
        std::uint32_t location;
        std::string semantic;
        std::uint32_t index;
    };
    std::vector<Input> inputs;
    bool failed = false;
};

// What a pipeline's functions read, from Metal's reflection, so a slot the game
// left empty gets a zero stand-in (D3D reads zeros there; Metal requires a binding).
struct StageUse {
    std::uint32_t buffers = 0;   // bit per constant buffer index
    std::uint32_t textures = 0;  // bit per texture index
    std::uint32_t depth = 0;     // of those, the depth2d ones
    std::uint32_t cube = 0;      // and the texturecube ones
    std::uint32_t ms = 0;        // and the texture2d_ms ones
    std::uint32_t samplers = 0;
    // Bytes the function reads from each constant buffer.
    std::uint32_t buffer_size[kBuffers] = {};
};
struct Pipeline {
    id<MTLRenderPipelineState> state = nil;
    StageUse vs, ps;
};

// A buffer's current bytes: a range of an upload arena, or a buffer of its own
// for large uploads.
struct BufferRef {
    id<MTLBuffer> buf = nil;
    NSUInteger off = 0, len = 0;
    const void* contents() const { return static_cast<const std::uint8_t*>(buf.contents) + off; }
};

struct Device {
    id<MTLDevice> dev = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLCommandBuffer> cmd = nil;
    id<MTLRenderCommandEncoder> enc = nil;
    std::uint32_t enc_rtv[kTargets]{};
    // What is bound on the current encoder, so a draw only sets what changed.
    // Cleared whenever a new encoder starts.
    struct Bound {
        void* pipeline = nullptr;
        void* depth = nullptr;
        double viewport[6] = {-1, -1, -1, -1, -1, -1};
        NSUInteger scissor[4] = {~0ul, ~0ul, ~0ul, ~0ul};
        int cull = -1, winding = -1;
        float blend[4] = {-1, -1, -1, -1};
        void* buf[2][kStreamBase + kStreams] = {};
        NSUInteger off[2][kStreamBase + kStreams] = {};
        void* tex[2][kSlots] = {};
        void* samp[2][kSlots] = {};
    } bound;
    std::uint8_t enc_mip[kTargets]{};
    std::uint8_t enc_slice[kTargets]{};
    std::uint32_t enc_dsv = 0;
    // The current encoder's multisampled attachments whose store action waits
    // for end_pass (MTLStoreActionUnknown): colour bits, depth, stencil.
    std::uint32_t enc_defer_color = 0;
    bool enc_defer_depth = false, enc_defer_stencil = false;
    std::string shader_dir;
    // The GPU samples BC1-BC7 itself (all Macs, recent iPads and iPhones);
    // otherwise BC textures are decoded on upload. DCUSA_BC_DECODE=1 forces that.
    bool bc_native = true;
    // DCUSA_TEXTURE_LIMIT=<side>: a sampled texture with mip levels larger than
    // this starts at the first level that fits (iOS: 1024, a GB less in attract;
    // elsewhere 0, every level).
    std::uint32_t texture_limit = 0;
    std::unordered_map<std::uint32_t, Texture> textures;
    std::unordered_map<std::uint32_t, BufferRef> buffers;
    // Upload arenas: buffer updates are copied into the current arena, so a
    // draw already encoded keeps the bytes it was given. A full arena waits in
    // `retired` until the command buffer that read it completes, then is reused.
    id<MTLBuffer> arena = nil;
    NSUInteger arena_used = 0;
    std::vector<id<MTLBuffer>> retired, spare_arenas;
    // Per arena, how many buffers' current bytes are in it. An arena the GPU is
    // done with is reused only at zero; until then it waits in `parked`.
    std::unordered_map<void*, unsigned> arena_live;
    std::vector<id<MTLBuffer>> parked;
    // The static arena: a buffer's first bytes (meshes, index buffers, constants
    // set once) are packed here instead of a Metal buffer each (tens of
    // thousands of a few KB, each at least a page), and so are long-lived
    // buffers moved out of parked arenas (compact_parked).
    id<MTLBuffer> static_arena = nil;
    NSUInteger static_used = 0;
    // The buffer ring (set_guest_ring): guest memory wrapped without a copy.
    id<MTLBuffer> ring = nil;
    const std::uint8_t* ring_base = nullptr;
    std::size_t ring_bytes = 0;
    // Frames committed without waiting, each with the arenas it retired.
    std::deque<std::pair<id<MTLCommandBuffer>, std::vector<id<MTLBuffer>>>> in_flight;
    std::unordered_map<std::uint32_t, id<MTLSamplerState>> samplers;
    std::unordered_map<std::uint64_t, Program> programs;
    std::map<std::pair<std::uint64_t, std::vector<std::uint32_t>>, Program> trimmed;  // vertex_for
    std::map<std::pair<std::uint64_t, std::uint64_t>, Program*> vertex_of;           // (vs, ps) -> vertex_for
    std::unordered_map<std::string, Pipeline> pipelines;
    id<MTLBuffer> zero_buffer = nil;
    id<MTLTexture> zero_texture = nil, zero_depth = nil, zero_cube = nil, zero_ms = nil;
    id<MTLSamplerState> default_sampler = nil;
    std::unordered_map<std::uint32_t, id<MTLDepthStencilState>> depth_states;
    std::unordered_map<std::string, bool> reported;
    Stats stats;
};

Device* g_dev = nullptr;
bool g_checked = false;
bool g_trace = false;  // set_trace(): one line per draw
// DCUSA_RT_LOG: the render thread's waits, summed (gpu_queue.mm prints them).
double g_rt_gpu_wait_ms = 0, g_rt_drawable_ms = 0;

void trace_draw(const DrawState& s, const char* kind, std::uint32_t count, const char* result) {
    if (!g_trace) return;
    std::fprintf(stderr, "draw %s n %u vs %016llx ps %016llx rt %06x/%06x ds %06x vp %.0f,%.0f %.0fx%.0f z %.2f-%.2f topo %u "
                 "blend %d %u/%u/%u %u/%u/%u mask %x cull %u ccw %d scissor %d depth %d/%d/%u vb %06x stride %u off %u ib %06x fmt %u srv",
                 kind, count, static_cast<unsigned long long>(s.vs), static_cast<unsigned long long>(s.ps), s.rtv[0],
                 s.rtv[1], s.dsv, s.viewport[0], s.viewport[1], s.viewport[2], s.viewport[3], s.viewport[4], s.viewport[5],
                 s.topology, s.blend[0].enable, s.blend[0].src, s.blend[0].dst, s.blend[0].op, s.blend[0].src_alpha,
                 s.blend[0].dst_alpha, s.blend[0].op_alpha, s.blend[0].write_mask, s.raster.cull, s.raster.front_ccw, s.raster.scissor,
                 s.depth.enable, s.depth.write, s.depth.func, s.vb[0], s.stride[0], s.voff[0], s.ib, s.ib_format);
    for (unsigned i = 0; i < 6; ++i) std::fprintf(stderr, " %06x", s.ps_srv[i]);
    std::fprintf(stderr, " cb %06x %06x: %s", s.ps_cb[0], s.vs_cb[0], result);
    auto b = g_dev->buffers.find(s.ps_cb[0]);
    if (s.ps_cb[0] && b != g_dev->buffers.end()) {
        const float* f = static_cast<const float*>(b->second.contents());
        std::fprintf(stderr, " ps_cb[%lu]", static_cast<unsigned long>(b->second.len));
        // DCUSA_METAL_TRACE_CB=<n>: print n floats of it (default 24).
        static const NSUInteger shown = std::getenv("DCUSA_METAL_TRACE_CB") ? std::atoi(std::getenv("DCUSA_METAL_TRACE_CB")) : 24;
        for (NSUInteger i = 0; i < std::min<NSUInteger>(shown, b->second.len / 4); ++i) std::fprintf(stderr, " %.3g", f[i]);
    } else if (s.ps_cb[0]) {
        std::fprintf(stderr, " ps_cb never uploaded");
    }
    std::fprintf(stderr, "\n");
    if (std::getenv("DCUSA_METAL_TRACE_CB") != nullptr) {
        for (unsigned slot = 1; slot < kBuffers; ++slot) {
            auto cb = g_dev->buffers.find(s.ps_cb[slot]);
            if (!s.ps_cb[slot] || cb == g_dev->buffers.end()) continue;
            const float* f = static_cast<const float*>(cb->second.contents());
            std::fprintf(stderr, "    ps_cb%u[%lu]", slot, static_cast<unsigned long>(cb->second.len));
            for (NSUInteger i = 0; i < std::min<NSUInteger>(128, cb->second.len / 4); ++i) std::fprintf(stderr, " %.3g", f[i]);
            std::fprintf(stderr, "\n");
        }
    }
}

bool verbose() {
    static const bool on = std::getenv("DCUSA_STATS") != nullptr;
    return on;
}

void problem(const std::string& what) {
    Device& d = *g_dev;
    d.stats.last_problem = what;
    if (d.reported.emplace(what, true).second && verbose()) std::fprintf(stderr, "metal: %s\n", what.c_str());
}

MTLPixelFormat pixel_format(std::uint32_t dxgi, bool depth, bool* is_depth) {
    *is_depth = false;
    if (depth) {
        *is_depth = true;
        switch (dxgi) {
        case 19: case 20: case 44: case 45: return MTLPixelFormatDepth32Float_Stencil8;
        default: return MTLPixelFormatDepth32Float;  // 39, 40, 53, 55
        }
    }
    switch (dxgi) {
    case 1: case 2: return MTLPixelFormatRGBA32Float;
    case 9: case 10: return MTLPixelFormatRGBA16Float;
    case 11: return MTLPixelFormatRGBA16Unorm;
    case 12: return MTLPixelFormatRGBA16Uint;
    case 13: return MTLPixelFormatRGBA16Snorm;
    case 15: case 16: return MTLPixelFormatRG32Float;
    case 23: case 24: return MTLPixelFormatRGB10A2Unorm;
    case 26: return MTLPixelFormatRG11B10Float;
    case 27: case 28: return MTLPixelFormatRGBA8Unorm;
    case 29: return MTLPixelFormatRGBA8Unorm_sRGB;
    case 30: return MTLPixelFormatRGBA8Uint;
    case 31: return MTLPixelFormatRGBA8Snorm;
    case 33: case 34: return MTLPixelFormatRG16Float;
    case 35: return MTLPixelFormatRG16Unorm;
    case 39: case 41: return MTLPixelFormatR32Float;
    case 42: return MTLPixelFormatR32Uint;
    case 48: case 49: return MTLPixelFormatRG8Unorm;
    case 53: case 54: return MTLPixelFormatR16Float;
    case 56: return MTLPixelFormatR16Unorm;
    case 60: case 61: return MTLPixelFormatR8Unorm;
    case 65: return MTLPixelFormatA8Unorm;
    case 70: case 71: return MTLPixelFormatBC1_RGBA;
    case 72: return MTLPixelFormatBC1_RGBA_sRGB;
    case 73: case 74: return MTLPixelFormatBC2_RGBA;
    case 75: return MTLPixelFormatBC2_RGBA_sRGB;
    case 76: case 77: return MTLPixelFormatBC3_RGBA;
    case 78: return MTLPixelFormatBC3_RGBA_sRGB;
    case 79: case 80: return MTLPixelFormatBC4_RUnorm;
    case 82: case 83: return MTLPixelFormatBC5_RGUnorm;
    case 87: case 88: case 90: return MTLPixelFormatBGRA8Unorm;
    case 91: return MTLPixelFormatBGRA8Unorm_sRGB;
    case 94: case 95: return MTLPixelFormatBC6H_RGBUfloat;
    case 96: return MTLPixelFormatBC6H_RGBFloat;
    case 97: case 98: return MTLPixelFormatBC7_RGBAUnorm;
    case 99: return MTLPixelFormatBC7_RGBAUnorm_sRGB;
    default: return MTLPixelFormatInvalid;
    }
}

bool has_stencil(MTLPixelFormat f) { return f == MTLPixelFormatDepth32Float_Stencil8; }

MTLVertexFormat vertex_format(std::uint32_t dxgi) {
    switch (dxgi) {
    case 2: return MTLVertexFormatFloat4;
    case 3: return MTLVertexFormatUInt4;
    case 4: return MTLVertexFormatInt4;
    case 6: return MTLVertexFormatFloat3;
    case 7: return MTLVertexFormatUInt3;
    case 10: return MTLVertexFormatHalf4;
    case 11: return MTLVertexFormatUShort4Normalized;
    case 12: return MTLVertexFormatUShort4;
    case 13: return MTLVertexFormatShort4Normalized;
    case 14: return MTLVertexFormatShort4;
    case 16: return MTLVertexFormatFloat2;
    case 17: return MTLVertexFormatUInt2;
    case 28: return MTLVertexFormatUChar4Normalized;
    case 30: return MTLVertexFormatUChar4;
    case 31: return MTLVertexFormatChar4Normalized;
    case 32: return MTLVertexFormatChar4;
    case 34: return MTLVertexFormatHalf2;
    case 35: return MTLVertexFormatUShort2Normalized;
    case 36: return MTLVertexFormatUShort2;
    case 37: return MTLVertexFormatShort2Normalized;
    case 41: return MTLVertexFormatFloat;
    case 42: return MTLVertexFormatUInt;
    case 43: return MTLVertexFormatInt;
    case 87: return MTLVertexFormatUChar4Normalized_BGRA;
    default: return MTLVertexFormatInvalid;
    }
}

MTLBlendFactor blend_factor(std::uint32_t b) {
    switch (b) {
    case 1: return MTLBlendFactorZero;
    case 2: return MTLBlendFactorOne;
    case 3: return MTLBlendFactorSourceColor;
    case 4: return MTLBlendFactorOneMinusSourceColor;
    case 5: return MTLBlendFactorSourceAlpha;
    case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return MTLBlendFactorDestinationAlpha;
    case 8: return MTLBlendFactorOneMinusDestinationAlpha;
    case 9: return MTLBlendFactorDestinationColor;
    case 10: return MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return MTLBlendFactorBlendColor;
    case 15: return MTLBlendFactorOneMinusBlendColor;
    case 16: return MTLBlendFactorSource1Color;
    case 17: return MTLBlendFactorOneMinusSource1Color;
    case 18: return MTLBlendFactorSource1Alpha;
    case 19: return MTLBlendFactorOneMinusSource1Alpha;
    default: return MTLBlendFactorOne;
    }
}

MTLBlendOperation blend_op(std::uint32_t op) {
    switch (op) {
    case 2: return MTLBlendOperationSubtract;
    case 3: return MTLBlendOperationReverseSubtract;
    case 4: return MTLBlendOperationMin;
    case 5: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

MTLCompareFunction compare(std::uint32_t f) {
    switch (f) {
    case 1: return MTLCompareFunctionNever;
    case 2: return MTLCompareFunctionLess;
    case 3: return MTLCompareFunctionEqual;
    case 4: return MTLCompareFunctionLessEqual;
    case 5: return MTLCompareFunctionGreater;
    case 6: return MTLCompareFunctionNotEqual;
    case 7: return MTLCompareFunctionGreaterEqual;
    default: return MTLCompareFunctionAlways;
    }
}

MTLSamplerAddressMode address(std::uint32_t a) {
    switch (a) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}

std::string key_text(std::uint64_t key) {
    char text[24];
    std::snprintf(text, sizeof text, "%016llx", static_cast<unsigned long long>(key));
    return text;
}

bool word_char(char ch) { return std::isalnum(static_cast<unsigned char>(ch)) || ch == '_'; }

// Whole-word occurrences of `name` in `text`.
std::size_t count_word(const std::string& text, const std::string& name) {
    std::size_t n = 0;
    for (std::size_t at = text.find(name); at != std::string::npos; at = text.find(name, at + name.size()))
        if ((at == 0 || !word_char(text[at - 1])) && (at + name.size() >= text.size() || !word_char(text[at + name.size()])))
            ++n;
    return n;
}

// SPIRV-Cross declares a texture the HLSL samples with SampleCmp as texture2d
// and casts it at each use (spvDepthCast(t).sample_compare). Bound to that, the
// backend would hand it the R32Float copy of the depth texture, and comparing
// against a colour texture works on a Mac but returns nothing on an iPhone (every
// shadow test failed: dark cars, black fences). A texture used only that way is
// declared as the depth type instead, so it gets the depth texture itself.
std::string declare_compared_as_depth(std::string src) {
    static const std::string cast = "spvDepthCast(";
    std::vector<std::string> names;
    for (std::size_t at = src.find(cast); at != std::string::npos; at = src.find(cast, at + 1)) {
        const std::size_t open = at + cast.size(), close = src.find(')', open);
        if (close == std::string::npos) break;
        std::string name = src.substr(open, close - open);
        if (!name.empty() && std::all_of(name.begin(), name.end(), word_char) &&
            std::find(names.begin(), names.end(), name) == names.end())
            names.push_back(name);
    }
    static const std::pair<const char*, const char*> kinds[] = {{"texture2d<float> ", "depth2d<float> "},
                                                                {"texture2d_array<float> ", "depth2d_array<float> "},
                                                                {"texturecube<float> ", "depthcube<float> "},
                                                                {"texturecube_array<float> ", "depthcube_array<float> "}};
    for (const std::string& name : names) {
        const std::string use = cast + name + ")";
        std::size_t uses = 0;
        for (std::size_t at = src.find(use); at != std::string::npos; at = src.find(use, at + 1)) ++uses;
        // The declaration and the casts, nothing else (not passed to a helper).
        if (count_word(src, name) != uses + 1) continue;
        bool declared = false;
        for (const auto& [from, to] : kinds) {
            const std::string decl = std::string(from) + name + " [[texture(";
            if (const std::size_t at = src.find(decl); at != std::string::npos) {
                src.replace(at, std::strlen(from), to);
                declared = true;
                break;
            }
        }
        if (!declared) continue;
        for (std::size_t at = src.find(use); at != std::string::npos; at = src.find(use, at)) src.replace(at, use.size(), name);
    }
    return src;
}

// The members of `struct <name>` in translated source: [begin, end) of each
// member's line, its name and its user(locnN) number (-1: another attribute).
struct Member {
    std::size_t begin, end;
    std::string name;
    int location;
};

std::vector<Member> struct_members(const std::string& src, const std::string& name, std::size_t* close = nullptr) {
    std::vector<Member> out;
    const std::size_t at = src.find("struct " + name + "\n{\n");
    if (at == std::string::npos) return out;
    std::size_t line = src.find('\n', src.find('{', at)) + 1;
    while (line < src.size()) {
        const std::size_t eol = src.find('\n', line);
        if (eol == std::string::npos) break;
        const std::string text = src.substr(line, eol - line);
        if (text.rfind("};", 0) == 0) {
            if (close) *close = line;
            break;
        }
        // "    float4 _name [[user(locn3)]];" (or [[position]], [[clip_distance]]...)
        const std::size_t attr = text.find(" [[");
        std::size_t name_end = attr != std::string::npos ? attr : text.find(';');
        std::size_t name_begin = text.rfind(' ', name_end - 1) + 1;
        Member m{line, eol + 1, text.substr(name_begin, name_end - name_begin), -1};
        if (const std::size_t u = text.find("[[user(locn"); u != std::string::npos) m.location = std::atoi(text.c_str() + u + 11);
        out.push_back(m);
        line = eol + 1;
    }
    return out;
}

// How often `prefix + name` appears as a whole member access.
std::size_t count_access(const std::string& src, const std::string& prefix, const std::string& name, bool* only_writes) {
    const std::string pat = prefix + name;
    std::size_t n = 0;
    for (std::size_t at = src.find(pat); at != std::string::npos; at = src.find(pat, at + 1)) {
        if (at > 0 && word_char(src[at - 1])) continue;
        if (at + pat.size() < src.size() && word_char(src[at + pat.size()])) continue;
        ++n;
        if (only_writes) {
            // A statement of its own that assigns it: "    out.x = ...;" or "    out.x.y = ...;"
            const std::size_t bol = src.rfind('\n', at) + 1;
            bool lead = true;
            for (std::size_t i = bol; i < at; ++i)
                if (src[i] != ' ') lead = false;
            std::size_t i = at + pat.size();
            while (i < src.size() && (src[i] == '.' || word_char(src[i]))) ++i;
            if (!lead || src.compare(i, 3, " = ") != 0) *only_writes = false;
        }
    }
    return n;
}

// A fragment function's stage_in members it never reads are dropped, so the
// vertex function feeding it needs only those it does (vertex_for).
std::string trim_fragment_inputs(std::string src, std::vector<std::uint32_t>* locations) {
    std::vector<Member> ms = struct_members(src, "main0_in");
    std::vector<const Member*> drop;
    std::size_t kept = 0;
    for (const Member& m : ms) {
        if (m.location >= 0 && count_access(src, "in.", m.name, nullptr) == 0) drop.push_back(&m);
        else ++kept;
    }
    if (kept == 0 && !drop.empty()) drop.pop_back();  // no empty stage_in struct
    for (auto it = drop.rbegin(); it != drop.rend(); ++it) src.erase((*it)->begin, (*it)->end - (*it)->begin);
    for (const Member& m : struct_members(src, "main0_in"))
        if (m.location >= 0) locations->push_back(static_cast<std::uint32_t>(m.location));
    std::sort(locations->begin(), locations->end());
    return src;
}

// A vertex function's outputs cut to `keep` (user locations): the members and
// the statements writing them go, and the compiler drops the work behind them.
// Empty when it cannot be done safely (an output read back, say).
std::string trim_vertex_outputs(const std::string& src, const std::vector<std::uint32_t>& keep) {
    std::string out = src;
    std::vector<Member> ms = struct_members(out, "main0_out");
    std::vector<const Member*> drop;
    for (const Member& m : ms)
        if (m.location >= 0 && !std::binary_search(keep.begin(), keep.end(), static_cast<std::uint32_t>(m.location)))
            drop.push_back(&m);
    if (drop.empty()) return {};
    std::vector<std::string> names;
    for (const Member* m : drop) {
        bool writes = true;
        count_access(out, "out.", m->name, &writes);
        if (!writes) return {};
        names.push_back(m->name);
    }
    for (auto it = drop.rbegin(); it != drop.rend(); ++it) out.erase((*it)->begin, (*it)->end - (*it)->begin);
    for (const std::string& name : names) {
        const std::string pat = "out." + name;
        for (std::size_t at = out.find(pat); at != std::string::npos; at = out.find(pat, at)) {
            if ((at > 0 && word_char(out[at - 1])) || (at + pat.size() < out.size() && word_char(out[at + pat.size()]))) {
                at += pat.size();
                continue;
            }
            const std::size_t bol = out.rfind('\n', at) + 1;
            const std::size_t semi = out.find(";\n", at);
            if (semi == std::string::npos) return {};
            out.erase(bol, semi + 2 - bol);
            at = bol;
        }
    }
    return out;
}

id<MTLFunction> compile_main0(const std::string& source, std::string* error_text) {
    MTLCompileOptions* options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion2_1;
    // Relaxed: fast arithmetic that still honours NaN and infinity, which the
    // D3D11 min / max rules in the translated shaders rely on (translate_shaders.py).
    options.mathMode = MTLMathModeRelaxed;
    NSError* error = nil;
    hitch::Timer compile_timer(hitch::Pipeline);
    id<MTLLibrary> lib = [g_dev->dev newLibraryWithSource:@(source.c_str()) options:options error:&error];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"main0"] : nil;
    if (fn == nil && error_text)
        *error_text = error ? std::string(error.localizedDescription.UTF8String).substr(0, 200) : "no main0";
    return fn;
}

bool trim_enabled() {
    // DCUSA_TRIM_VS=1: vertex functions cut to what their fragment functions
    // read. Off by default: no gain on an iPhone (vertex time is not in the outputs).
    static const bool on = [] {
        const char* v = std::getenv("DCUSA_TRIM_VS");
        return v != nullptr && std::strcmp(v, "0") != 0;
    }();
    return on;
}

// The game's nearest shadow cascade is read with a 4x4 filter: two loops of
// sample_compare over offsets -2..1, averaged by 0.0625 (107 pixel shaders,
// all the lit world). The lookup is already shifted half a texel, so each
// compare tap blends a 2x2 block: the even offsets alone (-2 and 0) cover the
// same 4x4 texels in 4 taps instead of 16. DCUSA_PCF=4 (the iOS default) or
// 16 (as translated, elsewhere).
std::string lighter_shadow_filter(std::string src) {
    static const int taps = [] {
        const char* v = std::getenv("DCUSA_PCF");
        return v != nullptr ? std::atoi(v) : (TARGET_OS_IPHONE ? 4 : 16);
    }();
    if (taps != 4) return src;
    std::size_t at = 0;
    while ((at = src.find("for (int ", at)) != std::string::npos) {
        // "for (int _A = -2; _A <= 1; _B = _C, _A++)" (outer), the inner one next.
        const std::size_t eol = src.find('\n', at);
        const std::string line = src.substr(at, eol - at);
        const std::size_t name_end = line.find(' ', 9);
        const std::string var = line.substr(9, name_end - 9);
        if (line.find(" = -2; " + var + " <= 1; ") == std::string::npos || line.find(", " + var + "++)") == std::string::npos) {
            at = eol;
            continue;
        }
        const std::size_t inner = src.find("for (int ", eol);
        const std::size_t avg = src.find(" * 0.0625)", eol);
        if (inner == std::string::npos || avg == std::string::npos || inner > at + 400 || avg > at + 900 || avg < inner) {
            at = eol;
            continue;
        }
        const std::size_t inner_eol = src.find('\n', inner);
        const std::string iline = src.substr(inner, inner_eol - inner);
        const std::size_t iname_end = iline.find(' ', 9);
        const std::string ivar = iline.substr(9, iname_end - 9);
        if (iline.find(" = -2; " + ivar + " <= 1; ") == std::string::npos || iline.find(", " + ivar + "++)") == std::string::npos) {
            at = eol;
            continue;
        }
        static int rewritten = 0;
        if (std::getenv("DCUSA_PCF_LOG")) std::fprintf(stderr, "pcf: 4-tap filter %d\n", ++rewritten);
        src.replace(avg, 10, " * 0.25)");
        src.replace(inner + iline.find(", " + ivar + "++)"), ivar.size() + 5, ", " + ivar + " += 2)");
        src.replace(at + line.find(", " + var + "++)"), var.size() + 5, ", " + var + " += 2)");
        at = inner_eol;
    }
    return src;
}

// A pixel shader whose output alpha is an opacity map read ("X.w = (g_OpacityMap
// .sample(...)...;"), drawn with source-alpha blending, gains nothing from a
// pixel whose alpha is 0: the catch fence's holes ran the whole lit material
// (12 textures) to blend in nothing. This variant reads the opacity first, as
// soon as what it needs is defined, and discards those pixels. Empty when the
// shader has no such line. DCUSA_ALPHA_DISCARD=1 turns it on (off by default:
// no gain on an iPhone, the fence's holes and wires are too finely mixed).
std::string alpha_discard_variant(const std::string& src) {
    const std::size_t hit = src.find(".w = (g_OpacityMap.sample(");
    if (hit == std::string::npos) return {};
    const std::size_t bol = src.rfind('\n', hit) + 1;
    const std::size_t eq = src.find(" = ", bol);
    const std::size_t semi = src.find(";\n", eq);
    if (eq == std::string::npos || semi == std::string::npos) return {};
    const std::string rhs = src.substr(eq + 3, semi - eq - 3);
    const std::size_t body = src.find("main0_out out = {};\n");
    if (body == std::string::npos || body > bol) return {};
    // After the last definition of a local the expression uses.
    std::size_t after = body + std::strlen("main0_out out = {};\n");
    for (std::size_t i = 0; i < rhs.size(); ++i) {
        if (rhs[i] != '_' || (i > 0 && word_char(rhs[i - 1])) || i + 1 >= rhs.size() || !std::isdigit(static_cast<unsigned char>(rhs[i + 1])))
            continue;
        std::size_t j = i + 1;
        while (j < rhs.size() && word_char(rhs[j])) ++j;
        const std::string name = rhs.substr(i, j - i);
        i = j;
        // A parameter (declared in the signature, before the body) needs nothing.
        const std::string decl_tail = " " + name + " = ";
        std::size_t def = std::string::npos;
        for (std::size_t at = src.find(decl_tail, body); at != std::string::npos && at < bol; at = src.find(decl_tail, at + 1)) {
            const std::size_t line = src.rfind('\n', at) + 1;
            // "    <type> _N = ...": a type before the name, not "    _N = " (an update).
            if (src.compare(line, 4, "    ") == 0 && line + 4 < at && src[line + 4] != '_') def = src.find('\n', at) + 1;
        }
        if (def == std::string::npos) {
            if (src.find(decl_tail, body) != std::string::npos && src.find(decl_tail, body) < bol) return {};
            continue;
        }
        after = std::max(after, def);
    }
    std::string out = src;
    out.insert(after, "    if ((" + rhs + ") < 0.002) discard_fragment();\n");
    return out;
}

// Comma-separated hex keys from an environment variable.
std::vector<std::uint64_t> env_keys(const char* name) {
    std::vector<std::uint64_t> out;
    if (const char* v = std::getenv(name))
        for (const char* p = v; *p;) {
            char* end = nullptr;
            out.push_back(std::strtoull(p, &end, 16));
            if (end == p) break;
            p = *end == ',' ? end + 1 : end;
        }
    return out;
}

// Each call `name(...)` in src (balanced parentheses) replaced by `with`.
std::string replace_calls(std::string src, const std::string& name, const std::string& with) {
    for (std::size_t at = src.find(name); at != std::string::npos; at = src.find(name, at + with.size())) {
        std::size_t i = at + name.size();
        if (i >= src.size() || src[i] != '(') {
            at += name.size() - with.size();
            continue;
        }
        int depth = 0;
        for (; i < src.size(); ++i) {
            if (src[i] == '(') ++depth;
            else if (src[i] == ')' && --depth == 0) break;
        }
        if (i >= src.size()) break;
        src.replace(at, i + 1 - at, with);
    }
    return src;
}

// Lighter versions of costly pixel shaders (DCUSA_LITE_PS, hex keys; on iOS
// the catch fence 41cb0c4d61f2dfe5, which alone took the grandstand frames
// from about 17 to 28 ms of an iPhone's GPU, and the stadium's three, whose
// shading was about 4.8 ms of a race frame), rewritten when they load
// (DCUSA_LITE_LEVEL, lite_shader). DCUSA_LITE_PS=0: none.
const std::vector<std::uint64_t>& lite_keys() {
    static const std::vector<std::uint64_t> keys = [] {
        const char* v = std::getenv("DCUSA_LITE_PS");
        if (v != nullptr) return std::strcmp(v, "0") == 0 ? std::vector<std::uint64_t>{} : env_keys("DCUSA_LITE_PS");
        // The catch fence and the stadium's three (the user approved the look).
        return TARGET_OS_IPHONE ? std::vector<std::uint64_t>{0x41cb0c4d61f2dfe5ull, 0xec84dad4c1c9bee8ull, 0xe3853f2da9440e08ull,
                                                              0xe4869609cfda9c01ull}
                                : std::vector<std::uint64_t>{};
    }();
    return keys;
}

std::string lite_shader(std::string src) {
    for (const char* cascade : {"spvDepthCast(g_TextureShadow0).sample_compare", "spvDepthCast(g_TextureShadow1).sample_compare",
                                "spvDepthCast(g_TextureShadow2).sample_compare"})
        src = replace_calls(src, cascade, "1.0");
    // DCUSA_LITE_LEVEL=2: also no environment reflection (a neutral grey) and
    // a flat normal map (the surface's own normal).
    // DCUSA_LITE_LEVEL: 1 no dynamic shadows; 2 also no reflection and a flat
    // normal map; 3 (default) albedo x (lightmap + sun), below. Measured for
    // the fence on an iPhone (grandstand stretch): 1 and 2 about 28 ms of GPU
    // a frame as before, 3 about 19 ms.
    static const int level = std::getenv("DCUSA_LITE_LEVEL") ? std::atoi(std::getenv("DCUSA_LITE_LEVEL")) : 3;
    if (level == 2) {
        src = replace_calls(src, "g_EnvMapUser.sample", "float4(0.25)");
        src = replace_calls(src, "g_NormalMap.sample", "float4(0.5, 0.5, 1.0, 1.0)");
    }
    if (level >= 3) {
        // The colour becomes albedo x (lightmap + the sun on the surface's own
        // normal): emissive, fog and the output scale as before, the opacity as
        // alpha; normal map, specular, shadows and reflections go (dead code).
        auto param = [&](const char* type) -> std::string {
            const std::size_t at = src.find(std::string("constant ") + type + "& ");
            if (at == std::string::npos) return {};
            const std::size_t b = at + std::strlen("constant ") + std::strlen(type) + 2;
            return src.substr(b, src.find(' ', b) - b);
        };
        const std::string scene = param("CB_PER_SCENE"), mat = param("CB_PER_SHAPE_MATERIAL"), pass = param("CB_PER_RENDERPASS");
        const std::size_t lm_at = src.find(" = g_TextureLightMap.sample(");
        const std::size_t out_at = src.find("    out._entryPointOutput = float4(");
        if (scene.empty() || mat.empty() || pass.empty() || lm_at == std::string::npos || out_at == std::string::npos ||
            src.find("in._In_Fog") == std::string::npos || src.find("in._In_Nrm") == std::string::npos)
            return src;
        const std::size_t lm_b = src.rfind(' ', lm_at - 1) + 1;
        const std::string lm = src.substr(lm_b, lm_at - lm_b);
        const std::size_t out_end = src.find(";\n", out_at);
        const std::string line = src.substr(out_at, out_end - out_at);
        const std::size_t alpha = line.rfind(", ");
        if (alpha == std::string::npos || line.compare(line.size() - 3, 3, ".w)") != 0) return src;
        const std::string albedo = line.substr(alpha + 2, line.size() - 3 - alpha - 2);
        const std::string lite = "    out._entryPointOutput = float4(d3d_min(((((" + albedo + ".xyz * (" + lm + ".xyz + (" + scene +
                                 ".DLightColor * (0.3183099 * d3d_max(dot(fast::normalize(in._In_Nrm.xyz), float3(" + scene +
                                 ".DLightDirection)), 0.0))))) + " + mat + ".Emissive.xyz) * in._In_Fog.w) + in._In_Fog.xyz) * " +
                                 pass + ".OutputScale, float3(65500.0)), " + albedo + ".w)";
        src.replace(out_at, out_end - out_at, lite);
        if (std::getenv("DCUSA_PCF_LOG")) std::fprintf(stderr, "lite shader: albedo x (lightmap + sun)\n");
    }
    return src;
}

// A translation as this platform compiles it: the depth compares declared,
// and for pixel shaders the lighter shadow filter, the lighter shaders
// (DCUSA_LITE_PS) and trimmed inputs (DCUSA_TRIM_VS).
std::string prepared_source(std::uint64_t key, bool vertex, std::string source, std::vector<std::uint32_t>* locations) {
    source = declare_compared_as_depth(std::move(source));
    if (!vertex) source = lighter_shadow_filter(source);
    if (!vertex && std::find(lite_keys().begin(), lite_keys().end(), key) != lite_keys().end()) source = lite_shader(source);
    if (!vertex && trim_enabled()) source = trim_fragment_inputs(source, locations);
    return source;
}

// A vertex shader's inputs (location, semantic, index), from its .refl.
void read_inputs(const std::string& base, Program& p) {
    std::ifstream in(base + ".refl");
    std::string kind;
    std::string line;
    while (std::getline(in, line)) {
        std::istringstream ls(line);
        ls >> kind;
        if (kind != "input") continue;
        Program::Input i;
        ls >> i.location >> i.semantic >> i.index;
        p.inputs.push_back(i);
    }
}

Program& program(std::uint64_t key, bool vertex) {
    Device& d = *g_dev;
    Program& p = d.programs[key];
    if (p.fn != nil || p.failed) return p;
    const std::string base = d.shader_dir + "/msl/" + key_text(key);
    NSString* path = [NSString stringWithUTF8String:(base + ".metal").c_str()];
    NSString* source = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (source == nil) {
        p.failed = true;
        problem("no translated shader " + key_text(key));
        return p;
    }
    p.source = prepared_source(key, vertex, source.UTF8String, &p.locations);
    std::string error;
    p.fn = compile_main0(p.source, &error);
    if (p.fn == nil) {
        p.failed = true;
        problem("shader " + key_text(key) + " does not compile: " + error);
        return p;
    }
    if (vertex) read_inputs(base, p);
    return p;
}

// The vertex function for a pipeline with `ps` (nullptr: no fragment function):
// cut to the outputs ps reads, else the one translated.
Program& vertex_for(std::uint64_t key, const Program* ps) {
    Program& base = program(key, true);
    if (base.fn == nil || !trim_enabled()) return base;
    static const std::vector<std::uint32_t> none;
    const std::vector<std::uint32_t>& keep = ps ? ps->locations : none;
    Device& d = *g_dev;
    auto [it, fresh] = d.trimmed.try_emplace({key, keep});
    Program& p = it->second;
    if (!fresh) return p.fn != nil ? p : base;
    const std::string src = trim_vertex_outputs(base.source, keep);
    if (src.empty()) return base;
    std::string error;
    p.fn = compile_main0(src, &error);
    if (p.fn == nil) {
        problem("vertex shader " + key_text(key) + " cut to its fragment's inputs does not compile: " + error);
        return base;
    }
    p.inputs = base.inputs;
    p.trimmed_from = true;
    return p;
}

std::string upper(std::string s) {
    for (char& ch : s) ch = static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
    return s;
}

// Ends the render pass, if one is open.
void* g_end_bt[8];  // DCUSA_MS_LOG=3: who ended the last pass
int g_end_bt_n = 0;

Texture* texture(std::uint32_t key);

// Ends the current pass. `resumes`: it may go on after this (a blit, a clear
// or mip generation in the middle of it), so multisampled samples are kept;
// otherwise (other targets next, or the frame's end) they are only resolved.
void end_pass(bool resumes = true) {
    Device& d = *g_dev;
    static const bool bt = std::getenv("DCUSA_MS_LOG") && std::atoi(std::getenv("DCUSA_MS_LOG")) >= 3;
    if (d.enc != nil && bt) g_end_bt_n = backtrace(g_end_bt, 8);
    if (d.enc != nil && (d.enc_defer_color || d.enc_defer_depth || d.enc_defer_stencil)) {
        const MTLStoreAction a = resumes ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve;
        for (unsigned i = 0; i < kTargets; ++i)
            if (d.enc_defer_color & (1u << i)) {
                [d.enc setColorStoreAction:a atIndex:i];
                if (Texture* t = texture(d.enc_rtv[i])) t->ms_dropped = !resumes;
            }
        if (d.enc_defer_depth) [d.enc setDepthStoreAction:a];
        if (d.enc_defer_stencil) [d.enc setStencilStoreAction:a];
        if (d.enc_defer_depth || d.enc_defer_stencil)
            if (Texture* t = texture(d.enc_dsv)) t->ms_dropped = !resumes;
    }
    d.enc_defer_color = 0;
    d.enc_defer_depth = d.enc_defer_stencil = false;
    if (d.enc != nil) {
        [d.enc endEncoding];
        d.enc = nil;
    }
}

// A committed frame the GPU has not finished.
bool gpu_busy() {
    for (auto& entry : g_dev->in_flight)
        if (entry.first.status < MTLCommandBufferStatusCompleted) return true;
    return false;
}

void check_completed(id<MTLCommandBuffer> cmd) {
    if (cmd.status == MTLCommandBufferStatusError)
        problem(std::string("command buffer failed: ") + (cmd.error ? cmd.error.localizedDescription.UTF8String : "?"));
}

// A free arena: a spare one, or a new one.
id<MTLBuffer> take_arena() {
    Device& d = *g_dev;
    if (!d.spare_arenas.empty()) {
        id<MTLBuffer> a = d.spare_arenas.back();
        d.spare_arenas.pop_back();
        return a;
    }
    id<MTLBuffer> a = [d.dev newBufferWithLength:kArenaSize options:MTLResourceStorageModeShared];
    d.arena_live[(__bridge void*)a] = 0;
    return a;
}

// `size` bytes (<= kArenaSize) in `arena`, bump-allocated from `used`; a full
// arena is retired and another taken.
BufferRef bump_alloc(id<MTLBuffer> __strong& arena, NSUInteger& used, NSUInteger size) {
    // 256 bytes: the strictest offset alignment Metal asks of a constant buffer.
    NSUInteger off = (used + 255) & ~NSUInteger(255);
    if (arena == nil || off + size > kArenaSize) {
        if (arena != nil) g_dev->retired.push_back(arena);
        arena = take_arena();
        off = 0;
    }
    used = off + size;
    return {arena, off, size};
}

// `size` bytes in the current upload arena (size <= kArenaSize).
BufferRef arena_alloc(NSUInteger size) { return bump_alloc(g_dev->arena, g_dev->arena_used, size); }

// `size` bytes in the static arena.
BufferRef static_alloc(NSUInteger size) { return bump_alloc(g_dev->static_arena, g_dev->static_used, size); }

// A constant buffer as a function reads it. D3D11 reads zeros past the end of a
// bound constant buffer; a shorter buffer gets a zero-padded copy, since past
// its end in an arena is the next upload's data.
BufferRef constant_view(const BufferRef& b, std::uint32_t wanted) {
    if (wanted <= b.len || wanted > kArenaSize) return b;
    BufferRef r = arena_alloc(wanted);
    auto* dst = static_cast<std::uint8_t*>(const_cast<void*>(r.contents()));
    std::memcpy(dst, b.contents(), b.len);
    std::memset(dst + b.len, 0, wanted - b.len);
    return r;
}

// The GPU is done with these arenas: reuse the ones no buffer still lives in.
void release_arenas(const std::vector<id<MTLBuffer>>& arenas) {
    Device& d = *g_dev;
    for (id<MTLBuffer> a : arenas) {
        if (d.arena_live[(__bridge void*)a] == 0) d.spare_arenas.push_back(a);
        else d.parked.push_back(a);
    }
}

void set_buffer(std::uint32_t key, const BufferRef& r);

// Arenas parked by a few long-lived buffers (updated once or twice, then kept)
// would pile up, 8 MB each. Those buffers move to the static arena, and the
// arenas wait for the current command buffer (draws encoded since may still
// read the old place) before they are reused.
void compact_parked() {
    Device& d = *g_dev;
    if (d.parked.size() < 4) return;
    static unsigned calls = 0;  // a walk over every buffer: not every frame
    if (++calls % 30 != 0) return;
    // Live bytes per parked arena; only the partly empty ones are moved out
    // (under three quarters full; a packed static arena stays where it is).
    std::unordered_map<void*, NSUInteger> live;
    for (id<MTLBuffer> a : d.parked) live[(__bridge void*)a] = 0;
    for (const auto& [key, b] : d.buffers)
        if (auto it = live.find((__bridge void*)b.buf); it != live.end()) it->second += b.len;
    std::vector<std::pair<std::uint32_t, BufferRef>> moving;
    for (const auto& [key, b] : d.buffers)
        if (auto it = live.find((__bridge void*)b.buf); it != live.end() && it->second < kArenaSize * 3 / 4)
            moving.emplace_back(key, b);
    if (moving.empty()) return;
    for (const auto& [key, b] : moving) {
        BufferRef r = static_alloc(b.len);
        std::memcpy(const_cast<void*>(r.contents()), b.contents(), b.len);
        set_buffer(key, r);
    }
    auto keep = d.parked.begin();
    for (id<MTLBuffer> a : d.parked) {
        if (d.arena_live[(__bridge void*)a] == 0) d.retired.push_back(a);
        else *keep++ = a;
    }
    d.parked.erase(keep, d.parked.end());
}

// Parked arenas whose last buffer has moved on.
void unpark_arenas() {
    Device& d = *g_dev;
    auto keep = d.parked.begin();
    for (id<MTLBuffer> a : d.parked) {
        if (d.arena_live[(__bridge void*)a] == 0) d.spare_arenas.push_back(a);
        else *keep++ = a;
    }
    d.parked.erase(keep, d.parked.end());
}

// A buffer's bytes are now `r` (or gone, when r.buf is nil).
void set_buffer(std::uint32_t key, const BufferRef& r) {
    Device& d = *g_dev;
    auto it = d.buffers.find(key);
    if (it != d.buffers.end()) {
        if (auto live = d.arena_live.find((__bridge void*)it->second.buf); live != d.arena_live.end()) --live->second;
        if (r.buf == nil) d.buffers.erase(it);
    }
    if (r.buf == nil) return;
    if (auto live = d.arena_live.find((__bridge void*)r.buf); live != d.arena_live.end()) ++live->second;
    d.buffers[key] = r;
}

// Every command buffer committed so far has completed (one queue completes in
// order): every retired arena the GPU read is free of draws.
void recycle_arenas() {
    Device& d = *g_dev;
    for (auto& [cmd, arenas] : d.in_flight) {
        check_completed(cmd);
        release_arenas(arenas);
    }
    d.in_flight.clear();
    release_arenas(d.retired);
    d.retired.clear();
    unpark_arenas();
    compact_parked();
}

id<MTLCommandBuffer> command_buffer() {
    Device& d = *g_dev;
    if (d.cmd == nil) d.cmd = [d.queue commandBuffer];
    return d.cmd;
}

// DCUSA_GPU_PASSES=<n>[,<n>...]: GPU time per pass for those frames (counting
// command buffers that drew anything; DCUSA_GPU_PASSES_LOG=1 prints each one's
// draw count). DCUSA_GPU_PASSES=d<draws>: frames with at least that many draws
// that follow one that had them, at most one in 300. Every render and blit pass of the frame gets
// a timestamp at its start and end, printed as a table once the GPU has run it.
// Passes overlap on the GPU (one's vertex work runs during the last one's
// fragment work), so the column does not sum to the frame.
struct PassProfile {
    std::vector<unsigned> frames;  // sorted
    unsigned frame = 0, frame_draws = 0, min_draws = 0, last_print = 0;
    bool on = false, active = false;
    id<MTLCounterSampleBuffer> samples = nil;
    struct Row { std::string label; unsigned draws = 0; std::unordered_map<std::uint64_t, unsigned> ps; };
    std::vector<Row> rows;
    int open = -1;  // the row of the open render pass
} g_pp;
constexpr unsigned kProfilePasses = 2048;

void profile_init() {
    static bool done = false;
    if (done) return;
    done = true;
    const char* v = std::getenv("DCUSA_GPU_PASSES");
    if (v == nullptr) return;
    id<MTLDevice> dev = g_dev->dev;
    if (![dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
        std::fprintf(stderr, "metal: no stage-boundary counters; DCUSA_GPU_PASSES ignored\n");
        return;
    }
    for (id<MTLCounterSet> set in dev.counterSets) {
        if (![set.name isEqualToString:MTLCommonCounterSetTimestamp]) continue;
        MTLCounterSampleBufferDescriptor* sd = [MTLCounterSampleBufferDescriptor new];
        sd.counterSet = set;
        sd.storageMode = MTLStorageModeShared;
        sd.sampleCount = 2 * kProfilePasses;
        NSError* err = nil;
        g_pp.samples = [dev newCounterSampleBufferWithDescriptor:sd error:&err];
    }
    if (g_pp.samples == nil) {
        std::fprintf(stderr, "metal: no timestamp counter set; DCUSA_GPU_PASSES ignored\n");
        return;
    }
    if (*v == 'd') g_pp.min_draws = static_cast<unsigned>(std::atoi(v + 1));
    for (const char* p = v; *p && *v != 'd';) {
        g_pp.frames.push_back(static_cast<unsigned>(std::strtoul(p, const_cast<char**>(&p), 10)));
        while (*p == ',' || *p == ' ') ++p;
    }
    std::sort(g_pp.frames.begin(), g_pp.frames.end());
    g_pp.on = true;
    g_pp.active = !g_pp.frames.empty() && g_pp.frames.front() == 1;
}

// Puts timestamps on a render pass of the profiled frame.
void profile_pass(MTLRenderPassDescriptor* pass, std::string label) {
    g_pp.open = -1;
    if (!g_pp.active || g_pp.rows.size() >= kProfilePasses) return;
    const NSUInteger i = g_pp.rows.size();
    pass.sampleBufferAttachments[0].sampleBuffer = g_pp.samples;
    pass.sampleBufferAttachments[0].startOfVertexSampleIndex = 2 * i;
    pass.sampleBufferAttachments[0].endOfVertexSampleIndex = MTLCounterDontSample;
    pass.sampleBufferAttachments[0].startOfFragmentSampleIndex = MTLCounterDontSample;
    pass.sampleBufferAttachments[0].endOfFragmentSampleIndex = 2 * i + 1;
    g_pp.rows.push_back({std::move(label)});
    g_pp.open = static_cast<int>(i);
}

void profile_draw(std::uint64_t ps) {
    ++g_pp.frame_draws;
    if (g_pp.open < 0) return;
    PassProfile::Row& r = g_pp.rows[g_pp.open];
    ++r.draws;
    ++r.ps[ps];
}

id<MTLBlitCommandEncoder> blit_encoder(const char* label) {
    g_pp.open = -1;
    if (!g_pp.active || g_pp.rows.size() >= kProfilePasses) return [command_buffer() blitCommandEncoder];
    const NSUInteger i = g_pp.rows.size();
    MTLBlitPassDescriptor* pass = [MTLBlitPassDescriptor blitPassDescriptor];
    pass.sampleBufferAttachments[0].sampleBuffer = g_pp.samples;
    pass.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2 * i;
    pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = 2 * i + 1;
    g_pp.rows.push_back({label});
    return [command_buffer() blitCommandEncoderWithDescriptor:pass];
}

std::string target_label(const char* kind, Texture* t, std::uint32_t mip) {
    char b[96];
    if (t == nullptr) return kind;
    std::snprintf(b, sizeof b, "%s %ux%u fmt %u", kind, std::max(1u, t->desc.width >> mip), std::max(1u, t->desc.height >> mip),
                  t->desc.format);
    return b;
}

// After the profiled frame's commit: waits for it and prints the table. Then
// decides whether the next frame is profiled.
void profile_submitted(id<MTLCommandBuffer> cmd) {
    if (!g_pp.on || g_pp.frame_draws == 0) return;
    ++g_pp.frame;
    if (std::getenv("DCUSA_GPU_PASSES_LOG")) std::fprintf(stderr, "gpu frame %u draws %u\n", g_pp.frame, g_pp.frame_draws);
    if (g_pp.active && g_pp.min_draws && g_pp.frame_draws < g_pp.min_draws) g_pp.active = false;
    if (g_pp.active) {
        g_pp.last_print = g_pp.frame;
        [cmd waitUntilCompleted];
        const NSUInteger n = g_pp.rows.size();
        NSData* data = [g_pp.samples resolveCounterRange:NSMakeRange(0, 2 * n)];
        const auto* ts = data ? static_cast<const MTLCounterResultTimestamp*>(data.bytes) : nullptr;
        std::uint64_t lo = ~0ull, hi = 0;
        for (NSUInteger k = 0; ts && k < 2 * n; ++k) {
            const std::uint64_t t = ts[k].timestamp;
            if (t == MTLCounterErrorValue || t == 0) continue;
            lo = std::min(lo, t);
            hi = std::max(hi, t);
        }
        // Timestamps are GPU ticks; the command buffer's span gives the scale.
        const double span = cmd.GPUEndTime - cmd.GPUStartTime;
        const double us = hi > lo ? span * 1e6 / static_cast<double>(hi - lo) : 0;
        std::fprintf(stderr, "gpu passes: frame %u, %lu passes, %u draws, command buffer %.2f ms\n", g_pp.frame,
                     static_cast<unsigned long>(n), g_pp.frame_draws, span * 1e3);
        for (NSUInteger k = 0; ts && k < n; ++k) {
            const std::uint64_t a = ts[2 * k].timestamp, b = ts[2 * k + 1].timestamp;
            const bool ok = a != MTLCounterErrorValue && b != MTLCounterErrorValue && b >= a && a != 0;
            const PassProfile::Row& r = g_pp.rows[k];
            std::uint64_t top = 0;
            unsigned top_n = 0;
            for (const auto& [key, c] : r.ps)
                if (c > top_n) top = key, top_n = c;
            std::fprintf(stderr, "  %4lu %8.1f us  start %8.1f  %-34s draws %4u ps %zu", static_cast<unsigned long>(k),
                         ok ? (b - a) * us : -1.0, a > lo && a != MTLCounterErrorValue ? (a - lo) * us : 0.0,
                         r.label.c_str(), r.draws, r.ps.size());
            if (top_n) std::fprintf(stderr, " top %016llx x%u", static_cast<unsigned long long>(top), top_n);
            std::fprintf(stderr, "\n");
        }
        g_pp.rows.clear();
    }
    g_pp.rows.clear();
    g_pp.active = g_pp.min_draws ? g_pp.frame_draws >= g_pp.min_draws && (g_pp.last_print == 0 || g_pp.frame - g_pp.last_print >= 300)
                                 : std::binary_search(g_pp.frames.begin(), g_pp.frames.end(), g_pp.frame + 1);
    g_pp.frame_draws = 0;
    g_pp.open = -1;
}

Texture* texture(std::uint32_t key) {
    auto it = g_dev->textures.find(key);
    return it == g_dev->textures.end() || it->second.tex == nil ? nullptr : &it->second;
}

// Deferred clears. A D3D clear encoded as its own pass makes a tile-based GPU
// write the whole surface out, and the next pass read it back in. Instead the
// clear waits on the texture and becomes the load action of the next pass that
// renders to it (begin_pass). Anything else that reads the texture first
// encodes it as a pass of its own here.
void flush_clears(Texture& t) {
    if (t.clear_mips == 0 && t.clear_ds == 0) return;
    end_pass();
    for (std::uint32_t mip = 0; mip < 16; ++mip) {
        if (!(t.clear_mips & (1u << mip))) continue;
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = t.tex;
        pass.colorAttachments[0].level = mip;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        if (t.ms != nil && mip == 0) {  // the multisampled surface too, resolved into tex
            pass.colorAttachments[0].texture = t.ms;
            pass.colorAttachments[0].level = 0;
            pass.colorAttachments[0].resolveTexture = t.tex;
            pass.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
        }
        const float* c = t.clear_rgba[mip];
        pass.colorAttachments[0].clearColor = MTLClearColorMake(c[0], c[1], c[2], c[3]);
        profile_pass(pass, target_label("clear", &t, mip));
        [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
    if (t.clear_ds) {
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.depthAttachment.texture = t.tex;
        pass.depthAttachment.loadAction = (t.clear_ds & 1u) ? MTLLoadActionClear : MTLLoadActionLoad;
        pass.depthAttachment.storeAction = MTLStoreActionStore;
        pass.depthAttachment.clearDepth = t.clear_depth;
        if (t.ms != nil) {
            pass.depthAttachment.texture = t.ms;
            pass.depthAttachment.resolveTexture = t.tex;
            pass.depthAttachment.storeAction = MTLStoreActionStoreAndMultisampleResolve;
            pass.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
        }
        if (has_stencil(t.format)) {
            pass.stencilAttachment.texture = t.tex;
            pass.stencilAttachment.loadAction = (t.clear_ds & 2u) ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.stencilAttachment.storeAction = MTLStoreActionStore;
            pass.stencilAttachment.clearStencil = t.clear_stencil;
        }
        profile_pass(pass, target_label("clear depth", &t, 0));
        [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
    t.clear_mips = 0;
    t.clear_ds = 0;
    t.ms_dropped = false;
}

// The texture behind `key`, with any clear it is owed encoded.
Texture* used(std::uint32_t key) {
    Texture* t = texture(key);
    if (t != nullptr) flush_clears(*t);
    return t;
}

// The open pass renders to `key`.
bool attached(std::uint32_t key) {
    const Device& d = *g_dev;
    if (d.enc == nil) return false;
    if (d.enc_dsv == key) return true;
    for (std::uint32_t r : d.enc_rtv)
        if (r == key) return true;
    return false;
}

bool is_cube(const TextureDesc& desc) {
    return (desc.misc & 0x4u) != 0 && desc.array >= 6 && desc.array % 6 == 0 && desc.width == desc.height;
}

id<MTLTexture> new_texture(const TextureDesc& desc, MTLPixelFormat format, bool depth, std::uint32_t mips) {
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                 width:desc.width
                                                                                height:desc.height
                                                                             mipmapped:NO];
    if (is_cube(desc)) {
        td.textureType = desc.array == 6 ? MTLTextureTypeCube : MTLTextureTypeCubeArray;
        td.arrayLength = desc.array / 6;
    }
    td.mipmapLevelCount = mips;
    MTLTextureUsage usage = MTLTextureUsageShaderRead;
    if ((desc.bind & 0x60u) != 0 || depth) usage |= MTLTextureUsageRenderTarget;
    td.usage = usage;
    td.storageMode = depth || (desc.bind & 0x20u) != 0 ? MTLStorageModePrivate : MTLStorageModeShared;
    return [g_dev->dev newTextureWithDescriptor:td];
}

// A render pass on exactly these targets, opened with `load` (or clears).
// The levels a shader resource view covers: the texture itself, or a view of
// levels first .. first + count - 1 (count 0: to the last level). The bloom
// chain reads one level of a texture while rendering the next; reading the whole
// texture there would read the level being written.
id<MTLTexture> mip_view(Texture& t, std::uint32_t first, std::uint32_t count) {
    const NSUInteger levels = t.tex.mipmapLevelCount;
    if (t.skip != 0) {  // the game's levels, less the ones left out
        const std::uint32_t end = count == 0 ? static_cast<std::uint32_t>(levels) + t.skip : first + count;
        first = first > t.skip ? first - t.skip : 0;
        count = end > t.skip + first ? end - t.skip - first : 1;
    }
    if (first >= levels) first = static_cast<std::uint32_t>(levels - 1);
    const NSUInteger n = count == 0 ? levels - first : std::min<NSUInteger>(count, levels - first);
    if (first == 0 && n == levels) return t.tex;
    if (t.views_of != t.tex) {
        t.views.clear();
        t.views_of = t.tex;
    }
    const std::uint32_t key = first << 8 | static_cast<std::uint32_t>(n);
    if (auto it = t.views.find(key); it != t.views.end()) return it->second;
    const NSUInteger slices = t.tex.arrayLength * (t.cube ? 6 : 1);
    id<MTLTexture> v = [t.tex newTextureViewWithPixelFormat:t.tex.pixelFormat textureType:t.tex.textureType
                                                     levels:NSMakeRange(first, n) slices:NSMakeRange(0, slices)];
    t.views[key] = v;
    return v;
}

// The sample count a pass over these targets renders with: the targets'
// multisampled surfaces when every one has them with the same count, else 1.
std::uint32_t pass_samples(const std::uint32_t rtv[kTargets], std::uint32_t dsv) {
    std::uint32_t n = 0;
    bool mixed = false;
    auto note = [&](Texture* t) {
        if (t == nullptr) return;
        const std::uint32_t c = t->ms != nil ? t->samples : 1;
        if (n == 0) n = c;
        else if (n != c) mixed = true;
    };
    for (unsigned i = 0; i < kTargets; ++i) note(rtv[i] ? texture(rtv[i]) : nullptr);
    note(dsv ? texture(dsv) : nullptr);
    if (mixed) {
        problem("pass mixes multisampled and single-sampled targets; drawn single-sampled");
        return 1;
    }
    return n == 0 ? 1 : n;
}

std::uint64_t g_ms_frame = 0;  // frames submitted, for DCUSA_MS_LOG=2

// Multisampled surfaces: a pass resolves into the texture everything else
// reads, and keeps the samples only when the pass may resume (end_pass). A
// pass that loads samples a finished pass dropped, or a shader reading
// texture2d_ms, makes that surface keep them from then on (the first such use
// saw none: one frame). DCUSA_MS_STORE=1: always kept, as before;
// DCUSA_MS_LOG=1 (2: every load, 3: with who ended the pass before) logs it.
void ms_store(Texture& t, const char* why) {
    static const int log = std::getenv("DCUSA_MS_LOG") ? std::atoi(std::getenv("DCUSA_MS_LOG")) : 0;
    if (log >= 2) std::fprintf(stderr, "metal: frame %llu %s samples %s\n", static_cast<unsigned long long>(g_ms_frame), target_label("multisampled", &t, 0).c_str(), why);
    if (log >= 3) backtrace_symbols_fd(g_end_bt, g_end_bt_n, 2);
    if (t.ms_needed) return;
    t.ms_needed = true;
    t.ms_dropped = false;
    if (std::getenv("DCUSA_MS_LOG"))
        std::fprintf(stderr, "metal: %s samples %s, kept from now on\n", target_label("multisampled", &t, 0).c_str(), why);
}

MTLStoreAction ms_store_action(const Texture& t) {
    // DCUSA_MS_STORE=never: never kept (a test: passes that load them see nothing).
    static const int mode = [] {
        const char* v = std::getenv("DCUSA_MS_STORE");
        if (v == nullptr) return 0;
        return std::strcmp(v, "never") == 0 ? 2 : std::strcmp(v, "0") != 0 ? 1 : 0;
    }();
    if (mode == 2) return MTLStoreActionMultisampleResolve;
    return mode == 1 || t.ms_needed ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionUnknown;
}

bool begin_pass(const std::uint32_t rtv[kTargets], const std::uint8_t mip[kTargets], const std::uint8_t slice[kTargets],
                std::uint32_t dsv) {
    Device& d = *g_dev;
    if (d.enc != nil && std::memcmp(d.enc_rtv, rtv, sizeof d.enc_rtv) == 0 &&
        std::memcmp(d.enc_mip, mip, sizeof d.enc_mip) == 0 && std::memcmp(d.enc_slice, slice, sizeof d.enc_slice) == 0 &&
        d.enc_dsv == dsv)
        return true;
    end_pass(false);
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    bool any = false;
    // MSAA: draw into the multisampled surfaces, keep them (a later pass may
    // load them) and resolve into the textures everything else reads.
    const bool msaa = pass_samples(rtv, dsv) > 1;
    for (unsigned i = 0; i < kTargets; ++i) {
        Texture* t = rtv[i] ? texture(rtv[i]) : nullptr;
        if (t == nullptr || t->depth) continue;
        const NSUInteger level = std::min<NSUInteger>(mip[i], t->tex.mipmapLevelCount - 1);
        pass.colorAttachments[i].texture = msaa ? t->ms : t->tex;
        pass.colorAttachments[i].level = msaa ? 0 : level;
        pass.colorAttachments[i].slice = t->cube ? std::min<NSUInteger>(slice[i], 6 * t->tex.arrayLength - 1) : 0;
        pass.colorAttachments[i].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
        if (msaa) {
            pass.colorAttachments[i].resolveTexture = t->tex;
            pass.colorAttachments[i].resolveLevel = level;
        }
        if (level < 16 && slice[i] == 0 && (t->clear_mips & (1u << level))) {
            const float* c = t->clear_rgba[level];
            pass.colorAttachments[i].loadAction = MTLLoadActionClear;
            pass.colorAttachments[i].clearColor = MTLClearColorMake(c[0], c[1], c[2], c[3]);
            t->clear_mips &= ~(1u << level);
        } else if (msaa && t->ms_dropped) {
            ms_store(*t, "loaded");
        }
        if (msaa) {
            pass.colorAttachments[i].storeAction = ms_store_action(*t);
            if (pass.colorAttachments[i].storeAction == MTLStoreActionUnknown) d.enc_defer_color |= 1u << i;
        }
        if (t->clear_mips) flush_clears(*t);  // other mips: not this pass's
        any = true;
    }
    if (Texture* t = dsv ? texture(dsv) : nullptr; t != nullptr && t->depth) {
        ++t->written;
        pass.depthAttachment.texture = msaa ? t->ms : t->tex;
        pass.depthAttachment.loadAction = (t->clear_ds & 1u) ? MTLLoadActionClear : MTLLoadActionLoad;
        if (msaa && t->ms_dropped && (!(t->clear_ds & 1u) || (has_stencil(t->format) && !(t->clear_ds & 2u))))
            ms_store(*t, "loaded");
        pass.depthAttachment.storeAction = msaa ? ms_store_action(*t) : MTLStoreActionStore;
        d.enc_defer_depth = pass.depthAttachment.storeAction == MTLStoreActionUnknown;
        pass.depthAttachment.clearDepth = t->clear_depth;
        if (msaa) {
            pass.depthAttachment.resolveTexture = t->tex;
            pass.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
        }
        if (has_stencil(t->format)) {
            pass.stencilAttachment.texture = msaa ? t->ms : t->tex;
            pass.stencilAttachment.loadAction = (t->clear_ds & 2u) ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.stencilAttachment.storeAction = msaa ? ms_store_action(*t) : MTLStoreActionStore;
            d.enc_defer_stencil = pass.stencilAttachment.storeAction == MTLStoreActionUnknown;
            pass.stencilAttachment.clearStencil = t->clear_stencil;
            if (msaa) pass.stencilAttachment.resolveTexture = t->tex;
        }
        t->clear_ds = 0;
        any = true;
    }
    if (!any) return false;
    // DCUSA_ENCODER_LABELS=1: each render encoder named after its targets, so
    // Instruments' Metal System Trace shows which pass is which.
    static const bool labels = std::getenv("DCUSA_ENCODER_LABELS") != nullptr;
    if (g_pp.active || labels) {
        Texture* t0 = nullptr;
        unsigned n = 0;
        for (unsigned i = 0; i < kTargets; ++i)
            if (Texture* t = rtv[i] ? texture(rtv[i]) : nullptr; t != nullptr && !t->depth) {
                if (t0 == nullptr) t0 = t;
                ++n;
            }
        std::string label = t0 ? target_label("pass", t0, mip[0]) : std::string("pass depth-only");
        if (n > 1) label += " +" + std::to_string(n - 1);
        if (dsv) label += " ds";
        if (g_pp.active) profile_pass(pass, label);
        else g_pp.open = -1;
        if (labels) {
            d.enc = [command_buffer() renderCommandEncoderWithDescriptor:pass];
            d.enc.label = [NSString stringWithUTF8String:label.c_str()];
        }
    } else {
        g_pp.open = -1;
    }
    if (!labels) d.enc = [command_buffer() renderCommandEncoderWithDescriptor:pass];
    d.bound = Device::Bound{};
    std::memcpy(d.enc_rtv, rtv, sizeof d.enc_rtv);
    std::memcpy(d.enc_mip, mip, sizeof d.enc_mip);
    std::memcpy(d.enc_slice, slice, sizeof d.enc_slice);
    d.enc_dsv = dsv;
    return true;
}

void note_use(NSArray<id<MTLBinding>>* bindings, StageUse* use) {
    for (id<MTLBinding> b in bindings) {
        if (!b.used || b.index >= 32) continue;
        const std::uint32_t bit = 1u << b.index;
        if (b.type == MTLBindingTypeBuffer && b.index < kBuffers) {
            use->buffers |= bit;
            use->buffer_size[b.index] = static_cast<std::uint32_t>(static_cast<id<MTLBufferBinding>>(b).bufferDataSize);
        }
        if (b.type == MTLBindingTypeTexture) {
            use->textures |= bit;
            const id<MTLTextureBinding> tb = static_cast<id<MTLTextureBinding>>(b);
            if (tb.isDepthTexture) use->depth |= bit;
            if (tb.textureType == MTLTextureTypeCube || tb.textureType == MTLTextureTypeCubeArray) use->cube |= bit;
            if (tb.textureType == MTLTextureType2DMultisample) use->ms |= bit;
        }
        if (b.type == MTLBindingTypeSampler) use->samplers |= bit;
    }
}

// The shader warm-up (warmup_start): every translated shader compiled, and
// the pipelines in the lists built, before the game draws, so a scene's first
// frames do not wait for the Metal compiler. Pipelines are found again by
// describe(): the shader keys and everything the descriptor holds, as text,
// one line each in the lists.
struct Warmup {
    std::atomic<unsigned> done{0}, total{0};
    std::atomic<bool> finished{true};
    std::unordered_map<std::string, Pipeline> pipelines;  // describe() line -> built
    std::unordered_set<std::string> known;                // lines in the lists, and recorded since
    std::FILE* record = nullptr;                          // new lines go here
};
Warmup g_warm;

std::string describe(std::uint64_t vs, std::uint64_t ps, MTLRenderPipelineDescriptor* pd) {
    char b[160];
    std::snprintf(b, sizeof b, "v%016llx p%016llx s%lu z%lu,%lu a%d", static_cast<unsigned long long>(vs),
                  static_cast<unsigned long long>(ps), static_cast<unsigned long>(pd.rasterSampleCount),
                  static_cast<unsigned long>(pd.depthAttachmentPixelFormat),
                  static_cast<unsigned long>(pd.stencilAttachmentPixelFormat), pd.alphaToCoverageEnabled ? 1 : 0);
    std::string line = b;
    MTLVertexDescriptor* vd = pd.vertexDescriptor;
    std::uint32_t buffers = 0;
    for (unsigned i = 0; i < 31; ++i) {
        MTLVertexAttributeDescriptor* a = vd.attributes[i];
        if (a.format == MTLVertexFormatInvalid) continue;
        std::snprintf(b, sizeof b, " A%u,%lu,%lu,%lu", i, static_cast<unsigned long>(a.format),
                      static_cast<unsigned long>(a.offset), static_cast<unsigned long>(a.bufferIndex));
        line += b;
        if (a.bufferIndex < 31) buffers |= 1u << a.bufferIndex;
    }
    for (unsigned i = 0; i < 31; ++i) {
        if (!(buffers & (1u << i))) continue;
        MTLVertexBufferLayoutDescriptor* l = vd.layouts[i];
        std::snprintf(b, sizeof b, " L%u,%lu,%lu,%lu", i, static_cast<unsigned long>(l.stride),
                      static_cast<unsigned long>(l.stepFunction), static_cast<unsigned long>(l.stepRate));
        line += b;
    }
    for (unsigned i = 0; i < kTargets; ++i) {
        MTLRenderPipelineColorAttachmentDescriptor* c = pd.colorAttachments[i];
        if (c.pixelFormat == MTLPixelFormatInvalid) continue;
        std::snprintf(b, sizeof b, " C%u,%lu,%d,%lu,%lu,%lu,%lu,%lu,%lu,%lu", i, static_cast<unsigned long>(c.pixelFormat),
                      c.blendingEnabled ? 1 : 0, static_cast<unsigned long>(c.sourceRGBBlendFactor),
                      static_cast<unsigned long>(c.destinationRGBBlendFactor), static_cast<unsigned long>(c.rgbBlendOperation),
                      static_cast<unsigned long>(c.sourceAlphaBlendFactor),
                      static_cast<unsigned long>(c.destinationAlphaBlendFactor),
                      static_cast<unsigned long>(c.alphaBlendOperation), static_cast<unsigned long>(c.writeMask));
        line += b;
    }
    return line;
}

// The descriptor a describe() line was made from, without its functions.
MTLRenderPipelineDescriptor* parse_described(const std::string& line, std::uint64_t* vs, std::uint64_t* ps) {
    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    std::istringstream in(line);
    std::string t;
    bool have_vs = false;
    while (in >> t) {
        const char* a = t.c_str() + 1;
        unsigned long v[10] = {};
        switch (t[0]) {
            case 'v': *vs = std::strtoull(a, nullptr, 16), have_vs = true; break;
            case 'p': *ps = std::strtoull(a, nullptr, 16); break;
            case 's': pd.rasterSampleCount = std::strtoul(a, nullptr, 10); break;
            case 'z':
                if (std::sscanf(a, "%lu,%lu", &v[0], &v[1]) != 2) return nil;
                pd.depthAttachmentPixelFormat = static_cast<MTLPixelFormat>(v[0]);
                pd.stencilAttachmentPixelFormat = static_cast<MTLPixelFormat>(v[1]);
                break;
            case 'a': pd.alphaToCoverageEnabled = std::atoi(a) != 0; break;
            case 'A':
                if (std::sscanf(a, "%lu,%lu,%lu,%lu", &v[0], &v[1], &v[2], &v[3]) != 4 || v[0] >= 31) return nil;
                vd.attributes[v[0]].format = static_cast<MTLVertexFormat>(v[1]);
                vd.attributes[v[0]].offset = v[2];
                vd.attributes[v[0]].bufferIndex = v[3];
                break;
            case 'L':
                if (std::sscanf(a, "%lu,%lu,%lu,%lu", &v[0], &v[1], &v[2], &v[3]) != 4 || v[0] >= 31) return nil;
                vd.layouts[v[0]].stride = v[1];
                vd.layouts[v[0]].stepFunction = static_cast<MTLVertexStepFunction>(v[2]);
                vd.layouts[v[0]].stepRate = v[3];
                break;
            case 'C': {
                if (std::sscanf(a, "%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6],
                                &v[7], &v[8], &v[9]) != 10 || v[0] >= kTargets)
                    return nil;
                MTLRenderPipelineColorAttachmentDescriptor* c = pd.colorAttachments[v[0]];
                c.pixelFormat = static_cast<MTLPixelFormat>(v[1]);
                c.blendingEnabled = v[2] != 0;
                c.sourceRGBBlendFactor = static_cast<MTLBlendFactor>(v[3]);
                c.destinationRGBBlendFactor = static_cast<MTLBlendFactor>(v[4]);
                c.rgbBlendOperation = static_cast<MTLBlendOperation>(v[5]);
                c.sourceAlphaBlendFactor = static_cast<MTLBlendFactor>(v[6]);
                c.destinationAlphaBlendFactor = static_cast<MTLBlendFactor>(v[7]);
                c.alphaBlendOperation = static_cast<MTLBlendOperation>(v[8]);
                c.writeMask = static_cast<MTLColorWriteMask>(v[9]);
                break;
            }
            default: return nil;
        }
    }
    if (!have_vs) return nil;
    pd.vertexDescriptor = vd;
    return pd;
}

const Pipeline* pipeline(const DrawState& s, Program& vs, Program& ps, bool plain) {
    Device& d = *g_dev;
    // The key covers everything the descriptor reads, as raw bytes: this runs
    // on every draw, and formatting it as text was most of the draw's cost.
    static std::string k;
    k.clear();
    auto put = [](std::uint64_t v) { k.append(reinterpret_cast<const char*>(&v), sizeof v); };
    put(s.vs);
    put(s.ps);
    put(s.layout_serial);
    for (unsigned i = 0; i < kStreams; ++i) put(s.stride[i]);
    for (unsigned i = 0; i < kTargets; ++i) {
        Texture* t = s.rtv[i] ? texture(s.rtv[i]) : nullptr;
        put(t ? static_cast<std::uint64_t>(t->format) : 0u);
        const BlendTarget& b = s.blend[i];
        put(std::uint64_t(b.enable) | std::uint64_t(b.src) << 8 | std::uint64_t(b.dst) << 16 | std::uint64_t(b.op) << 24 |
            std::uint64_t(b.src_alpha) << 32 | std::uint64_t(b.dst_alpha) << 40 | std::uint64_t(b.op_alpha) << 48 |
            std::uint64_t(b.write_mask) << 56);
    }
    Texture* dt = s.dsv ? texture(s.dsv) : nullptr;
    put(dt ? static_cast<std::uint64_t>(dt->format) : 0u);
    put(s.alpha_to_coverage ? 1u : 0u);
    const std::uint32_t samples = pass_samples(s.rtv, s.dsv);
    put(samples);
    if (auto it = d.pipelines.find(k); it != d.pipelines.end()) return it->second.state ? &it->second : nullptr;

    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vs.fn;
    pd.fragmentFunction = ps.fn;
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    bool used[kStreams]{};
    for (const Program::Input& in : vs.inputs) {
        const VertexElement* found = nullptr;
        if (s.layout != nullptr)
            for (const VertexElement& e : *s.layout)
                if (upper(e.semantic) == in.semantic && e.index == in.index) found = &e;
        if (found == nullptr || found->slot >= kStreams) {
            problem("input layout has no " + in.semantic + std::to_string(in.index) + " for VS " + key_text(s.vs));
            d.pipelines[k] = Pipeline{};
            return nullptr;
        }
        const MTLVertexFormat vf = vertex_format(found->format);
        if (vf == MTLVertexFormatInvalid) {
            problem("vertex format " + std::to_string(found->format) + " not mapped");
            d.pipelines[k] = Pipeline{};
            return nullptr;
        }
        vd.attributes[in.location].format = vf;
        vd.attributes[in.location].offset = found->offset;
        vd.attributes[in.location].bufferIndex = kStreamBase + found->slot;
        used[found->slot] = true;
        vd.layouts[kStreamBase + found->slot].stride = s.stride[found->slot] ? s.stride[found->slot] : 4;
        vd.layouts[kStreamBase + found->slot].stepFunction =
            found->instance ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
        vd.layouts[kStreamBase + found->slot].stepRate = found->instance ? (found->step ? found->step : 1) : 1;
    }
    (void)used;
    pd.vertexDescriptor = vd;
    for (unsigned i = 0; i < kTargets; ++i) {
        Texture* t = s.rtv[i] ? texture(s.rtv[i]) : nullptr;
        if (t == nullptr || t->depth) continue;
        MTLRenderPipelineColorAttachmentDescriptor* ca = pd.colorAttachments[i];
        ca.pixelFormat = t->format;
        const BlendTarget& b = s.blend[i];
        ca.blendingEnabled = b.enable;
        ca.sourceRGBBlendFactor = blend_factor(b.src);
        ca.destinationRGBBlendFactor = blend_factor(b.dst);
        ca.rgbBlendOperation = blend_op(b.op);
        ca.sourceAlphaBlendFactor = blend_factor(b.src_alpha);
        ca.destinationAlphaBlendFactor = blend_factor(b.dst_alpha);
        ca.alphaBlendOperation = blend_op(b.op_alpha);
        MTLColorWriteMask m = MTLColorWriteMaskNone;
        if (b.write_mask & 1) m |= MTLColorWriteMaskRed;
        if (b.write_mask & 2) m |= MTLColorWriteMaskGreen;
        if (b.write_mask & 4) m |= MTLColorWriteMaskBlue;
        if (b.write_mask & 8) m |= MTLColorWriteMaskAlpha;
        ca.writeMask = m;
    }
    // With one sample a pixel, alpha to coverage is an alpha test at 0.5, as in
    // D3D11: the leaves of the trees are cut-out cards that relied on it.
    pd.alphaToCoverageEnabled = s.alpha_to_coverage;
    pd.rasterSampleCount = samples;
    if (dt != nullptr && dt->depth) {
        pd.depthAttachmentPixelFormat = dt->format;
        if (has_stencil(dt->format)) pd.stencilAttachmentPixelFormat = dt->format;
    }
    // Built by the warm-up? (Only for the shaders as translated, not a test's
    // or a variant's functions.) Otherwise built here, and recorded.
    std::string line;
    if (plain && (g_warm.record != nullptr || !g_warm.pipelines.empty())) {
        line = describe(s.vs, s.ps, pd);
        if (auto it = g_warm.pipelines.find(line); it != g_warm.pipelines.end()) {
            ++d.stats.pipelines;
            d.pipelines[k] = it->second;
            return &d.pipelines[k];
        }
    }
    NSError* error = nil;
    MTLRenderPipelineReflection* reflection = nil;
    hitch::Timer build_timer(hitch::Pipeline);
    id<MTLRenderPipelineState> state = [d.dev newRenderPipelineStateWithDescriptor:pd
                                                                           options:MTLPipelineOptionBindingInfo
                                                                        reflection:&reflection
                                                                             error:&error];
    Pipeline made;
    made.state = state;
    if (reflection != nil) {
        note_use(reflection.vertexBindings, &made.vs);
        note_use(reflection.fragmentBindings, &made.ps);
    }
    if (state == nil) {
        ++d.stats.pipeline_failures;
        problem("pipeline " + key_text(s.vs) + "/" + key_text(s.ps) + ": " +
                (error ? std::string(error.localizedDescription.UTF8String).substr(0, 300) : "?"));
    } else {
        ++d.stats.pipelines;
        if (!line.empty() && g_warm.record != nullptr && g_warm.known.insert(line).second) {
            std::fprintf(g_warm.record, "%s\n", line.c_str());
            std::fflush(g_warm.record);
        }
    }
    d.pipelines[k] = made;
    return state ? &d.pipelines[k] : nullptr;
}

// Zero stand-ins for what a stage reads and the game did not bind.
void stand_ins() {
    Device& d = *g_dev;
    if (d.zero_buffer != nil) return;
    d.zero_buffer = [d.dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
    std::memset(d.zero_buffer.contents, 0, 65536);
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:1
                                                                                height:1
                                                                             mipmapped:NO];
    d.zero_texture = [d.dev newTextureWithDescriptor:td];
    const std::uint32_t zero = 0;
    [d.zero_texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];
    MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                 width:1
                                                                                height:1
                                                                             mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.zero_depth = [d.dev newTextureWithDescriptor:dd];
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = d.zero_depth;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = 0;
    [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
    MTLTextureDescriptor* cd = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     size:1
                                                                                mipmapped:NO];
    d.zero_cube = [d.dev newTextureWithDescriptor:cd];
    for (NSUInteger face = 0; face < 6; ++face)
        [d.zero_cube replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:face withBytes:&zero bytesPerRow:4
                     bytesPerImage:4];
    MTLTextureDescriptor* md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:1
                                                                                height:1
                                                                             mipmapped:NO];
    md.textureType = MTLTextureType2DMultisample;
    md.sampleCount = 4;
    md.storageMode = MTLStorageModePrivate;
    md.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.zero_ms = [d.dev newTextureWithDescriptor:md];
    MTLRenderPassDescriptor* mpass = [MTLRenderPassDescriptor renderPassDescriptor];
    mpass.colorAttachments[0].texture = d.zero_ms;
    mpass.colorAttachments[0].loadAction = MTLLoadActionClear;
    mpass.colorAttachments[0].storeAction = MTLStoreActionStore;
    mpass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    [[command_buffer() renderCommandEncoderWithDescriptor:mpass] endEncoding];
    d.default_sampler = [d.dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
}

id<MTLDepthStencilState> depth_state(const DepthDesc& dd) {
    Device& d = *g_dev;
    const std::uint32_t k = std::uint32_t(dd.enable) | std::uint32_t(dd.write) << 1 | dd.func << 2;
    if (auto it = d.depth_states.find(k); it != d.depth_states.end()) return it->second;
    MTLDepthStencilDescriptor* desc = [MTLDepthStencilDescriptor new];
    desc.depthCompareFunction = dd.enable ? compare(dd.func) : MTLCompareFunctionAlways;
    desc.depthWriteEnabled = dd.enable && dd.write;
    id<MTLDepthStencilState> state = [d.dev newDepthStencilStateWithDescriptor:desc];
    d.depth_states[k] = state;
    return state;
}

MTLPrimitiveType primitive(std::uint32_t topology, bool* ok) {
    *ok = true;
    switch (topology) {
    case 1: return MTLPrimitiveTypePoint;
    case 2: return MTLPrimitiveTypeLine;
    case 3: return MTLPrimitiveTypeLineStrip;
    case 4: return MTLPrimitiveTypeTriangle;
    case 5: return MTLPrimitiveTypeTriangleStrip;
    default: *ok = false; return MTLPrimitiveTypeTriangle;
    }
}

Texture* dt_bound(const DrawState& s) {
    Texture* t = s.dsv ? texture(s.dsv) : nullptr;
    return t != nullptr && t->depth ? t : nullptr;
}

// The R32Float copy of depth texture `t`, brought up to date. Ends the open pass.
id<MTLTexture> depth_as_color(Texture& t) {
    Device& d = *g_dev;
    flush_clears(t);
    if (t.as_color != nil && t.copied == t.written) return t.as_color;
    const NSUInteger w = t.desc.width, h = t.desc.height;
    if (t.as_color == nil) {
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                     width:w
                                                                                    height:h
                                                                                 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead;
        t.as_color = [d.dev newTextureWithDescriptor:td];
    }
    end_pass();
    if (t.depth_staging == nil)
        t.depth_staging = [d.dev newBufferWithLength:w * h * 4 options:MTLResourceStorageModePrivate];
    id<MTLBuffer> staging = t.depth_staging;
    id<MTLBlitCommandEncoder> blit = blit_encoder("depth copy");
    [blit copyFromTexture:t.tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1) toBuffer:staging destinationOffset:0 destinationBytesPerRow:w * 4
    destinationBytesPerImage:w * h * 4 options:has_stencil(t.format) ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone];
    [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:w * 4 sourceBytesPerImage:w * h * 4
              sourceSize:MTLSizeMake(w, h, 1) toTexture:t.as_color destinationSlice:0 destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    t.copied = t.written;
    return t.as_color;
}

// Binds everything and returns the open encoder, or nil when the draw cannot run.

id<MTLRenderCommandEncoder> prepare(const DrawState& s, MTLPrimitiveType* prim) {
    Device& d = *g_dev;
    bool ok = false;
    *prim = primitive(s.topology, &ok);
    if (!ok) {
        problem("topology " + std::to_string(s.topology));
        return nil;
    }
    if (s.vs == 0) {
        problem("draw without a translated vertex shader");
        return nil;
    }
    // No pixel shader is a depth-only pass (shadow maps): D3D rasterizes and
    // writes depth, and so does a Metal pipeline without a fragment function.
    static Program none;
    // DCUSA_FLAT_PS=<keys>: those pixel shaders replaced by one colour (a test:
    // how much of a draw's GPU time is its shading).
    static const std::vector<std::uint64_t> flat_keys = env_keys("DCUSA_FLAT_PS");
    static Program flat;
    const bool is_flat = !flat_keys.empty() && std::find(flat_keys.begin(), flat_keys.end(), s.ps) != flat_keys.end();
    if (is_flat && flat.fn == nil)
        flat.fn = compile_main0("#include <metal_stdlib>\nusing namespace metal;\n"
                                "fragment float4 main0() { return float4(0.45, 0.45, 0.45, 1.0); }\n", nullptr);
    Program* ps_ptr = is_flat ? &flat : s.ps != 0 ? &program(s.ps, false) : &none;
    Program* const plain_ps = ps_ptr;
    if (s.ps != 0 && ps_ptr->fn == nil) return nil;
    // Source-alpha blending into target 0: the alpha-discard variant, if any.
    static const bool alpha_discard = [] {
        const char* v = std::getenv("DCUSA_ALPHA_DISCARD");
        return v != nullptr && std::strcmp(v, "0") != 0;
    }();
    if (alpha_discard && !is_flat && s.ps != 0 && s.blend[0].enable && s.blend[0].src == 5 && s.blend[0].dst == 6 &&
        s.blend[0].op == 1) {
        static std::unordered_map<std::uint64_t, Program> discards;
        auto [it, fresh] = discards.try_emplace(s.ps);
        if (fresh) {
            const std::string src = alpha_discard_variant(ps_ptr->source);
            if (!src.empty()) {
                std::string error;
                it->second.fn = compile_main0(src, &error);
                it->second.source = src;
                it->second.locations = ps_ptr->locations;
                if (it->second.fn == nil) problem("alpha-discard variant of " + key_text(s.ps) + " does not compile: " + error);
                else if (std::getenv("DCUSA_PCF_LOG")) std::fprintf(stderr, "alpha discard: %s\n", key_text(s.ps).c_str());
            }
        }
        if (it->second.fn != nil) ps_ptr = &it->second;
    }
    Program& ps = *ps_ptr;
    const bool plain = !is_flat && ps_ptr == plain_ps;
    // The pair's vertex function, looked up once (most draws repeat the last pair).
    static std::uint64_t last_vs = 0, last_ps = ~0ull;
    static Program* last = nullptr;
    if (s.vs != last_vs || s.ps != last_ps || last == nullptr) {
        Program*& slot = g_dev->vertex_of[{s.vs, s.ps}];
        if (slot == nullptr) slot = &vertex_for(s.vs, s.ps != 0 ? &ps : nullptr);
        last_vs = s.vs, last_ps = s.ps, last = slot;
    }
    Program& vs = *last;
    if (vs.fn == nil) return nil;
    const Pipeline* pl = pipeline(s, vs, ps, plain);
    if (pl == nullptr) return nil;
    id<MTLRenderPipelineState> state = pl->state;
    stand_ins();
    // Depth read as colour: copies made before the pass opens (a blit cannot
    // run inside it).
    id<MTLTexture> color_of_depth[2][kSlots] = {};
    for (unsigned i = 0; i < kSlots; ++i) {
        const std::uint32_t bit = 1u << i;
        const std::uint32_t ids[2] = {s.vs_srv[i], s.ps_srv[i]};
        const StageUse* uses[2] = {&pl->vs, &pl->ps};
        for (int st = 0; st < 2; ++st) {
            Texture* t = ids[st] && (uses[st]->textures & bit) ? used(ids[st]) : nullptr;
            if (t != nullptr && t->depth && !(uses[st]->depth & bit)) {
                if (ids[st] == s.dsv) problem("depth texture bound as target and read as colour");
                else color_of_depth[st][i] = depth_as_color(*t);
            } else if (t != nullptr && t->depth && ids[st] != s.dsv) {
                // Read as depth (shadow maps, sample_compare): a clear the game
                // asked for and no pass has applied yet must land first, as the
                // R32Float copy above applies it.
                flush_clears(*t);
            }
        }
    }
    if (!begin_pass(s.rtv, s.rtv_mip, s.rtv_slice, s.dsv)) {
        problem("draw with no Metal render target");
        return nil;
    }
    id<MTLRenderCommandEncoder> e = d.enc;
    Device::Bound& b = d.bound;
    if (b.pipeline != (__bridge void*)state) {
        [e setRenderPipelineState:state];
        b.pipeline = (__bridge void*)state;
    }
    DepthDesc dd = s.depth;
    if (dt_bound(s) == nullptr) dd.enable = false;  // no depth attachment: nothing to test or write
    if (id<MTLDepthStencilState> ds = depth_state(dd); b.depth != (__bridge void*)ds) {
        [e setDepthStencilState:ds];
        b.depth = (__bridge void*)ds;
    }
    const double vpd[6] = {s.viewport[0], s.viewport[1], s.viewport[2], s.viewport[3], s.viewport[4], s.viewport[5]};
    if (std::memcmp(vpd, b.viewport, sizeof vpd) != 0) {
        [e setViewport:MTLViewport{vpd[0], vpd[1], vpd[2], vpd[3], vpd[4], vpd[5]}];
        std::memcpy(b.viewport, vpd, sizeof vpd);
    }
    // The target size bounds the scissor; without ScissorEnable it is the whole target.
    Texture* first = nullptr;
    for (unsigned i = 0; i < kTargets && first == nullptr; ++i) first = s.rtv[i] ? texture(s.rtv[i]) : nullptr;
    if (first == nullptr && s.dsv) first = texture(s.dsv);
    const int tw = first ? static_cast<int>(first->desc.width) : 1, th = first ? static_cast<int>(first->desc.height) : 1;
    int x0 = 0, y0 = 0, x1 = tw, y1 = th;
    if (s.raster.scissor) {
        x0 = std::max(0, std::min(s.scissor[0], tw));
        y0 = std::max(0, std::min(s.scissor[1], th));
        x1 = std::max(x0, std::min(s.scissor[2], tw));
        y1 = std::max(y0, std::min(s.scissor[3], th));
    }
    if (x1 <= x0 || y1 <= y0) return nil;  // nothing passes the scissor
    const NSUInteger sc[4] = {static_cast<NSUInteger>(x0), static_cast<NSUInteger>(y0), static_cast<NSUInteger>(x1 - x0),
                              static_cast<NSUInteger>(y1 - y0)};
    if (std::memcmp(sc, b.scissor, sizeof sc) != 0) {
        [e setScissorRect:MTLScissorRect{sc[0], sc[1], sc[2], sc[3]}];
        std::memcpy(b.scissor, sc, sizeof sc);
    }
    const int cull = s.raster.cull == 2 ? int(MTLCullModeFront) : s.raster.cull == 3 ? int(MTLCullModeBack) : int(MTLCullModeNone);
    if (cull != b.cull) {
        [e setCullMode:static_cast<MTLCullMode>(cull)];
        b.cull = cull;
    }
    const int winding = s.raster.front_ccw ? int(MTLWindingCounterClockwise) : int(MTLWindingClockwise);
    if (winding != b.winding) {
        [e setFrontFacingWinding:static_cast<MTLWinding>(winding)];
        b.winding = winding;
    }
    if (std::memcmp(s.blend_factor, b.blend, sizeof b.blend) != 0) {
        [e setBlendColorRed:s.blend_factor[0] green:s.blend_factor[1] blue:s.blend_factor[2] alpha:s.blend_factor[3]];
        std::memcpy(b.blend, s.blend_factor, sizeof b.blend);
    }
    // Only what the functions read is bound (the reflection's bitmasks); D3D
    // slots a shader ignores do not matter.
    auto set_buffer_at = [&](int stage, unsigned index, id<MTLBuffer> buf, NSUInteger off) {
        if (b.buf[stage][index] == (__bridge void*)buf && b.off[stage][index] == off) return;
        if (stage == 0) [e setVertexBuffer:buf offset:off atIndex:index];
        else [e setFragmentBuffer:buf offset:off atIndex:index];
        b.buf[stage][index] = (__bridge void*)buf;
        b.off[stage][index] = off;
    };
    const std::uint32_t* cbs[2] = {s.vs_cb, s.ps_cb};
    const StageUse* uses[2] = {&pl->vs, &pl->ps};
    for (int stage = 0; stage < 2; ++stage)
        for (std::uint32_t m = uses[stage]->buffers; m != 0; m &= m - 1) {
            const unsigned i = static_cast<unsigned>(__builtin_ctz(m));
            if (i >= kBuffers) break;
            auto it = cbs[stage][i] ? d.buffers.find(cbs[stage][i]) : d.buffers.end();
            if (it != d.buffers.end()) {
                const BufferRef r = constant_view(it->second, uses[stage]->buffer_size[i]);
                set_buffer_at(stage, i, r.buf, r.off);
            } else {
                set_buffer_at(stage, i, d.zero_buffer, 0);
            }
        }
    std::uint32_t streams = 0;
    if (s.layout != nullptr)
        for (const VertexElement& el : *s.layout)
            if (el.slot < kStreams) streams |= 1u << el.slot;
    for (std::uint32_t m = streams; m != 0; m &= m - 1) {
        const unsigned i = static_cast<unsigned>(__builtin_ctz(m));
        auto it = s.vb[i] ? d.buffers.find(s.vb[i]) : d.buffers.end();
        if (it != d.buffers.end()) set_buffer_at(0, kStreamBase + i, it->second.buf, it->second.off + s.voff[i]);
    }
    // A texture the function reads as depth2d needs a depth texture, and
    // texture2d a colour one: a mismatch gets the zero stand-in of the right kind.
    auto pick = [&](std::uint32_t id_, std::uint32_t bit, const StageUse& use, id<MTLTexture> converted,
                    std::uint32_t first_mip, std::uint32_t count) -> id<MTLTexture> {
        if (converted != nil) return converted;
        const bool want_depth = (use.depth & bit) != 0;
        const bool want_cube = (use.cube & bit) != 0;
        Texture* t = id_ ? texture(id_) : nullptr;
        if (use.ms & bit) {  // texture2d_ms: the multisampled surface itself
            if (t != nullptr && t->ms != nil && !t->depth) {
                ms_store(*t, "sampled");
                return t->ms;
            }
            problem("texture2d_ms read without a multisampled colour texture");
            return d.zero_ms;
        }
        if (t != nullptr && t->depth == want_depth && t->cube == want_cube) return mip_view(*t, first_mip, count);
        if (t != nullptr) problem(std::string("texture kind mismatch: ") + (t->depth ? "depth" : t->cube ? "cube" : "colour") +
                                  " bound where the shader reads " + (want_depth ? "depth" : want_cube ? "cube" : "colour"));
        return want_depth ? d.zero_depth : want_cube ? d.zero_cube : d.zero_texture;
    };
    const std::uint32_t* srvs[2] = {s.vs_srv, s.ps_srv};
    const std::uint8_t* mips[2] = {s.vs_srv_mip, s.ps_srv_mip};
    const std::uint8_t* counts[2] = {s.vs_srv_mips, s.ps_srv_mips};
    const std::uint32_t* samps[2] = {s.vs_samp, s.ps_samp};
    for (int stage = 0; stage < 2; ++stage) {
        for (std::uint32_t m = uses[stage]->textures; m != 0; m &= m - 1) {
            const unsigned i = static_cast<unsigned>(__builtin_ctz(m));
            if (i >= kSlots) break;
            id<MTLTexture> t = pick(srvs[stage][i], 1u << i, *uses[stage], color_of_depth[stage][i], mips[stage][i],
                                    counts[stage][i]);
            if (b.tex[stage][i] == (__bridge void*)t) continue;
            if (stage == 0) [e setVertexTexture:t atIndex:i];
            else [e setFragmentTexture:t atIndex:i];
            b.tex[stage][i] = (__bridge void*)t;
        }
        for (std::uint32_t m = uses[stage]->samplers; m != 0; m &= m - 1) {
            const unsigned i = static_cast<unsigned>(__builtin_ctz(m));
            if (i >= kSlots) break;
            auto it = samps[stage][i] ? d.samplers.find(samps[stage][i]) : d.samplers.end();
            id<MTLSamplerState> st = it != d.samplers.end() ? it->second : d.default_sampler;
            if (b.samp[stage][i] == (__bridge void*)st) continue;
            if (stage == 0) [e setVertexSamplerState:st atIndex:i];
            else [e setFragmentSamplerState:st atIndex:i];
            b.samp[stage][i] = (__bridge void*)st;
        }
    }
    return e;
}


// Is this translation a vertex shader? (Its main0 is declared `vertex ...`.)
bool is_vertex_source(const std::string& src) {
    const std::size_t at = src.find(" main0(");
    if (at == std::string::npos) return false;
    const std::size_t bol = src.rfind('\n', at);
    const std::string head = src.substr(bol == std::string::npos ? 0 : bol + 1, at - (bol == std::string::npos ? 0 : bol + 1));
    return head.find("vertex ") != std::string::npos;
}

// The warm-up's work, on a thread of its own while the caller shows progress.
// Nothing else touches the programs or pipelines until it has finished (the
// game has not started).
void run_warmup(std::vector<std::string> lists, std::string record) {
    @autoreleasepool {
        Device& d = *g_dev;
        const auto t0 = std::chrono::steady_clock::now();
        std::vector<std::string> wanted;
        for (const std::string& path : lists) {
            std::ifstream in(path);
            std::string line;
            while (std::getline(in, line))
                if (!line.empty() && line[0] != '#' && g_warm.known.insert(line).second) wanted.push_back(line);
        }
        // Every translated shader.
        struct Source {
            std::uint64_t key;
            bool vertex;
            std::string text;
            std::vector<std::uint32_t> locations;
        };
        std::vector<Source> sources;
        std::error_code ec;
        for (const auto& entry : std::filesystem::directory_iterator(d.shader_dir + "/msl", ec)) {
            if (entry.path().extension() != ".metal") continue;
            const std::uint64_t key = std::strtoull(entry.path().stem().c_str(), nullptr, 16);
            if (key == 0 || d.programs.count(key)) continue;
            std::ifstream in(entry.path());
            std::stringstream text;
            text << in.rdbuf();
            Source src{key, false, text.str(), {}};
            src.vertex = is_vertex_source(src.text);
            src.text = prepared_source(key, src.vertex, std::move(src.text), &src.locations);
            sources.push_back(std::move(src));
        }
        g_warm.total = static_cast<unsigned>(sources.size() + wanted.size());

        // The shaders, compiled on every core.
        std::vector<id<MTLFunction>> fns(sources.size());
        {
            id<MTLFunction> __strong* out = fns.data();
            const Source* in = sources.data();
            dispatch_apply(sources.size(), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
                @autoreleasepool {
                    out[i] = compile_main0(in[i].text, nullptr);
                }
                ++g_warm.done;
            });
        }
        unsigned shader_failures = 0;
        for (std::size_t i = 0; i < sources.size(); ++i) {
            Program& p = d.programs[sources[i].key];
            p.fn = fns[i];
            p.source = std::move(sources[i].text);
            p.locations = std::move(sources[i].locations);
            if (p.fn == nil) {
                p.failed = true;
                ++shader_failures;
                continue;
            }
            if (sources[i].vertex) read_inputs(d.shader_dir + "/msl/" + key_text(sources[i].key), p);
        }
        const auto t1 = std::chrono::steady_clock::now();

        // The pipelines in the lists, with the functions a draw would use.
        std::vector<MTLRenderPipelineDescriptor*> pds;
        std::vector<const std::string*> pd_lines;
        for (const std::string& line : wanted) {
            std::uint64_t vs = 0, ps = 0;
            MTLRenderPipelineDescriptor* pd = parse_described(line, &vs, &ps);
            Program* psp = ps != 0 ? &program(ps, false) : nullptr;
            if (pd == nil || (psp != nullptr && psp->fn == nil)) {
                ++g_warm.done;
                continue;
            }
            Program& vsp = vertex_for(vs, psp);
            if (vsp.fn == nil) {
                ++g_warm.done;
                continue;
            }
            pd.vertexFunction = vsp.fn;
            pd.fragmentFunction = psp != nullptr ? psp->fn : nil;
            pds.push_back(pd);
            pd_lines.push_back(&line);
        }
        std::vector<Pipeline> built(pds.size());
        {
            Pipeline* out = built.data();
            MTLRenderPipelineDescriptor* __strong* in = pds.data();
            id<MTLDevice> dev = d.dev;
            dispatch_apply(pds.size(), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
                @autoreleasepool {
                    MTLRenderPipelineReflection* reflection = nil;
                    out[i].state = [dev newRenderPipelineStateWithDescriptor:in[i]
                                                                     options:MTLPipelineOptionBindingInfo
                                                                  reflection:&reflection
                                                                       error:nil];
                    if (reflection != nil) {
                        note_use(reflection.vertexBindings, &out[i].vs);
                        note_use(reflection.fragmentBindings, &out[i].ps);
                    }
                }
                ++g_warm.done;
            });
        }
        unsigned pipeline_failures = 0;
        for (std::size_t i = 0; i < built.size(); ++i) {
            if (built[i].state == nil) ++pipeline_failures;
            else g_warm.pipelines.emplace(*pd_lines[i], built[i]);
        }
        if (!record.empty()) {
            std::filesystem::create_directories(std::filesystem::path(record).parent_path(), ec);
            g_warm.record = std::fopen(record.c_str(), "a");
        }
        const auto t2 = std::chrono::steady_clock::now();
        std::fprintf(stderr, "metal: warm-up: %zu shaders (%u failed) in %.1f s, %zu pipelines (%u failed) in %.1f s\n",
                     sources.size(), shader_failures, std::chrono::duration<double>(t1 - t0).count(), pds.size(),
                     pipeline_failures, std::chrono::duration<double>(t2 - t1).count());
        g_warm.finished.store(true, std::memory_order_release);
    }
}
}  // namespace

void selftest_bc(id<MTLDevice> dev);

bool enabled() {
    if (g_checked) return g_dev != nullptr;
    g_checked = true;
    const char* on = std::getenv("DCUSA_METAL");
    const char* dir = std::getenv("DCUSA_SHADERS");
    if (on == nullptr || std::strcmp(on, "0") == 0 || dir == nullptr) return false;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (dev == nil) {
        std::fprintf(stderr, "metal: no device; DCUSA_METAL ignored\n");
        return false;
    }
    g_dev = new Device;
    g_dev->dev = dev;
    g_dev->queue = [dev newCommandQueue];
    profile_init();
    g_dev->shader_dir = dir;
    {
        const char* limit = std::getenv("DCUSA_TEXTURE_LIMIT");
        g_dev->texture_limit = limit != nullptr ? static_cast<std::uint32_t>(std::atoi(limit)) : TARGET_OS_IPHONE ? 1024u : 0u;
    }
    {
        const char* force = std::getenv("DCUSA_BC_DECODE");
        g_dev->bc_native = dev.supportsBCTextureCompression && !(force != nullptr && std::strcmp(force, "1") == 0);
    }
    if (const char* v = std::getenv("DCUSA_SELFTEST_BC"); v != nullptr && std::strcmp(v, "1") == 0) selftest_bc(dev);
    std::fprintf(stderr, "metal: %s, BCn %s, 32-bit float filtering %s\n", dev.name.UTF8String,
                 dev.supportsBCTextureCompression ? "yes" : "no", dev.supports32BitFloatFiltering ? "yes" : "no");
    return true;
}

void warmup_start(const std::vector<std::string>& lists, const std::string& record) {
    if (g_dev == nullptr || !g_warm.finished.load()) return;
    if (const char* v = std::getenv("DCUSA_WARMUP"); v != nullptr && std::strcmp(v, "0") == 0) {
        // Still record what is built, so the lists grow.
        if (!record.empty()) g_warm.record = std::fopen(record.c_str(), "a");
        return;
    }
    g_warm.done = 0;
    g_warm.total = 0;
    g_warm.finished = false;
    std::thread(run_warmup, lists, record).detach();
}

bool warmup_progress(unsigned* done, unsigned* total) {
    *done = g_warm.done.load();
    *total = g_warm.total.load();
    return g_warm.finished.load(std::memory_order_acquire);
}

bool is_bc(std::uint32_t dxgi) {
    return (dxgi >= 70 && dxgi <= 84) || (dxgi >= 94 && dxgi <= 99);
}

// A BC upload decoded to the texture's plain format; `bytes`, `size` and
// `row_pitch` then describe the decoded pixels.
bool decode_bc(std::uint32_t dxgi, std::uint32_t w, std::uint32_t h, const std::uint8_t*& bytes, std::size_t& size,
               std::uint32_t& row_pitch, std::vector<std::uint8_t>& out) {
    const std::uint32_t bpp = bc_decoded_bytes(dxgi);
    const std::uint32_t pitch = w * bpp;
    out.resize(static_cast<std::size_t>(pitch) * h);
    if (bpp == 0 || !bc_decode(dxgi, bytes, size, row_pitch, w, h, out.data(), pitch)) return false;
    bytes = out.data();
    size = out.size();
    row_pitch = pitch;
    return true;
}

// DCUSA_SELFTEST_BC=1: the GPU's own BC decoding against gpu/bc_decode, on
// random blocks of each format (tests/test_bc_decode.mm does this on a Mac;
// this runs it on the device the game is on). One line per format to stderr.
void selftest_bc(id<MTLDevice> dev) {
    if (!dev.supportsBCTextureCompression) return;
    NSError* error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                                    "kernel void read_all(texture2d<float, access::read> t [[texture(0)]],"
                                                    " device float4* o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {"
                                                    " o[g.y * t.get_width() + g.x] = t.read(g); }"
                                           options:nil
                                             error:&error];
    id<MTLComputePipelineState> pipe =
        lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"read_all"] error:&error] : nil;
    if (pipe == nil) return;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    struct F { std::uint32_t dxgi; MTLPixelFormat mf; const char* name; };
    const F formats[] = {{71, MTLPixelFormatBC1_RGBA, "BC1"}, {74, MTLPixelFormatBC2_RGBA, "BC2"},
                         {77, MTLPixelFormatBC3_RGBA, "BC3"}, {80, MTLPixelFormatBC4_RUnorm, "BC4"},
                         {83, MTLPixelFormatBC5_RGUnorm, "BC5"}, {95, MTLPixelFormatBC6H_RGBUfloat, "BC6H"},
                         {98, MTLPixelFormatBC7_RGBAUnorm, "BC7"}};
    std::uint32_t seed = 1234;
    constexpr std::uint32_t kB = 32, kW = kB * 4;
    for (const F& f : formats) {
        const std::uint32_t bb = f.dxgi == 71 || f.dxgi == 80 ? 8 : 16, bpp = bc_decoded_bytes(f.dxgi);
        std::vector<std::uint8_t> blocks(kB * kB * bb);
        for (auto& b : blocks) b = static_cast<std::uint8_t>((seed = seed * 1664525u + 1013904223u) >> 24);
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f.mf width:kW height:kW mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        [tex replaceRegion:MTLRegionMake2D(0, 0, kW, kW) mipmapLevel:0 withBytes:blocks.data() bytesPerRow:kB * bb];
        id<MTLBuffer> out = [dev newBufferWithLength:16 * kW * kW options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:pipe];
        [enc setTexture:tex atIndex:0];
        [enc setBuffer:out offset:0 atIndex:0];
        [enc dispatchThreads:MTLSizeMake(kW, kW, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        std::vector<std::uint8_t> cpu(kW * kW * bpp);
        bc_decode(f.dxgi, blocks.data(), blocks.size(), kB * bb, kW, kW, cpu.data(), kW * bpp);
        const float* gpu = static_cast<const float*>(out.contents);
        const bool half = bpp == 8;
        const std::uint32_t channels = half ? 3 : bpp;
        std::uint32_t off = 0, alpha_off = 0;
        double worst = 0;
        for (std::uint32_t p = 0; p < kW * kW; ++p)
            for (std::uint32_t c = 0; c < channels; ++c) {
                double want;
                if (half) {
                    __fp16 h;
                    std::memcpy(&h, &cpu[p * bpp + 2 * c], 2);
                    want = static_cast<float>(h);
                } else {
                    want = cpu[p * bpp + c] / 255.0;
                }
                const double d = std::fabs(gpu[4 * p + c] - want) * (half ? 1.0 : 255.0);
                if (d > (half ? 1e-3 * std::fabs(want) + 1e-6 : 0.501)) {
                    ++off;
                    if (c == 3) ++alpha_off;
                }
                worst = std::max(worst, d);
            }
        std::fprintf(stderr, "selftest %s: %u of %u values differ (alpha %u), worst %.3f\n", f.name, off,
                     kW * kW * channels, alpha_off, worst);
    }
}

// The device itself. gpu_queue.mm runs these on the render thread, in the
// order the guest called them.
namespace direct {

void upload_texture_sub(std::uint32_t key, std::uint32_t slice, std::uint32_t mip, const std::uint8_t* bytes, std::size_t size,
                        std::uint32_t row_pitch);

void create_texture(std::uint32_t key, const TextureDesc& desc) {
    if (!enabled()) return;
    bool depth = false;
    MTLPixelFormat format = pixel_format(desc.format, (desc.bind & 0x40u) != 0, &depth);
    Texture t;
    if (!g_dev->bc_native && is_bc(desc.format)) {
        switch (bc_decoded_bytes(desc.format)) {
        case 1: format = MTLPixelFormatR8Unorm; break;
        case 2: format = MTLPixelFormatRG8Unorm; break;
        case 8: format = MTLPixelFormatRGBA16Float; break;  // BC6H
        case 4:
            format = desc.format == 72 || desc.format == 75 || desc.format == 78 || desc.format == 99
                         ? MTLPixelFormatRGBA8Unorm_sRGB
                         : MTLPixelFormatRGBA8Unorm;
            break;
        default: format = MTLPixelFormatInvalid; break;  // the signed BC4 / BC5: not decoded
        }
        t.bc_decoded = true;
    }
    t.desc = desc;
    t.format = format;
    t.depth = depth;
    t.cube = is_cube(desc) && !depth;
    if (format == MTLPixelFormatInvalid || desc.width == 0 || desc.height == 0) {
        problem("texture format " + std::to_string(desc.format) + " not mapped");
        g_dev->textures[key] = t;
        return;
    }
    // Only mip 0 of uploaded data arrives from the guest, so an uploaded texture
    // has more levels only when the game asks Metal to generate them. A render
    // target keeps its levels: the bloom and glare chains render each level
    // while reading the one above it.
    const bool chain = desc.mips != 1 && ((desc.misc & 1u) != 0 || (desc.bind & 0x20u) != 0);
    std::uint32_t levels = 1;
    std::uint32_t full = 1;
    for (std::uint32_t w = std::max(desc.width, desc.height); w > 1; w >>= 1) ++full;
    if (chain) levels = desc.mips > 1 ? std::min(full, desc.mips) : full;
    // A texture the game fills itself (initial data, or UpdateSubresource per
    // level, which is how it loads most of them) keeps every level it declares:
    // without the smaller levels distant fences and signs shimmered and the
    // road's normal-mapped sheen broke up into speckles.
    if ((t.cube || !chain) && desc.mips != 1 && (desc.bind & 0x60u) == 0)
        levels = desc.mips == 0 ? full : std::min(full, desc.mips);
    if (g_dev->texture_limit != 0 && !depth && (desc.bind & 0x60u) == 0) {
        while ((std::max(desc.width, desc.height) >> t.skip) > g_dev->texture_limit && levels - t.skip > 1) ++t.skip;
    }
    if (t.skip != 0) {
        TextureDesc smaller = desc;
        smaller.width = std::max(1u, desc.width >> t.skip);
        smaller.height = std::max(1u, desc.height >> t.skip);
        t.tex = new_texture(smaller, format, depth, levels - t.skip);
    } else {
        t.tex = new_texture(desc, format, depth, levels);
    }
    if (desc.samples > 1 && (desc.bind & 0x60u) != 0 && !t.cube && [g_dev->dev supportsTextureSampleCount:desc.samples]) {
        MTLTextureDescriptor* md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:desc.width
                                                                                     height:desc.height mipmapped:NO];
        md.textureType = MTLTextureType2DMultisample;
        md.sampleCount = desc.samples;
        md.storageMode = MTLStorageModePrivate;
        md.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        t.ms = [g_dev->dev newTextureWithDescriptor:md];
        t.samples = desc.samples;
    }
    ++g_dev->stats.textures;
    g_dev->textures[key] = t;
    // D3D11 creates resources zero-filled; Metal leaves private textures
    // undefined, and stale bits there (NaN included) reach the composite.
    if (t.tex.storageMode == MTLStorageModePrivate) {
        end_pass();
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        if (depth) {
            pass.depthAttachment.texture = t.tex;
            pass.depthAttachment.loadAction = MTLLoadActionClear;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.clearDepth = 0;
            if (has_stencil(format)) {
                pass.stencilAttachment.texture = t.tex;
                pass.stencilAttachment.loadAction = MTLLoadActionClear;
                pass.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        } else {
            pass.colorAttachments[0].texture = t.tex;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        }
        [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
        // A cube map's other faces (slice 0 was cleared above).
        for (NSUInteger face = 1; !depth && t.cube && face < 6 * t.tex.arrayLength; ++face) {
            pass.colorAttachments[0].slice = face;
            [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
        }
        if (t.ms != nil) {  // and the multisampled surface
            if (depth) {
                pass.depthAttachment.texture = t.ms;
                if (has_stencil(format)) pass.stencilAttachment.texture = t.ms;
            } else {
                pass.colorAttachments[0].texture = t.ms;
                pass.colorAttachments[0].slice = 0;
            }
            [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
        }
    }
}

void upload_texture(std::uint32_t key, const std::uint8_t* bytes, std::size_t size, std::uint32_t row_pitch) {
    if (!enabled()) return;
    auto it = g_dev->textures.find(key);
    if (it == g_dev->textures.end() || it->second.tex == nil || it->second.depth || bytes == nullptr) return;
    Texture& t = it->second;
    if (t.cube) return upload_texture_sub(key, 0, 0, bytes, size, row_pitch);  // face 0, level 0
    if (t.skip != 0) return;  // level 0 is left out
    flush_clears(t);
    std::vector<std::uint8_t> decoded;
    if (t.bc_decoded && !decode_bc(t.desc.format, t.desc.width, t.desc.height, bytes, size, row_pitch, decoded)) return;
    const bool bc = !t.bc_decoded && is_bc(t.desc.format);
    const std::uint32_t rows = bc ? (t.desc.height + 3) / 4 : t.desc.height;
    if (row_pitch == 0 || static_cast<std::size_t>(row_pitch) * rows > size) return;
    // A texture a pending draw may read gets a new Metal texture for the new bytes.
    if (t.tex.storageMode == MTLStorageModePrivate) {
        id<MTLBuffer> staging = [g_dev->dev newBufferWithBytes:bytes length:size options:MTLResourceStorageModeShared];
        end_pass();
        id<MTLBlitCommandEncoder> blit = blit_encoder("texture upload");
        [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:row_pitch sourceBytesPerImage:row_pitch * rows
                  sourceSize:MTLSizeMake(t.desc.width, t.desc.height, 1) toTexture:t.tex destinationSlice:0
            destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    } else {
        // A draw still recorded or still on the GPU may read the old bytes.
        if (g_dev->cmd != nil || gpu_busy()) {
            id<MTLTexture> old = t.tex;
            t.tex = new_texture(t.desc, t.format, false, static_cast<std::uint32_t>(t.tex.mipmapLevelCount));
            // The smaller levels carry over (only level 0 is replaced below).
            if (old.mipmapLevelCount > 1) {
                end_pass();
                id<MTLBlitCommandEncoder> blit = blit_encoder("mip carry-over");
                for (NSUInteger level = 1; level < old.mipmapLevelCount; ++level)
                    [blit copyFromTexture:old sourceSlice:0 sourceLevel:level toTexture:t.tex destinationSlice:0
                         destinationLevel:level sliceCount:1 levelCount:1];
                [blit endEncoding];
                t.carried = true;
            }
        }
        [t.tex replaceRegion:MTLRegionMake2D(0, 0, t.desc.width, t.desc.height) mipmapLevel:0 withBytes:bytes
                 bytesPerRow:row_pitch];
    }
    ++g_dev->stats.uploads;
}

void upload_texture_sub(std::uint32_t key, std::uint32_t slice, std::uint32_t mip, const std::uint8_t* bytes, std::size_t size,
                        std::uint32_t row_pitch) {
    if (!enabled()) return;
    Texture* t = texture(key);
    if (t == nullptr || t->depth || bytes == nullptr || mip < t->skip || mip - t->skip >= t->tex.mipmapLevelCount) return;
    const NSUInteger slices = t->tex.arrayLength * (t->cube ? 6 : 1);
    if (slice >= slices) return;
    flush_clears(*t);
    const std::uint32_t w = std::max(1u, t->desc.width >> mip), h = std::max(1u, t->desc.height >> mip);
    const std::uint32_t level = mip - t->skip;  // in the Metal texture
    std::vector<std::uint8_t> decoded;
    if (t->bc_decoded && !decode_bc(t->desc.format, w, h, bytes, size, row_pitch, decoded)) return;
    const bool bc = !t->bc_decoded && is_bc(t->desc.format);
    const std::uint32_t rows = bc ? (h + 3) / 4 : h;
    if (row_pitch == 0 || static_cast<std::size_t>(row_pitch) * rows > size) return;
    // Once the GPU is idle any carry-over blit has run, and CPU writes are safe again.
    if (t->carried && g_dev->cmd == nil && !gpu_busy()) t->carried = false;
    if (t->tex.storageMode == MTLStorageModePrivate || t->carried) {
        id<MTLBuffer> staging = [g_dev->dev newBufferWithBytes:bytes length:size options:MTLResourceStorageModeShared];
        end_pass();
        id<MTLBlitCommandEncoder> blit = blit_encoder("texture upload");
        [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:row_pitch sourceBytesPerImage:row_pitch * rows
                  sourceSize:MTLSizeMake(w, h, 1) toTexture:t->tex destinationSlice:slice destinationLevel:level
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    } else {
        [t->tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:slice withBytes:bytes bytesPerRow:row_pitch
                bytesPerImage:static_cast<NSUInteger>(row_pitch) * rows];
    }
    ++g_dev->stats.uploads;
}

void upload_texture_region(std::uint32_t key, std::uint32_t x, std::uint32_t y, std::uint32_t w, std::uint32_t h,
                           const std::uint8_t* bytes, std::size_t size, std::uint32_t row_pitch) {
    if (!enabled()) return;
    Texture* t = texture(key);
    if (t == nullptr || t->depth || bytes == nullptr || w == 0 || h == 0) return;
    if (x + w > t->desc.width || y + h > t->desc.height) return;
    if (t->skip != 0) return;  // level 0 is left out
    flush_clears(*t);
    std::vector<std::uint8_t> decoded;
    if (t->bc_decoded && !decode_bc(t->desc.format, w, h, bytes, size, row_pitch, decoded)) return;
    const bool bc = !t->bc_decoded && is_bc(t->desc.format);
    const std::uint32_t rows = bc ? (h + 3) / 4 : h;
    if (row_pitch == 0 || static_cast<std::size_t>(row_pitch) * rows > size) return;
    // Through a blit, so draws already encoded still read the old texels.
    id<MTLBuffer> staging = [g_dev->dev newBufferWithBytes:bytes length:size options:MTLResourceStorageModeShared];
    end_pass();
    id<MTLBlitCommandEncoder> blit = blit_encoder("texture region upload");
    [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:row_pitch sourceBytesPerImage:row_pitch * rows
              sourceSize:MTLSizeMake(w, h, 1) toTexture:t->tex destinationSlice:0 destinationLevel:0
       destinationOrigin:MTLOriginMake(x, y, 0)];
    [blit endEncoding];
    ++g_dev->stats.uploads;
}

void generate_mips(std::uint32_t key) {
    if (!enabled()) return;
    Texture* t = used(key);
    if (t == nullptr || t->tex.mipmapLevelCount < 2) return;
    end_pass();
    id<MTLBlitCommandEncoder> blit = blit_encoder("generate mips");
    [blit generateMipmapsForTexture:t->tex];
    [blit endEncoding];
}

void upload_buffer(std::uint32_t key, const std::uint8_t* bytes, std::size_t size) {
    if (!enabled() || bytes == nullptr || size == 0) return;
    // Always new storage: draws already encoded keep the bytes they were given.
    Device& d = *g_dev;
    static const bool no_arena = [] {
        const char* v = std::getenv("DCUSA_ARENA");
        return v != nullptr && std::strcmp(v, "0") == 0;
    }();
    // The first bytes a buffer gets (static meshes, index buffers, constants set
    // once) go to the static arena; buffers the game updates again (per-frame
    // constants, dynamic vertices) use the upload arena.
    const bool first = d.buffers.find(key) == d.buffers.end();
    if (no_arena || size > kArenaSize / 8) {
        set_buffer(key, {[d.dev newBufferWithBytes:bytes length:size options:MTLResourceStorageModeShared], 0, size});
    } else if (first) {
        BufferRef r = static_alloc(size);
        std::memcpy(const_cast<void*>(r.contents()), bytes, size);
        set_buffer(key, r);
    } else {
        BufferRef r = arena_alloc(size);
        std::memcpy(const_cast<void*>(r.contents()), bytes, size);
        set_buffer(key, r);
    }
    ++g_dev->stats.uploads;
}

// The bytes stay in the guest's ring; the buffer points there.
void use_guest_bytes(std::uint32_t key, const std::uint8_t* bytes, std::size_t size) {
    if (!enabled() || bytes == nullptr || size == 0) return;
    Device& d = *g_dev;
    if (d.ring == nil || bytes < d.ring_base || bytes + size > d.ring_base + d.ring_bytes) return upload_buffer(key, bytes, size);
    set_buffer(key, {d.ring, static_cast<NSUInteger>(bytes - d.ring_base), size});
    ++d.stats.uploads;
}

void create_sampler(std::uint32_t key, const SamplerDesc& desc) {
    if (!enabled()) return;
    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    // D3D11_FILTER: bit 0 mip linear, bit 2 mag linear, bit 4 min linear,
    // 0x55 anisotropic, 0x80 comparison.
    const std::uint32_t f = desc.filter & 0x7Fu;
    sd.mipFilter = (f & 0x1u) ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    sd.magFilter = (f & 0x4u) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.minFilter = (f & 0x10u) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    // DCUSA_MAX_ANISO=<n>: anisotropic filtering capped at n taps (a test: 2 or 4
    // made no difference on an iPhone, even for the catch fence seen edge-on).
    static const std::uint32_t aniso_cap = [] {
        const char* v = std::getenv("DCUSA_MAX_ANISO");
        return static_cast<std::uint32_t>(v != nullptr ? std::max(1, std::atoi(v)) : 16);
    }();
    if ((f & 0x40u) != 0) sd.maxAnisotropy = std::max<std::uint32_t>(1, std::min<std::uint32_t>(aniso_cap, desc.max_aniso));
    sd.sAddressMode = address(desc.address[0]);
    sd.tAddressMode = address(desc.address[1]);
    sd.rAddressMode = address(desc.address[2]);
    sd.lodMinClamp = std::max(0.0f, desc.min_lod);
    sd.lodMaxClamp = desc.max_lod;
    if ((desc.filter & 0x80u) != 0) sd.compareFunction = compare(desc.compare);
    const bool white = desc.border[0] > 0.5f && desc.border[3] > 0.5f;
    sd.borderColor = white ? MTLSamplerBorderColorOpaqueWhite
                           : desc.border[3] > 0.5f ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorTransparentBlack;
    g_dev->samplers[key] = [g_dev->dev newSamplerStateWithDescriptor:sd];
}

void destroy(std::uint32_t key) {
    if (!enabled()) return;
    g_dev->textures.erase(key);
    set_buffer(key, {});
    g_dev->samplers.erase(key);
}

void clear_target(std::uint32_t key, std::uint32_t mip, std::uint32_t slice, const float rgba[4]) {
    if (!enabled()) return;
    Texture* t = texture(key);
    if (g_trace) std::fprintf(stderr, "clear %06x %g %g %g %g\n", key, rgba[0], rgba[1], rgba[2], rgba[3]);
    if (t == nullptr || t->depth) return;
    if (attached(key)) end_pass();  // draws already encoded on it come first
    const std::uint32_t level = std::min<std::uint32_t>(mip, static_cast<std::uint32_t>(t->tex.mipmapLevelCount) - 1);
    if (t->cube && slice != 0) {
        // A face other than the first is cleared at once (deferred clears track slice 0 only).
        flush_clears(*t);
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = t->tex;
        pass.colorAttachments[0].level = level;
        pass.colorAttachments[0].slice = std::min<NSUInteger>(slice, 6 * t->tex.arrayLength - 1);
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(rgba[0], rgba[1], rgba[2], rgba[3]);
        profile_pass(pass, target_label("clear", t, mip));
        [[command_buffer() renderCommandEncoderWithDescriptor:pass] endEncoding];
        ++g_dev->stats.clears;
        return;
    }
    if (level >= 16) return;
    t->clear_mips |= 1u << level;
    std::memcpy(t->clear_rgba[level], rgba, sizeof t->clear_rgba[level]);
    ++g_dev->stats.clears;
}

unsigned shadow_every();
bool shadow_phase_skips();

void clear_depth(std::uint32_t key, float depth, std::uint8_t stencil, std::uint32_t flags) {
    if (!enabled()) return;
    Texture* t = texture(key);
    if (t == nullptr || !t->depth) return;
    // Every n-th frame: the skipped frames keep the last shadows. Off (0): the
    // maps are still cleared each frame, so they hold no shadows.
    if (t->shadow && shadow_every() > 1 && shadow_phase_skips()) return;
    if (attached(key)) end_pass();
    ++t->written;
    if (flags & 1u) t->clear_depth = depth;
    if (flags & 2u) t->clear_stencil = stencil;
    t->clear_ds |= flags & 3u;
    ++g_dev->stats.clears;
}

// DCUSA_SKIP_PS=<key>[,<key>...]: draws with these pixel shaders (hex keys, as
// DCUSA_METAL_TRACE prints them) are left out; DCUSA_SKIP_SRV=<texture>[,...]
// leaves out draws whose first pixel shader texture is one of these. Used to
// take the title screen without its text.
std::vector<std::uint64_t> hex_list(const char* name) {
        std::vector<std::uint64_t> out;
        if (const char* v = std::getenv(name)) {
            std::string list(v);
            for (std::size_t at = 0; at < list.size();) {
                const std::size_t comma = list.find(',', at);
                out.push_back(std::strtoull(list.substr(at, comma - at).c_str(), nullptr, 16));
                if (comma == std::string::npos) break;
                at = comma + 1;
            }
        }
        return out;
}

// DCUSA_SKIP_PS_RT=<ps key>@<target>: only the draws with that pixel shader
// into that render target (the title's text quads go into the backbuffer)
// whose texture is narrower than DCUSA_SKIP_WIDTH (default 1024: the text
// images, not the title art).
// DCUSA_SKIP_SIZES=<w>x<h>[,...] skips these sizes as well, whatever the width.
bool small_source(const DrawState& s) {
    static const std::uint32_t limit = std::getenv("DCUSA_SKIP_WIDTH") ? std::atoi(std::getenv("DCUSA_SKIP_WIDTH")) : 1024;
    static const std::vector<std::pair<std::uint32_t, std::uint32_t>> sizes = [] {
        std::vector<std::pair<std::uint32_t, std::uint32_t>> out;
        if (const char* v = std::getenv("DCUSA_SKIP_SIZES")) {
            unsigned w = 0, h = 0;
            for (const char* p = v; p != nullptr && std::sscanf(p, "%ux%u", &w, &h) == 2;) {
                out.emplace_back(w, h);
                p = std::strchr(p, ',');
                if (p != nullptr) ++p;
            }
        }
        return out;
    }();
    auto it = g_dev->textures.find(s.ps_srv[0]);
    if (it == g_dev->textures.end()) return true;
    const std::uint32_t w = it->second.desc.width, h = it->second.desc.height;
    if (std::getenv("DCUSA_SKIP_TRACE")) std::fprintf(stderr, "overlay quad %06x %ux%u\n", s.ps_srv[0], w, h);
    return w < limit || std::find(sizes.begin(), sizes.end(), std::make_pair(w, h)) != sizes.end();
}

// The glow chain (the bloom / glare passes' small downsample and blur draws).
// DCUSA_GLOW_EVERY=<n>: drawn on every n-th frame that has them (default 1;
// 0 off, the targets cleared). On an iPhone every other frame showed stale,
// broken glow in between, so it is not the default there; in between its targets keep the last frame's glow, which the
// composite reads one frame late. The game does not clear these targets.
bool glow_skipped(std::uint64_t ps) {
    if (ps != 0x4ae3dda931a688a0ull && ps != 0xbe32070ae50eb03bull && ps != 0x49ba19fcf203dc15ull) return false;
    static const unsigned every = [] {
        const char* e = std::getenv("DCUSA_GLOW_EVERY");
        const int n = e != nullptr ? std::atoi(e) : 1;
        return static_cast<unsigned>(n < 0 ? 1 : n);
    }();
    if (every == 1) return false;
    if (every == 0) return true;  // off: the targets are cleared instead (skipped_draw)
    static std::uint64_t frame = ~0ull;
    static unsigned phase = 0;
    if (g_dev->stats.frames != frame) {  // the first glow draw of a frame
        frame = g_dev->stats.frames;
        phase = (phase + 1) % every;
    }
    return phase != 0;
}

// The dynamic shadow maps (the cascades: depth textures of at most 1024
// drawn into with no colour target). DCUSA_SHADOW_EVERY=<n>: drawn on every
// n-th frame that draws them (default 1; 0 off, the maps only cleared). On
// an iPhone every other frame flickered with stale shadows, so it is not the
// default there. In between, their clear
// and draws are left out, so they keep the last frame's shadows. The static
// shadow maps (2048 and up, baked now and then) are never left out.
unsigned shadow_every() {
    static const unsigned every = [] {
        const char* e = std::getenv("DCUSA_SHADOW_EVERY");
        const int n = e != nullptr ? std::atoi(e) : 1;
        return static_cast<unsigned>(n < 0 ? 1 : n);
    }();
    return every;
}

bool shadow_phase_skips() {
    if (shadow_every() == 0) return true;
    static std::uint64_t frame = ~0ull;
    static unsigned phase = 0;
    if (g_dev->stats.frames != frame) {  // the first shadow work of a frame
        frame = g_dev->stats.frames;
        phase = (phase + 1) % shadow_every();
    }
    return phase != 0;
}

// DCUSA_SHADOW_DROP=<k>: the k-th dynamic shadow map drawn each frame (1-based,
// in the order the game first draws into them) gets no draws, only its clear,
// so it holds no shadows (a test for which map is which; 0: none).
// A list is allowed ("3,4"); the result is a bit mask of ranks.
unsigned shadow_drop() {
    static const unsigned mask = [] {
        unsigned m = 0;
        if (const char* v = std::getenv("DCUSA_SHADOW_DROP"))
            for (const char* p = v; *p;) {
                const int k = std::atoi(p);
                if (k >= 1 && k <= 8) m |= 1u << (k - 1);
                while (*p && *p != ',') ++p;
                if (*p == ',') ++p;
            }
        return m;
    }();
    return mask;
}

bool shadow_dropped(const DrawState& s) {
    if (shadow_drop() == 0 || s.rtv[0] != 0 || s.dsv == 0) return false;
    auto it = g_dev->textures.find(s.dsv);
    if (it == g_dev->textures.end()) return false;
    const Texture& t = it->second;
    if (!t.depth || t.desc.width != t.desc.height || t.desc.width > 1024) return false;
    static std::uint64_t frame = ~0ull;
    static std::uint32_t seen[8];
    static unsigned n = 0;
    if (g_dev->stats.frames != frame) {
        frame = g_dev->stats.frames;
        n = 0;
    }
    unsigned rank = 0;
    for (unsigned i = 0; i < n; ++i)
        if (seen[i] == s.dsv) rank = i + 1;
    if (rank == 0 && n < 8) {
        seen[n++] = s.dsv;
        rank = n;
    }
    return rank != 0 && (shadow_drop() & (1u << (rank - 1))) != 0;
}

bool shadow_skipped(const DrawState& s) {
    if (shadow_dropped(s)) return true;
    if (shadow_every() == 1 || s.rtv[0] != 0 || s.dsv == 0) return false;
    auto it = g_dev->textures.find(s.dsv);
    if (it == g_dev->textures.end()) return false;
    Texture& t = it->second;
    if (!t.shadow) {
        if (!t.depth || t.desc.width != t.desc.height || t.desc.width > 1024) return false;
        t.shadow = true;
    }
    return shadow_phase_skips();
}

void clear_target(std::uint32_t key, std::uint32_t mip, std::uint32_t slice, const float rgba[4]);

bool skipped_draw(const DrawState& s) {
    if (glow_skipped(s.ps)) {
        // Off (DCUSA_GLOW_EVERY=0): a glow target holds no glow rather than an old one.
        static const bool off = [] { const char* e = std::getenv("DCUSA_GLOW_EVERY"); return e != nullptr && std::atoi(e) == 0; }();
        if (off && s.rtv[0] != 0) {
            const float zero[4] = {0, 0, 0, 0};
            clear_target(s.rtv[0], s.rtv_mip[0], s.rtv_slice[0], zero);
        }
        return true;
    }
    if (shadow_skipped(s)) return true;
    static const std::vector<std::uint64_t> ps = hex_list("DCUSA_SKIP_PS"), srv = hex_list("DCUSA_SKIP_SRV");
    static const std::pair<std::uint64_t, std::uint32_t> ps_rt = [] {
        std::pair<std::uint64_t, std::uint32_t> out{0, 0};
        if (const char* v = std::getenv("DCUSA_SKIP_PS_RT")) {
            const char* at = std::strchr(v, '@');
            out.first = std::strtoull(v, nullptr, 16);
            if (at != nullptr) out.second = static_cast<std::uint32_t>(std::strtoul(at + 1, nullptr, 16));
        }
        return out;
    }();
    // DCUSA_SKIP_ODD=1: the DCUSA_SKIP_PS draws are left out of odd frames only,
    // so consecutive frames show what they draw.
    static const bool odd_only = std::getenv("DCUSA_SKIP_ODD") != nullptr;
    if (odd_only && (g_ms_frame & 1) == 0) return false;
    return (!ps.empty() && std::find(ps.begin(), ps.end(), s.ps) != ps.end()) ||
           (!srv.empty() && std::find(srv.begin(), srv.end(), s.ps_srv[0]) != srv.end()) ||
           (ps_rt.first != 0 && s.ps == ps_rt.first && s.rtv[0] == ps_rt.second && small_source(s));
}

// The native glow (DCUSA_GLOW=native, the iOS default): the game's glow
// chain downsamples the bright-pass image (960x540) into 64, 128 and 512 px
// targets (shader 4ae3dda9) and blurs each with two Gaussian passes
// (be32070a, 49ba19fc): nine passes, costly on a phone's GPU. Natively, the
// bright-pass image is copied once a frame into a mipmapped texture, and each
// downsample draw becomes one pass of a 5x5 Gaussian at that target's blur
// width (the game's tables, two-sided sigma in target texels), read from the
// mip level that fits; the blur draws are left out. Same targets, so the
// game's composite is unchanged.
constexpr const char* kGlowSource = R"(
#include <metal_stdlib>
using namespace metal;
struct Out { float4 pos [[position]]; float2 uv; };
vertex Out glow_vs(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    Out o;
    o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = uv;
    return o;
}
struct GlowParams { float2 sigma; float2 adjust; float scatter; float lod; };
fragment float4 glow_fs(Out in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],
                        constant GlowParams& p [[buffer(0)]]) {
    const float2 uv = in.uv * p.adjust;
    float3 acc = float3(0.0);
    float ws = 0.0;
    for (int j = -2; j <= 2; ++j)
        for (int i = -2; i <= 2; ++i) {
            const float2 q = uv + float2(i, j) * p.sigma;
            if (any(q < 0.0) || any(q > 1.0)) continue;  // as the game's blur: outside counts nothing
            const float w = exp(-0.5 * float(i * i + j * j));
            acc += t.sample(s, q, level(p.lod)).rgb * w;
            ws += w;
        }
    return float4(max(acc / max(ws, 1e-6) * p.scatter, 0.0), 1.0);
}
)";

struct GlowState {
    id<MTLRenderPipelineState> pipeline[4] = {};  // by colour format slot
    MTLPixelFormat formats[4] = {};
    id<MTLSamplerState> sampler = nil;
    id<MTLTexture> mips = nil;
    std::uint64_t mips_frame = ~0ull;
    bool failed = false;
} g_glow;

bool native_glow_on() {
    static const bool on = [] {
        const char* e = std::getenv("DCUSA_GLOW");
        if (e != nullptr) return std::strcmp(e, "native") == 0;
        return TARGET_OS_IPHONE != 0;
    }();
    return on;
}

bool is_glow_blur(std::uint64_t ps) { return ps == 0xbe32070ae50eb03bull || ps == 0x49ba19fcf203dc15ull; }

id<MTLRenderPipelineState> glow_pipeline(MTLPixelFormat format) {
    for (int i = 0; i < 4; ++i)
        if (g_glow.pipeline[i] != nil && g_glow.formats[i] == format) return g_glow.pipeline[i];
    Device& d = *g_dev;
    NSError* error = nil;
    id<MTLLibrary> lib = [d.dev newLibraryWithSource:@(kGlowSource) options:nil error:&error];
    if (lib == nil) {
        problem(std::string("glow shader: ") + (error ? error.localizedDescription.UTF8String : "?"));
        g_glow.failed = true;
        return nil;
    }
    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"glow_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"glow_fs"];
    pd.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> state = [d.dev newRenderPipelineStateWithDescriptor:pd error:&error];
    if (state == nil) {
        problem(std::string("glow pipeline: ") + (error ? error.localizedDescription.UTF8String : "?"));
        g_glow.failed = true;
        return nil;
    }
    for (int i = 0; i < 4; ++i)
        if (g_glow.pipeline[i] == nil) {
            g_glow.pipeline[i] = state;
            g_glow.formats[i] = format;
            break;
        }
    if (g_glow.sampler == nil) {
        MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        g_glow.sampler = [d.dev newSamplerStateWithDescriptor:sd];
    }
    return state;
}

// One of the game's glow downsample draws, done natively. False: leave it to the game.
bool native_glow_draw(const DrawState& s) {
    Device& d = *g_dev;
    Texture* src = texture(s.ps_srv[0]);
    Texture* dst = texture(s.rtv[0]);
    if (src == nullptr || dst == nullptr || src->tex == nil || dst->tex == nil || dst->ms != nil || g_glow.failed) return false;
    id<MTLRenderPipelineState> state = glow_pipeline(dst->tex.pixelFormat);
    if (state == nil) return false;
    // The game's ScatterRate and AdjustUV (its constant buffer: float, pad, float2).
    float scatter = 0.05f, adjust[2] = {1, 1};
    if (auto b = d.buffers.find(s.ps_cb[0]); b != d.buffers.end() && b->second.buf.storageMode == MTLStorageModeShared &&
                                                   b->second.len >= 16) {
        const float* f = reinterpret_cast<const float*>(static_cast<const std::uint8_t*>(b->second.buf.contents) + b->second.off);
        scatter = f[0];
        adjust[0] = f[2];
        adjust[1] = f[3];
    }
    // The bright-pass image with mips, once a frame.
    const NSUInteger sw = src->tex.width, sh = src->tex.height;
    if (g_glow.mips == nil || g_glow.mips.width != sw || g_glow.mips.height != sh || g_glow.mips.pixelFormat != src->tex.pixelFormat) {
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src->tex.pixelFormat width:sw
                                                                                     height:sh mipmapped:YES];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        g_glow.mips = [d.dev newTextureWithDescriptor:td];
        g_glow.mips_frame = ~0ull;
    }
    if (g_glow.mips_frame != d.stats.frames) {
        g_glow.mips_frame = d.stats.frames;
        flush_clears(*src);
        end_pass();
        id<MTLBlitCommandEncoder> blit = blit_encoder("glow mips");
        [blit copyFromTexture:src->tex sourceSlice:0 sourceLevel:0 toTexture:g_glow.mips destinationSlice:0 destinationLevel:0
                   sliceCount:1 levelCount:1];
        [blit generateMipmapsForTexture:g_glow.mips];
        [blit endEncoding];
    }
    // This target's blur width (the game's tables), in uv.
    const float size = static_cast<float>(dst->desc.width);
    float sx = 1.69f, sy = 2.87f;  // 512
    if (dst->desc.width <= 64) sx = 9.0f, sy = 16.0f;
    else if (dst->desc.width <= 128) sx = 2.81f, sy = 5.0f;
    struct { float sigma[2]; float adjust[2]; float scatter; float lod; } p;
    p.sigma[0] = sx / size;
    p.sigma[1] = sy / size;
    p.adjust[0] = adjust[0];
    p.adjust[1] = adjust[1];
    p.scatter = scatter;
    // Taps one sigma apart: read the level whose texels are about that wide.
    const float tap_texels = std::max(p.sigma[0] * sw, p.sigma[1] * sh);
    p.lod = std::max(0.0f, std::log2(std::max(1.0f, tap_texels)));
    const std::uint8_t zero[kTargets] = {};
    std::uint32_t rtv[kTargets] = {};
    rtv[0] = s.rtv[0];
    std::uint8_t mip[kTargets] = {};
    mip[0] = s.rtv_mip[0];
    if (!begin_pass(rtv, mip, zero, 0)) return false;
    id<MTLRenderCommandEncoder> e = d.enc;
    [e setRenderPipelineState:state];
    [e setViewport:MTLViewport{0, 0, double(std::max(1u, dst->desc.width >> mip[0])), double(std::max(1u, dst->desc.height >> mip[0])), 0, 1}];
    [e setScissorRect:MTLScissorRect{0, 0, std::max(1u, dst->desc.width >> mip[0]), std::max(1u, dst->desc.height >> mip[0])}];
    [e setCullMode:MTLCullModeNone];
    [e setFragmentTexture:g_glow.mips atIndex:0];
    [e setFragmentSamplerState:g_glow.sampler atIndex:0];
    [e setFragmentBytes:&p length:sizeof p atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    d.bound = Device::Bound{};  // the next draw binds everything again
    ++dst->written;
    ++d.stats.draws;
    return true;
}

// Lower-detail meshes (DCUSA_LOD): draws with the listed pixel shaders (on
// iOS the stadium's: its 870,000 indices a frame were about 3 ms of an
// iPhone's GPU) are drawn from index buffers simplified with meshoptimizer.
// Each draw's mesh (its index range and the positions it reaches) is copied
// once and simplified on a background queue; until that is done the draw
// uses the game's indices. Chunk borders are locked so neighbours meet.
struct Lod {
    std::atomic<int> state{0};  // 0 being made, 1 ready, 2 not worth it
    id<MTLBuffer> buf = nil;
    std::uint32_t count = 0;
};

const std::vector<std::uint64_t>& lod_keys() {
    static const std::vector<std::uint64_t> keys = [] {
        const char* on = std::getenv("DCUSA_LOD");
        if (on != nullptr && std::strcmp(on, "0") == 0) return std::vector<std::uint64_t>{};
        if (std::getenv("DCUSA_LOD_PS") != nullptr) return env_keys("DCUSA_LOD_PS");
        if (TARGET_OS_IPHONE == 0 && on == nullptr) return std::vector<std::uint64_t>{};
        return std::vector<std::uint64_t>{0xec84dad4c1c9bee8ull, 0xe3853f2da9440e08ull, 0xe4869609cfda9c01ull};
    }();
    return keys;
}

// The simplified indices for this draw, or nullptr (not ready, not a lod draw).
const Lod* lod_for(const DrawState& s, const BufferRef& ib, NSUInteger ib_at, std::uint32_t count, std::int32_t base) {
    const auto& keys = lod_keys();
    if (keys.empty() || s.topology != 4 || count < 600 || std::find(keys.begin(), keys.end(), s.ps) == keys.end())
        return nullptr;
    if (s.layout == nullptr) return nullptr;
    const VertexElement* pos = nullptr;
    for (const VertexElement& e : *s.layout)
        if (e.index == 0 && upper(e.semantic) == "POSITION") pos = &e;
    if (pos == nullptr || pos->format != 6 || pos->slot >= kStreams) return nullptr;  // R32G32B32_FLOAT
    auto vb = g_dev->buffers.find(s.vb[pos->slot]);
    if (vb == g_dev->buffers.end()) return nullptr;
    const std::uint32_t stride = s.stride[pos->slot];
    const NSUInteger vb_at = vb->second.off + s.voff[pos->slot] + pos->offset;
    const bool wide = s.ib_format == 42;
    struct Key {
        const void* ib;
        NSUInteger ib_at;
        const void* vb;
        NSUInteger vb_at;
        std::uint32_t count, stride;
        std::int32_t base;
        bool operator==(const Key& o) const { return std::memcmp(this, &o, sizeof *this) == 0; }
    };
    struct Hash {
        std::size_t operator()(const Key& k) const {
            std::size_t h = 1469598103934665603ull;
            const auto* b = reinterpret_cast<const unsigned char*>(&k);
            for (std::size_t i = 0; i < sizeof k; ++i) h = (h ^ b[i]) * 1099511628211ull;
            return h;
        }
    };
    static std::unordered_map<Key, std::shared_ptr<Lod>, Hash> lods;
    Key k{};
    k.ib = (__bridge const void*)ib.buf;
    k.ib_at = ib.off + ib_at;
    k.vb = (__bridge const void*)vb->second.buf;
    k.vb_at = vb_at;
    k.count = count;
    k.stride = stride;
    k.base = base;
    auto [it, fresh] = lods.try_emplace(k);
    if (!fresh) return it->second->state.load(std::memory_order_acquire) == 1 ? it->second.get() : nullptr;
    auto lod = std::make_shared<Lod>();
    it->second = lod;
    // Copy the mesh now (the arenas move on), simplify it elsewhere.
    std::vector<std::uint32_t> idx(count);
    const std::uint8_t* ib_bytes = static_cast<const std::uint8_t*>(ib.buf.contents) + ib.off + ib_at;
    std::uint32_t top = 0;
    for (std::uint32_t i = 0; i < count; ++i) {
        idx[i] = wide ? reinterpret_cast<const std::uint32_t*>(ib_bytes)[i] : reinterpret_cast<const std::uint16_t*>(ib_bytes)[i];
        top = std::max(top, idx[i]);
    }
    const std::int64_t first = static_cast<std::int64_t>(base);
    const std::uint8_t* vb_bytes = static_cast<const std::uint8_t*>(vb->second.buf.contents);
    const NSUInteger vb_len = vb->second.buf.length;
    if (first < 0 || vb_at + (static_cast<NSUInteger>(first) + top) * stride + 12 > vb_len) {
        lod->state = 2;
        return nullptr;
    }
    std::vector<float> xyz(3 * (static_cast<std::size_t>(top) + 1));
    for (std::uint32_t v = 0; v <= top; ++v)
        std::memcpy(&xyz[3 * v], vb_bytes + vb_at + (static_cast<NSUInteger>(first) + v) * stride, 12);
    static const float ratio = std::getenv("DCUSA_LOD_RATIO") ? std::atof(std::getenv("DCUSA_LOD_RATIO")) : 0.5f;
    static const float error = std::getenv("DCUSA_LOD_ERROR") ? std::atof(std::getenv("DCUSA_LOD_ERROR")) : 0.01f;
    static const bool log = std::getenv("DCUSA_LOD_LOG") != nullptr;
    id<MTLDevice> dev = g_dev->dev;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::vector<std::uint32_t> out(idx.size());
        float got = 0;
        const std::size_t target = static_cast<std::size_t>(idx.size() * ratio) / 3 * 3;
        const std::size_t n = meshopt_simplify(out.data(), idx.data(), idx.size(), xyz.data(), xyz.size() / 3, 12, target,
                                               error, meshopt_SimplifyLockBorder, &got);
        if (log)
            std::fprintf(stderr, "lod: %zu -> %zu indices, %zu vertices, error %.4f\n", idx.size(), n, xyz.size() / 3, got);
        if (n == 0 || n > idx.size() * 9 / 10) {
            lod->state.store(2, std::memory_order_release);
            return;
        }
        lod->buf = [dev newBufferWithBytes:out.data() length:n * 4 options:MTLResourceStorageModeShared];
        lod->count = static_cast<std::uint32_t>(n);
        lod->state.store(1, std::memory_order_release);
    });
    return nullptr;
}

void draw_indexed(const DrawState& s, std::uint32_t count, std::uint32_t start, std::int32_t base) {
    if (native_glow_on() && enabled()) {
        if (is_glow_blur(s.ps)) return;  // the native glow did the blur
        if (s.ps == 0x4ae3dda931a688a0ull && native_glow_draw(s)) return;
    }
    if (!enabled() || count == 0 || skipped_draw(s)) return;
    MTLPrimitiveType prim;
    id<MTLRenderCommandEncoder> e = prepare(s, &prim);
    auto ib = g_dev->buffers.find(s.ib);
    if (e == nil || ib == g_dev->buffers.end()) {
        trace_draw(s, "indexed", count, e == nil ? "skipped" : "no index buffer");
        ++g_dev->stats.skipped;
        if (e != nil) problem("indexed draw without an index buffer");
        return;
    }
    const bool wide = s.ib_format == 42;
    const NSUInteger size = wide ? 4 : 2;
    const NSUInteger offset = s.ib_off + static_cast<NSUInteger>(start) * size;
    if (offset + count * size > ib->second.len) {
        ++g_dev->stats.skipped;
        problem("index range outside the index buffer");
        return;
    }
    // DCUSA_HALF_PS=<keys>: those draws keep the first half of their triangles
    // (a test: how much of their GPU time is geometry).
    static const std::vector<std::uint64_t> half_keys = env_keys("DCUSA_HALF_PS");
    if (!half_keys.empty() && std::find(half_keys.begin(), half_keys.end(), s.ps) != half_keys.end())
        count = std::max<std::uint32_t>(3, count / 6 * 3);
    if (const Lod* lod = lod_for(s, ib->second, offset, count, base)) {
        trace_draw(s, "indexed lod", lod->count, "drawn");
        [e drawIndexedPrimitives:prim indexCount:lod->count indexType:MTLIndexTypeUInt32 indexBuffer:lod->buf
                 indexBufferOffset:0 instanceCount:1 baseVertex:base baseInstance:0];
        ++g_dev->stats.draws;
        profile_draw(s.ps);
        return;
    }
    trace_draw(s, "indexed", count, "drawn");
    [e drawIndexedPrimitives:prim indexCount:count indexType:wide ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                 indexBuffer:ib->second.buf indexBufferOffset:ib->second.off + offset instanceCount:1 baseVertex:base baseInstance:0];
    ++g_dev->stats.draws;
    profile_draw(s.ps);
}

void draw(const DrawState& s, std::uint32_t count, std::uint32_t start) {
    if (!enabled() || count == 0 || skipped_draw(s)) return;
    MTLPrimitiveType prim;
    id<MTLRenderCommandEncoder> e = prepare(s, &prim);
    if (e == nil) {
        ++g_dev->stats.skipped;
        return;
    }
    trace_draw(s, "plain", count, "drawn");
    [e drawPrimitives:prim vertexStart:start vertexCount:count];
    ++g_dev->stats.draws;
    profile_draw(s.ps);
}

namespace {

CAMetalLayer* g_layer = nil;
id<MTLRenderPipelineState> g_show_pipeline = nil;
id<MTLSamplerState> g_show_sampler = nil;
// The overlay (set_overlay): a texture drawn over the shown frame, lower left,
// blended (premultiplied alpha).
id<MTLRenderPipelineState> g_overlay_pipeline = nil;
std::atomic<std::uint32_t> g_overlay_key{0};

// A full-screen triangle that samples the frame; the viewport does the scaling.
constexpr const char* kShowSource = R"(
#include <metal_stdlib>
using namespace metal;
struct Out { float4 pos [[position]]; float2 uv; };
vertex Out show_vs(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    Out o;
    o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = uv;
    return o;
}
fragment float4 show_fs(Out in [[stage_in]], texture2d<float> frame [[texture(0)]], sampler s [[sampler(0)]]) {
    return float4(frame.sample(s, in.uv).rgb, 1.0);
}
)";

bool make_show_pipeline() {
    if (g_show_pipeline != nil) return true;
    Device& d = *g_dev;
    NSError* error = nil;
    id<MTLLibrary> lib = [d.dev newLibraryWithSource:@(kShowSource) options:nil error:&error];
    if (lib == nil) {
        problem(std::string("show shader: ") + (error ? error.localizedDescription.UTF8String : "?"));
        return false;
    }
    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"show_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"show_fs"];
    pd.colorAttachments[0].pixelFormat = g_layer.pixelFormat;
    g_show_pipeline = [d.dev newRenderPipelineStateWithDescriptor:pd error:&error];
    if (g_show_pipeline == nil) {
        problem(std::string("show pipeline: ") + (error ? error.localizedDescription.UTF8String : "?"));
        return false;
    }
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    g_overlay_pipeline = [d.dev newRenderPipelineStateWithDescriptor:pd error:&error];
    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    g_show_sampler = [d.dev newSamplerStateWithDescriptor:sd];
    return true;
}

// FXAA (Lottes' FXAA 3.11 quality algorithm, written for Metal): finds edges
// by luma contrast, walks along each edge to its ends, and blends across it.
constexpr const char* kFxaaSource = R"(
#include <metal_stdlib>
using namespace metal;
struct Out { float4 pos [[position]]; float2 uv; };
vertex Out fxaa_vs(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    Out o;
    o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = uv;
    return o;
}
static float luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }
static float L(texture2d<float> t, sampler s, float2 uv) { return luma(t.sample(s, uv, level(0)).rgb); }
fragment float4 fxaa_fs(Out in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
    const float2 rcp = 1.0 / float2(t.get_width(), t.get_height());
    const float2 uv = in.uv;
    const float4 rgbaM = t.sample(s, uv, level(0));
    const float lM = luma(rgbaM.rgb);
    const float lN = L(t, s, uv + float2(0, -rcp.y)), lS = L(t, s, uv + float2(0, rcp.y));
    const float lE = L(t, s, uv + float2(rcp.x, 0)), lW = L(t, s, uv + float2(-rcp.x, 0));
    const float lMax = max(lM, max(max(lN, lS), max(lE, lW)));
    const float lMin = min(lM, min(min(lN, lS), min(lE, lW)));
    const float range = lMax - lMin;
    if (range < max(0.0312, lMax * 0.125)) return rgbaM;
    const float lNW = L(t, s, uv + float2(-rcp.x, -rcp.y)), lNE = L(t, s, uv + float2(rcp.x, -rcp.y));
    const float lSW = L(t, s, uv + float2(-rcp.x, rcp.y)), lSE = L(t, s, uv + float2(rcp.x, rcp.y));
    // Sub-pixel aliasing: how far the centre is from its neighbourhood.
    const float avg = (2.0 * (lN + lS + lE + lW) + lNW + lNE + lSW + lSE) / 12.0;
    const float sub = smoothstep(0.0, 1.0, saturate(abs(avg - lM) / range));
    const float subOffset = sub * sub * 0.75;
    const float edgeH = abs(-2.0 * lW + lNW + lSW) + 2.0 * abs(-2.0 * lM + lN + lS) + abs(-2.0 * lE + lNE + lSE);
    const float edgeV = abs(-2.0 * lN + lNW + lNE) + 2.0 * abs(-2.0 * lM + lW + lE) + abs(-2.0 * lS + lSW + lSE);
    const bool horz = edgeH >= edgeV;
    const float l1 = horz ? lN : lW, l2 = horz ? lS : lE;
    const float g1 = l1 - lM, g2 = l2 - lM;
    const bool steep1 = abs(g1) >= abs(g2);
    const float gradScaled = 0.25 * max(abs(g1), abs(g2));
    float stepLen = horz ? rcp.y : rcp.x;
    float lLocal;
    if (steep1) { stepLen = -stepLen; lLocal = 0.5 * (l1 + lM); } else { lLocal = 0.5 * (l2 + lM); }
    float2 cur = uv;
    if (horz) cur.y += stepLen * 0.5; else cur.x += stepLen * 0.5;
    const float2 off = horz ? float2(rcp.x, 0) : float2(0, rcp.y);
    float2 uv1 = cur - off, uv2 = cur + off;
    float e1 = L(t, s, uv1) - lLocal, e2 = L(t, s, uv2) - lLocal;
    bool r1 = abs(e1) >= gradScaled, r2 = abs(e2) >= gradScaled;
    const float steps[10] = {1.0, 1.0, 1.0, 1.5, 2.0, 2.0, 2.0, 2.0, 4.0, 8.0};
    for (int i = 0; i < 10 && !(r1 && r2); ++i) {
        if (!r1) { uv1 -= off * steps[i]; e1 = L(t, s, uv1) - lLocal; r1 = abs(e1) >= gradScaled; }
        if (!r2) { uv2 += off * steps[i]; e2 = L(t, s, uv2) - lLocal; r2 = abs(e2) >= gradScaled; }
    }
    const float d1 = horz ? uv.x - uv1.x : uv.y - uv1.y;
    const float d2 = horz ? uv2.x - uv.x : uv2.y - uv.y;
    const bool dir1 = d1 < d2;
    const float pixelOffset = -min(d1, d2) / (d1 + d2) + 0.5;
    const bool centreSmaller = lM < lLocal;
    const bool correct = ((dir1 ? e1 : e2) < 0.0) != centreSmaller;
    const float finalOffset = max(correct ? pixelOffset : 0.0, subOffset);
    float2 fuv = uv;
    if (horz) fuv.y += finalOffset * stepLen; else fuv.x += finalOffset * stepLen;
    return float4(t.sample(s, fuv, level(0)).rgb, rgbaM.a);
}
)";

struct Fxaa {
    id<MTLRenderPipelineState> state = nil;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    id<MTLSamplerState> sampler = nil;
    id<MTLTexture> scratch = nil;
    bool failed = false;
} g_fxaa;

// FXAA: DCUSA_AA=1 on, 0 off, split on the right half; unset, on only when
// MSAA (DCUSA_MSAA, 4x by default) is off.
bool aa_enabled() {
    static const bool on = [] {
        if (const char* v = std::getenv("DCUSA_AA")) return std::strcmp(v, "0") != 0;
        const char* m = std::getenv("DCUSA_MSAA");
        return m != nullptr && std::atoi(m) == 0;
    }();
    return on;
}

}  // namespace

void antialias(std::uint32_t key) {
    if (!enabled() || !aa_enabled() || g_fxaa.failed) return;
    Texture* t = used(key);
    if (t == nullptr || t->tex == nil || t->depth || t->cube) return;
    Device& d = *g_dev;
    if (g_fxaa.state == nil || g_fxaa.format != t->format) {
        NSError* error = nil;
        id<MTLLibrary> lib = [d.dev newLibraryWithSource:@(kFxaaSource) options:nil error:&error];
        MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"fxaa_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fxaa_fs"];
        pd.colorAttachments[0].pixelFormat = t->format;
        g_fxaa.state = lib ? [d.dev newRenderPipelineStateWithDescriptor:pd error:&error] : nil;
        if (g_fxaa.state == nil) {
            problem(std::string("fxaa: ") + (error ? error.localizedDescription.UTF8String : "?"));
            g_fxaa.failed = true;
            return;
        }
        g_fxaa.format = t->format;
        MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        g_fxaa.sampler = [d.dev newSamplerStateWithDescriptor:sd];
        g_fxaa.scratch = nil;
    }
    const NSUInteger w = t->tex.width, h = t->tex.height;
    if (g_fxaa.scratch == nil || g_fxaa.scratch.width != w || g_fxaa.scratch.height != h ||
        g_fxaa.scratch.pixelFormat != t->format) {
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t->format width:w height:h
                                                                                   mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        g_fxaa.scratch = [d.dev newTextureWithDescriptor:td];
    }
    end_pass();
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = g_fxaa.scratch;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    profile_pass(pass, "fxaa");
    id<MTLRenderCommandEncoder> e = [command_buffer() renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:g_fxaa.state];
    [e setFragmentTexture:mip_view(*t, 0, 1) atIndex:0];
    [e setFragmentSamplerState:g_fxaa.sampler atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    // Back into the back buffer, so the window, read back and frame dumps all see it.
    id<MTLBlitCommandEncoder> blit = blit_encoder("fxaa copy");
    // DCUSA_AA=split: the right half only, to compare with and without.
    static const bool split = [] {
        const char* v = std::getenv("DCUSA_AA");
        return v != nullptr && std::strcmp(v, "split") == 0;
    }();
    const NSUInteger x0 = split ? w / 2 : 0;
    [blit copyFromTexture:g_fxaa.scratch sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x0, 0, 0)
               sourceSize:MTLSizeMake(w - x0, h, 1) toTexture:t->tex destinationSlice:0 destinationLevel:0
        destinationOrigin:MTLOriginMake(x0, 0, 0)];
    [blit endEncoding];
}

void prepare_layer(void*) {}

void set_layer(void* layer) {
    if (!enabled()) return;
    g_layer = (__bridge CAMetalLayer*)layer;
    if (g_layer == nil) return;
    g_layer.device = g_dev->dev;
    g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    g_layer.framebufferOnly = YES;
    // The game's frame is sRGB-encoded; tag it so the display converts it.
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    g_layer.colorspace = srgb;
    CGColorSpaceRelease(srgb);
    g_show_pipeline = nil;
}

void show(std::uint32_t key) {
    static const bool trace = std::getenv("DCUSA_SHOW_TRACE") != nullptr;
    static int traced = 0;
    if (!enabled() || g_layer == nil) {
        if (trace && traced++ % 60 == 0) std::fprintf(stderr, "show %08x: no layer\n", key);
        return;
    }
    Texture* t = used(key);
    if (t == nullptr || t->tex == nil || t->depth || !make_show_pipeline()) {
        if (trace && traced++ % 60 == 0) std::fprintf(stderr, "show %08x: texture %p\n", key, static_cast<void*>(t));
        return;
    }
    if (trace && traced++ % 60 == 0) std::fprintf(stderr, "show %08x %ux%u\n", key, t->desc.width, t->desc.height);
    end_pass();
    // Follow the window: the drawable is the layer's size in pixels.
    const CGSize points = g_layer.bounds.size;
    const CGFloat scale = g_layer.contentsScale;
    const CGSize pixels = CGSizeMake(std::max<CGFloat>(1, points.width * scale), std::max<CGFloat>(1, points.height * scale));
    if (!CGSizeEqualToSize(g_layer.drawableSize, pixels)) g_layer.drawableSize = pixels;
    const auto d0 = std::chrono::steady_clock::now();
    id<CAMetalDrawable> drawable = [g_layer nextDrawable];
    g_rt_drawable_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d0).count();
    if (drawable == nil) return;
    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    id<MTLRenderCommandEncoder> e = [command_buffer() renderCommandEncoderWithDescriptor:pass];
    // Fit the frame's aspect ratio inside the drawable, centred.
    const double fw = t->desc.width, fh = t->desc.height;
    const double s = std::min(pixels.width / fw, pixels.height / fh);
    const double w = fw * s, h = fh * s;
    [e setViewport:MTLViewport{(pixels.width - w) / 2, (pixels.height - h) / 2, w, h, 0, 1}];
    [e setRenderPipelineState:g_show_pipeline];
    [e setFragmentTexture:mip_view(*t, 0, 1) atIndex:0];
    [e setFragmentSamplerState:g_show_sampler atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    // The overlay, 4.5% of the picture's height, in its lower-left corner.
    if (const std::uint32_t ok = g_overlay_key.load(std::memory_order_relaxed); ok != 0 && g_overlay_pipeline != nil) {
        if (Texture* o = texture(ok); o != nullptr && o->tex != nil && o->desc.height != 0) {
            const double oh = h * 0.045, ow = oh * o->desc.width / o->desc.height;
            const double ox = (pixels.width - w) / 2 + h * 0.015, oy = (pixels.height + h) / 2 - oh - h * 0.015;
            [e setViewport:MTLViewport{ox, oy, ow, oh, 0, 1}];
            [e setRenderPipelineState:g_overlay_pipeline];
            [e setFragmentTexture:o->tex atIndex:0];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
    }
    [e endEncoding];
    [command_buffer() presentDrawable:drawable];
}

// GPU time per command buffer, accumulated from the completion handler (Metal's
// thread) and read on the guest's: an atomic sum in microseconds.
std::atomic<std::uint64_t> g_gpu_us{0};
std::atomic<unsigned> g_gpu_buffers{0};

// The GPU start and end of each frame's command buffer (one per present, in
// order), for the game's timestamp queries (frame_gpu_times).
struct FrameTimes {
    std::atomic<std::uint64_t> frame{~0ull}, start_us{0}, end_us{0};
};
constexpr std::size_t kFrameTimes = 64;
FrameTimes g_frame_times[kFrameTimes];
std::uint64_t g_frames_committed = 0;  // the render thread's (or the device's) count
std::atomic<std::uint64_t> g_frames_done{0};  // frames_completed()

void time_gpu(id<MTLCommandBuffer> cmd) {
    const std::uint64_t frame = g_frames_committed++;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> done) {
        // One queue completes in order; the maximum, in case handlers overlap.
        for (std::uint64_t seen = g_frames_done.load(std::memory_order_relaxed);
             seen < frame + 1 && !g_frames_done.compare_exchange_weak(seen, frame + 1, std::memory_order_release);) {
        }
        const double s = done.GPUEndTime - done.GPUStartTime;
        if (s > 0) g_gpu_us += static_cast<std::uint64_t>(s * 1e6);
        ++g_gpu_buffers;
        FrameTimes& f = g_frame_times[frame % kFrameTimes];
        f.start_us.store(static_cast<std::uint64_t>(done.GPUStartTime * 1e6), std::memory_order_relaxed);
        f.end_us.store(static_cast<std::uint64_t>(done.GPUEndTime * 1e6), std::memory_order_relaxed);
        f.frame.store(frame, std::memory_order_release);
    }];
}

void submit() {
    if (!enabled()) return;
    Device& d = *g_dev;
    end_pass(false);
    // Every present commits one command buffer, empty or not: the game's
    // timestamp queries count frames by them (time_gpu).
    if (d.cmd == nil) command_buffer();
    time_gpu(d.cmd);
    ++g_ms_frame;
    [d.cmd commit];
    profile_submitted(d.cmd);
    d.in_flight.emplace_back(d.cmd, std::move(d.retired));
    d.retired.clear();
    d.cmd = nil;
    ++d.stats.frames;
    // At most two frames queued (DCUSA_FRAMES_IN_FLIGHT): the guest runs ahead
    // of the GPU by one frame.
    static const std::size_t in_flight = [] {
        const char* v = std::getenv("DCUSA_FRAMES_IN_FLIGHT");
        const int n = v ? std::atoi(v) : 2;
        return static_cast<std::size_t>(n < 1 ? 1 : n > 4 ? 4 : n);
    }();
    while (!d.in_flight.empty()) {
        auto& [cmd, arenas] = d.in_flight.front();
        if (d.in_flight.size() > in_flight) {
            const auto w0 = std::chrono::steady_clock::now();
            [cmd waitUntilCompleted];
            g_rt_gpu_wait_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - w0).count();
        }
        else if (cmd.status < MTLCommandBufferStatusCompleted) break;
        check_completed(cmd);
        release_arenas(arenas);
        d.in_flight.pop_front();
    }
    unpark_arenas();
    // Arenas it frees join the next command buffer's retired list, so they
    // wait for every frame still in flight.
    compact_parked();
}

bool read_rgba8_inner(std::uint32_t key, std::vector<std::uint8_t>* out, std::uint32_t* width, std::uint32_t* height);

// In a pool of its own: the caller may be a thread without one (the game
// thread with DCUSA_GPU_THREAD=0), where the staging buffer and command buffer
// were never released (frame dumps after every boot hitch took an iPhone to
// 5 GB in 20 s).
bool read_rgba8(std::uint32_t key, std::vector<std::uint8_t>* out, std::uint32_t* width, std::uint32_t* height) {
    @autoreleasepool {
        return read_rgba8_inner(key, out, width, height);
    }
}

bool read_rgba8_inner(std::uint32_t key, std::vector<std::uint8_t>* out, std::uint32_t* width, std::uint32_t* height) {
    if (!enabled()) return false;
    Texture* t = used(key);
    if (t == nullptr || (t->format != MTLPixelFormatRGBA8Unorm && t->format != MTLPixelFormatBGRA8Unorm &&
                         t->format != MTLPixelFormatRGBA8Unorm_sRGB && t->format != MTLPixelFormatBGRA8Unorm_sRGB))
        return false;
    end_pass();
    const NSUInteger w = t->desc.width, h = t->desc.height, row = w * 4;
    id<MTLBuffer> staging = [g_dev->dev newBufferWithLength:row * h options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [command_buffer() blitCommandEncoder];
    [blit copyFromTexture:t->tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1) toBuffer:staging destinationOffset:0 destinationBytesPerRow:row
    destinationBytesPerImage:row * h];
    [blit endEncoding];
    id<MTLCommandBuffer> cmd = g_dev->cmd;
    g_dev->cmd = nil;
    time_gpu(cmd);  // a present's command buffer, like submit's
    [cmd commit];
    [cmd waitUntilCompleted];
    check_completed(cmd);
    recycle_arenas();
    out->resize(row * h);
    std::memcpy(out->data(), staging.contents, row * h);
    if (t->format == MTLPixelFormatBGRA8Unorm || t->format == MTLPixelFormatBGRA8Unorm_sRGB)
        for (std::size_t i = 0; i + 3 < out->size(); i += 4) std::swap((*out)[i], (*out)[i + 2]);
    *width = static_cast<std::uint32_t>(w);
    *height = static_cast<std::uint32_t>(h);
    ++g_dev->stats.frames;
    return true;
}

void set_trace(bool on) { g_trace = on; }

void scan_targets() {
    if (!enabled()) return;
    for (auto& entry : g_dev->textures) flush_clears(entry.second);
    end_pass();
    if (g_dev->cmd != nil) {
        [g_dev->cmd commit];
        [g_dev->cmd waitUntilCompleted];
        g_dev->cmd = nil;
        recycle_arenas();
    }
    for (auto& [key, t] : g_dev->textures) {
        if (t.tex == nil || (t.desc.bind & 0x60u) == 0 || t.depth) continue;
        const NSUInteger bpp = t.format == MTLPixelFormatRGBA16Float ? 8 : t.format == MTLPixelFormatRGBA32Float ? 16
                             : t.format == MTLPixelFormatRG16Float || t.format == MTLPixelFormatR32Float ||
                                       t.format == MTLPixelFormatRGBA8Unorm || t.format == MTLPixelFormatBGRA8Unorm
                                 ? 4
                             : t.format == MTLPixelFormatR16Float ? 2 : 0;
        if (bpp == 0) continue;
        const NSUInteger w = t.desc.width, h = t.desc.height, row = w * bpp;
        id<MTLBuffer> buf = [g_dev->dev newBufferWithLength:row * h options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cmd = [g_dev->queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromTexture:t.tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:0 destinationBytesPerRow:row
        destinationBytesPerImage:row * h];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        const std::uint8_t* p = static_cast<const std::uint8_t*>(buf.contents);
        std::size_t nonzero = 0;
        for (std::size_t i = 0; i < row * h; i += bpp)
            for (NSUInteger b = 0; b < bpp; ++b)
                if (p[i + b]) {
                    ++nonzero;
                    break;
                }
        // Per-channel maximum: bytes for 8-bit formats, values for half floats.
        float mx[4] = {};
        std::size_t nans = 0, negative = 0;
        // Where the NaNs are: texels with any NaN channel, per-channel counts, bounding box.
        std::size_t nan_texels = 0, nan_ch[4] = {};
        NSUInteger nx0 = w, ny0 = h, nx1 = 0, ny1 = 0;
        const unsigned channels = t.format == MTLPixelFormatRGBA16Float ? 4 : (bpp == 4 && t.format != MTLPixelFormatR32Float &&
                                  t.format != MTLPixelFormatRG16Float) ? 4 : 0;
        for (std::size_t i = 0; channels && i < row * h; i += bpp) {
            bool texel_nan = false;
            for (unsigned ch = 0; ch < 4; ++ch) {
                float v;
                if (t.format == MTLPixelFormatRGBA16Float) {
                    __fp16 hv;
                    std::memcpy(&hv, p + i + ch * 2, 2);
                    v = hv;
                    if (v != v) {
                        ++nans;
                        ++nan_ch[ch];
                        texel_nan = true;
                    } else if (v < 0) {
                        ++negative;
                    }
                } else {
                    v = p[i + ch];
                }
                if (v > mx[ch]) mx[ch] = v;
            }
            if (texel_nan) {
                ++nan_texels;
                const NSUInteger x = (i % row) / bpp, y = i / row;
                nx0 = std::min(nx0, x), ny0 = std::min(ny0, y), nx1 = std::max(nx1, x), ny1 = std::max(ny1, y);
            }
        }
        std::fprintf(stderr, "target %06x %4lux%-4lu dxgi %2u: %zu of %lu texels non-zero, max %.3g %.3g %.3g %.3g nan %zu neg %zu\n", key,
                     static_cast<unsigned long>(w), static_cast<unsigned long>(h), t.desc.format, nonzero,
                     static_cast<unsigned long>(w * h), mx[0], mx[1], mx[2], mx[3], nans, negative);
        if (nan_texels)
            std::fprintf(stderr, "  nan texels %zu (r %zu g %zu b %zu a %zu) in x %lu..%lu y %lu..%lu\n", nan_texels,
                         nan_ch[0], nan_ch[1], nan_ch[2], nan_ch[3], static_cast<unsigned long>(nx0),
                         static_cast<unsigned long>(nx1), static_cast<unsigned long>(ny0), static_cast<unsigned long>(ny1));
    }
}

const Stats& stats() {
    static Stats none;
    if (g_dev == nullptr) return none;
    g_dev->stats.gpu_seconds = static_cast<double>(g_gpu_us.load()) / 1e6;
    g_dev->stats.gpu_buffers = g_gpu_buffers.load();
    return g_dev->stats;
}

}  // namespace direct

std::uint64_t gpu_busy_us() { return direct::g_gpu_us.load(std::memory_order_relaxed); }

std::uint64_t frames_completed() { return direct::g_frames_done.load(std::memory_order_acquire); }

// Before the first use_guest_bytes is recorded, so the render thread sees it
// (the queue's handover orders the two).
bool set_guest_ring(void* base, std::size_t bytes) {
    if (!enabled() || base == nullptr || bytes == 0) return false;
    Device& d = *g_dev;
    if (d.ring == nil) {
        d.ring = [d.dev newBufferWithBytesNoCopy:base length:bytes options:MTLResourceStorageModeShared deallocator:nil];
        if (d.ring == nil) return false;
        d.ring_base = static_cast<const std::uint8_t*>(base);
        d.ring_bytes = bytes;
    }
    return d.ring_base == base && d.ring_bytes == bytes;
}

bool frame_gpu_times(std::uint64_t frame, std::uint64_t* start_us, std::uint64_t* end_us) {
    const direct::FrameTimes& f = direct::g_frame_times[frame % direct::kFrameTimes];
    if (f.frame.load(std::memory_order_acquire) != frame) return false;
    *start_us = f.start_us.load(std::memory_order_relaxed);
    *end_us = f.end_us.load(std::memory_order_relaxed);
    return true;
}

// DCUSA_MEM: what the device holds, by kind (MB). Reads the device's tables
// from the game thread: use with DCUSA_GPU_THREAD=0.
std::string memory_report() {
    if (g_dev == nullptr) return {};
    Device& d = *g_dev;
    double sampled = 0, targets = 0, depth = 0, ms = 0, as_color = 0, decoded = 0, big2k = 0, big1k = 0, small = 0, priv = 0;
    unsigned n_sampled = 0, n_targets = 0;
    for (auto& [key, t] : d.textures) {
        if (t.tex == nil) continue;
        const double mb = static_cast<double>(t.tex.allocatedSize) / 1048576.0;
        if (t.depth) depth += mb;
        else if ((t.desc.bind & 0x20u) != 0) targets += mb, ++n_targets;
        else {
            sampled += mb, ++n_sampled;
            const std::uint32_t side = std::max(t.desc.width, t.desc.height);
            (side >= 2048 ? big2k : side >= 1024 ? big1k : small) += mb;
            if (t.tex.storageMode == MTLStorageModePrivate) priv += mb;
        }
        if (t.bc_decoded) decoded += mb;
        if (t.ms != nil) ms += static_cast<double>(t.ms.allocatedSize) / 1048576.0;
        if (t.as_color != nil) as_color += static_cast<double>(t.as_color.allocatedSize) / 1048576.0;
    }
    if (std::getenv("DCUSA_MEM_LIST") != nullptr) {
        static bool listed = false;
        for (auto& [key, t] : d.textures)
            if (!listed && t.tex != nil && (t.depth || (t.desc.bind & 0x20u) != 0))
                std::fprintf(stderr, "memlist %ux%u fmt %lu mips %lu samples %u ms %d private %d alloc %.1f\n",
                             t.desc.width, t.desc.height, static_cast<unsigned long>(t.tex.pixelFormat),
                             static_cast<unsigned long>(t.tex.mipmapLevelCount), t.desc.samples, t.ms != nil,
                             t.tex.storageMode == MTLStorageModePrivate,
                             static_cast<double>(t.tex.allocatedSize + (t.ms != nil ? t.ms.allocatedSize : 0)) / 1048576.0);
        listed = true;
    }
    double own_buffers = 0;
    unsigned n_own = 0;
    for (auto& [key, b] : d.buffers)
        if (b.buf != nil && b.len == b.buf.length && b.buf.length != kArenaSize)
            own_buffers += static_cast<double>(b.buf.allocatedSize) / 1048576.0, ++n_own;
    const double arenas = static_cast<double>(d.arena_live.size()) * kArenaSize / 1048576.0;
    double parked_live = 0;
    for (const auto& [key, b] : d.buffers)
        for (id<MTLBuffer> p : d.parked)
            if (b.buf == p) parked_live += static_cast<double>(b.len) / 1048576.0;
    std::size_t in_flight_arenas = 0;
    for (const auto& f : d.in_flight) in_flight_arenas += f.second.size();
    char arena_line[256];
    std::snprintf(arena_line, sizeof arena_line, " [spare %zu parked %zu (live %.1f MB) retired %zu in-flight %zu/%zu]",
                  d.spare_arenas.size(), d.parked.size(), parked_live, d.retired.size(), in_flight_arenas, d.in_flight.size());
    char line[512];
    std::snprintf(line, sizeof line,
                  "sampled %.0f (%u, BC-decoded %.0f) targets %.0f (%u) depth %.0f msaa %.0f depth-copies %.0f "
                  "buffers %.0f (%u) arenas %.0f (%zu) device total %.0f",
                  sampled, n_sampled, decoded, targets, n_targets, depth, ms, as_color, own_buffers, n_own, arenas,
                  d.arena_live.size(), static_cast<double>(d.dev.currentAllocatedSize) / 1048576.0);
    char size_line[160];
    std::snprintf(size_line, sizeof size_line, " {sampled >=2048 %.0f, >=1024 %.0f, smaller %.0f; private %.0f; pipelines %zu}",
                  big2k, big1k, small, priv, d.pipelines.size());
    return std::string(line) + arena_line + size_line;
}

void rt_waits(double* gpu_ms, double* drawable_ms) {
    *gpu_ms = g_rt_gpu_wait_ms;
    *drawable_ms = g_rt_drawable_ms;
}

void set_overlay(std::uint32_t texture) { direct::g_overlay_key.store(texture, std::memory_order_relaxed); }

}  // namespace dcusa::gpu
