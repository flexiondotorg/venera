// Stage 4b: Metal compute on Venus (and the command buffer the render encoder of 4c shares). Buffers, command queues and buffers, compute and blit encoders, compute
// pipelines. Deliberately simple: every buffer is host-visible coherent memory (the host GPU is integrated), a command
// buffer is one VkCommandBuffer submitted at commit, a full memory barrier follows every command, and completion is a
// VkFence waited on a background queue.
//
// Kernel dispatch follows the translator's contract (metal2vulkan docs/HOWTO.md, "Configure the stage interface"):
// `[[buffer(n)]]` is set 0 binding n, the local size is specialization constants 0..2, and a ThreadsDynamic kernel
// reads a 48-byte push-constant block (thread grid, thread base, threadgroup base, threadgroup grid) per region of
// KernelDispatch::plan (full groups, then the partial tail of each dimension with its own local size).
#include <os/lock.h>
#include <smmintrin.h>
#include <sys/stat.h>
#include <time.h>
extern os_unfair_lock gVgSurfaceSync;   // VGMTLTexture.m: surface sync state (round 21)
#import "objects.h"
#import <CommonCrypto/CommonDigest.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>

// ---- MTLBuffer ---------------------------------------------------------------------------------------------------


static void vg_tint_backing(id buffer, VGMTLCommandBuffer *cmd, const char *op, NSUInteger off, NSUInteger size) {
    if ([buffer isKindOfClass:[VGMTLBuffer class]] && ((VGMTLBuffer *)buffer)->_tintBacking && vg_tint_record()) {
        if (cmd) {
            cmd->_tintBuffer = YES;
        }
        vglog("tintbuf %s cb%p vkcb%p buf%p off%lu size%lu", op, cmd, cmd ? cmd->_cb : VK_NULL_HANDLE,
              buffer, (unsigned long)off, (unsigned long)size);
    }
}
@implementation VGMTLBuffer
- (instancetype)init {
    if ((self = [super init])) {
        _uses = dispatch_group_create();
    }
    return self;
}
- (BOOL)isComplete { return dispatch_group_wait(_uses, DISPATCH_TIME_NOW) == 0; }
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)identity { return KERN_SUCCESS; }   // memory accounting (5d)
// The blob resource of this buffer's memory, for tools (5c: tools/blobtest).
- (uint32_t)vgResId { return _b.subChunk ? 0 : vg_memory_res_id(_b.memory); }   // a shared chunk's is no buffer's
@synthesize label = _label;
- (id<MTLDevice>)device { return _dev; }
- (void)dealloc {
    if (_tintBacking && vg_tint_record()) {
        vglog("tintbuf free buf%p vkbuf%p", self, _b.buffer);
    }
    vg_staging_put(&_b);   // back to the pool: a command buffer that used it holds it until it is done (5c round 6)
    if (_deallocator) {
        _deallocator(_host, _length);
    }
}
- (void *)contents {
    vg_tint_backing(self, nil, "map", 0, _length);
    return _host ? _host : _b.map;
}
// Textures over the buffer's memory (public, and Core Animation's tiled / linear SPI).
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr {
    return vg_new_buffer_texture(self, d, offset, bpr);
}
- (id<MTLTexture>)newTiledTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr {
    return vg_new_buffer_texture(self, d, offset, bpr);
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset
                                      bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi {
    return vg_new_buffer_texture(self, d, offset, bpr);
}
// Metal's own no-copy path makes [[buffer class] alloc] and sends this (seen from WindowServer, 5b).
- (instancetype)initStandinWithDevice:(id<MTLDevice>)device bytesNoCopy:(void *)pointer length:(NSUInteger)length
                          deallocator:(void (^)(void *, NSUInteger))deallocator {
    if ((self = [self init])) {
        if (vg_vulkan_init() || vg_staging_get(length ? length : 4, &_b)) {
            return nil;
        }
        _length = length;
        _dev = device;
        _host = pointer;
        _deallocator = deallocator;
        if (pointer) {
            memcpy(_b.map, pointer, length);
        } else {
            memset(_b.map, 0, length);   // pooled memory: as new
        }
    }
    return self;
}
- (NSUInteger)length { return _length; }
- (NSUInteger)allocatedSize { return (NSUInteger)_b.size; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options >> MTLResourceStorageModeShift) & 0xf); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_options & 0xf); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (void)didModifyRange:(NSRange)range {
    vg_tint_backing(self, nil, "modified", range.location, range.length);
}
- (uint64_t)gpuAddress { return 0; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return vg_purgeable(self, state); }
- (BOOL)isAliasable { return vg_heap_aliasable(self); }
- (void)makeAliasable { vg_heap_make_aliasable(self); }
- (id<MTLHeap>)heap { return vg_heap_of(self); }
- (NSUInteger)heapOffset { return vg_heap_offset_of(self); }
@end

id<MTLBuffer> vg_new_buffer(id<MTLDevice> device, NSUInteger length, MTLResourceOptions options, const void *bytes) {
    if (vg_vulkan_init()) {
        return nil;
    }
    VGMTLBuffer *b = [VGMTLBuffer new];
    if (vg_staging_get(length ? length : 4, &b->_b)) {   // pooled (5c round 6)
        return nil;
    }
    b->_length = length;
    b->_options = options;
    b->_dev = device;
    if (bytes) {
        memcpy(b->_b.map, bytes, length);
    } else {
        memset(b->_b.map, 0, length);   // pooled memory: as new (Metal's new buffers read as zeros)
    }
    return b;
}

id<MTLBuffer> vg_new_buffer_nocopy(id<MTLDevice> device, void *pointer, NSUInteger length, MTLResourceOptions options,
                                   void (^deallocator)(void *, NSUInteger)) {
    VGMTLBuffer *b = (VGMTLBuffer *)vg_new_buffer(device, length, options, pointer);
    if (b) {
        b->_host = pointer;
        b->_deallocator = deallocator;
    }
    return b;
}

// ---- SPIR-V: what each binding of a set is ----------------------------------------------------------------------

// Reads OpDecorate DescriptorSet/Binding/Block/BufferBlock, the pointer and image types and OpVariable:
// StorageBuffer (and Uniform+BufferBlock) -> storage buffer, Uniform -> uniform buffer, UniformConstant of
// OpTypeImage -> sampled (Sampled 1) or storage (Sampled 2) image, OpTypeSampler -> sampler,
// OpTypeSampledImage -> combined. Arrays of descriptors are refused with a message; push constants aren't
// bindings (vg_spirv_has_push_constants).
int vg_spirv_bindings(NSData *spv, uint32_t wantSet, vg_binding *out, int max, NSString **error) {
    const uint32_t *w = spv.bytes;
    size_t n = spv.length / 4;
    if (n < 5 || w[0] != 0x07230203) {
        *error = @"not SPIR-V";
        return -1;
    }
    size_t bound = w[3];
    uint32_t *set = calloc(bound, 4), *bind = calloc(bound, 4), *ptrType = calloc(bound, 4);
    uint8_t *block = calloc(bound, 1), *hasBind = calloc(bound, 1), *kind = calloc(bound, 1);
    typedef struct { uint32_t id, type, cls; } var;
    var *vars = calloc(bound, sizeof(var));
    size_t nvars = 0;
    enum { kImageSampled = 1, kImageStorage, kSampler, kSampledImage, kArray };
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (!len || i + len > n) {
            break;
        }
        uint32_t id = len > 1 ? w[i + 1] : 0;
        if (op == 71 && len >= 3 && id < bound) {   // OpDecorate id decoration [value]
            uint32_t d = w[i + 2];
            if (d == 34 && len >= 4) {
                set[id] = w[i + 3];
            } else if (d == 33 && len >= 4) {
                bind[id] = w[i + 3];
                hasBind[id] = 1;
            } else if (d == 2) {
                block[id] = 1;
            } else if (d == 3) {
                block[id] = 2;
            }
        } else if (op == 32 && len >= 4 && id < bound) {   // OpTypePointer result class type
            ptrType[id] = w[i + 3];
        } else if (op == 25 && len >= 9 && id < bound) {   // OpTypeImage result sampledType dim depth arrayed ms sampled format
            kind[id] = w[i + 7] == 2 ? kImageStorage : kImageSampled;
        } else if (op == 26 && id < bound) {
            kind[id] = kSampler;
        } else if (op == 27 && id < bound) {
            kind[id] = kSampledImage;
        } else if ((op == 28 || op == 29) && id < bound) {   // OpTypeArray / OpTypeRuntimeArray
            kind[id] = kArray;
        } else if (op == 59 && len >= 4 && w[i + 2] < bound) {   // OpVariable type result class
            vars[nvars++] = (var){w[i + 2], w[i + 1], w[i + 3]};
        }
        i += len;
    }
    int count = 0, rc = *error ? -1 : 0;
    for (size_t v = 0; v < nvars && !rc; v++) {
        uint32_t id = vars[v].id;
        if (!hasBind[id]) {
            continue;
        }
        if (set[id] == 3 && bind[id] >= 192 && bind[id] < 200) {
            continue;   // [[color(n)]] framebuffer fetch: its own set, made by the render code (VGMTLRender.m)
        }
        if (set[id] != wantSet || bind[id] >= 640) {   // the bindless heap (set 2) or the buffer address table (640+)
            *error = [NSString stringWithFormat:@"the module uses set %u binding %u (bindless heap / address table): "
                                                @"not supported yet", set[id], bind[id]];
            rc = -1;
            break;
        }
        uint32_t pointee = vars[v].type < bound ? ptrType[vars[v].type] : 0;
        uint8_t k = pointee < bound ? kind[pointee] : 0;
        VkDescriptorType t;
        if (vars[v].cls == 12) {   // StorageBuffer
            t = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        } else if (vars[v].cls == 2) {   // Uniform
            t = (pointee < bound && block[pointee] == 2) ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER : VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        } else if (vars[v].cls == 0 && k == kImageSampled) {
            t = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        } else if (vars[v].cls == 0 && k == kImageStorage) {
            t = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        } else if (vars[v].cls == 0 && k == kSampler) {
            t = VK_DESCRIPTOR_TYPE_SAMPLER;
        } else if (vars[v].cls == 0 && k == kSampledImage) {
            t = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        } else {
            *error = [NSString stringWithFormat:@"binding %u (storage class %u, kind %u) not supported yet", bind[id],
                                                vars[v].cls, k];
            rc = -1;
            break;
        }
        if (count < max) {
            out[count++] = (vg_binding){bind[id], t, VK_NULL_HANDLE};
        }
    }
    free(set), free(bind), free(ptrType), free(block), free(hasBind), free(kind), free(vars);
    return rc ? -1 : count;
}

BOOL vg_spirv_has_push_constants(NSData *spv) {
    const uint32_t *w = spv.bytes;
    size_t n = spv.length / 4;
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (!len || i + len > n) {
            break;
        }
        if (op == 59 && len >= 4 && w[i + 3] == 9) {   // OpVariable ... PushConstant
            return YES;
        }
        i += len;
    }
    return NO;
}

NSData *vg_spirv_retarget_set(NSData *spv, uint32_t newSet) {
    NSMutableData *m = [spv mutableCopy];
    uint32_t *w = m.mutableBytes;
    size_t n = m.length / 4;
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (!len || i + len > n) {
            break;
        }
        if (op == 71 && len >= 4 && w[i + 2] == 34 && w[i + 3] == 0) {
            w[i + 3] = newSet;
        }
        i += len;
    }
    return m;
}

// A fragment module for a pipeline drawing into a luminance-alpha surface's texture (vg_texture_make_la): each 4-wide
// output at one of `locations` (a bit per location; Index 1, a dual-source blend's second color, left alone) stores
// (r, a, b, a), so the target's green keeps the fragment's alpha, as Apple's GPUs keep an LA surface's. nil if an
// output there is written in pieces (an access chain) or isn't 4 wide.
NSData *vg_spirv_alpha_to_green(NSData *spv, uint32_t locations) {
    const uint32_t *w = spv.bytes;
    size_t n = spv.length / 4;
    if (n < 5) {
        return nil;
    }
    uint32_t bound = w[3];
    if (!bound || bound > (1u << 22)) {
        return nil;
    }
    // per id: its Location (~0 none), a vector type's width, an Output pointer type's pointee, the 4-wide type stored
    // through a chosen output; flags: Index 1, chosen
    uint32_t *loc = malloc(sizeof(uint32_t) * bound * 4);
    uint8_t *flags = calloc(bound, 1);
    if (!loc || !flags) {
        free(loc);
        free(flags);
        return nil;
    }
    uint32_t *vecCount = loc + bound, *ptrType = loc + 2 * (size_t)bound, *vecOf4 = loc + 3 * (size_t)bound;
    memset(loc, 0xff, sizeof(uint32_t) * bound);
    memset(vecCount, 0, sizeof(uint32_t) * bound * 3);
    NSData *result = nil;
    NSMutableData *out = nil;
    BOOL any = NO;
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if (!len || i + len > n) {
            goto done;
        }
        if (op == 71 && len >= 4 && w[i + 1] < bound && w[i + 2] == 30) {   // OpDecorate Location
            loc[w[i + 1]] = w[i + 3];
        } else if (op == 71 && len >= 4 && w[i + 1] < bound && w[i + 2] == 32 && w[i + 3] == 1) {   // Index 1
            flags[w[i + 1]] |= 1;
        } else if (op == 23 && len >= 4 && w[i + 1] < bound) {   // OpTypeVector
            vecCount[w[i + 1]] = w[i + 3];
        } else if (op == 32 && len >= 4 && w[i + 1] < bound && w[i + 2] == 3) {   // OpTypePointer Output
            ptrType[w[i + 1]] = w[i + 3];
        } else if (op == 59 && len >= 4 && w[i + 2] < bound && w[i + 3] == 3) {   // OpVariable Output
            uint32_t v = w[i + 2], l = loc[v];
            if (l < 32 && (locations & (1u << l)) && !(flags[v] & 1)) {
                uint32_t pt = w[i + 1] < bound ? ptrType[w[i + 1]] : 0;
                if (!pt || vecCount[pt] != 4) {
                    goto done;
                }
                vecOf4[v] = pt;
                flags[v] |= 2;
            }
        }
        i += len;
    }
#define VG_TARGET(id) ((id) < w[3] && (flags[id] & 2))
    out = [NSMutableData dataWithCapacity:spv.length + 64];
    [out appendBytes:w length:5 * 4];
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
        if ((op == 65 || op == 66 || op == 67) && len >= 4 && VG_TARGET(w[i + 3])) {
            goto done;   // an access chain into the output: a piece of it written
        }
        if (op == 62 && len >= 3 && VG_TARGET(w[i + 1])) {   // OpStore %output %value: shuffle the value first
            uint32_t id = bound++;
            const uint32_t sh[9] = {9u << 16 | 79, vecOf4[w[i + 1]], id, w[i + 2], w[i + 2], 0, 3, 2, 3};
            [out appendBytes:sh length:sizeof(sh)];
            NSMutableData *st = [NSMutableData dataWithBytes:w + i length:len * 4];
            ((uint32_t *)st.mutableBytes)[2] = id;
            [out appendData:st];
            any = YES;
        } else {
            [out appendBytes:w + i length:len * 4];
        }
        i += len;
    }
#undef VG_TARGET
    if (!any) {
        result = spv;   // nothing stored there
        goto done;
    }
    ((uint32_t *)out.mutableBytes)[3] = bound;
    result = out;
done:
    free(loc);
    free(flags);
    return result;
}

// ---- descriptors from a stage's argument tables ------------------------------------------------------------------

// What an unbound slot reads (5b): Metal tolerates a declared resource the draw never touches (Core Animation's
// specialized shaders keep declarations whose uses folded away); Vulkan needs something valid in the descriptor.
// A zeroed 64 KB buffer, a 1x1 transparent 2D texture, a linear clamp sampler.
static VkBuffer vg_dummy_buffer(void) {
    static vg_buffer b;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!vg_buffer_create(65536, &b)) {
            memset(b.map, 0, 65536);
        }
    });
    return b.buffer;
}
static VGMTLTexture *vg_dummy_texture(id<MTLDevice> dev) {
    static VGMTLTexture *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:1
                                                                                    height:1
                                                                                 mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        t = (VGMTLTexture *)vg_new_texture(dev, d);
        uint32_t zero = 0;
        [t replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];
    });
    return t;
}
static VkSampler vg_dummy_sampler(void) {
    static VkSampler s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        VkSamplerCreateInfo ci = {VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        ci.magFilter = ci.minFilter = VK_FILTER_LINEAR;
        ci.addressModeU = ci.addressModeV = ci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        ci.maxLod = 1000.0f;
        gVk.vkCreateSampler(gVk.device, &ci, NULL, &s);
    });
    return s;
}
static void vg_unbound(NSString *who, const char *what, int slot) {
    static int logged = 0;
    if (logged++ < 10) {
        vglog("%s: nothing bound at %s(%d): a placeholder instead", who.UTF8String, what, slot);
    }
}

