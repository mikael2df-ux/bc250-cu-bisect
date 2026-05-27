#!/usr/bin/env bash
# bc250-graphics-verify.sh — Vulkan graphics-pipeline correctness test for BC-250.
#
# Why this exists: bc250-compute-verify.sh exercises CUs via the compute path
# but games crash with 40 CU enabled even when compute-verify reports 0 errors.
# This test routes the same kind of work through the *graphics* pipeline
# (vertex shader -> rasterizer -> fragment shader -> color buffer ROP) so a
# defect that only manifests under graphics dispatch can be detected.
#
# Strategy:
#   - 512x512 R32G32B32A32_UINT render target. Bit-exact, no blending.
#   - One fullscreen triangle. Fragment shader does compute-verify-equivalent
#     ALU per fragment, plus a texelFetch self-feedback chain.
#   - Run PASSES paint cycles with the same inputs; all outputs MUST be
#     bit-identical. errors = number of passes whose FNV-1a-64 hash differs
#     from pass 0. This catches non-deterministic bit flips (the failure
#     mode that a flaky WGP produces).
#   - Bonus: pass 0 is also CPU-golden checked at 256 sampled pixels.
#
# Hang protection:
#   - vkWaitForFences uses an 8-second timeout per submit. If the GPU
#     stops responding, we exit rc=3 with TIMEOUT and let the caller move on.
#   - External `timeout(1)` wrapper in bc250-cu-loo.sh is the second line.
#
# Output: prints a "summary " line in the same format as compute-verify so
# bc250-cu-loo.sh's run_verify can parse it without changes.

set -euo pipefail

ELEMENTS=262144      # 512x512; kept for CLI compat with compute-verify
PASSES=8             # number of repeated paint cycles (more = more chance to see flake)
ITERS=64             # inner ALU iters per fragment
KEEP_TMP=0

usage() {
	cat <<EOF
Usage: $0 [--elements N] [--passes N] [--iters N] [--keep-tmp]

Vulkan graphics-pipeline test:
  - 512x512 R32G32B32A32_UINT render target
  - heavy fragment shader (FP fma + int rotate/xor like compute-verify)
  - texelFetch self-feedback (exercises texture cache)
  - determinism check across PASSES repeated paints

CLI is compute-verify-compatible. --elements is ignored (target is fixed
at 512x512 = 262144 pixels). Default: passes=$PASSES iters=$ITERS
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--elements)  ELEMENTS="${2:?missing value for --elements}"; shift 2 ;;
		--passes)    PASSES="${2:?missing value for --passes}";     shift 2 ;;
		--iters)     ITERS="${2:?missing value for --iters}";       shift 2 ;;
		--keep-tmp)  KEEP_TMP=1; shift ;;
		-h|--help)   usage; exit 0 ;;
		*)           echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
	esac
done

case "$ELEMENTS:$PASSES:$ITERS" in
	*[!0-9:]*|"")
		echo "ERROR: --elements, --passes, and --iters must be positive integers" >&2
		exit 2 ;;
esac

[ "$PASSES" -gt 0 ] && [ "$ITERS" -gt 0 ] || {
	echo "ERROR: passes/iters must be positive" >&2; exit 2; }

command -v glslangValidator >/dev/null || { echo "ERROR: glslangValidator missing" >&2; exit 1; }
command -v gcc              >/dev/null || { echo "ERROR: gcc missing" >&2; exit 1; }

TMPDIR="$(mktemp -d)"
if [ "$KEEP_TMP" -eq 0 ]; then
	trap 'rm -rf "$TMPDIR"' EXIT
else
	echo "Keeping temporary files in $TMPDIR"
fi

# ---------- Vertex shader ----------
cat >"$TMPDIR/bc250_gfx_verify.vert" <<'GLSL'
#version 450
// Fullscreen triangle covering the [-1,1] viewport with no vertex buffer.
// gl_VertexIndex in {0,1,2}.
void main() {
    vec2 p = vec2(
        (gl_VertexIndex == 1) ?  3.0 : -1.0,
        (gl_VertexIndex == 2) ?  3.0 : -1.0
    );
    gl_Position = vec4(p, 0.0, 1.0);
}
GLSL

# ---------- Fragment shader ----------
# Per-fragment work mirrors compute-verify's inner loop: FMA chain on a float
# derived from xy + xor/rotate/mul chain on uints. texelFetch from a UINT
# input image adds memory-side load (the input image is procedurally
# initialized on CPU; we don't ping-pong here).
cat >"$TMPDIR/bc250_gfx_verify.frag" <<'GLSL'
#version 450
layout(location = 0) out uvec4 out_color;