// Descriptor pools recycled between command buffers (5c round 4): reset when a command buffer completes, instead of
// destroyed and created again per command buffer.
static pthread_mutex_t gPoolsLock = PTHREAD_MUTEX_INITIALIZER;
static VkDescriptorPool gFreePools[128];
static int gFreePoolCount;
static VkDescriptorPool vg_pool_get(void) {
    VkDescriptorPool p = VK_NULL_HANDLE;
    pthread_mutex_lock(&gPoolsLock);
    if (gFreePoolCount) {
        p = gFreePools[--gFreePoolCount];
    }
    pthread_mutex_unlock(&gPoolsLock);
    return p;
}
static void vg_pool_put(VkDescriptorPool p) {
    gVk.vkResetDescriptorPool(gVk.device, p, 0);
    pthread_mutex_lock(&gPoolsLock);
    if (gFreePoolCount < 128) {
        gFreePools[gFreePoolCount++] = p;
        p = VK_NULL_HANDLE;
    }
    pthread_mutex_unlock(&gPoolsLock);
    if (p) {
        gVk.vkDestroyDescriptorPool(gVk.device, p, NULL);
    }
}

// Descriptor sets are remembered per command buffer by what they hold (5c round 4): Core Animation's draws often bind
// exactly what the previous draw of the same pipeline bound, and every allocation + update is commands Venus' host
// thread decodes and replays (~8 ms of host CPU per WindowServer frame before the GPU even started).
enum { kVGMemoEntries = 16 };
typedef struct {
    VkDescriptorSetLayout dsl;
    int n;
    uint64_t sig[64 * 3];
    VkDescriptorSet set;
} vg_set_memo;

VkDescriptorSet vg_write_set(VGMTLCommandBuffer *cmd, VkDescriptorSetLayout dsl, const vg_binding *bindings, int n,
                             const vg_stage_bindings *t, NSString *who) {
    VkDescriptorSet set = VK_NULL_HANDLE;   // allocated once we know no remembered set has the same contents
    VkDescriptorBufferInfo binfo[64];
    VkDescriptorImageInfo iinfo[64];
    VkWriteDescriptorSet writes[64];
    for (int i = 0; i < n && i < 64; i++) {
        uint32_t b = bindings[i].binding;
        VkDescriptorType type = bindings[i].type;
        writes[i] = (VkWriteDescriptorSet){VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, NULL, set, b, 0, 1, type, NULL, NULL, NULL};
        if (type == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER || type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER) {
            VkDeviceSize range = VK_WHOLE_SIZE;
            if (type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER) {
                range = MIN((VkDeviceSize)gVk.props.limits.maxUniformBufferRange, 65536);
            }
            if (b >= kVGMaxBufferSlots || !t->buf[b]) {
                vg_unbound(who, "buffer", (int)b);
                binfo[i] = (VkDescriptorBufferInfo){vg_dummy_buffer(), 0, VK_WHOLE_SIZE};
            } else {
                binfo[i] = (VkDescriptorBufferInfo){t->buf[b], t->off[b], range};
                VkDeviceSize al = type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER ? gVk.props.limits.minUniformBufferOffsetAlignment
                                                                            : gVk.props.limits.minStorageBufferOffsetAlignment;
                static int said;
                if (al && t->off[b] % al && said < 20) {
                    said++;
                    vglog("%s: buffer(%u) at offset %llu, not a multiple of the device's %llu (%s)", who.UTF8String, b,
                          (unsigned long long)t->off[b], (unsigned long long)al,
                          type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER ? "uniform" : "storage");
                }
            }
            writes[i].pBufferInfo = &binfo[i];
            continue;
        }
        uint32_t slot;
        if (type == VK_DESCRIPTOR_TYPE_SAMPLER && bindings[i].fixed) {
            iinfo[i] = (VkDescriptorImageInfo){bindings[i].fixed, VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED};
        } else if (type == VK_DESCRIPTOR_TYPE_SAMPLER) {
            slot = b - kVGSamplerBase;
            if (b < kVGSamplerBase || slot >= kVGMaxSamplerSlots || !t->smp[slot]) {
                vg_unbound(who, "sampler", (int)b - kVGSamplerBase);
                iinfo[i] = (VkDescriptorImageInfo){vg_dummy_sampler(), VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED};
            } else {
                iinfo[i] = (VkDescriptorImageInfo){t->smp[slot]->_sampler, VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED};
            }
        } else {
            uint32_t base = type == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE ? kVGStorageTextureBase : kVGTextureBase;
            slot = b - base;
            VGMTLTexture *tex = (b >= base && slot < kVGMaxTextureSlots) ? t->tex[slot] : nil;
            if (!tex && type == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE) {
                vg_unbound(who, "texture", (int)b - (int)base);
                tex = vg_dummy_texture(cmd.device);
            }
            if (!tex) {
                [cmd fail:[NSString stringWithFormat:@"%@: nothing bound at texture(%d)", who, (int)b - (int)base]];
                return VK_NULL_HANDLE;
            }
            VkImageLayout layout = VK_IMAGE_LAYOUT_GENERAL;
            for (uint32_t f = 0; f < cmd->_nfeedback; f++) {   // an attachment of the open pass, read in place (5d)
                if (cmd->_feedbackImages[f] == tex->_image) {
                    layout = VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT;
                }
            }
            VkImageView view = type == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE && tex->_sampleView
                                   ? vg_la_sample_view(tex) : tex->_view;
            iinfo[i] = (VkDescriptorImageInfo){VK_NULL_HANDLE, view, layout};
            vg_tint_buffer(tex, cmd, type == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE ? "storage" : "sample",
                           iinfo[i].imageView, 0);
            if (type == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE && slot == 3 && vg_mask_size(tex->_width, tex->_height) &&
                !strcmp(getprogname(), "WindowServer") && vg_synclog()) {
                VGMTLTexture *root = tex->_parent ?: tex;
                vglog("synclog mask bind: cb %p t3 binding %u surface %u tex %p root %p image %p view %p pf%lu vk%d",
                      cmd, b, root->_surface ? IOSurfaceGetID(root->_surface) : 0, tex, root, tex->_image,
                      iinfo[i].imageView, (unsigned long)tex->_pixelFormat, tex->_format);
            }
            if (type == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE && !strcmp(getprogname(), "iconservicesagent") && vg_synclog()) {
                VGMTLTexture *root = tex->_parent ?: tex;
                if (root->_surface && IOSurfaceGetPixelFormat(root->_surface) == 'LA08') {
                    MTLTextureSwizzleChannels s = tex->_swz;
                    vglog("synclog tint sample: cb %p %s b%u s%u tex %p root %p pf%lu usage%lx swz%u,%u,%u,%u view=%s",
                          cmd, who.UTF8String, b, IOSurfaceGetID(root->_surface), tex, root, (unsigned long)tex->_pixelFormat,
                          (unsigned long)tex->_usage, (unsigned)s.red, (unsigned)s.green, (unsigned)s.blue, (unsigned)s.alpha,
                          iinfo[i].imageView == tex->_sampleView && tex->_sampleView ? "LA" : "ordinary");
                }
            }
            if (type == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) {
                [cmd fail:[NSString stringWithFormat:@"%@: combined image-samplers aren't supported yet", who]];
                return VK_NULL_HANDLE;
            }
        }
        writes[i].pImageInfo = &iinfo[i];
    }
    // the contents, as compared against the remembered sets
    int m = MIN(n, 64);
    uint64_t sig[64 * 3];
    for (int i = 0; i < m; i++) {
        if (writes[i].pBufferInfo) {
            sig[3 * i] = (uint64_t)binfo[i].buffer, sig[3 * i + 1] = binfo[i].offset, sig[3 * i + 2] = binfo[i].range;
        } else {
            sig[3 * i] = (uint64_t)iinfo[i].sampler, sig[3 * i + 1] = (uint64_t)iinfo[i].imageView,
                    sig[3 * i + 2] = writes[i].descriptorType | (uint64_t)iinfo[i].imageLayout << 32;
        }
    }
    if (!cmd->_setMemo) {
        cmd->_setMemo = calloc(kVGMemoEntries, sizeof(vg_set_memo));
    }
    vg_set_memo *memo = cmd->_setMemo;
    for (int e = 0; memo && e < kVGMemoEntries; e++) {
        if (memo[e].set && memo[e].dsl == dsl && memo[e].n == m && !memcmp(memo[e].sig, sig, sizeof(uint64_t) * 3 * m)) {
            vg_perf(VG_PERF_SET_REUSED, 0, 0);
            return memo[e].set;
        }
    }
    set = [cmd allocSet:dsl];
    if (!set) {
        [cmd fail:@"no descriptor set"];
        return VK_NULL_HANDLE;
    }
    for (int i = 0; i < m; i++) {
        writes[i].dstSet = set;
    }
    gVk.vkUpdateDescriptorSets(gVk.device, (uint32_t)m, writes, 0, NULL);
    vg_perf(VG_PERF_SET_WRITTEN, 0, 0);
    if (memo) {
        vg_set_memo *e = &memo[cmd->_setMemoNext++ % kVGMemoEntries];
        e->dsl = dsl, e->n = m, e->set = set;
        memcpy(e->sig, sig, sizeof(uint64_t) * 3 * m);
    }
    return set;
}

// ---- MTLComputePipelineState -------------------------------------------------------------------------------------

// One translation (the threadgroup-memory lengths are baked into the SPIR-V) and its layout; pipelines per local size.
@interface VGComputeVariant : NSObject {
@public
    VkShaderModule module;
    char tileSHA[2 * CC_SHA256_DIGEST_LENGTH + 1];
    VkDescriptorSetLayout dsl;
    VkPipelineLayout layout;
    vg_binding bindings[64];
    int nbindings;
    NSMutableDictionary<NSString *, NSValue *> *pipelines;   // "x,y,z" -> VkPipeline
}
@end
@implementation VGComputeVariant
- (void)dealloc {
    // The command buffer retains the pipeline state, which owns these variants, through completion.
    for (NSValue *pipeline in pipelines.objectEnumerator) {
        gVk.vkDestroyPipeline(gVk.device, (VkPipeline)pipeline.pointerValue, NULL);
    }
    if (layout) {
        gVk.vkDestroyPipelineLayout(gVk.device, layout, NULL);
    }
    if (dsl) {
        gVk.vkDestroyDescriptorSetLayout(gVk.device, dsl, NULL);
    }
    if (module) {
        gVk.vkDestroyShaderModule(gVk.device, module, NULL);
    }
}
@end

@interface VGMTLComputePipelineState : NSObject <MTLComputePipelineState> {
@public
    NSString *_ll;
    NSDictionary<NSNumber *, NSData *> *_fc;
    NSDictionary *_reflection;
    NSString *_name;
    BOOL _dynamic;          // ThreadsDynamic: the 48-byte region block at _pushOffset; otherwise Workgroups
    uint32_t _pushOffset;
    uint32_t _maxThreads;
    BOOL _noop;             // a [[stage_in]] kernel with no layout it can read: dispatches do nothing (see below)
    NSData *_stageIn;       // its stage-input layout, as the translator takes it (nil: none)
    uint32_t _stageInSlot;  // the buffer slot the translator gave the [[stage_in]] parameter
    uint32_t _stageInBuffer;   // the application's buffer it reads (the layout's buffer index)
    uint64_t _writes;       // the buffer slots the kernel writes (bit n: buffer(n))
    NSMutableDictionary<NSString *, VGComputeVariant *> *_variants;   // threadgroup-length key -> variant
    NSObject *_lock;
    id<MTLDevice> _dev;
}
@property(readonly) id<MTLDevice> device;
@property(readonly) NSString *label;
@end

@implementation VGMTLComputePipelineState
@synthesize label = _label;
- (id<MTLDevice>)device { return _dev; }
// Callers divide by these (VFX's RGMTLComputeCommandEncoderDispatchOnGrid1D rounds the thread count to a multiple of
// the width: a 0 there killed Setup Assistant at its Memoji step with SIGFPE), so neither is ever 0, and the width
// never exceeds the limit.
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _maxThreads ? _maxThreads : 1024; }
- (NSUInteger)threadExecutionWidth { return _maxThreads && _maxThreads < 32 ? _maxThreads : 32; }   // Metal's simdgroup width, which the translator keeps
- (NSUInteger)staticThreadgroupMemoryLength { return 0; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
- (MTLResourceID)gpuResourceID { return (MTLResourceID){0}; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)d { return 0; }

- (VGComputeVariant *)variantFor:(const uint32_t *)tg error:(NSString **)error {
    NSMutableString *key = [NSMutableString string];
    for (int i = 0; i < kVGMaxThreadgroupSlots; i++) {
        if (tg[i]) {
            [key appendFormat:@"%d=%u,", i, tg[i]];
        }
    }
    @synchronized(_lock) {
        VGComputeVariant *v = _variants[key];
        if (v) {
            return v;
        }
        uint64_t t0 = mach_absolute_time();
        void vg_translate_set_stage_in(const uint32_t *words, uint32_t count);
        vg_translate_set_stage_in(_stageIn.bytes, (uint32_t)(_stageIn.length / 4));
        NSData *spv = vg_translate(_ll, "kernel", _fc, tg, kVGMaxThreadgroupSlots, error);
        vg_translate_set_stage_in(NULL, 0);
        if (!spv) {
            return nil;
        }
        v = [VGComputeVariant new];
        if (vg_calltrace() && [_name isEqualToString:@"VTMTSComputeFunction"] && spv.length <= UINT32_MAX) {
            const char *trace = getenv("VGMTL_TILETRACE");
            if (trace && !strcmp(trace, "1") && !strcmp(getprogname(), "sips")) {
                unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256(spv.bytes, (CC_LONG)spv.length, digest);
                for (size_t i = 0; i < sizeof(digest); i++) {
                    snprintf(v->tileSHA + 2 * i, 3, "%02x", digest[i]);
                }
            }
        }
        v->pipelines = [NSMutableDictionary dictionary];
        v->nbindings = vg_spirv_bindings(spv, 0, v->bindings, 64, error);
        if (v->nbindings < 0) {
            return nil;
        }
        for (int i = 0; i < v->nbindings; i++) {
            if (v->bindings[i].type == VK_DESCRIPTOR_TYPE_SAMPLER) {   // constexpr samplers, from the (cached) reflection
                vg_apply_static_samplers(_reflection, v->bindings, v->nbindings);
                break;
            }
        }
        VkShaderModuleCreateInfo smci = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, NULL, 0, spv.length, spv.bytes};
        VkShaderModule module = VK_NULL_HANDLE;
        VkResult r = gVk.vkCreateShaderModule(gVk.device, &smci, NULL, &module);
        VkDescriptorSetLayoutBinding lb[64];
        for (int i = 0; i < v->nbindings; i++) {
            lb[i] = (VkDescriptorSetLayoutBinding){v->bindings[i].binding, v->bindings[i].type, 1,
                                                   VK_SHADER_STAGE_COMPUTE_BIT, NULL};
        }
        VkDescriptorSetLayoutCreateInfo dci = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0,
                                               (uint32_t)v->nbindings, lb};
        if (r == VK_SUCCESS) {
            v->module = module;
            VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
            r = gVk.vkCreateDescriptorSetLayout(gVk.device, &dci, NULL, &dsl);
            if (r == VK_SUCCESS) {
                v->dsl = dsl;
            }
        }
        VkPushConstantRange pcr = {VK_SHADER_STAGE_COMPUTE_BIT, 0, _pushOffset + 48};
        VkPipelineLayoutCreateInfo plci = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, NULL, 0, 1, &v->dsl,
                                           _dynamic ? 1u : 0u, &pcr};
        if (r == VK_SUCCESS) {
            VkPipelineLayout layout = VK_NULL_HANDLE;
            r = gVk.vkCreatePipelineLayout(gVk.device, &plci, NULL, &layout);
            if (r == VK_SUCCESS) {
                v->layout = layout;
            }
        }
        if (r != VK_SUCCESS) {
            *error = [NSString stringWithFormat:@"shader module / layout: VkResult %d", r];
            return nil;
        }
        vglog("pipeline %s: translated (%s) to %lu bytes of SPIR-V, %d bindings, in %.1f ms", _name.UTF8String,
              key.length ? key.UTF8String : "no threadgroup memory", (unsigned long)spv.length, v->nbindings,
              (mach_absolute_time() - t0) / 1e6);
        _variants[key] = v;
        return v;
    }
}

- (VkPipeline)pipelineFor:(VGComputeVariant *)v local:(const uint32_t *)ls error:(NSString **)error {
    NSString *key = [NSString stringWithFormat:@"%u,%u,%u", ls[0], ls[1], ls[2]];
    @synchronized(_lock) {
        NSValue *have = v->pipelines[key];
        if (have) {
            return (VkPipeline)have.pointerValue;
        }
        VkSpecializationMapEntry me[3] = {{0, 0, 4}, {1, 4, 4}, {2, 8, 4}};
        VkSpecializationInfo si = {3, me, 12, ls};
        VkComputePipelineCreateInfo cpci = {VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
        cpci.stage = (VkPipelineShaderStageCreateInfo){VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0,
                                                       VK_SHADER_STAGE_COMPUTE_BIT, v->module, "main", &si};
        cpci.layout = v->layout;
        VkPipeline p = VK_NULL_HANDLE;
        uint64_t t0 = mach_absolute_time();
        VkResult r = gVk.vkCreateComputePipelines(gVk.device, VK_NULL_HANDLE, 1, &cpci, NULL, &p);
        if (r != VK_SUCCESS) {
            if (p) {
                gVk.vkDestroyPipeline(gVk.device, p, NULL);
            }
            *error = [NSString stringWithFormat:@"vkCreateComputePipelines %d", r];
            return VK_NULL_HANDLE;
        }
        vglog("pipeline %s: local size %s built in %.1f ms", _name.UTF8String, key.UTF8String,
              (mach_absolute_time() - t0) / 1e6);
        v->pipelines[key] = [NSValue valueWithPointer:p];
        return p;
    }
}
@end

// A compute pipeline's stage-input layout in the words nvmtl_translate_set_kernel_stage_in reads (NullMoth's
// nvmtl_stage_in_words): attributes (index, buffer, offset, format), then the layouts of the buffers they name (buffer,
// stride, step function, rate). Venera's kernels read one buffer for their [[stage_in]]: *buffer is it, or the reason.
static NSString *vg_stage_in_words(MTLStageInputOutputDescriptor *sd, NSMutableData *words, uint32_t *buffer) {
    uint32_t a[1 + 16 * 4 + 1 + 31 * 4], n = 1, na = 0, b = UINT32_MAX;
    for (NSUInteger i = 0; i < 16; i++) {
        MTLAttributeDescriptor *at = [sd.attributes objectAtIndexedSubscript:i];
        if (at.format == MTLAttributeFormatInvalid) {
            continue;
        }
        if (at.bufferIndex >= 31) {
            return [NSString stringWithFormat:@"stage-in attribute %lu uses buffer %lu", (unsigned long)i, (unsigned long)at.bufferIndex];
        }
        if (b != UINT32_MAX && b != at.bufferIndex) {
            return @"stage-in attributes in more than one buffer";
        }
        b = (uint32_t)at.bufferIndex;
        a[n++] = (uint32_t)i;
        a[n++] = b;
        a[n++] = (uint32_t)at.offset;
        a[n++] = (uint32_t)at.format;
        na++;
    }
    if (!na) {
        return @"a stage-input descriptor with no attributes";
    }
    a[0] = na;
    MTLBufferLayoutDescriptor *ly = [sd.layouts objectAtIndexedSubscript:b];
    a[n++] = 1;
    a[n++] = b;
    a[n++] = (uint32_t)ly.stride;
    a[n++] = (uint32_t)ly.stepFunction;
    a[n++] = (uint32_t)ly.stepRate;
    [words appendBytes:a length:n * sizeof(a[0])];
    *buffer = b;
    return nil;
}

id<MTLComputePipelineState> vg_new_compute_pipeline_sd(id<MTLDevice> device, id<MTLFunction> function,
                                                      MTLStageInputOutputDescriptor *stageIn, NSError **error);
id<MTLComputePipelineState> vg_new_compute_pipeline(id<MTLDevice> device, id<MTLFunction> function, NSError **error) {
    return vg_new_compute_pipeline_sd(device, function, nil, error);
}
id<MTLComputePipelineState> vg_new_compute_pipeline_sd(id<MTLDevice> device, id<MTLFunction> function,
                                                      MTLStageInputOutputDescriptor *stageIn, NSError **error) {
    if (error) {
        *error = nil;
    }
    NSString *why = nil;
    NSDictionary *refl = nil;
    if (![(NSObject *)function respondsToSelector:@selector(vgLL)] || ![[(NSObject *)function vgStage] isEqual:@"kernel"]) {
        why = @"not a VirtioGPUMetal kernel function";
    } else if (vg_vulkan_init()) {
        why = @"Venus is down";
    } else {
        refl = vg_reflect([(NSObject *)function vgLL], "kernel", [(NSObject *)function vgFC], &why);
    }
    VGMTLComputePipelineState *p = nil;
    if (refl) {
        p = [VGMTLComputePipelineState new];
        p->_dev = device;
        p->_name = function.name;
        p->_ll = [(NSObject *)function vgLL];
        p->_fc = [(NSObject *)function vgFC];
        p->_reflection = refl;
        p->_variants = [NSMutableDictionary dictionary];
        p->_lock = [NSObject new];
        id kd = refl[@"kernel_dispatch"];
        if ([kd isKindOfClass:[NSDictionary class]] && kd[@"ThreadsDynamic"]) {
            p->_dynamic = YES;
            p->_pushOffset = [kd[@"ThreadsDynamic"][@"offset"] unsignedIntValue];
        } else if ([kd isKindOfClass:[NSString class]] && [kd isEqual:@"Workgroups"]) {
            p->_dynamic = NO;
        } else {
            why = [NSString stringWithFormat:@"kernel dispatch %@ not supported yet", kd];
            p = nil;
        }
        id mx = refl[@"max_work_group_size"];
        if (p) {
            p->_maxThreads = [mx isKindOfClass:[NSNumber class]] && [mx unsignedIntValue] ? MIN([mx unsignedIntValue], 1024u) : 1024u;
            if ([mx isKindOfClass:[NSNumber class]] && [mx unsignedIntValue] < 32) {
                vglog("compute pipeline %s: max_work_group_size %u (0 = unknown: 1024)", p->_name ? p->_name.UTF8String : "?",
                      [mx unsignedIntValue]);
            }
        }
        BOOL stageInBound = NO;
        uint32_t stageInSlot = 0;
        for (NSDictionary *b in refl[@"bindings"]) {
            NSString *kind = b[@"kind"];
            if ([kind isEqual:@"KernelStageInput"]) {
                stageInBound = YES;
                stageInSlot = [b[@"metal_index"] unsignedIntValue];
            } else if (p && [kind isEqual:@"Buffer"] && [b[@"metal_index"] unsignedIntValue] < 64 &&
                       [@[ @"ReadWrite", @"WriteOnly", @"Storage" ] containsObject:b[@"access"] ?: @""]) {
                p->_writes |= 1ull << [b[@"metal_index"] unsignedIntValue];
            } else if (p && ![@[ @"Buffer", @"ThreadgroupBuffer", @"Texture", @"StorageImage", @"Sampler", @"StaticSampler" ] containsObject:kind]) {
                why = [NSString stringWithFormat:@"binding kind %@ not supported yet", kind];
                p = nil;
            }
        }
        // A kernel reading [[stage_in]]: translated with the pipeline's stage-input layout, it reads its attributes
        // from the application's buffer (the layout's), which each dispatch puts in the slot the translator gave the
        // parameter. Without a layout it can read (none, or attributes in more than one buffer) it gets a pipeline
        // whose dispatches do nothing rather than none: VFX (AvatarKit's Memoji stickers in Setup Assistant)
        // dispatches on the pipeline without checking it and divided by a nil one's thread width (SIGFPE).
        if (p && stageInBound) {
            NSMutableData *words = [NSMutableData data];
            uint32_t buffer = 0;
            NSString *bad = stageIn ? vg_stage_in_words(stageIn, words, &buffer) : @"no stage-input descriptor";
            if (bad) {
                p->_noop = YES;
                vglog("pipeline %s: [[stage_in]] with %s: its dispatches do nothing", function.name.UTF8String, bad.UTF8String);
            } else {
                p->_stageIn = words;
                p->_stageInSlot = stageInSlot;
                p->_stageInBuffer = buffer;
                NSMutableString *w = [NSMutableString string];
                for (NSUInteger i = 0; i < words.length / 4; i++) {
                    [w appendFormat:@"%s%u", i ? " " : "", ((const uint32_t *)words.bytes)[i]];
                }
                vglog("pipeline %s: [[stage_in]] from buffer %u (slot %u), layout [%s], index buffer %lu type %lu",
                      function.name.UTF8String, buffer, stageInSlot, w.UTF8String, (unsigned long)stageIn.indexBufferIndex,
                      (unsigned long)stageIn.indexType);
            }
        }
    }
    if (!p) {
        vglog("pipeline %s: refused: %s", function.name.UTF8String, why.UTF8String);
        if (error) {
            *error = [NSError errorWithDomain:@"VirtioGPUMetal" code:1 userInfo:@{NSLocalizedDescriptionKey : why ?: @"?"}];
        }
    }
    return p;
}

// ---- MTLCommandBuffer and encoders -----------------------------------------------------------------------------

@class VGMTLCommandQueue;

// Command buffers of one queue run in the order they were enqueued, as Metal's do: -enqueue (or -commit, for one not
// enqueued) takes the next place on the queue, and a command buffer committed while one ahead of it is still
// uncommitted waits, without holding up its thread, until that one is committed; the commit that fills the gap then
// submits the waiting ones after it. Committed in the opposite order of their enqueues, two command buffers used to
// run in commit order (the later one's writes were overwritten by the earlier one's). Each queue keeps its own order:
// one waiting for an uncommitted place holds up no other queue.
// They complete in that order on the queue's serial queue (one VkQueue runs them in that order anyway), and their
// completed handlers run in that order on the caller's completion queue when it set one (Core Animation does,
// -setCompletionQueue:, and keeps fence bookkeeping that isn't safe from concurrent handlers).
@interface VGMTLCommandQueue : NSObject <MTLCommandQueue> {
@public
    dispatch_queue_t _serial;
    dispatch_queue_t _userCompletion;
    VGMTLCommandBuffer *_lastCommitted;   // for completing in queue order (see submitInOrder)
    pthread_mutex_t _order;
    uint64_t _nextTicket, _nextSubmit;
    NSMutableDictionary<NSNumber *, id> *_ready;   // committed (or dropped: NSNull) places after the next to submit
    BOOL _draining;                                // a thread is submitting this queue's ready command buffers
}
- (uint64_t)vg_reserve;
- (void)vg_ready:(id)cb ticket:(uint64_t)ticket;
@property(readonly) id<MTLDevice> device;
@property(copy, atomic) NSString *label;
@end

@implementation VGMTLCommandQueue
@synthesize device = _device, label = _label;
// Priorities (5d: Core Image, WebKit): one Vulkan queue, so accepted and not applied.
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority { return YES; }
- (NSUInteger)getGPUPriority { return 0; }
- (NSUInteger)getBackgroundGPUPriority { return 0; }
- (instancetype)initWithDevice:(id<MTLDevice>)device {
    if ((self = [super init])) {
        _device = device;
        pthread_mutex_init(&_order, NULL);
        _ready = [NSMutableDictionary dictionary];
        // USER_INTERACTIVE (5c round 3): Venus waits for a fence with short sleeps, which macOS stretches at lower
        // classes; completions gate what WindowServer shows next.
        _serial = dispatch_queue_create("local.homelab.VirtioGPUMetal.completion",
                                        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                                QOS_CLASS_USER_INTERACTIVE, 0));
        [self setCompletionQueue:nil];
    }
    return self;
}
// The queue's handlers run on: marked, so a wait called from it (or from a queue that targets it) can tell (see
// vg_waiting_on_handlers).
static char kVGCompletionQueueKey;
- (void)setCompletionQueue:(dispatch_queue_t)q {
    // A handler can wait for a later command buffer on this queue. Order callbacks separately
    // from fence waits and status updates so that the later command buffer can still finish.
    if (!q) {
        q = dispatch_queue_create("local.homelab.VirtioGPUMetal.handlers",
                                  dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                          QOS_CLASS_USER_INTERACTIVE, 0));
    }
    _userCompletion = q;
    dispatch_queue_set_specific(q, &kVGCompletionQueueKey, (__bridge void *)q, NULL);
}
- (uint64_t)vg_reserve {
    pthread_mutex_lock(&_order);
    uint64_t t = _nextTicket++;
    pthread_mutex_unlock(&_order);
    return t;
}
// A place is ready: its command buffer was committed (or, NSNull, released uncommitted). The first thread to find the
// next place ready submits it and every ready one after it, in order; the others return at once.
- (void)vg_ready:(id)cb ticket:(uint64_t)ticket {
    pthread_mutex_lock(&_order);
    _ready[@(ticket)] = cb;
    if (_draining) {
        pthread_mutex_unlock(&_order);
        return;
    }
    _draining = YES;
    for (;;) {
        id next = _ready[@(_nextSubmit)];
        if (!next) {
            break;
        }
        [_ready removeObjectForKey:@(_nextSubmit)];
        _nextSubmit++;
        pthread_mutex_unlock(&_order);
        if (next != [NSNull null]) {
            [(VGMTLCommandBuffer *)next submitInOrder];
        }
        next = nil;
        pthread_mutex_lock(&_order);
    }
    _draining = NO;
    pthread_mutex_unlock(&_order);
}
- (void)dealloc {
    pthread_mutex_destroy(&_order);
}
- (void)setSubmissionQueue:(dispatch_queue_t)q { }
- (void)setGPUPriority:(NSUInteger)p { }
- (id<MTLCommandBuffer>)commandBuffer;
{
    VGMTLCommandBuffer *c = [VGMTLCommandBuffer new];
    [c setValue:_device forKey:@"device"];
    [c setValue:self forKey:@"commandQueue"];
    VGCALL("queue %p commandBuffer -> %p", self, c);
    return c;
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)d { return [self commandBuffer]; }
- (void)insertDebugCaptureBoundary { }
@end

id<MTLCommandQueue> vg_new_queue(id<MTLDevice> device) {
    return vg_vulkan_init() ? nil : [[VGMTLCommandQueue alloc] initWithDevice:device];
}

@implementation VGEncoder
@synthesize device = _device, label = _label;
- (instancetype)initWithCommandBuffer:(VGMTLCommandBuffer *)cmd {
    if ((self = [super init])) {
        _owner = cmd;
        _device = cmd.device;
    }
    return self;
}
- (void)endEncoding {
    VGCALL("encoder %p (%s) endEncoding", self, object_getClassName(self));
    vg_callstack("endEncoding");
}
// Fences (5d): nothing to do. Every encoder ends with a full barrier and every queue submits to the one Vulkan queue in
// order, so whatever a fence orders is already ordered.
- (void)updateFence:(id<MTLFence>)fence { }
- (void)waitForFence:(id<MTLFence>)fence { }
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages { }
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages { }
- (uint64_t)globalTraceObjectID { return 0; }
- (void)insertDebugSignpost:(NSString *)s { }
- (void)pushDebugGroup:(NSString *)s { }
- (void)popDebugGroup { }
@end

VkBuffer vg_vkbuffer(id<MTLBuffer> b) {
    if (![(NSObject *)b isKindOfClass:[VGMTLBuffer class]]) {
        return VK_NULL_HANDLE;
    }
    VGMTLBuffer *vb = (VGMTLBuffer *)b;
    if (vb->_host) {
        memcpy(vb->_b.map, vb->_host, vb->_length);   // a no-copy buffer: what the CPU wrote, at bind time
    }
    return vb->_b.buffer;
}

@interface VGComputeEncoder : VGEncoder <MTLComputeCommandEncoder> {
@public
    VGMTLComputePipelineState *_pso;
    vg_stage_bindings _t;
    VkDeviceSize _tileStart;
    NSUInteger _tileBytes;   // Zero for setBuffer, NSUIntegerMax for a failed upload.
    NSUInteger _len[kVGMaxBufferSlots];   // each bound buffer's length (for a misaligned offset's copy)
    uint32_t _tg[kVGMaxThreadgroupSlots];
}
@end