layout(set = 0, binding = 0) uniform usampler2D inputTex;

layout(push_constant) uniform Params {
    uint width;
    uint height;
    uint seed;
    uint iters;
} pc;

uint rotl32(uint v, uint s) {
    s &= 31u;
    return s == 0u ? v : ((v << s) | (v >> (32u - s)));
}

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    uint idx = uint(p.y) * pc.width + uint(p.x);

    // Same initialization formula as the CPU golden (see bc250_gfx_verify.c).
    uint a = idx * 17u + 3u;
    uint b = rotl32(idx ^ 0x9e3779b9u, idx & 31u) + 0x85ebca6bu;

    // Mix in a texelFetch from the input texture (exercises TA/TC).
    uvec4 sampled = texelFetch(inputTex, p, 0);

    uint x = a ^ pc.seed ^ sampled.x;
    uint y = b + rotl32(idx ^ pc.seed, 7u) + sampled.y;
    float f = uintBitsToFloat(0x3f800000u | (x & 0x007fffffu));

    for (uint j = 0u; j < pc.iters; ++j) {
        x = x * 1664525u + 1013904223u + j;
        x ^= rotl32(y + j * 0x45d9f3bu, j);
        y += x ^ (j * 0x27d4eb2du) ^ (x >> ((j & 7u) + 1u));
        f = fma(f, 1.0009765625, float(int(y & 255u) - 128) * 0.00000011920928955078125);
    }

    out_color = uvec4(x, y, floatBitsToUint(f), idx);
}
GLSL

# ---------- Host program ----------
cat >"$TMPDIR/bc250_gfx_verify.c" <<'C'
#define _POSIX_C_SOURCE 200809L

#include <vulkan/vulkan.h>
#include <inttypes.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define IMG_W 512u
#define IMG_H 512u
#define FENCE_TIMEOUT_NS  8000000000ull  /* 8 seconds */
#define RC_TIMEOUT       3
#define RC_ERROR         2
#define RC_FATAL         1

#define CHECK(call) do { \
    VkResult _r = (call); \
    if (_r != VK_SUCCESS) { \
        fprintf(stderr, "%s failed: %d at line %d\n", #call, _r, __LINE__); \
        return RC_FATAL; \
    } \
} while (0)

struct params {
    uint32_t width;
    uint32_t height;
    uint32_t seed;
    uint32_t iters;
};

static uint32_t rotl32(uint32_t v, uint32_t s) {
    s &= 31u;
    return s == 0u ? v : (uint32_t)((v << s) | (v >> (32u - s)));
}

static uint32_t f32_bits(float f) { uint32_t u; memcpy(&u, &f, sizeof u); return u; }
static float    bits_f32(uint32_t u) { float f; memcpy(&f, &u, sizeof f); return f; }

static uint32_t fp32_ordered(uint32_t b) {
    return (b & 0x80000000u) ? (0x80000000u - (b & 0x7fffffffu)) : (0x80000000u + b);
}
static uint32_t fp32_ulp(uint32_t a, uint32_t b) {
    uint32_t oa = fp32_ordered(a), ob = fp32_ordered(b);
    return oa > ob ? oa - ob : ob - oa;
}

/* CPU golden — must exactly mirror the fragment shader. */
static void cpu_golden(uint32_t px, uint32_t py, const uint32_t *input,
                       const struct params *p,
                       uint32_t *ox, uint32_t *oy, uint32_t *ofp, uint32_t *oidx)
{
    uint32_t idx = py * p->width + px;
    uint32_t a = idx * 17u + 3u;
    uint32_t b = rotl32(idx ^ 0x9e3779b9u, idx & 31u) + 0x85ebca6bu;
    uint32_t sx = input[idx * 4u + 0u];
    uint32_t sy = input[idx * 4u + 1u];
    uint32_t x = a ^ p->seed ^ sx;
    uint32_t y = b + rotl32(idx ^ p->seed, 7u) + sy;
    float f = bits_f32(0x3f800000u | (x & 0x007fffffu));
    for (uint32_t j = 0; j < p->iters; ++j) {
        x = x * 1664525u + 1013904223u + j;
        x ^= rotl32(y + j * 0x45d9f3bu, j);
        y += x ^ (j * 0x27d4eb2du) ^ (x >> ((j & 7u) + 1u));
        f = fmaf(f, 1.0009765625f,
                 (float)((int)(y & 255u) - 128) * 0.00000011920928955078125f);
    }
    *ox = x; *oy = y; *ofp = f32_bits(f); *oidx = idx;
}