@implementation VGComputeEncoder
- (MTLDispatchType)dispatchType { return MTLDispatchTypeSerial; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
    _pso = (VGMTLComputePipelineState *)state;
    if (state) {
        [_owner->_keep addObject:state];
    }
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index >= kVGMaxBufferSlots) {
        return;
    }
    _t.buf[index] = vg_vkbuffer(buffer);
    _t.off[index] = offset;
    _len[index] = buffer.length;
    if (!index) {
        _tileStart = offset;
        _tileBytes = 0;
    }
    if (buffer) {
        [_owner->_keep addObject:buffer];
    }
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (index < kVGMaxTextureSlots) {
        _t.tex[index] = [(NSObject *)texture isKindOfClass:[VGMTLTexture class]] ? (VGMTLTexture *)texture : nil;
        if (texture) {
            [_owner->_keep addObject:texture];
            if (!vg_surface_pull(_t.tex[index])) {
                [_owner fail:@"could not pull IOSurface for compute texture"];
                return;
            }
            if (texture.usage & MTLTextureUsageShaderWrite) {
                vg_cmd_wrote(_owner, _t.tex[index]);
            }
        }
    }
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (index < kVGMaxSamplerSlots) {
        _t.smp[index] = (VGMTLSamplerState *)sampler;
        if (sampler) {
            [_owner->_keep addObject:sampler];
        }
    }
}
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index < kVGMaxBufferSlots) {
        _t.off[index] = offset;
    }
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained[])buffers offsets:(const NSUInteger[])offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) {
        [self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
    }
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (index >= kVGMaxBufferSlots) {
        return;
    }
    if (!index) {
        _tileBytes = NSUIntegerMax;
    }
    if (![_owner upload:bytes length:length buffer:&_t.buf[index] offset:&_t.off[index]]) {
        [_owner fail:@"setBytes: no upload memory"];
    } else if (!index && bytes && length) {
        _tileStart = _t.off[0];
        _tileBytes = length;
    }
    _len[index] = (NSUInteger)_t.off[index] + length;
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    if (index < kVGMaxThreadgroupSlots) {
        _tg[index] = (uint32_t)length;
    }
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { }
- (void)useResources:(const id<MTLResource> __unsafe_unretained[])r count:(NSUInteger)n usage:(MTLResourceUsage)u { }
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope { }   // every dispatch is followed by a full barrier
// [[stage_in]] kernels do nothing yet (their pipeline says why): their region is accepted
- (void)setStageInRegion:(MTLRegion)region { }
- (void)setStageInRegionWithIndirectBuffer:(id<MTLBuffer>)buffer indirectBufferOffset:(NSUInteger)offset { }
- (void)memoryBarrierWithResources:(const id<MTLResource> __unsafe_unretained[])r count:(NSUInteger)n { }

// The translator's KernelDispatch::plan, here: per dimension the full groups, then the tail as one smaller group.
- (void)dispatchGrid:(MTLSize)threads local:(MTLSize)tptg {
    VGCALL("cb %p dispatch %s %lux%lux%lu local %lux%lux%lu", _owner, _pso ? _pso->_name.UTF8String : "(no pipeline)",
           (unsigned long)threads.width, (unsigned long)threads.height, (unsigned long)threads.depth,
           (unsigned long)tptg.width, (unsigned long)tptg.height, (unsigned long)tptg.depth);
    if (!_pso) {
        [_owner fail:@"dispatch without a compute pipeline"];
        return;
    }
    if (_pso->_noop) {
        return;   // a [[stage_in]] kernel (see its pipeline)
    }
    const vg_buffer *params = NULL;
    // Sequoia 24H326: check the source transform used to sample odd columns of a 4:2:2 image.
    if (vg_calltrace() && _t.buf[0] && [_pso->_name isEqualToString:@"VTMTSComputeFunction"]) {
        const vg_buffer *b = NULL;
        for (int i = 0; i < _owner->_narena; i++) {
            if (_owner->_arena[i].buffer == _t.buf[0]) {
                b = &_owner->_arena[i];
                if (_tileBytes && _tileStart <= _len[0] && _tileBytes == _len[0] - _tileStart) {
                    params = b;
                }
            }
        }
        for (id obj in _owner->_keep) {
            if ([obj isKindOfClass:[VGMTLBuffer class]] && ((VGMTLBuffer *)obj)->_b.buffer == _t.buf[0]) {
                b = &((VGMTLBuffer *)obj)->_b;
                if (!_tileBytes && !((VGMTLBuffer *)obj)->_host && _len[0] == ((VGMTLBuffer *)obj)->_length) {
                    params = b;
                }
            }
        }
        VkDeviceSize offset = _t.off[0];
        if (b && b->map && offset <= _len[0] && _len[0] <= b->size && _len[0] - offset >= 56) {
            float m[6];
            memcpy(m, (const uint8_t *)b->map + offset + 32, sizeof(m));
            vglog("affine0: %a %a %a %a %a %a", m[0], m[1], m[2], m[3], m[4], m[5]);
        } else {
            vglog("affine0: no mapped input");
        }
    }
    uint32_t grid[3] = {(uint32_t)threads.width, (uint32_t)threads.height, (uint32_t)threads.depth};
    uint32_t nominal[3] = {(uint32_t)tptg.width, (uint32_t)tptg.height, (uint32_t)tptg.depth};
    if (!grid[0] || !grid[1] || !grid[2]) {
        return;
    }
    if (!nominal[0] || !nominal[1] || !nominal[2] || (uint64_t)nominal[0] * nominal[1] * nominal[2] > _pso->_maxThreads) {
        [_owner fail:[NSString stringWithFormat:@"threadgroup %ux%ux%u", nominal[0], nominal[1], nominal[2]]];
        return;
    }
    NSString *why = nil;
    VGComputeVariant *v = [_pso variantFor:_tg error:&why];
    if (!v || ![_owner begin]) {
        [_owner fail:why ?: @"no command buffer"];
        return;
    }
    // One descriptor set for every region: the same resources. A [[stage_in]] kernel reads the application's buffer
    // (its layout's) from the slot the translator gave the parameter.
    VkBuffer keepBuf = VK_NULL_HANDLE;
    VkDeviceSize keepOff = 0;
    BOOL moved = _pso->_stageIn && _pso->_stageInSlot < kVGMaxBufferSlots && _pso->_stageInBuffer < kVGMaxBufferSlots;
    if (v->tileSHA[0] && !moved) {
        VGMTLTexture *view = _t.tex[2], *root = view;
        while (root && root->_parent) {
            root = root->_parent;
        }
        VkDeviceSize off = _t.off[0];
        vglog("tile cb %p sha256=%s tex2=%p %lux%lu root=%p %lux%lu surface=%u off=%llu length=%lu source=%s",
              _owner, v->tileSHA, view, view ? view->_width : 0, view ? view->_height : 0, root,
              root ? root->_width : 0, root ? root->_height : 0, root && root->_surface ? IOSurfaceGetID(root->_surface) : 0,
              (unsigned long long)off, _len[0], !params ? "unknown" : _tileBytes ? "setBytes" : "setBuffer");
        // Sequoia and Tahoe have the same destination header. Record only its encode-time values.
        if (view && grid[0] == 128 && grid[1] == 256 && grid[2] == 1 &&
            nominal[0] == 32 && nominal[1] == 32 && nominal[2] == 1 &&
            params && params->map && off == _tileStart && off <= _len[0] && _len[0] <= params->size &&
            (_len[0] - off == 512 || _len[0] - off == 1000)) {
            uint32_t size[2];
            int32_t xy[2];
            memcpy(size, (const uint8_t *)params->map + off, sizeof(size));
            memcpy(xy, (const uint8_t *)params->map + off + 8, sizeof(xy));
            vglog("tile cb %p dst=%ux%u offset=%d,%d", _owner, size[0], size[1], xy[0], xy[1]);
            // Only this Tahoe 422f module has the verified source layout and sampler pairing.
            if (!_tileBytes && !off && _len[0] == 1000 &&
                !strcmp(v->tileSHA, "7370706eb4426c9dbb81200f9449e2bd7fda3931697a0b9d9ab31469a511bbd2")) {
                float f[6] = {0};
                memcpy(f, (const uint8_t *)params->map + off + 56, 2 * sizeof(float));
                memcpy(f + 2, (const uint8_t *)params->map + off + 80, 4 * sizeof(float));
                vglog("tile cb %p b0 txTy=%a,%a sxSy=%a,%a oxOy=%a,%a", _owner, f[0], f[1], f[2], f[3], f[4], f[5]);
                for (int i = 0; i < 6; i++) {
                    ((volatile float *)f)[i] = 0;
                }
                for (int i = 0; i < v->nbindings; i++) {
                    vg_binding b = v->bindings[i];
                    if (b.type != VK_DESCRIPTOR_TYPE_SAMPLER || b.binding != kVGSamplerBase + 1) {
                        continue;
                    }
                    // Match vg_write_set: a fixed sampler takes precedence over the app's slot 1.
                    VGMTLSamplerState *s = b.fixed ? vg_debug_fixed_sampler(b.fixed) : _t.smp[1];
                    const char *source = b.fixed ? "fixed" : "app1";
                    if (!b.fixed && !s) {
                        vglog("tile cb %p b161=dummy metal=none vkNorm=1 vkMinMagMip=1,1,0 vkUVW=2,2,2", _owner);
                    } else if (![s isKindOfClass:[VGMTLSamplerState class]] || !s->_tileValid) {
                        vglog("tile cb %p b161=%s unavailable", _owner, source);
                    } else {
                        vglog("tile cb %p b161=%s metalNorm=%u metalMinMagMip=%u,%u,%u metalSTR=%u,%u,%u "
                              "vkNorm=%u vkMinMagMip=%u,%u,%u vkUVW=%u,%u,%u",
                              _owner, source, !(b.fixed ? s->_dbgStaticPixel : s->_dbgPixel),
                              s->_tileMin, s->_tileMag, s->_tileMip, s->_tileS, s->_tileT, s->_tileR,
                              !s->_dbgPixel, s->_dbgMin, s->_dbgMag, s->_dbgMip, s->_dbgU, s->_dbgV, s->_tileW);
                    }
                    break;
                }
            }
        } else {
            vglog("tile cb %p dst=unavailable", _owner);
        }
    }
    if (moved) {
        keepBuf = _t.buf[_pso->_stageInSlot];
        keepOff = _t.off[_pso->_stageInSlot];
        _t.buf[_pso->_stageInSlot] = _t.buf[_pso->_stageInBuffer];
        _t.off[_pso->_stageInSlot] = _t.off[_pso->_stageInBuffer];
    }
    // A buffer bound at an offset the device can't take (Metal allows any multiple of the data's size: the Memoji's
    // blend-shape kernels read 16-bit indices at offsets of 2 mod 4, and Intel's Vulkan wants 4) is copied, from its
    // offset to its end, to scratch memory that is aligned, and bound there; one the kernel writes is copied back
    // after the dispatch.
    struct { uint32_t slot; VkBuffer buf, tmp; VkDeviceSize off, tmpOff, size; } fix[8];
    int nfix = 0;
    VkBuffer fixKeepBuf[8];
    VkDeviceSize fixKeepOff[8];
    for (int i = 0; i < v->nbindings && nfix < 8; i++) {
        uint32_t b = v->bindings[i].binding;
        VkDescriptorType type = v->bindings[i].type;
        if ((type != VK_DESCRIPTOR_TYPE_STORAGE_BUFFER && type != VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER) ||
            b >= kVGMaxBufferSlots || !_t.buf[b]) {
            continue;
        }
        VkDeviceSize al = type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER ? gVk.props.limits.minUniformBufferOffsetAlignment
                                                                    : gVk.props.limits.minStorageBufferOffsetAlignment;
        NSUInteger len = moved && b == _pso->_stageInSlot ? _len[_pso->_stageInBuffer] : _len[b];
        if (!al || !(_t.off[b] % al) || len <= _t.off[b] || len - _t.off[b] > (16u << 20)) {
            continue;
        }
        VkDeviceSize size = len - _t.off[b], tmpOff = 0;
        VkBuffer tmp = VK_NULL_HANDLE;
        if (![_owner scratch:size buffer:&tmp offset:&tmpOff]) {
            break;
        }
        fix[nfix].slot = b, fix[nfix].buf = _t.buf[b], fix[nfix].off = _t.off[b];
        fix[nfix].tmp = tmp, fix[nfix].tmpOff = tmpOff, fix[nfix].size = size;
        VkBufferCopy region = {_t.off[b], tmpOff, size};
        gVk.vkCmdCopyBuffer(_owner->_cb, _t.buf[b], tmp, 1, &region);
        fixKeepBuf[nfix] = _t.buf[b], fixKeepOff[nfix] = _t.off[b];
        _t.buf[b] = tmp, _t.off[b] = tmpOff;
        nfix++;
    }
    if (nfix) {
        [_owner barrier];
    }
    VkDescriptorSet set = vg_write_set(_owner, v->dsl, v->bindings, v->nbindings, &_t, _pso->_name);
    for (int f = nfix - 1; f >= 0; f--) {
        _t.buf[fix[f].slot] = fixKeepBuf[f], _t.off[fix[f].slot] = fixKeepOff[f];
    }
    if (moved) {
        _t.buf[_pso->_stageInSlot] = keepBuf;
        _t.off[_pso->_stageInSlot] = keepOff;
    }
    if (!set) {
        return;
    }
    uint32_t groups[3];
    for (int d = 0; d < 3; d++) {
        groups[d] = (grid[d] + nominal[d] - 1) / nominal[d];
    }
    for (unsigned mask = 0; mask < 8; mask++) {
        uint32_t local[3], count[3], tbase[3] = {0}, gbase[3] = {0};
        BOOL nonempty = YES;
        for (int d = 0; d < 3; d++) {
            uint32_t full = grid[d] / nominal[d], tail = grid[d] % nominal[d];
            local[d] = nominal[d];
            if (!(mask & (1u << d))) {
                count[d] = full;
            } else if (!tail) {
                nonempty = NO;
                count[d] = 0;
            } else {
                local[d] = tail;
                count[d] = 1;
                tbase[d] = full * nominal[d];
                gbase[d] = full;
            }
            nonempty = nonempty && count[d];
        }
        if (!nonempty) {
            continue;
        }
        if (!_pso->_dynamic && mask) {
            [_owner fail:@"a whole-workgroup kernel dispatched with a partial threadgroup"];
            return;
        }
        VkPipeline p = [_pso pipelineFor:v local:local error:&why];
        if (!p) {
            [_owner fail:why];
            return;
        }
        gVk.vkCmdBindPipeline(_owner->_cb, VK_PIPELINE_BIND_POINT_COMPUTE, p);
        gVk.vkCmdBindDescriptorSets(_owner->_cb, VK_PIPELINE_BIND_POINT_COMPUTE, v->layout, 0, 1, &set, 0, NULL);
        if (_pso->_dynamic) {
            uint32_t pc[12] = {grid[0], grid[1], grid[2], tbase[0], tbase[1], tbase[2],
                               gbase[0], gbase[1], gbase[2], groups[0], groups[1], groups[2]};
            gVk.vkCmdPushConstants(_owner->_cb, v->layout, VK_SHADER_STAGE_COMPUTE_BIT, _pso->_pushOffset, sizeof(pc), pc);
        }
        gVk.vkCmdDispatch(_owner->_cb, count[0], count[1], count[2]);
    }
    [_owner barrier];
    BOOL back = NO;
    for (int f = 0; f < nfix; f++) {
        if (fix[f].slot < 64 && (_pso->_writes >> fix[f].slot & 1)) {
            VkBufferCopy region = {fix[f].tmpOff, fix[f].off, fix[f].size};
            gVk.vkCmdCopyBuffer(_owner->_cb, fix[f].tmp, fix[f].buf, 1, &region);
            back = YES;
        }
    }
    if (back) {
        [_owner barrier];
    }
}
- (void)dispatchThreads:(MTLSize)threads threadsPerThreadgroup:(MTLSize)tptg {
    [self dispatchGrid:threads local:tptg];
}
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)tptg {
    [self dispatchGrid:MTLSizeMake(groups.width * tptg.width, groups.height * tptg.height, groups.depth * tptg.depth)
                 local:tptg];
}
@end

@interface VGBlitEncoder : VGEncoder <MTLBlitCommandEncoder>
@end

@implementation VGBlitEncoder
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)dst
     destinationOffset:(NSUInteger)doff size:(NSUInteger)size {
    VkBuffer s = vg_vkbuffer(src), d = vg_vkbuffer(dst);
    if (!s || !d || ![_owner begin]) {
        [_owner fail:@"copyFromBuffer: not our buffers"];
        return;
    }
    [_owner->_keep addObject:src];
    [_owner->_keep addObject:dst];
    if (size) {
        VkBufferCopy region = {so, doff, size};
        gVk.vkCmdCopyBuffer(_owner->_cb, s, d, 1, &region);
        vg_tint_backing(dst, _owner, "buffer-copy", doff, size);
        [_owner barrier];
    }
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value {
    VkBuffer b = vg_vkbuffer(buffer);
    if (!b || ![_owner begin]) {
        [_owner fail:@"fillBuffer: not our buffer"];
        return;
    }
    if ((range.location | range.length) & 3) {
        [_owner fail:@"fillBuffer: range not 4-byte aligned (not supported yet)"];
        return;
    }
    [_owner->_keep addObject:buffer];
    if (range.length) {
        gVk.vkCmdFillBuffer(_owner->_cb, b, range.location, range.length, value * 0x01010101u);
        vg_tint_backing(buffer, _owner, "fill", range.location, range.length);
        [_owner barrier];
    }
}
- (void)synchronizeResource:(id<MTLResource>)r { VGCALL("cb %p synchronizeResource %p", _owner, r); }   // coherent memory
- (void)synchronizeTexture:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l { }
// Each level from the one above with a linear blit (5d: WebKit's canvas and WebGL). Images live in GENERAL; a barrier
// between levels orders each read after the previous write.
static VGMTLTexture *vg_blit_texture(VGMTLCommandBuffer *cmd, id<MTLTexture> t, BOOL writes);
- (void)generateMipmapsForTexture:(id<MTLTexture>)t {
    VGMTLTexture *x = vg_blit_texture(_owner, t, YES);
    if (!x || x->_mips < 2 || ![_owner begin]) {
        return;
    }
    VkCommandBuffer cb = _owner->_cb;
    [_owner barrier];
    int32_t w = (int32_t)x->_width, h = (int32_t)x->_height, d = (int32_t)MAX(x->_depth, 1);
    for (uint32_t l = 1; l < x->_mips; l++) {
        int32_t nw = MAX(w / 2, 1), nh = MAX(h / 2, 1), nd = MAX(d / 2, 1);
        VkImageBlit b = {{x->_aspect, l - 1, 0, (uint32_t)x->_layers}, {{0, 0, 0}, {w, h, d}},
                         {x->_aspect, l, 0, (uint32_t)x->_layers}, {{0, 0, 0}, {nw, nh, nd}}};
        gVk.vkCmdBlitImage(cb, x->_image, VK_IMAGE_LAYOUT_GENERAL, x->_image, VK_IMAGE_LAYOUT_GENERAL, 1, &b,
                           VK_FILTER_LINEAR);
        [_owner barrier];
        w = nw, h = nh, d = nd;
    }
}
- (uint64_t)globalTraceObjectID { return 0; }

// ---- texture copies (5b: Core Animation and MPS in WindowServer) ----
static VGMTLTexture *vg_blit_texture(VGMTLCommandBuffer *cmd, id<MTLTexture> t, BOOL writes) {
    if (![(NSObject *)t isKindOfClass:[VGMTLTexture class]]) {
        return nil;
    }
    VGMTLTexture *v = (VGMTLTexture *)t;
    [cmd->_keep addObject:v];
    // A copy into a surface may cover only part of it, and the write-back at completion writes all of it: the image
    // must hold what the surface does first, or what the CPU drew outside the copied region is overwritten with stale
    // pixels (5d: Safari's page, grown from 466 to 608 rows by a GPU copy of the old rows, lost the CPU-painted strip
    // below them for good -- a black band). A pull is nothing when the surface hasn't changed.
    if (!vg_surface_pull(v)) {
        [cmd fail:@"could not pull IOSurface for blit"];
        return nil;
    }
    if (writes) {
        vg_cmd_wrote(cmd, v);
    }
    return v;
}
static VkImageSubresourceLayers vg_layers(VGMTLTexture *t, NSUInteger slice, NSUInteger level) {
    return (VkImageSubresourceLayers){t->_aspect & ~VK_IMAGE_ASPECT_STENCIL_BIT, (uint32_t)level, (uint32_t)slice, 1};
}

// OpenGL resolves stencil via a 4x R8Uint texture. Vulkan cannot copy multisampled images to or from a buffer.
static id<MTLComputePipelineState> vg_pack_stencil;
static id<MTLRenderPipelineState> vg_unpack_stencil;
static void vg_stencil_pipelines(id<MTLDevice> dev) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *source = @"#include <metal_stdlib>\n"
                            "using namespace metal;\n"
                            "kernel void packMS(texture2d_ms<uint> t [[texture(0)]], device uint *b [[buffer(0)]],\n"
                            "                   uint2 p [[thread_position_in_grid]]) {\n"
                            "    b[p.y*t.get_width()+p.x] = t.read(p,0).x | (t.read(p,1).x<<8) |\n"
                            "                              (t.read(p,2).x<<16) | (t.read(p,3).x<<24);\n"
                            "}\n"
                            "vertex float4 coverMS(uint i [[vertex_id]]) { return float4(i==1?3:-1,i==2?3:-1,0,1); }\n"
                            "fragment uint unpackMS(float4 p [[position]], uint s [[sample_id]],\n"
                            "                       device const uint *b [[buffer(0)]], constant uint &w [[buffer(1)]]) {\n"
                            "    return (b[uint(p.y)*w+uint(p.x)]>>(s*8))&255;\n"
                            "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source options:[MTLCompileOptions new] error:&err];
        if (lib) {
            vg_pack_stencil = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"packMS"] error:&err];
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [lib newFunctionWithName:@"coverMS"];
            d.fragmentFunction = [lib newFunctionWithName:@"unpackMS"];
            d.rasterSampleCount = 4;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Uint;
            vg_unpack_stencil = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        }
        if (!vg_pack_stencil || !vg_unpack_stencil) {
            vglog("4x stencil transfer: %s", err.localizedDescription.UTF8String ?: "missing pipeline");
        }
    });
}

static BOOL vg_packed_ms4(VGMTLTexture *t, MTLOrigin origin, MTLSize size, NSUInteger bpr) {
    return t.textureType == MTLTextureType2DMultisample && t.sampleCount == 4 && !origin.x && !origin.y &&
           size.width == t.width && size.height == t.height && bpr == 4 * size.width;
}

- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)bpr
    destinationBytesPerImage:(NSUInteger)bpi options:(MTLBlitOption)opt {
    VGMTLTexture *s = vg_blit_texture(_owner, src, NO);
    VkBuffer d = vg_vkbuffer(dst);
    NSUInteger bpp = s ? vg_bytes_per_pixel(s->_pixelFormat) : 0;
    if (!s || !d || !bpp || ![_owner begin]) {
        [_owner fail:@"copyFromTexture:toBuffer: not our objects or format"];
        return;
    }
    [_owner->_keep addObject:dst];
    if ((opt & MTLBlitOptionStencilFromDepthStencil) && s->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
        vg_packed_ms4(s, so, size, bpr)) {
        vg_stencil_pipelines(self.device);
        id<MTLTexture> stencil = [s newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        if (!stencil || !vg_pack_stencil) {
            [_owner fail:@"cannot pack 4x stencil samples"];
            return;
        }
        id<MTLComputeCommandEncoder> ce = [_owner computeCommandEncoder];
        [ce setComputePipelineState:vg_pack_stencil];
        [ce setTexture:stencil atIndex:0];
        [ce setBuffer:dst offset:doff atIndex:0];
        [ce dispatchThreads:size threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        return;
    }
    VkBufferImageCopy r = {doff, (uint32_t)(bpr / bpp), bpr ? (uint32_t)(bpi / bpr) : 0, vg_layers(s, ss, sl),
                           {(int32_t)so.x, (int32_t)so.y, (int32_t)so.z},
                           {(uint32_t)size.width, (uint32_t)size.height, (uint32_t)MAX(size.depth, 1u)}};
    gVk.vkCmdCopyImageToBuffer(_owner->_cb, s->_image, VK_IMAGE_LAYOUT_GENERAL, d, 1, &r);
    vg_tint_backing(dst, _owner, "image-copy", doff, 0);   // rows, not a contiguous byte range
    [_owner barrier];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)bpr
    destinationBytesPerImage:(NSUInteger)bpi {
    [self copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size toBuffer:dst
        destinationOffset:doff destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:MTLBlitOptionNone];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)soff sourceBytesPerRow:(NSUInteger)bpr
    sourceBytesPerImage:(NSUInteger)bpi sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg
                options:(MTLBlitOption)opt {
    VkBuffer s = vg_vkbuffer(src);
    VGMTLTexture *d = vg_blit_texture(_owner, dst, NO);   // pulled; written where it lands
    if (d) {
        vg_cmd_wrote_rect(_owner, d, (int32_t)dorg.x, (int32_t)dorg.y, (int32_t)(dorg.x + size.width),
                          (int32_t)(dorg.y + size.height));
    }
    NSUInteger bpp = d ? vg_bytes_per_pixel(d->_pixelFormat) : 0;
    if (!s || !d || !bpp || ![_owner begin]) {
        [_owner fail:@"copyFromBuffer:toTexture: not our objects or format"];
        return;
    }
    [_owner->_keep addObject:src];
    if (d->_pixelFormat == MTLPixelFormatR8Uint && vg_packed_ms4(d, dorg, size, bpr)) {
        vg_stencil_pipelines(self.device);
        if (!vg_unpack_stencil) {
            [_owner fail:@"cannot unpack 4x stencil samples"];
            return;
        }
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [_owner renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:vg_unpack_stencil];
        [re setFragmentBuffer:src offset:soff atIndex:0];
        uint32_t width = (uint32_t)size.width;
        [re setFragmentBytes:&width length:sizeof(width) atIndex:1];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        return;
    }
    VkBufferImageCopy r = {soff, (uint32_t)(bpr / bpp), bpr ? (uint32_t)(bpi / bpr) : 0, vg_layers(d, ds, dl),
                           {(int32_t)dorg.x, (int32_t)dorg.y, (int32_t)dorg.z},
                           {(uint32_t)size.width, (uint32_t)size.height, (uint32_t)MAX(size.depth, 1u)}};
    if (opt & MTLBlitOptionStencilFromDepthStencil) {
        r.imageSubresource.aspectMask = VK_IMAGE_ASPECT_STENCIL_BIT;
        r.bufferRowLength = (uint32_t)bpr;   // one byte per resolved sample, not the combined format's stride
    }
    gVk.vkCmdCopyBufferToImage(_owner->_cb, s, d->_image, VK_IMAGE_LAYOUT_GENERAL, 1, &r);
    if (!dl) {
        vg_tint_buffer(d, _owner, "blit-buffer", s, soff);
    }
    [_owner barrier];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)soff sourceBytesPerRow:(NSUInteger)bpr
    sourceBytesPerImage:(NSUInteger)bpi sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg {
    [self copyFromBuffer:src sourceOffset:soff sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:size
               toTexture:dst destinationSlice:ds destinationLevel:dl destinationOrigin:dorg options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg {
    VGMTLTexture *s = vg_blit_texture(_owner, src, NO), *d = vg_blit_texture(_owner, dst, NO);
    if (!s || !d || ![_owner begin]) {
        [_owner fail:@"copyFromTexture:toTexture: not our textures"];
        return;
    }
    vg_cmd_wrote_rect(_owner, d, (int32_t)dorg.x, (int32_t)dorg.y, (int32_t)(dorg.x + size.width),
                      (int32_t)(dorg.y + size.height));
    VkImageCopy r = {vg_layers(s, ss, sl), {(int32_t)so.x, (int32_t)so.y, (int32_t)so.z}, vg_layers(d, ds, dl),
                     {(int32_t)dorg.x, (int32_t)dorg.y, (int32_t)dorg.z},
                     {(uint32_t)size.width, (uint32_t)size.height, (uint32_t)MAX(size.depth, 1u)}};
    gVk.vkCmdCopyImage(_owner->_cb, s->_image, VK_IMAGE_LAYOUT_GENERAL, d->_image, VK_IMAGE_LAYOUT_GENERAL, 1, &r);
    if (!dl) {
        vg_tint_buffer(d, _owner, "blit-image", s->_image, 0);
    }
    [_owner barrier];
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst {
    VGMTLTexture *s = (VGMTLTexture *)src;
    if (![(NSObject *)src isKindOfClass:[VGMTLTexture class]]) {
        [_owner fail:@"copyFromTexture:toTexture: not our textures"];
        return;
    }
    [self copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(s->_width, s->_height, MAX(s->_depth, 1u)) toTexture:dst destinationSlice:0
         destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
}
@end

static BOOL vg_dirty_rect(VGMTLCommandBuffer *c, VGMTLTexture *t, int32_t r[4]);

// CoreDisplay's own scanout surfaces (CreationProperties IsDisplayable): the display shows them through their twins,
// and nothing reads their CPU bytes; looked at once a texture.
// The framesig flag file (WindowServer, read at its start): after each presented frame, a signature of what the display
// shows (a 64x40 grid of pixels from the twin the kext flipped to last) and its time, logged when it changed: when a
// pane or window stops changing after a click, to time "click to usable" (round 23).
static void vg_frame_signature(void) {
    static int on = -1;
    static uint64_t last;
    if (on < 0) {
        on = vg_debug_flag("framesig");
    }
    if (!on) {
        return;
    }
    VGMTLTexture *t = vg_twinned_shown();
    const vg_buffer *tw = t ? (t->_twinUse && t->_twin2.map ? &t->_twin2 : &t->_twin) : NULL;
    if (!tw || !tw->map || !t->_width || !t->_height) {
        return;
    }
    const uint32_t *px = tw->map;
    uint64_t h = 1469598103934665603ull;
    for (NSUInteger y = 0; y < 40; y++) {
        const uint32_t *row = px + (y * t->_height / 40) * t->_width;
        for (NSUInteger x = 0; x < 64; x++) {
            h = (h ^ row[x * t->_width / 64]) * 1099511628211ull;
        }
    }
    if (h != last) {
        last = h;
        vglog("framesig %llu %016llx", (unsigned long long)clock_gettime_nsec_np(CLOCK_REALTIME), (unsigned long long)h);
    }
}

// SkyLight's "Selective Sharing" surface, written every frame while the screen is shared: a source on the GPU for
// the display stream's frames, which are what Screen Sharing reads on the CPU (ScreensharingAgent locks only the
// "DisplayStream surface N/8" ones, VM 109). Copied back to CPU memory and waited for every frame, it cost
// WindowServer most of its frame at Retina sizes (2880x1800: 20 MB a frame). No write-back and no wait now, as for a
// scanout surface; the flag file VirtioGPUMetal-selectivewriteback brings them back. Round 23.
static BOOL vg_surface_gpu_only(VGMTLTexture *t) {
    static int keep = -1;
    if (keep < 0) {
        keep = vg_debug_flag("selectivewriteback");
    }
    if (keep) {
        return NO;
    }
    if (t->_gpuOnly == 0) {
        t->_gpuOnly = -1;
        CFTypeRef nm = IOSurfaceCopyValue(t->_surface, kIOSurfaceName);
        if (nm && CFGetTypeID(nm) == CFStringGetTypeID() &&
            CFStringFind((CFStringRef)nm, CFSTR("Selective Sharing"), 0).location != kCFNotFound) {
            t->_gpuOnly = 1;
            vglog("surface %u is SkyLight's Selective Sharing: read on the GPU only, no write-back", IOSurfaceGetID(t->_surface));
        }
        if (nm) {
            CFRelease(nm);
        }
    }
    return t->_gpuOnly == 1;
}

static BOOL vg_surface_is_scanout(VGMTLTexture *t) {
    if (t->_scanout < 0) {
        t->_scanout = 0;
        CFTypeRef cp = IOSurfaceCopyValue(t->_surface, CFSTR("CreationProperties"));
        if (cp && CFGetTypeID(cp) == CFDictionaryGetTypeID()) {
            CFTypeRef d = CFDictionaryGetValue((CFDictionaryRef)cp, CFSTR("IsDisplayable"));
            t->_scanout = d && ((CFGetTypeID(d) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)d)) ||
                                (CFGetTypeID(d) == CFNumberGetTypeID() && [(__bridge NSNumber *)d boolValue]));
        }
        if (cp) {
            CFRelease(cp);
        }
    }
    return t->_scanout == 1;
}

// A later submit must not overwrite staging while the CPU copies this frame.
@interface VGWriteBack : NSObject {
@public
    vg_buffer staging;
    NSString *publication;
    BOOL stream, copied;
}
@end

@implementation VGWriteBack
- (void)dealloc {
    if (staging.buffer) {
        vg_staging_put(&staging);
    }
}
@end

// One fresh root-owned lease, removed before the first login input. Fail closed on sandbox denial.
static BOOL vg_clock_armed(void) {
    struct stat flag, console;
    if (strcmp(getprogname(), "WindowServer") ||
        lstat("/Library/GPUBundles/VirtioGPUMetal-clockrows", &flag) ||
        !S_ISREG(flag.st_mode) || flag.st_uid || (flag.st_mode & 022) || flag.st_size ||
        stat("/dev/console", &console) || !S_ISCHR(console.st_mode) || console.st_uid) {
        return NO;
    }
    time_t age = time(NULL) - flag.st_mtime;
    uint64_t now = vg_now();
    if (age < 0 || age >= 75 || (uint64_t)age >= now / 1000000000ull) {
        return NO;
    }
    static uint64_t until;
    uint64_t deadline = 0;
    __atomic_compare_exchange_n(&until, &deadline, now + (75 - age) * 1000000000ull, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
    return now < __atomic_load_n(&until, __ATOMIC_RELAXED);
}

// Sample both sides of the three observed cuts. No display bytes leave the command buffer.
static const unsigned vg_clock_y[] = {240, 281, 282, 299, 300, 347, 348, 365};
enum { VGClockRows = sizeof(vg_clock_y) / sizeof(vg_clock_y[0]), VGClockBytes = 590 * 4 };

static void vg_clock_count(const uint8_t *bgra, unsigned counts[VGClockRows]) {
    for (unsigned y = 0; y < VGClockRows; y++) {
        unsigned n = 0;
        for (unsigned x = 0; x < VGClockBytes; x += 4) {
            n += bgra[x + 2] > 78 && bgra[x + 1] > 132 && bgra[x] > 174;
        }
        counts[y] = n;
        bgra += VGClockBytes;
    }
}

static void vg_clock_probe(VGMTLCommandBuffer *cmd, VkBuffer twin, uint32_t surface, uint32_t frame, uint32_t index) {
    VGWriteBack *sample = [VGWriteBack new];
    if (!sample || vg_staging_get(VGClockRows * VGClockBytes, &sample->staging) || !sample->staging.map) {
        return;
    }
    VkBufferCopy rows[VGClockRows];
    for (unsigned i = 0; i < VGClockRows; i++) {
        rows[i] = (VkBufferCopy){(vg_clock_y[i] * 2560 + 985) * 4, i * VGClockBytes, VGClockBytes};
    }
    // Freeze the submitted twin before a subsequent frame can reuse it. The block retains only its own staging.
    [cmd barrier];
    gVk.vkCmdCopyBuffer(cmd->_cb, twin, sample->staging.buffer, VGClockRows, rows);
    [cmd barrier];
    uint64_t submitted = cmd->_submitted;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status != MTLCommandBufferStatusCompleted) {
            return;
        }
        unsigned n[VGClockRows] = {0};
        BOOL armed = vg_clock_armed();
        if (armed) {
            vg_clock_count(sample->staging.map, n);
        }
        memset(sample->staging.map, 0, VGClockRows * VGClockBytes);
        if (armed && vg_clock_armed()) {
            vglog("clockrows submit=%llu s=%u frame=%u twin=%u rows=%u,%u,%u,%u,%u,%u,%u,%u",
                  (unsigned long long)submitted, surface, frame, index, n[0], n[1], n[2], n[3], n[4], n[5], n[6], n[7]);
        }
    }];
}

// Read complete write-combined cache lines after the Vulkan fence. Keep the
// streaming loads between fences and finish the stores before IOSurfaceUnlock.
static __attribute__((target("sse4.1"))) void vg_read_lines(uint8_t *dst, const uint8_t *src, size_t bytes) {
    _mm_mfence();
    for (size_t i = 0; i < bytes; i += 64) {
        __m128i *line = (__m128i *)(src + i);
        __m128i a = _mm_stream_load_si128(line);
        __m128i b = _mm_stream_load_si128(line + 1);
        __m128i c = _mm_stream_load_si128(line + 2);
        __m128i d = _mm_stream_load_si128(line + 3);
        _mm_storeu_si128((__m128i *)(dst + i), a);
        _mm_storeu_si128((__m128i *)(dst + i + 16), b);
        _mm_storeu_si128((__m128i *)(dst + i + 32), c);
        _mm_storeu_si128((__m128i *)(dst + i + 48), d);
    }
    _mm_mfence();
}

@implementation VGMTLCommandBuffer
@synthesize device = _device, commandQueue = _commandQueue, label = _label;

- (instancetype)init {
    if ((self = [super init])) {
        _keep = [NSMutableArray array];
        _handlers = [NSMutableArray array];
        _scheduledHandlers = [NSMutableArray array];
        _done = dispatch_group_create();
        _statusSet = dispatch_group_create();
        _fenced = dispatch_group_create();
        _scheduledGroup = dispatch_group_create();
        _scheduledHandled = dispatch_group_create();
        _completedHandled = dispatch_group_create();
        _status = MTLCommandBufferStatusNotEnqueued;
        _surfacesWritten = [NSMutableSet set];
        _drawables = [NSMutableArray array];
    }
    return self;
}

// The command buffer whose handlers this thread is running (a handler that waits for its own command buffer).
static __thread __unsafe_unretained VGMTLCommandBuffer *tlRunningHandlersOf;

// waitUntilScheduled and waitUntilCompleted return once the handlers have run, as Metal's do. From where those
// handlers run -- the queue's completion queue, which is serial (Core Animation's), or one of this command buffer's
// own handlers -- they would wait for themselves; there they wait only for the status, as before.
static BOOL vg_waiting_on_handlers(VGMTLCommandBuffer *cb) {
    if (tlRunningHandlersOf == cb) {
        return NO;
    }
    if ([(NSObject *)cb.commandQueue isKindOfClass:[VGMTLCommandQueue class]]) {
        VGMTLCommandQueue *q = (VGMTLCommandQueue *)cb.commandQueue;
        if (q->_userCompletion && dispatch_get_specific(&kVGCompletionQueueKey) == (__bridge void *)q->_userCompletion) {
            return NO;
        }
    }
    return YES;
}

// Released without a commit: its place on the queue goes (Apple's driver keeps it, and the queue waits for good), and
// a command buffer encoded but never committed gives back what it holds.
- (void)dealloc {
    if (_ticketed && !_committed && [(NSObject *)_commandQueue isKindOfClass:[VGMTLCommandQueue class]]) {
        VGMTLCommandQueue *q = (VGMTLCommandQueue *)_commandQueue;
        uint64_t ticket = _ticket;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            [q vg_ready:[NSNull null] ticket:ticket];
        });
    }
    if (!_committed && _cmdPool) {
        if (_cb) {
            gVk.vkFreeCommandBuffers(gVk.device, _cmdPool, 1, &_cb);
        }
        vg_cmdpool_put(_cmdPool);
    }
}