static uint64_t fnv1a64(const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; ++i) { h ^= p[i]; h *= 0x100000001b3ull; }
    return h;
}

static uint32_t find_memtype(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags flags) {
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; ++i)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & flags) == flags)
            return i;
    return UINT32_MAX;
}

static int read_file(const char *path, char **buf, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f) return 1;
    if (fseek(f, 0, SEEK_END)) { fclose(f); return 1; }
    long len = ftell(f);
    if (len <= 0) { fclose(f); return 1; }
    rewind(f);
    *buf = malloc((size_t)len);
    if (!*buf) { fclose(f); return 1; }
    if (fread(*buf, 1, (size_t)len, f) != (size_t)len) { fclose(f); free(*buf); return 1; }
    fclose(f);
    *size = (size_t)len;
    return 0;
}

static double now_sec(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static VkShaderModule load_shader(VkDevice dev, const char *path) {
    char *blob = NULL; size_t sz = 0;
    if (read_file(path, &blob, &sz)) {
        fprintf(stderr, "failed to read SPIR-V: %s\n", path);
        return VK_NULL_HANDLE;
    }
    VkShaderModuleCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = sz,
        .pCode = (const uint32_t *)blob,
    };
    VkShaderModule m;
    VkResult r = vkCreateShaderModule(dev, &ci, NULL, &m);
    free(blob);
    return r == VK_SUCCESS ? m : VK_NULL_HANDLE;
}