- (void)fail:(NSString *)why {
    vglog("command buffer: %s", why.UTF8String);
    if (!_error) {
        _error = [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                                 userInfo:@{NSLocalizedDescriptionKey : why ?: @"?"}];
    }
}

- (BOOL)begin {
    if (_cb) {
        return YES;
    }
    _cmdPool = vg_cmdpool_get();
    if (!_cmdPool) {
        return NO;
    }
    VkCommandBufferAllocateInfo ai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, _cmdPool,
                                      VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkResult r = gVk.vkAllocateCommandBuffers(gVk.device, &ai, &_cb);
    if (r != VK_SUCCESS) {
        _cb = VK_NULL_HANDLE;
        vg_cmdpool_put(_cmdPool);
        _cmdPool = VK_NULL_HANDLE;
        return NO;
    }
    VkCommandBufferBeginInfo bi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL,
                                   VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL};
    gVk.vkBeginCommandBuffer(_cb, &bi);
    _timePair = vg_gpu_time_begin(_cb);
    return YES;
}

- (void)barrier {
    VkMemoryBarrier mb = {VK_STRUCTURE_TYPE_MEMORY_BARRIER, NULL,
                          VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT | VK_ACCESS_HOST_WRITE_BIT |
                              VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
                          VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT |
                              VK_ACCESS_TRANSFER_WRITE_BIT | VK_ACCESS_HOST_READ_BIT | VK_ACCESS_UNIFORM_READ_BIT |
                              VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT |
                              VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_READ_BIT | VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT |
                              VK_ACCESS_VERTEX_ATTRIBUTE_READ_BIT | VK_ACCESS_INDEX_READ_BIT |
                              VK_ACCESS_INDIRECT_COMMAND_READ_BIT};
    gVk.vkCmdPipelineBarrier(_cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                             VK_PIPELINE_STAGE_ALL_COMMANDS_BIT | VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0,
                             NULL);
}

- (VkDescriptorSet)allocSet:(VkDescriptorSetLayout)dsl {
    const uint32_t perPool = 64;
    if (!_npools || _setsInPool == perPool) {
        if (_npools == 64) {
            return VK_NULL_HANDLE;
        }
        VkDescriptorPoolSize sizes[5] = {{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, perPool * 32},
                                         {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, perPool * 32},
                                         {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, perPool * 32},
                                         {VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, perPool * 16},
                                         {VK_DESCRIPTOR_TYPE_SAMPLER, perPool * 16}};
        VkDescriptorPoolCreateInfo pci = {VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, NULL, 0, perPool, 5, sizes};
        _pools[_npools] = vg_pool_get();   // a recycled pool, reset (5c round 4)
        if (!_pools[_npools] && gVk.vkCreateDescriptorPool(gVk.device, &pci, NULL, &_pools[_npools]) != VK_SUCCESS) {
            return VK_NULL_HANDLE;
        }
        _npools++;
        _setsInPool = 0;
    }
    VkDescriptorSetAllocateInfo ai = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, _pools[_npools - 1], 1, &dsl};
    VkDescriptorSet set = VK_NULL_HANDLE;
    if (gVk.vkAllocateDescriptorSets(gVk.device, &ai, &set) != VK_SUCCESS) {
        return VK_NULL_HANDLE;
    }
    _setsInPool++;
    return set;
}

- (BOOL)upload:(const void *)bytes length:(NSUInteger)len buffer:(VkBuffer *)buf offset:(VkDeviceSize *)off {
    if (![self scratch:len buffer:buf offset:off]) {
        return NO;
    }
    memcpy((uint8_t *)_arena[_narena - 1].map + *off, bytes, len);
    return YES;
}
- (BOOL)scratch:(NSUInteger)len buffer:(VkBuffer *)buf offset:(VkDeviceSize *)off {
    VkDeviceSize align = MAX(gVk.props.limits.minStorageBufferOffsetAlignment, gVk.props.limits.minUniformBufferOffsetAlignment);
    align = MAX(align, 16);
    VkDeviceSize at = (_arenaUsed + align - 1) & ~(align - 1);
    if (!_narena || at + len > _arena[_narena - 1].size) {
        if (_narena == 64 || vg_staging_get(MAX(65536, len), &_arena[_narena])) {
            return NO;
        }
        _narena++;
        at = 0;
    }
    *buf = _arena[_narena - 1].buffer;
    *off = at;
    _arenaUsed = at + len;
    return YES;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
    VGCALL("cb %p computeCommandEncoder", self);
    return [[VGComputeEncoder alloc] initWithCommandBuffer:self];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)t {
    return [self computeCommandEncoder];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)d {
    return [self computeCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    VGCALL("cb %p blitCommandEncoder", self);
    vg_callstack("blitCommandEncoder");
    return [[VGBlitEncoder alloc] initWithCommandBuffer:self];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)d {
    return [self blitCommandEncoder];
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
    VGCALL("cb %p addCompletedHandler (status %lu)", self, (unsigned long)_status);
    @synchronized(self) {
        [_handlers addObject:[block copy]];
    }
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {
    @synchronized(self) {
        if (_status < MTLCommandBufferStatusScheduled) {
            [_scheduledHandlers addObject:[block copy]];
            return;
        }
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        block(self);   // already scheduled: still not on the caller's thread
    });
}
- (void)enqueue {
    VGMTLCommandQueue *q = [(NSObject *)_commandQueue isKindOfClass:[VGMTLCommandQueue class]]
                               ? (VGMTLCommandQueue *)_commandQueue
                               : nil;
    @synchronized(self) {
        if (_status != MTLCommandBufferStatusNotEnqueued) {
            return;
        }
        if (q) {
            _ticket = [q vg_reserve];
            _ticketed = YES;
        }
        _status = MTLCommandBufferStatusEnqueued;
    }
}
- (MTLCommandBufferStatus)status { return _status; }
- (NSError *)error { return _error; }
- (BOOL)retainedReferences { return YES; }
- (CFTimeInterval)GPUStartTime { return _submitted / 1e9; }
- (CFTimeInterval)GPUEndTime { return _completed / 1e9; }
- (CFTimeInterval)kernelStartTime { return _submitted / 1e9; }
- (CFTimeInterval)kernelEndTime { return _completed / 1e9; }
- (void)presentDrawable:(id<MTLDrawable>)d {
    if (d) {
        [_drawables addObject:d];
    }
}
- (void)presentDrawable:(id<MTLDrawable>)d atTime:(CFTimeInterval)t { [self presentDrawable:d]; }
- (void)presentDrawable:(id<MTLDrawable>)d afterMinimumDuration:(CFTimeInterval)t { [self presentDrawable:d]; }
- (void)pushDebugGroup:(NSString *)s { }
- (void)popDebugGroup { }

// Events (5d). A signal is set when the command buffer completes, after its surfaces are written back: WebKit signals a
// shared event when a canvas frame is done, and the consumer reads the IOSurface once it sees the value. A wait on a
// shared event that isn't there yet holds the commit (at most a second, then it goes on and says so); a plain MTLEvent
// needs nothing, since every queue submits to the one Vulkan queue in order.
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (!event) {
        return;
    }
    if (!_signals) {
        _signals = [NSMutableArray array];
    }
    [_signals addObject:@[ event, @(value) ]];
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (!event || ![(NSObject *)event respondsToSelector:@selector(signaledValue)]) {
        return;
    }
    if (!_waits) {
        _waits = [NSMutableArray array];
    }
    [_waits addObject:@[ event, @(value) ]];
}
static void vg_events_signal(NSArray *signals) {
    for (NSArray *s in signals) {
        id e = s[0];
        uint64_t v = [s[1] unsignedLongLongValue];
        if ([e respondsToSelector:@selector(setSignaledValue:)]) {
            if ([(id<MTLSharedEvent>)e signaledValue] < v) {
                [(id<MTLSharedEvent>)e setSignaledValue:v];
            }
        } else {
            static int logged = 0;
            if (logged++ < 3) {
                vglog("event: %s can't be signaled from the CPU (value %llu)", object_getClassName(e), v);
            }
        }
    }
}
static void vg_events_wait(NSArray *waits) {
    for (NSArray *w in waits) {
        id<MTLSharedEvent> e = w[0];
        uint64_t v = [w[1] unsignedLongLongValue], t0 = vg_now();
        while (e.signaledValue < v) {
            if (vg_now() - t0 > 1000000000ull) {
                vglog("event: waited 1 s for %s to reach %llu (at %llu): going on", object_getClassName(e), v,
                      e.signaledValue);
                break;
            }
            usleep(200);
        }
    }
}
// Debugging (flag file /Library/GPUBundles/VirtioGPUMetal-dumpsurf): what each written surface holds, logged, and
// its pixels saved into the translation cache's folder (raw, 4 bytes a pixel) for the first 40.
NSString *vg_disk_dir(void);
static void vg_surface_debug(VGMTLTexture *t, const uint8_t *p) {
    static int on = -1, n;
    static uint64_t checked;
    uint64_t now = vg_now();
    if (on < 0 || now - checked > 2000000000ull) {   // rechecked every 2 s: it can be turned on in a running process
        BOOL vg_debug_flag(const char *name);
        int was = on;
        on = vg_debug_flag("dumpsurf");
        checked = now;
        if (on && was == 0) {
            n = 0;
        }
    }
    size_t pe = IOSurfaceGetBytesPerElementOfPlane(t->_surface, t->_plane);
    if (!on || n >= 40 || (pe != 4 && pe != 8)) {
        return;
    }
    n++;
    size_t w = t->_width, h = t->_height, bpr = t->_surfaceBpr, opaque = 0;
    uint64_t sum[4] = {0};
    for (size_t y = 0; y < h; y++) {
        for (size_t x = 0; x < w; x++) {
            const uint8_t *q = p + y * bpr + x * pe;
            if (pe == 8) {   // half floats: the high byte of each, enough to see what's there
                opaque += (q[6] | q[7]) != 0;
                for (int c = 0; c < 4; c++) {
                    sum[c] += q[2 * c + 1];
                }
                continue;
            }
            opaque += q[3] != 0;
            for (int c = 0; c < 4; c++) {
                sum[c] += q[c];
            }
        }
    }
    size_t px = w * h ? w * h : 1;
    vglog("dumpsurf %d: IOSurface %u %zux%zu fmt %lu: %zu%% non-transparent, mean %llu %llu %llu %llu", n,
          IOSurfaceGetID(t->_surface), w, h, (unsigned long)t->_format, opaque * 100 / px, sum[0] / px, sum[1] / px,
          sum[2] / px, sum[3] / px);
    NSString *dir = vg_disk_dir();
    if (dir) {
        NSData *d = [NSData dataWithBytes:p length:bpr * h];
        [d writeToFile:[dir stringByAppendingFormat:@"/surf-%d-%u-%zux%zu-%zu.raw", n, IOSurfaceGetID(t->_surface), w, h, bpr]
            atomically:NO];
    }
}

static dispatch_group_t vg_resource_uses(id resource) {
    if ([resource isKindOfClass:[VGMTLTexture class]]) {
        return ((VGMTLTexture *)resource)->_uses;
    }
    if ([resource isKindOfClass:[VGMTLBuffer class]]) {
        return ((VGMTLBuffer *)resource)->_uses;
    }
    return nil;
}

- (void)finishWith:(MTLCommandBufferStatus)status fence:(VkFence)fence profile:(BOOL)profile {
    VGCALL("cb %p completing, status %lu", self, (unsigned long)status);
    uint64_t dequeued = vg_now(), observed = 0;
    if (_submitted) {
        vg_perf(VG_PERF_CB_QUEUE, 0, dequeued - _submitted);
    }
    if (fence) {
        VkResult waited = vg_wait_for_fence(fence, profile);
        observed = vg_now();
        vg_perf(VG_PERF_CB_WAIT, 0, observed - dequeued);
        gVk.vkDestroyFence(gVk.device, fence, NULL);
        if (_cb && waited == VK_SUCCESS) {
            vg_gpu_time_collect(_timePair, _submitted, observed, _present);
        } else if (_writeBacks.count || _twinFrames) {
            [self fail:[NSString stringWithFormat:@"vkWaitForFences %d", waited]];
            status = MTLCommandBufferStatusError;
        }
    }
    if (_snapNumber) {
        VGMTLTexture *shown = vg_twinned_shown();
        if (shown) {
            vg_snap_write(shown, _snapNumber);
        }
        _snapNumber = 0;
    }
    uint64_t markStart = _twinFrames ? vg_now() : 0;
    if (_twinFrames && status == MTLCommandBufferStatusCompleted) {   // the kext may flip to these frames
        const uint32_t *pair = _twinFrames.bytes;
        for (NSUInteger i = 0; i < _twinFrames.length / (2 * sizeof(uint32_t)); i++) {
            vg_twin_mark(pair[2 * i], pair[2 * i + 1], YES, NULL);
        }
    }
    if (_twinFrames) {
        uint64_t markEnd = vg_now();
        if (status != MTLCommandBufferStatusCompleted || markEnd - _submitted >= 50000000ULL) {
            static unsigned incidents;
            const uint32_t *pair = _twinFrames.bytes;
            for (NSUInteger i = 0; i < _twinFrames.length / (2 * sizeof(uint32_t)); i++) {
                if (__atomic_fetch_add(&incidents, 1, __ATOMIC_RELAXED) >= 32) {
                    break;
                }
                vglog("flipdiag s=%u frame=%u submit=%llu dequeued=%llu fenceObserved=%llu mark=%llu-%llu status=%lu",
                      pair[2 * i], pair[2 * i + 1], _submitted, dequeued, observed, markStart, markEnd,
                      (unsigned long)status);
            }
        }
    }
    _twinFrames = nil;
    if (_present) {
        vg_frame_signature();
    }
    if (_gpuDone) {
        dispatch_semaphore_signal(_gpuDone);
    }
    if (_fencedEntered) {
        _fencedEntered = NO;
        dispatch_group_leave(_fenced);   // vg_present_throttle waits for this, not for the handlers
    }
    _completed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    // The GPU is done with them (or they never ran): this command buffer's pool, used by no one else, goes back.
    if (_cb) {
        gVk.vkFreeCommandBuffers(gVk.device, _cmdPool, 1, &_cb);
        _cb = VK_NULL_HANDLE;
    }
    if (_pendingCb) {
        gVk.vkFreeCommandBuffers(gVk.device, _cmdPool, 1, &_pendingCb);
        _pendingCb = VK_NULL_HANDLE;
    }
    vg_cmdpool_put(_cmdPool);
    _cmdPool = VK_NULL_HANDLE;
    vg_pending_release(_pendingOwned);
    _pendingOwned = nil;
    for (int i = 0; i < _npools; i++) {
        vg_pool_put(_pools[i]);
    }
    _npools = 0;
    free(_setMemo);
    _setMemo = NULL;
    for (int i = 0; i < _narena; i++) {
        vg_staging_put(&_arena[i]);   // back to the pool (5c)
    }
    _narena = 0;
    if (_submitted) {
        vg_perf(VG_PERF_CB, 0, _completed - _submitted);
        if (_present) {
            vg_perf(VG_PERF_CB_PRESENT, 0, _completed - _submitted);
        }
    }
    if (status == MTLCommandBufferStatusCompleted) {
        for (VGMTLTexture *t in _writeBacks) {
            VGWriteBack *write = [_writeBacks objectForKey:t];
            const uint8_t *from = write->staging.map;
            uint64_t t0 = vg_now();
            int32_t dr[4];
            vg_dirty_rect(self, t, dr);
            // the image's texels, which a regrouping (round 23) makes bigger than the surface's elements
            NSUInteger px = vg_bytes_per_pixel(t->_pixelFormat);
            // Did anyone else write the surface since we last pulled it? Then the rest of it is newer than our image,
            // and the next bind must pull it (5d): marking it synced kept Safari's page image without what WebKit had
            // painted on the CPU meanwhile, and Core Animation drew that part black. The seed is read before our own
            // write lock, which bumps it (round 21): read after, every write-back looked like someone else's, the next
            // bind pulled the surface's bytes back in, and that pull, queued ahead of the next submit, landed on top
            // of a newer frame already drawn into the image -- WindowServer's screen surfaces went back a frame or
            // two under a fast drag, and the parts it didn't redraw stayed old: pieces of windows left behind.
            os_unfair_lock_lock(&gVgSurfaceSync);   // until the seed our unlock makes is recorded (round 21)
            BOOL whole = vg_surface_full_write(t, dr[0], dr[1], dr[2] - dr[0], dr[3] - dr[1]);
            NSArray<NSString *> *superseded = vg_writeback_prepare(t->_surface, write->publication, whole);
            if (!superseded) {
                os_unfair_lock_unlock(&gVgSurfaceSync);
                [self fail:@"could not prepare IOSurface write"];
                status = MTLCommandBufferStatusError;
                continue;
            }
            const uint32_t seedBefore = IOSurfaceGetSeed(t->_surface);
            // AvoidSync: this write-back is the pending GPU write that a waiting reader's lock waits for
            // (VGMTLLockWait.m)
            kern_return_t locked = IOSurfaceLock(t->_surface, kIOSurfaceLockAvoidSync, NULL);
            if (locked != KERN_SUCCESS) {
                os_unfair_lock_unlock(&gVgSurfaceSync);
                [self fail:[NSString stringWithFormat:@"IOSurfaceLock %d", locked]];
                status = MTLCommandBufferStatusError;
                continue;
            }
            const BOOL othersWrote = !t->_neverSynced && seedBefore != t->_syncedSeed;
            uint8_t *base = IOSurfaceGetBaseAddressOfPlane(t->_surface, t->_plane);
            size_t bytes = 0;
            if (dr[0] == 0 && dr[2] == (int32_t)t->_width) {   // whole rows: one copy
                size_t off = (size_t)dr[1] * t->_surfaceBpr;
                bytes = (size_t)(dr[3] - dr[1]) * t->_surfaceBpr;
                if (write->staging.streamRead && (((uintptr_t)(from + off) | bytes) & 63) == 0) {
                    vg_read_lines(base + off, from + off, bytes);
                } else {
                    memcpy(base + off, from + off, bytes);
                }
            } else {
                size_t rowBytes = (size_t)(dr[2] - dr[0]) * px;
                for (int32_t y = dr[1]; y < dr[3]; y++) {
                    size_t off = (size_t)y * t->_surfaceBpr + (size_t)dr[0] * px;
                    memcpy(base + off, from + off, rowBytes);
                }
                bytes = rowBytes * (size_t)(dr[3] - dr[1]);
            }
            uint32_t seed = 0;
            kern_return_t unlocked = IOSurfaceUnlock(t->_surface, kIOSurfaceLockAvoidSync, &seed);
            if (unlocked != KERN_SUCCESS) {
                vg_writeback_end(t->_surface, write->publication, YES, nil);
                write->publication = nil;
                os_unfair_lock_unlock(&gVgSurfaceSync);
                [self fail:[NSString stringWithFormat:@"IOSurfaceUnlock %d", unlocked]];
                status = MTLCommandBufferStatusError;
                continue;
            }
            vg_perf(VG_PERF_WB_COPY, bytes, vg_now() - t0);
            if (vg_synclog()) {
                vglog("synclog wrote back: cb %p surface %u rect %d,%d-%d,%d seed now %u%s", self,
                      IOSurfaceGetID(t->_surface), dr[0], dr[1], dr[2], dr[3], seed, othersWrote ? " (others wrote)" : "");
            }
            if (!othersWrote) {
                t->_syncedSeed = seed;   // our own write: no pull needed for it
                t->_neverSynced = NO;
                vg_surface_siblings_synced(t, seedBefore, seed);   // nor for the plane's other images (round 23)
            }
            os_unfair_lock_unlock(&gVgSurfaceSync);
            vg_surface_wrote_back(t, seed);   // and none for a process sharing this image (5d)
            write->copied = YES;
            vg_writeback_end(t->_surface, write->publication, NO, superseded);
            write->publication = nil;
            vg_streamsum_stamp(t, seed);
            vg_surface_debug(t, from);
        }
    }
    [_surfacesWritten removeAllObjects];
    _surfaceDirty = nil;
    for (VGMTLTexture *t in _writeBacks) {
        VGWriteBack *write = [_writeBacks objectForKey:t];
        if (write->publication) {   // cancelled before touching the surface
            vg_writeback_end(t->_surface, write->publication, NO, nil);
        }
        if (write->stream) {
            vg_lockwait_end(t, write->copied);
        }
    }
    _writeBacks = nil;
    // The fence and CPU copies are finished, including cleanup after an error.
    // A completion handler may itself check the resource.
    for (id resource in _keep) {
        dispatch_group_t uses = vg_resource_uses(resource);
        if (uses) {
            dispatch_group_leave(uses);
        }
    }
    if (_wroteBack) {   // commitAndWaitUntilSubmitted's caller may go on: the surfaces hold this frame (round 23)
        dispatch_semaphore_signal(_wroteBack);
    }
    for (id<MTLDrawable> d in _drawables) {
        [d present];
    }
    [_drawables removeAllObjects];
    if (_signals) {
        vg_events_signal(_signals);
        _signals = nil;
    }
    _status = status;
    dispatch_group_leave(_statusSet);
    NSArray *handlers;
    @synchronized(self) {
        handlers = [_handlers copy];
        [_handlers removeAllObjects];
    }
    VGMTLCommandQueue *q = [(NSObject *)self.commandQueue isKindOfClass:[VGMTLCommandQueue class]]
                               ? (VGMTLCommandQueue *)self.commandQueue
                               : nil;
    if (q && q->_userCompletion) {
        dispatch_async(q->_userCompletion, ^{
            VGMTLCommandBuffer *outer = tlRunningHandlersOf;
            tlRunningHandlersOf = self;
            for (MTLCommandBufferHandler h in handlers) {
                h(self);
            }
            tlRunningHandlersOf = outer;
            [self->_keep removeAllObjects];
            dispatch_group_leave(self->_completedHandled);
        });
        return;
    }
    VGMTLCommandBuffer *outer = tlRunningHandlersOf;
    tlRunningHandlersOf = self;
    for (MTLCommandBufferHandler h in handlers) {
        h(self);
    }
    tlRunningHandlersOf = outer;
    [_keep removeAllObjects];
    dispatch_group_leave(_completedHandled);
}

- (void)commit {
    VGCALL("cb %p commit (%lu completed, %lu scheduled handlers, error %s)", self, (unsigned long)_handlers.count,
           (unsigned long)_scheduledHandlers.count, _error ? _error.localizedDescription.UTF8String : "none");
    vg_callstack("commit");
    if (_waits) {
        vg_events_wait(_waits);
        _waits = nil;
    }
    [self enqueue];
    @synchronized(self) {
        if (_committed) {
            vglog("command buffer %p committed twice: the second commit ignored", self);
            return;
        }
        _committed = YES;
    }
    _status = MTLCommandBufferStatusCommitted;
    dispatch_group_enter(_done);
    dispatch_group_enter(_statusSet);
    dispatch_group_enter(_scheduledGroup);
    dispatch_group_enter(_scheduledHandled);
    dispatch_group_enter(_completedHandled);
    dispatch_group_enter(_fenced);
    _fencedEntered = YES;
    // Count each retained reference once, even while an earlier queue ticket
    // delays submission. finishWith: balances the same list before releasing it.
    for (id resource in _keep) {
        dispatch_group_t uses = vg_resource_uses(resource);
        if (uses) {
            dispatch_group_enter(uses);
        }
    }
    if (_ticketed) {   // its turn may not have come: an earlier place on the queue is still uncommitted
        [(VGMTLCommandQueue *)_commandQueue vg_ready:self ticket:_ticket];
    } else {
        [self submitInOrder];
    }
}