int main(int argc, char **argv) {
    if (argc != 5) {
        fprintf(stderr, "usage: %s vert.spv frag.spv passes iters\n", argv[0]);
        return RC_FATAL;
    }
    const char *vert_path = argv[1];
    const char *frag_path = argv[2];
    uint32_t passes = (uint32_t)strtoul(argv[3], NULL, 0);
    uint32_t iters  = (uint32_t)strtoul(argv[4], NULL, 0);
    if (!passes || !iters) { fprintf(stderr, "bad passes/iters\n"); return RC_FATAL; }

    /* ---- Instance ---- */
    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "bc250-graphics-verify",
        .apiVersion = VK_API_VERSION_1_1,
    };
    VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    VkInstance inst;
    CHECK(vkCreateInstance(&ici, NULL, &inst));

    /* ---- Physical device ---- */
    VkPhysicalDevice pds[16]; uint32_t pd_count = 16;
    CHECK(vkEnumeratePhysicalDevices(inst, &pd_count, pds));
    VkPhysicalDevice pd = VK_NULL_HANDLE;
    VkPhysicalDeviceProperties pdp;
    for (uint32_t i = 0; i < pd_count; ++i) {
        vkGetPhysicalDeviceProperties(pds[i], &pdp);
        if (pdp.vendorID == 0x1002 && strstr(pdp.deviceName, "BC-250")) { pd = pds[i]; break; }
    }
    if (pd == VK_NULL_HANDLE) {
        for (uint32_t i = 0; i < pd_count; ++i) {
            vkGetPhysicalDeviceProperties(pds[i], &pdp);
            if (pdp.vendorID == 0x1002) { pd = pds[i]; break; }
        }
    }
    if (pd == VK_NULL_HANDLE) { fprintf(stderr, "no AMD Vulkan device\n"); return RC_FATAL; }
    vkGetPhysicalDeviceProperties(pd, &pdp);

    /* ---- Queue family (graphics) ---- */
    VkQueueFamilyProperties qprops[32]; uint32_t qcount = 32;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &qcount, qprops);
    uint32_t qfi = UINT32_MAX;
    for (uint32_t i = 0; i < qcount; ++i)
        if (qprops[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qfi = i; break; }
    if (qfi == UINT32_MAX) { fprintf(stderr, "no graphics queue\n"); return RC_FATAL; }

    /* ---- Logical device ---- */
    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = qfi, .queueCount = 1, .pQueuePriorities = &prio,
    };
    VkDeviceCreateInfo dci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci,
    };
    VkDevice dev; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    VkQueue queue; vkGetDeviceQueue(dev, qfi, 0, &queue);

    /* ---- Color attachment image (R32G32B32A32_UINT, no host visibility) ---- */
    const VkFormat fmt = VK_FORMAT_R32G32B32A32_UINT;
    VkImage color_img;
    {
        VkImageCreateInfo ici2 = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = VK_IMAGE_TYPE_2D, .format = fmt,
            .extent = { IMG_W, IMG_H, 1 }, .mipLevels = 1, .arrayLayers = 1,
            .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
            .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
            .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        };
        CHECK(vkCreateImage(dev, &ici2, NULL, &color_img));
    }
    VkMemoryRequirements mreq; vkGetImageMemoryRequirements(dev, color_img, &mreq);
    VkDeviceMemory color_mem;
    {
        uint32_t mt = find_memtype(pd, mreq.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mt == UINT32_MAX) { fprintf(stderr, "no device-local memory\n"); return RC_FATAL; }
        VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                     .allocationSize = mreq.size, .memoryTypeIndex = mt };
        CHECK(vkAllocateMemory(dev, &mai, NULL, &color_mem));
        CHECK(vkBindImageMemory(dev, color_img, color_mem, 0));
    }
    VkImageView color_view;
    {
        VkImageViewCreateInfo vci = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = color_img, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = fmt,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        CHECK(vkCreateImageView(dev, &vci, NULL, &color_view));
    }

    /* ---- Input texture (R32G32B32A32_UINT, sampled) ---- */
    VkImage input_img;
    {
        VkImageCreateInfo ici2 = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = VK_IMAGE_TYPE_2D, .format = fmt,
            .extent = { IMG_W, IMG_H, 1 }, .mipLevels = 1, .arrayLayers = 1,
            .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
            .usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        };
        CHECK(vkCreateImage(dev, &ici2, NULL, &input_img));
    }
    VkMemoryRequirements ireq; vkGetImageMemoryRequirements(dev, input_img, &ireq);
    VkDeviceMemory input_mem;
    {
        uint32_t mt = find_memtype(pd, ireq.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mt == UINT32_MAX) { fprintf(stderr, "no device-local memory\n"); return RC_FATAL; }
        VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                     .allocationSize = ireq.size, .memoryTypeIndex = mt };
        CHECK(vkAllocateMemory(dev, &mai, NULL, &input_mem));
        CHECK(vkBindImageMemory(dev, input_img, input_mem, 0));
    }
    VkImageView input_view;
    {
        VkImageViewCreateInfo vci = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = input_img, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = fmt,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        CHECK(vkCreateImageView(dev, &vci, NULL, &input_view));
    }
    VkSampler sampler;
    {
        VkSamplerCreateInfo sci = {
            .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = VK_FILTER_NEAREST, .minFilter = VK_FILTER_NEAREST,
            .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .unnormalizedCoordinates = VK_FALSE,
        };
        CHECK(vkCreateSampler(dev, &sci, NULL, &sampler));
    }

    /* ---- Staging buffers ---- */
    const VkDeviceSize img_bytes = (VkDeviceSize)IMG_W * IMG_H * 4u * sizeof(uint32_t);
    VkBuffer stage_up, stage_down;
    VkDeviceMemory stage_up_mem, stage_down_mem;
    void *stage_up_map, *stage_down_map;
    for (int side = 0; side < 2; ++side) {
        VkBuffer *bp = (side == 0) ? &stage_up : &stage_down;
        VkDeviceMemory *mp = (side == 0) ? &stage_up_mem : &stage_down_mem;
        void **mapp = (side == 0) ? &stage_up_map : &stage_down_map;
        VkBufferUsageFlags usage = (side == 0) ?
            VK_BUFFER_USAGE_TRANSFER_SRC_BIT : VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        VkBufferCreateInfo bci = {
            .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
            .size = img_bytes, .usage = usage,
            .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        };
        CHECK(vkCreateBuffer(dev, &bci, NULL, bp));
        VkMemoryRequirements r; vkGetBufferMemoryRequirements(dev, *bp, &r);
        /* For the download buffer (side==1) request HOST_CACHED on top of
           HOST_COHERENT so CPU reads (FNV hash, per-word diff) hit the cache.
           Without it the reads come from write-combine memory at ~100 MB/s,
           making 200-pass loops take 3+ minutes instead of seconds. */
        VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                     VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        if (side == 1) want |= VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
        uint32_t mt = find_memtype(pd, r.memoryTypeBits, want);
        if (mt == UINT32_MAX && side == 1) {
            mt = find_memtype(pd, r.memoryTypeBits,
                              VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                              VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        }
        if (mt == UINT32_MAX) { fprintf(stderr, "no host-visible mem\n"); return RC_FATAL; }
        VkMemoryAllocateInfo mai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = r.size, .memoryTypeIndex = mt,
        };
        CHECK(vkAllocateMemory(dev, &mai, NULL, mp));
        CHECK(vkBindBufferMemory(dev, *bp, *mp, 0));
        CHECK(vkMapMemory(dev, *mp, 0, img_bytes, 0, mapp));
    }

    /* Fill input texture data on CPU. */
    uint32_t *input_cpu = (uint32_t *)stage_up_map;
    for (uint32_t y = 0; y < IMG_H; ++y) {
        for (uint32_t x = 0; x < IMG_W; ++x) {
            uint32_t idx = y * IMG_W + x;
            input_cpu[idx * 4u + 0u] = idx * 0x9e3779b9u + 1u;
            input_cpu[idx * 4u + 1u] = rotl32(idx, x & 31u) ^ 0xdeadbeefu;
            input_cpu[idx * 4u + 2u] = 0;
            input_cpu[idx * 4u + 3u] = 0;
        }
    }

    /* ---- Render pass ---- */
    VkAttachmentDescription att = {
        .format = fmt, .samples = VK_SAMPLE_COUNT_1_BIT,
        .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
        .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
        .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
    };
    VkAttachmentReference att_ref = { .attachment = 0, .layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    VkSubpassDescription sub = {
        .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
        .colorAttachmentCount = 1, .pColorAttachments = &att_ref,
    };
    /* External -> subpass: wait for any prior writes; subpass -> external:
       make color-attachment writes available to TRANSFER (copy-to-buffer).
       Without these, the copy can race with the last tile of the render. */
    VkSubpassDependency deps[2] = {
        {
            .srcSubpass = VK_SUBPASS_EXTERNAL, .dstSubpass = 0,
            .srcStageMask = VK_PIPELINE_STAGE_TRANSFER_BIT |
                            VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT |
                             VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        },
        {
            .srcSubpass = 0, .dstSubpass = VK_SUBPASS_EXTERNAL,
            .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstStageMask = VK_PIPELINE_STAGE_TRANSFER_BIT,
            .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT,
        },
    };
    VkRenderPassCreateInfo rpci = {
        .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &att,
        .subpassCount = 1, .pSubpasses = &sub,
        .dependencyCount = 2, .pDependencies = deps,
    };
    VkRenderPass rp; CHECK(vkCreateRenderPass(dev, &rpci, NULL, &rp));

    VkFramebufferCreateInfo fbci = {
        .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = rp, .attachmentCount = 1, .pAttachments = &color_view,
        .width = IMG_W, .height = IMG_H, .layers = 1,
    };
    VkFramebuffer fb; CHECK(vkCreateFramebuffer(dev, &fbci, NULL, &fb));

    /* ---- Descriptor set layout / pipeline layout ---- */
    VkDescriptorSetLayoutBinding bind = {
        .binding = 0, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
        .descriptorCount = 1, .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
    };
    VkDescriptorSetLayoutCreateInfo dslci = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = 1, .pBindings = &bind,
    };
    VkDescriptorSetLayout dsl; CHECK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));

    VkPushConstantRange pcr = {
        .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
        .offset = 0, .size = sizeof(struct params),
    };
    VkPipelineLayoutCreateInfo plci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 1, .pSetLayouts = &dsl,
        .pushConstantRangeCount = 1, .pPushConstantRanges = &pcr,
    };
    VkPipelineLayout pl; CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &pl));

    /* ---- Shaders ---- */
    VkShaderModule vmod = load_shader(dev, vert_path);
    VkShaderModule fmod = load_shader(dev, frag_path);
    if (!vmod || !fmod) return RC_FATAL;

    /* ---- Graphics pipeline ---- */
    VkPipelineShaderStageCreateInfo stages[2] = {
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
          .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vmod, .pName = "main" },
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
          .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fmod, .pName = "main" },
    };
    VkPipelineVertexInputStateCreateInfo vi = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
    };
    VkPipelineInputAssemblyStateCreateInfo ia = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    VkViewport vp = { 0, 0, (float)IMG_W, (float)IMG_H, 0.0f, 1.0f };
    VkRect2D sc = { {0,0}, {IMG_W, IMG_H} };
    VkPipelineViewportStateCreateInfo vps = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc,
    };
    VkPipelineRasterizationStateCreateInfo rs = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE,
        .frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE, .lineWidth = 1.0f,
    };
    VkPipelineMultisampleStateCreateInfo ms = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
    };
    VkPipelineColorBlendAttachmentState cba = {
        .blendEnable = VK_FALSE,
        .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                          VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT,
    };
    VkPipelineColorBlendStateCreateInfo cb = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &cba,
    };
    VkGraphicsPipelineCreateInfo gpci = {
        .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .stageCount = 2, .pStages = stages,
        .pVertexInputState = &vi, .pInputAssemblyState = &ia,
        .pViewportState = &vps, .pRasterizationState = &rs,
        .pMultisampleState = &ms, .pColorBlendState = &cb,
        .layout = pl, .renderPass = rp, .subpass = 0,
    };
    VkPipeline gp; CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gpci, NULL, &gp));

    /* ---- Descriptor pool & set ---- */
    VkDescriptorPoolSize pool_sz = {
        .type = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1,
    };
    VkDescriptorPoolCreateInfo dpci = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &pool_sz,
    };
    VkDescriptorPool dpool; CHECK(vkCreateDescriptorPool(dev, &dpci, NULL, &dpool));
    VkDescriptorSetAllocateInfo dsai = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = dpool, .descriptorSetCount = 1, .pSetLayouts = &dsl,
    };
    VkDescriptorSet ds; CHECK(vkAllocateDescriptorSets(dev, &dsai, &ds));
    VkDescriptorImageInfo dii = {
        .sampler = sampler, .imageView = input_view,
        .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    };
    VkWriteDescriptorSet wds = {
        .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = ds, .dstBinding = 0, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &dii,
    };
    vkUpdateDescriptorSets(dev, 1, &wds, 0, NULL);

    /* ---- Command pool & fence ---- */
    VkCommandPoolCreateInfo cpci = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
        .queueFamilyIndex = qfi,
    };
    VkCommandPool cpool; CHECK(vkCreateCommandPool(dev, &cpci, NULL, &cpool));
    VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    VkFence fence; CHECK(vkCreateFence(dev, &fci, NULL, &fence));

    /* ---- Upload input texture (one-time) ---- */
    {
        VkCommandBufferAllocateInfo cbai = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = cpool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        VkCommandBuffer cmd; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
        VkCommandBufferBeginInfo bbi = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        CHECK(vkBeginCommandBuffer(cmd, &bbi));

        VkImageMemoryBarrier b1 = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = 0, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
            .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .image = input_img,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        vkCmdPipelineBarrier(cmd,
            VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
            0, 0, NULL, 0, NULL, 1, &b1);

        VkBufferImageCopy bic = {
            .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .imageExtent = { IMG_W, IMG_H, 1 },
        };
        vkCmdCopyBufferToImage(cmd, stage_up, input_img,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);

        VkImageMemoryBarrier b2 = b1;
        b2.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
        b2.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
        b2.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        b2.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        vkCmdPipelineBarrier(cmd,
            VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
            0, 0, NULL, 0, NULL, 1, &b2);

        CHECK(vkEndCommandBuffer(cmd));
        VkSubmitInfo si = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .commandBufferCount = 1, .pCommandBuffers = &cmd,
        };
        CHECK(vkQueueSubmit(queue, 1, &si, fence));
        VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, FENCE_TIMEOUT_NS);
        if (wr == VK_TIMEOUT) {
            fprintf(stderr, "fence timeout during upload\n");
            printf("summary errors=%u int_errors=%u fp_errors=%u TIMEOUT\n", 1u, 1u, 0u);
            return RC_TIMEOUT;
        }
        CHECK(vkResetFences(dev, 1, &fence));
        vkFreeCommandBuffers(dev, cpool, 1, &cmd);
    }

    /* ---- Run PASSES paints, hash each readback ---- */
    printf("device=%s queue_family=%u target=%ux%u passes=%u iters=%u\n",
           pdp.deviceName, qfi, IMG_W, IMG_H, passes, iters);

    uint64_t hashes[256];
    if (passes > 256) passes = 256;
    uint32_t *pass0_data = (uint32_t *)malloc((size_t)img_bytes);
    if (!pass0_data) { fprintf(stderr, "OOM\n"); return RC_FATAL; }

    uint64_t total_errors = 0;
    uint64_t total_int_errors = 0;
    uint64_t total_fp_errors = 0;
    uint32_t first_error_pass = UINT32_MAX;

    for (uint32_t pass = 0; pass < passes; ++pass) {
        struct params p = {
            .width = IMG_W, .height = IMG_H,
            .seed = 0xa5a5a5a5u,    /* fixed across passes — output should be identical */
            .iters = iters,
        };
        VkCommandBufferAllocateInfo cbai = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = cpool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = 1,
        };
        VkCommandBuffer cmd; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
        VkCommandBufferBeginInfo bbi = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        CHECK(vkBeginCommandBuffer(cmd, &bbi));

        VkClearValue clear = { .color = { .uint32 = {0, 0, 0, 0} } };
        VkRenderPassBeginInfo rpbi = {
            .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = rp, .framebuffer = fb,
            .renderArea = { {0,0}, {IMG_W, IMG_H} },
            .clearValueCount = 1, .pClearValues = &clear,
        };
        vkCmdBeginRenderPass(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, gp);
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &ds, 0, NULL);
        vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_FRAGMENT_BIT, 0, sizeof p, &p);
        vkCmdDraw(cmd, 3, 1, 0, 0);
        vkCmdEndRenderPass(cmd);

        /* Copy color image -> staging download buffer */
        VkBufferImageCopy bic = {
            .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .imageExtent = { IMG_W, IMG_H, 1 },
        };
        vkCmdCopyImageToBuffer(cmd, color_img,
            VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, stage_down, 1, &bic);

        VkBufferMemoryBarrier bmb = {
            .sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
            .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
            .dstAccessMask = VK_ACCESS_HOST_READ_BIT,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .buffer = stage_down, .offset = 0, .size = VK_WHOLE_SIZE,
        };
        vkCmdPipelineBarrier(cmd,
            VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
            0, 0, NULL, 1, &bmb, 0, NULL);

        CHECK(vkEndCommandBuffer(cmd));

        VkSubmitInfo si = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .commandBufferCount = 1, .pCommandBuffers = &cmd,
        };
        double t0 = now_sec();
        CHECK(vkQueueSubmit(queue, 1, &si, fence));
        VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, FENCE_TIMEOUT_NS);
        double t1 = now_sec();
        if (wr == VK_TIMEOUT) {
            fprintf(stderr, "fence timeout in pass %u\n", pass);
            printf("summary errors=%u int_errors=%u fp_errors=%u TIMEOUT\n",
                   1u, 1u, 0u);
            return RC_TIMEOUT;
        }
        CHECK(vkResetFences(dev, 1, &fence));

        /* Hash readback */
        uint64_t h = fnv1a64(stage_down_map, (size_t)img_bytes);
        hashes[pass] = h;

        uint64_t pass_errors = 0, pass_ie = 0, pass_fe = 0;

        if (pass == 0) {
            memcpy(pass0_data, stage_down_map, (size_t)img_bytes);

            /* CPU golden check on 256 deterministic sample points. */
            for (uint32_t s = 0; s < 256; ++s) {
                uint32_t px = (s * 1664525u + 1013904223u) % IMG_W;
                uint32_t py = (s * 22695477u + 1u)         % IMG_H;
                uint32_t idx = py * IMG_W + px;
                uint32_t want_x, want_y, want_fp, want_idx;
                cpu_golden(px, py, input_cpu, &p, &want_x, &want_y, &want_fp, &want_idx);
                uint32_t got_x   = ((uint32_t *)stage_down_map)[idx * 4u + 0u];
                uint32_t got_y   = ((uint32_t *)stage_down_map)[idx * 4u + 1u];
                uint32_t got_fp  = ((uint32_t *)stage_down_map)[idx * 4u + 2u];
                uint32_t got_idx = ((uint32_t *)stage_down_map)[idx * 4u + 3u];
                if (got_x != want_x) { pass_errors++; pass_ie++;
                    if (pass_ie <= 8) fprintf(stderr,
                        "int.x mismatch pass=0 pix=(%u,%u) got=0x%08x want=0x%08x\n",
                        px, py, got_x, want_x); }
                if (got_y != want_y) { pass_errors++; pass_ie++;
                    if (pass_ie <= 8) fprintf(stderr,
                        "int.y mismatch pass=0 pix=(%u,%u) got=0x%08x want=0x%08x\n",
                        px, py, got_y, want_y); }
                if (got_idx != want_idx) { pass_errors++; pass_ie++;
                    if (pass_ie <= 8) fprintf(stderr,
                        "idx mismatch pass=0 pix=(%u,%u) got=0x%08x want=0x%08x\n",
                        px, py, got_idx, want_idx); }
                uint32_t ulp = fp32_ulp(got_fp, want_fp);
                if (ulp > (iters / 3u + 2u)) { pass_errors++; pass_fe++;
                    if (pass_fe <= 8) fprintf(stderr,
                        "fp mismatch pass=0 pix=(%u,%u) got=0x%08x want=0x%08x ulp=%u\n",
                        px, py, got_fp, want_fp, ulp); }
            }
        } else {
            /* Determinism check: compare full image vs pass 0. */
            const uint32_t *got = (const uint32_t *)stage_down_map;
            const uint32_t *want = pass0_data;
            uint64_t mismatches = 0;
            for (size_t k = 0; k < (size_t)img_bytes / sizeof(uint32_t); ++k) {
                if (got[k] != want[k]) {
                    mismatches++;
                    if (mismatches <= 8) fprintf(stderr,
                        "nondet pass=%u word=%zu got=0x%08x want=0x%08x\n",
                        pass, k, got[k], want[k]);
                }
            }
            pass_errors += mismatches;
            /* Words at offset %4 == 2 are fp32 results; rest are int. */
            for (size_t k = 0; k < (size_t)img_bytes / sizeof(uint32_t); ++k) {
                if (got[k] != want[k]) {
                    if ((k & 3u) == 2u) pass_fe++; else pass_ie++;
                }
            }
        }

        printf("pass=%u dispatch_sec=%.3f hash=0x%016" PRIx64 " errors=%" PRIu64
               " int_errors=%" PRIu64 " fp_errors=%" PRIu64 "\n",
               pass, t1 - t0, h, pass_errors, pass_ie, pass_fe);

        if (pass_errors && first_error_pass == UINT32_MAX) first_error_pass = pass;
        total_errors += pass_errors;
        total_int_errors += pass_ie;
        total_fp_errors  += pass_fe;
        vkFreeCommandBuffers(dev, cpool, 1, &cmd);
    }

    /* Report hash divergence summary. */
    uint64_t distinct = 1;
    for (uint32_t i = 1; i < passes; ++i) {
        uint64_t seen = 0;
        for (uint32_t j = 0; j < i; ++j) if (hashes[j] == hashes[i]) { seen = 1; break; }
        if (!seen) distinct++;
    }

    printf("summary pixels=%u passes=%u distinct_hashes=%" PRIu64
           " errors=%" PRIu64 " int_errors=%" PRIu64 " fp_errors=%" PRIu64 "\n",
           IMG_W * IMG_H, passes, distinct,
           total_errors, total_int_errors, total_fp_errors);
    if (first_error_pass != UINT32_MAX)
        printf("first_error_pass=%u\n", first_error_pass);

    free(pass0_data);
    vkDestroyFence(dev, fence, NULL);
    vkDestroyCommandPool(dev, cpool, NULL);
    vkDestroyDescriptorPool(dev, dpool, NULL);
    vkDestroyPipeline(dev, gp, NULL);
    vkDestroyShaderModule(dev, vmod, NULL);
    vkDestroyShaderModule(dev, fmod, NULL);
    vkDestroyPipelineLayout(dev, pl, NULL);
    vkDestroyDescriptorSetLayout(dev, dsl, NULL);
    vkDestroyFramebuffer(dev, fb, NULL);
    vkDestroyRenderPass(dev, rp, NULL);
    vkDestroySampler(dev, sampler, NULL);
    vkDestroyImageView(dev, input_view, NULL);
    vkDestroyImage(dev, input_img, NULL);
    vkFreeMemory(dev, input_mem, NULL);
    vkDestroyImageView(dev, color_view, NULL);
    vkDestroyImage(dev, color_img, NULL);
    vkFreeMemory(dev, color_mem, NULL);
    vkUnmapMemory(dev, stage_up_mem);  vkFreeMemory(dev, stage_up_mem, NULL);  vkDestroyBuffer(dev, stage_up, NULL);
    vkUnmapMemory(dev, stage_down_mem); vkFreeMemory(dev, stage_down_mem, NULL); vkDestroyBuffer(dev, stage_down, NULL);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(inst, NULL);

    return total_errors ? RC_ERROR : 0;
}
C

echo "Compiling graphics verifier..."
glslangValidator -V "$TMPDIR/bc250_gfx_verify.vert" -o "$TMPDIR/bc250_gfx_verify.vert.spv" >/dev/null
glslangValidator -V "$TMPDIR/bc250_gfx_verify.frag" -o "$TMPDIR/bc250_gfx_verify.frag.spv" >/dev/null
gcc -std=c11 -O2 -Wall -Wextra -o "$TMPDIR/bc250_gfx_verify" \
    "$TMPDIR/bc250_gfx_verify.c" -lvulkan -lm

echo "Running BC-250 graphics verifier..."
"$TMPDIR/bc250_gfx_verify" \
    "$TMPDIR/bc250_gfx_verify.vert.spv" \
    "$TMPDIR/bc250_gfx_verify.frag.spv" \
    "$PASSES" "$ITERS"