// Its turn on the queue: what commit leaves to the queue's order (the write-backs, the deferred work and the submit,
// then the handlers), on the thread whose commit filled the last gap ahead of it -- its own, unless it waited.
- (void)submitInOrder {
    // Earlier command buffers must have their final status when a handler runs. Waiting for their
    // handlers here would deadlock a handler that waits for this command buffer.
    if ([(NSObject *)self.commandQueue isKindOfClass:[VGMTLCommandQueue class]]) {
        VGMTLCommandQueue *cq = (VGMTLCommandQueue *)self.commandQueue;
        @synchronized(cq) {
            _prev = cq->_lastCommitted;
            cq->_lastCommitted = self;
        }
    }
    _submitted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const BOOL profile = vg_perf_on();
    VkFence fence = VK_NULL_HANDLE;
    if (_cb && !_error) {
        // IOSurface textures this command buffer wrote: image -> staging, written into the surface at completion.
        _allTwinned = _present && _surfacesWritten.count > 0;
        static int writeBackTwins = -1;
        if (writeBackTwins < 0) {
            const char *e = getenv("VGMTL_TWIN_WRITEBACK");
            writeBackTwins = e && e[0] == '1';
        }
        NSMutableArray<VGMTLTexture *> *gpuWrote = [NSMutableArray arrayWithCapacity:_surfacesWritten.count];
        for (VGMTLTexture *t in _surfacesWritten) {
            [self barrier];
            BOOL writerWaits = YES;
            if (vg_surface_gpu_only(t)) {   // Selective Sharing: read on the GPU only, no copy anywhere (round 23)
                [gpuWrote addObject:t];
                if (vg_synclog()) {
                    vglog("synclog gpu only, no write-back: surface %u %lux%lu", IOSurfaceGetID(t->_surface),
                          (unsigned long)t->_width, (unsigned long)t->_height);
                }
                continue;
            }
            // A display frame: into the surface's twin, which the kext scans out (5c). Such a surface is only read on
            // the GPU (Core Animation) and from the twin (the display), so its CPU write-back is skipped
            // (VGMTL_TWIN_WRITEBACK=1 keeps it).
            BOOL twinned = (_present || t->_twinRes) && vg_twin_ensure(t);
            if (twinned) {
                // number this copy: submitted now, ready when the fence is (the kext flips only to a ready frame). The
                // kext also says which of the two twins to copy it into: the one not on screen (round 17).
                uint32_t pair[2] = {IOSurfaceGetID(t->_surface), ++t->_twinGen}, use = 0;
                BOOL shown = vg_twin_mark(pair[0], pair[1], NO, &use);
                const uint32_t index = use && t->_twin2.buffer ? 1 : 0;
                t->_twinUse = index;
                VkBufferImageCopy tc = {0, (uint32_t)t->_width, (uint32_t)t->_height, {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                                        {0, 0, 0}, {(uint32_t)t->_width, (uint32_t)t->_height, 1}};
                VkBuffer twin = index ? t->_twin2.buffer : t->_twin.buffer;
                gVk.vkCmdCopyImageToBuffer(_cb, t->_image, VK_IMAGE_LAYOUT_GENERAL, twin, 1, &tc);
                if (_present && t->_width == 2560 && t->_height == 1600 && vg_clock_armed() &&
                    (shown || vg_surface_is_scanout(t))) {
                    vg_clock_probe(self, twin, pair[0], pair[1], index);
                }
                if (!_twinFrames) {
                    _twinFrames = [NSMutableData data];
                }
                [_twinFrames appendBytes:pair length:sizeof(pair)];
                if (_present && !_snapNumber) {
                    _snapNumber = vg_snap_wanted();   // served at completion, from what the screen shows then
                }
                // Only a surface the display has shown skips its CPU write-back (5c round 6): Core Animation renders
                // other screen-sized surfaces in display command buffers too, and some are read on the CPU right after
                // commitAndWaitUntilSubmitted (a Cmd-Shift-3 screenshot came out blank, then blank one time in three
                // without the wait). Those keep the write-back and the wait for it, except one of CoreDisplay's
                // scanout surfaces written by every frame: after 10 such frames in a row it is waited for no more.
                // Only a scanout surface: SkyLight's display stream ("DisplayStream surface N/8", what Screen Sharing
                // and screen recording read) is written every frame too, and read on the CPU as soon as this returns;
                // not waited for, Screen Sharing sent pieces of the frame before (trails it never redrew, 2026-11-20).
                uint64_t nowNs = vg_now();
                t->_hotWrites = t->_hotLast && nowNs - t->_hotLast < 100000000ull ? t->_hotWrites + 1 : 1;
                t->_hotLast = nowNs;
                // A CoreDisplay scanout surface (IsDisplayable) is read only by the display, through its twin, so its
                // CPU copy and the wait for it go whether or not the display has shown it yet (round 23). WindowServer
                // keeps six, and in a fast drag two of them never shown were written back every frame (3.9 MB each)
                // and waited for whenever the drag paused (the 10-frame rule restarts): 2.6 ms of waiting a submit.
                // Screenshots read SkyLight's CaptureSurfaces, which aren't scanout surfaces and keep both. The flag
                // file VirtioGPUMetal-scanoutwriteback brings back the write-back of scanout surfaces not yet shown.
                static int scanoutWB = -1;
                if (scanoutWB < 0) {
                    scanoutWB = vg_debug_flag("scanoutwriteback");
                }
                const BOOL scanoutOnly = !scanoutWB && vg_surface_is_scanout(t);
                writerWaits = !shown && !scanoutOnly && (t->_hotWrites < 10 || !vg_surface_is_scanout(t));
                [gpuWrote addObject:t];
                if ((shown || scanoutOnly) && !writeBackTwins) {
                    if (vg_synclog()) {
                        vglog("synclog %s, no write-back: surface %u %lux%lu seed %u synced %u",
                              shown ? "shown" : "scanout", IOSurfaceGetID(t->_surface), (unsigned long)t->_width, (unsigned long)t->_height,
                              IOSurfaceGetSeed(t->_surface), t->_syncedSeed);
                    }
                    continue;
                }
            }
            int32_t dr[4];
            BOOL drawn = vg_dirty_rect(self, t, dr);
            if (vg_synclog() && drawn && !t->_described) {   // once: what the surface is (name, how it was made)
                t->_described = YES;
                CFTypeRef nm = IOSurfaceCopyValue(t->_surface, kIOSurfaceName);
                CFTypeRef cp = IOSurfaceCopyValue(t->_surface, CFSTR("CreationProperties"));
                NSString *keys = cp && CFGetTypeID(cp) == CFDictionaryGetTypeID()
                                     ? [[(__bridge NSDictionary *)cp allKeys] componentsJoinedByString:@","]
                                     : @"-";
                vglog("synclog surface %u: name '%s', scanout %d, format 0x%x, creation keys %s", IOSurfaceGetID(t->_surface),
                      nm && CFGetTypeID(nm) == CFStringGetTypeID() ? [(__bridge NSString *)nm UTF8String] : "",
                      vg_surface_is_scanout(t), (unsigned)IOSurfaceGetPixelFormat(t->_surface), keys.UTF8String);
                if (nm) {
                    CFRelease(nm);
                }
                if (cp) {
                    CFRelease(cp);
                }
            }
            if (vg_synclog() && drawn) {
                vglog("synclog write: cb %p surface %u %lux%lu rect %d,%d-%d,%d%s%s seed %u synced %u", self,
                      IOSurfaceGetID(t->_surface), (unsigned long)t->_width, (unsigned long)t->_height, dr[0], dr[1],
                      dr[2], dr[3], _present ? " present" : "", twinned ? " twinned" : "", IOSurfaceGetSeed(t->_surface),
                      t->_syncedSeed);
            }
            if (drawn) {
                [gpuWrote addObject:t];
            }
            if (!drawn) {   // stored, but nothing drawn into it: nothing to copy out
                if (writerWaits) {
                    _allTwinned = NO;
                }
                if (vg_synclog()) {
                    vglog("synclog nothing drawn, no write-back: surface %u %lux%lu", IOSurfaceGetID(t->_surface),
                          (unsigned long)t->_width, (unsigned long)t->_height);
                }
                continue;
            }
            VGWriteBack *write = [VGWriteBack new];
            if (vg_staging_get(t->_surfaceBpr * t->_height, &write->staging)) {
                [self fail:@"could not stage IOSurface write"];
                break;
            }
            write->publication = vg_writeback_begin(t->_surface);
            if (!write->publication) {
                [self fail:@"could not publish IOSurface write"];
                break;
            }
            write->stream = writerWaits && vg_lockwait_begin(t);
            if (writerWaits && !write->stream) {
                _allTwinned = NO;
            }
            if (!_writeBacks) {
                _writeBacks = [NSMapTable strongToStrongObjectsMapTable];
            }
            [_writeBacks setObject:write forKey:t];
            NSUInteger px = vg_bytes_per_pixel(t->_pixelFormat);   // the image's texels (a regrouping's are bigger)
            VkBufferImageCopy c = {(VkDeviceSize)dr[1] * t->_surfaceBpr + (VkDeviceSize)dr[0] * px,
                                   (uint32_t)(t->_surfaceBpr / px), (uint32_t)t->_height,
                                   {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1}, {dr[0], dr[1], 0},
                                   {(uint32_t)(dr[2] - dr[0]), (uint32_t)(dr[3] - dr[1]), 1}};
            gVk.vkCmdCopyImageToBuffer(_cb, t->_image, VK_IMAGE_LAYOUT_GENERAL, write->staging.buffer, 1, &c);
        }
        if (_writeBacks.count) {
            [self barrier];
        }
        vg_gpu_time_end(_cb, _timePair);
        VkResult r = gVk.vkEndCommandBuffer(_cb);
        if (r != VK_SUCCESS) {
            [self fail:[NSString stringWithFormat:@"vkEndCommandBuffer %d", r]];
        }
        // Deferred work (new images, uploads, buffer-texture refreshes) in its own command buffer, ahead of ours, taken
        // and submitted in one step (vg_submit).
        VkFenceCreateInfo fci = {VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
        if (!_error) {
            r = gVk.vkCreateFence(gVk.device, &fci, NULL, &fence);
        }
        if (!_error && r == VK_SUCCESS) {
            uint64_t submitStart = profile ? vg_now() : 0;
            NSMutableData *owned = nil;
            r = vg_submit(_cmdPool, &_cb, 1, fence, &_pendingCb, &owned);
            if (_tintBuffer && vg_tint_record()) {
                vglog("tintbuf submit cb%p vkcb%p pre%p result%d", self, _cb, _pendingCb, r);
            }
            _pendingOwned = owned;
            uint64_t submitEnd = profile ? vg_now() : 0;
            if (profile) {
                vg_perf(VG_PERF_COMMIT_PREP, 0, submitStart - _submitted);
                vg_perf(VG_PERF_QUEUE_SUBMIT, 0, submitEnd - submitStart);
            }
            if (r != VK_SUCCESS) {
                [self fail:[NSString stringWithFormat:@"vkQueueSubmit %d", r]];
                gVk.vkDestroyFence(gVk.device, fence, NULL);
                fence = VK_NULL_HANDLE;
            }
        } else if (!_error) {
            [self fail:[NSString stringWithFormat:@"vkCreateFence %d", r]];
            fence = VK_NULL_HANDLE;
        }
        // Submitted: these images now hold their surfaces' newest pixels, and the plane's other images are copied
        // from them on the GPU before their next use (round 23).
        for (VGMTLTexture *t in !_error ? gpuWrote : @[]) {
            vg_surface_gpu_wrote(t);
        }
    }
    NSArray *scheduled;
    @synchronized(self) {
        _status = MTLCommandBufferStatusScheduled;
        scheduled = [_scheduledHandlers copy];
        [_scheduledHandlers removeAllObjects];
    }
    dispatch_group_leave(_scheduledGroup);
    MTLCommandBufferStatus end = _error ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted;
    VGMTLCommandQueue *q = [(NSObject *)self.commandQueue isKindOfClass:[VGMTLCommandQueue class]]
                               ? (VGMTLCommandQueue *)self.commandQueue
                               : nil;
    // Scheduled handlers run asynchronously, as Metal's do, and before the completed ones on the same queue: Core
    // Animation releases surfaces from them (set_surface_volatile), which must not happen inside its own frame on the
    // committing thread (5b).
    if (scheduled.count) {
        dispatch_queue_t sq = q && q->_userCompletion ? q->_userCompletion : dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
        dispatch_async(sq, ^{
            VGMTLCommandBuffer *outer = tlRunningHandlersOf;
            tlRunningHandlersOf = self;
            for (MTLCommandBufferHandler h in scheduled) {
                h(self);
            }
            tlRunningHandlersOf = outer;
            dispatch_group_leave(self->_scheduledHandled);
        });
    } else {
        dispatch_group_leave(_scheduledHandled);
    }
    uint64_t enqueued = profile && fence ? vg_now() : 0;
    dispatch_async(q && q->_userCompletion ? q->_serial : dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        uint64_t started = enqueued ? vg_now() : 0;
        VGMTLCommandBuffer *prev = self->_prev;
        self->_prev = nil;
        if (prev) {
            dispatch_group_wait(prev->_statusSet, DISPATCH_TIME_FOREVER);
        }
        if (enqueued) {
            vg_perf(VG_PERF_COMPLETION_DISPATCH, 0, started - enqueued);
            vg_perf(VG_PERF_COMPLETION_ORDER, 0, prev ? vg_now() - started : 0);
        }
        [self finishWith:end fence:fence profile:profile];
        dispatch_group_leave(self->_done);
    });
}

- (void)waitUntilScheduled {
    if (_committed) {
        dispatch_group_wait(vg_waiting_on_handlers(self) ? _scheduledHandled : _scheduledGroup, DISPATCH_TIME_FOREVER);
    }
}
// Core Animation in WindowServer commits this way (5b: lenient mode swallowed it, and its frames were never submitted).
// ... and then hands the frame's IOSurface to the display pipe, which copies the surface's CPU memory: the write-back
// must have landed by then (5c: when it returned at once, the pipe could show a surface before its last frame was in
// it, and pieces of old frames stayed on screen). So a command buffer that wrote IOSurfaces returns only once they
// are written back. VGMTL_NOWAIT_SUBMIT=1 returns at once again.
// Display frames in flight (5c round 3): the oldest present beyond the depth is waited for (its fence, not its
// completion handlers). WindowServer makes ~3 such calls per display frame (its composite flush, then the display
// surface's), so the depth counts command buffers, not frames: at depth 1 each call waited ~10 ms for the call before
// it and a frame took ~30 ms (5c round 6). VGMTL_PRESENT_DEPTH sets the start; /Library/GPUBundles/VirtioGPUMetal-depth
// (a number, 1-16) overrides it and is read again at most once a second, so it can be tuned without a restart.
static int vg_present_depth(void) {
    static int envDepth = -1, fileDepth = 0;
    static uint64_t checked;
    if (envDepth < 0) {
        const char *e = getenv("VGMTL_PRESENT_DEPTH");
        envDepth = e && atoi(e) > 0 ? atoi(e) : 6;   // 6: the best drag, scroll and resize pacing (5c round 6)
    }
    uint64_t now = vg_now();
    if (!checked || now - checked > 1000000000ull) {
        checked = now;
        int d = 0;
        FILE *f = fopen("/Library/GPUBundles/VirtioGPUMetal-depth", "r");
        if (f) {
            if (fscanf(f, "%d", &d) != 1) {
                d = 0;
            }
            fclose(f);
        }
        d = d >= 1 && d <= 16 ? d : 0;
        if (d != fileDepth) {
            fileDepth = d;
            vglog("present: at most %d display command buffer(s) in flight", fileDepth ? fileDepth : envDepth);
        }
    }
    return fileDepth ? fileDepth : envDepth;
}

static void vg_present_throttle(VGMTLCommandBuffer *cb) {
    static NSMutableArray<VGMTLCommandBuffer *> *inflight;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inflight = [NSMutableArray array];
    });
    NSMutableArray<VGMTLCommandBuffer *> *wait = [NSMutableArray array];
    @synchronized(inflight) {
        int depth = vg_present_depth();
        [inflight addObject:cb];
        while ((int)inflight.count > depth) {
            [wait addObject:inflight[0]];
            [inflight removeObjectAtIndex:0];
        }
    }
    for (VGMTLCommandBuffer *oldest in wait) {
        dispatch_group_wait(oldest->_fenced, DISPATCH_TIME_FOREVER);
    }
}

- (void)commitAndWaitUntilSubmitted {
    static int nowait = -1;
    if (nowait < 0) {
        const char *e = getenv("VGMTL_NOWAIT_SUBMIT");
        nowait = e && e[0] == '1';
    }
    BOOL wroteSurfaces = _surfacesWritten.count > 0;
    _present = YES;
    _gpuDone = wroteSurfaces ? dispatch_semaphore_create(0) : nil;
    _wroteBack = wroteSurfaces ? dispatch_semaphore_create(0) : nil;
    [self commit];
    // Submitted first (at once, unless an earlier place on its queue is still uncommitted): what follows reads what
    // the submit worked out.
    dispatch_group_wait(_scheduledGroup, DISPATCH_TIME_FOREVER);
    static int twinWait = -1;
    if (twinWait < 0) {
        const char *e = getenv("VGMTL_TWIN_WAIT");
        twinWait = e && e[0] == '1';
    }
    if (wroteSurfaces && !nowait) {
        uint64_t t0 = vg_now();
        if (_allTwinned) {
            // every surface has a twin the kext scans out, and the kext flips to a frame only once it is marked
            // ready (finishWith), so this frame needn't be waited for (5c round 3: that wait was 18.5 ms per frame,
            // 12 s of WindowServer's thread in a 40 s scroll). But without any wait WindowServer ran ahead of the GPU
            // and the screen fell further and further behind (a dragged window trailing the pointer): at most
            // VGMTL_PRESENT_DEPTH (default 2) display frames in flight, i.e. wait for the one before this.
            // VGMTL_TWIN_WAIT=1 waits for this frame as before.
            if (twinWait) {
                dispatch_semaphore_wait(_gpuDone, DISPATCH_TIME_FOREVER);
            } else {
                vg_present_throttle(self);
            }
        } else if (_status == MTLCommandBufferStatusError || !_wroteBack) {
            dispatch_group_wait(_done, DISPATCH_TIME_FOREVER);
        } else {
            // Until its surfaces' CPU copies are in (round 23): a reader of them (Screen Sharing's display stream,
            // a screenshot) gets them as soon as this returns. Waiting for the whole completion -- the queue's
            // handlers and the clean-up after them too -- cost WindowServer a quarter of its frames while sharing.
            dispatch_semaphore_wait(_wroteBack, DISPATCH_TIME_FOREVER);
        }
        vg_perf(VG_PERF_SUBMIT_WAIT, 0, vg_now() - t0);
    }
}
- (NSMutableDictionary *)userDictionary {
    @synchronized(self) {
        NSMutableDictionary *d = objc_getAssociatedObject(self, @selector(userDictionary));
        if (!d) {
            d = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(self, @selector(userDictionary), d, OBJC_ASSOCIATION_RETAIN);
        }
        return d;
    }
}
- (void)waitUntilCompleted {
    if (_status >= MTLCommandBufferStatusCommitted) {
        uint64_t t0 = vg_now();
        dispatch_group_wait(vg_waiting_on_handlers(self) ? _completedHandled : _done, DISPATCH_TIME_FOREVER);
        vg_perf(VG_PERF_WAIT_COMPLETED, 0, vg_now() - t0);
    }
}
@end

// What a command buffer wrote of a surface (5d): only that rectangle is copied out at completion. Copying all of it
// put the image's stale copy over what the CPU had drawn elsewhere in the surface meanwhile -- a GPU pass drew Safari's
// animated cells into its page surface while WebKit painted the rest on the CPU, and on a cold start, when the timing
// fell that way, the rest of the page stayed black. On a Mac the GPU writes only the pixels it draws. An empty
// rectangle (a pass that stored but drew nothing) copies nothing.
void vg_cmd_wrote_rect(id cmd, VGMTLTexture *t, int32_t x0, int32_t y0, int32_t x1, int32_t y1) {
    while (t && t->_parent) {
        t = t->_parent;   // a view writes its texture
    }
    if (!t || !t->_surface) {
        return;
    }
    VGMTLCommandBuffer *c = cmd;
    [c->_surfacesWritten addObject:t];
    if (!c->_surfaceDirty) {
        c->_surfaceDirty = [NSMutableDictionary dictionary];
    }
    int32_t w = (int32_t)t->_width, h = (int32_t)t->_height;
    x0 = MAX(x0, 0), y0 = MAX(y0, 0), x1 = MIN(x1, w), y1 = MIN(y1, h);
    NSValue *k = [NSValue valueWithPointer:(__bridge void *)t];
    NSData *old = c->_surfaceDirty[k];
    int32_t r[4] = {x0, y0, x1, y1};
    if (old) {
        const int32_t *o = old.bytes;
        BOOL oldEmpty = o[2] <= o[0] || o[3] <= o[1], newEmpty = x1 <= x0 || y1 <= y0;
        if (newEmpty) {
            memcpy(r, o, sizeof(r));
        } else if (!oldEmpty) {
            r[0] = MIN(o[0], x0), r[1] = MIN(o[1], y0), r[2] = MAX(o[2], x1), r[3] = MAX(o[3], y1);
        }
    }
    c->_surfaceDirty[k] = [NSData dataWithBytes:r length:sizeof(r)];
}
void vg_cmd_wrote(id cmd, VGMTLTexture *t) {
    vg_cmd_wrote_rect(cmd, t, 0, 0, INT32_MAX, INT32_MAX);
}
// The written rectangle of t in this command buffer (all of it when nothing says otherwise); NO when it is empty.
static BOOL vg_dirty_rect(VGMTLCommandBuffer *c, VGMTLTexture *t, int32_t r[4]) {
    NSData *d = c->_surfaceDirty[[NSValue valueWithPointer:(__bridge void *)t]];
    if (!d) {
        r[0] = 0, r[1] = 0, r[2] = (int32_t)t->_width, r[3] = (int32_t)t->_height;
        return YES;
    }
    memcpy(r, d.bytes, 4 * sizeof(int32_t));
    return r[2] > r[0] && r[3] > r[1];
}
