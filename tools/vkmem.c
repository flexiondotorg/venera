// Isolate CPU access to Venus mappings, without any GPU work on the buffers.
#define _POSIX_C_SOURCE 200809L
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan_core.h>
#include <cpuid.h>
#include <dlfcn.h>
#include <emmintrin.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef VkResult (VKAPI_PTR *PFN_negotiate)(uint32_t *);
typedef uint32_t (*PFN_resource_id)(VkDevice, VkDeviceMemory);

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void report(const char *phase, size_t size, uint64_t start) {
    uint64_t ns = now_ns() - start;
    printf("phase=%s bytes=%zu ns=%" PRIu64 " MiB/s=%.2f\n",
           phase, size, ns, ns ? (double)size * 1e9 / (1048576.0 * ns) : 0.0);
}

// Compile with -fno-builtin-memcpy/-memset to time libc, including the
// same full-buffer zero and staging-to-CPU copy as the driver.
static int exercise(void *map, const uint32_t *source, uint32_t *readback, size_t size) {
    puts("begin=zero");
    uint64_t start = now_ns();
    memset(map, 0, size);
    report("zero", size, start);

    puts("begin=read_zero");
    start = now_ns();
    memcpy(readback, map, size);
    report("read_zero", size, start);

    size_t bad_zero = 0, bad_pattern = 0;
    for (size_t i = 0; i < size / sizeof(*readback); i++) {
        bad_zero += readback[i] != 0;
    }

    puts("begin=write_pattern");
    start = now_ns();
    memcpy(map, source, size);
    report("write_pattern", size, start);

    puts("begin=read_pattern");
    start = now_ns();
    memcpy(readback, map, size);
    report("read_pattern", size, start);
    for (size_t i = 0; i < size / sizeof(*readback); i++) {
        bad_pattern += readback[i] != source[i];
    }
    printf("check bad_zero_words=%zu bad_pattern_words=%zu %s\n", bad_zero, bad_pattern,
           bad_zero || bad_pattern ? "FAIL" : "PASS");
    return bad_zero || bad_pattern;
}

// Regular unaligned SSE2 loads and stores, no streaming stores, cache
// instructions, or reads beyond the requested range.
static __attribute__((noinline)) void *copy_sse2(void *dst, const void *src, size_t size) {
    unsigned char *d = dst;
    const unsigned char *s = src;
    while (size >= 64) {
        __m128i a = _mm_loadu_si128((const __m128i *)(s));
        __m128i b = _mm_loadu_si128((const __m128i *)(s + 16));
        __m128i c = _mm_loadu_si128((const __m128i *)(s + 32));
        __m128i e = _mm_loadu_si128((const __m128i *)(s + 48));
        _mm_storeu_si128((__m128i *)(d), a);
        _mm_storeu_si128((__m128i *)(d + 16), b);
        _mm_storeu_si128((__m128i *)(d + 32), c);
        _mm_storeu_si128((__m128i *)(d + 48), e);
        d += 64;
        s += 64;
        size -= 64;
    }
    while (size >= 16) {
        _mm_storeu_si128((__m128i *)d, _mm_loadu_si128((const __m128i *)s));
        d += 16;
        s += 16;
        size -= 16;
    }
    while (size) {
        *d++ = *s++;
        size--;
    }
    return dst;
}

static int exercise_copy(void *map, const uint32_t *source, uint32_t *readback, size_t size, unsigned pass) {
    void *(*copy)(void *, const void *, size_t) = pass ? copy_sse2 : memcpy;
    printf("method=%s map=%p bytes=%zu\n", pass ? "sse2" : "libc", map, size);
    memset(readback, 0xff, size);

    // First full write to the fresh allocation, then read the known bytes.
    // Keep verification and ordinary RAM preparation outside the timers.
    puts("begin=write_pattern");
    uint64_t start = now_ns();
    copy(map, source, size);
    report("write_pattern", size, start);
    puts("begin=read_pattern");
    start = now_ns();
    copy(readback, map, size);
    report("read_pattern", size, start);

    size_t words = size / sizeof(*readback), bad = 0;
    uint64_t expected = UINT64_C(14695981039346656037), actual = expected;
    for (size_t i = 0; i < words; i++) {
        bad += source[i] != readback[i];
        expected = (expected ^ source[i]) * UINT64_C(1099511628211);
        actual = (actual ^ readback[i]) * UINT64_C(1099511628211);
    }
    printf("check words=%zu bad_words=%zu source_hash=%016" PRIx64 " readback_hash=%016" PRIx64 " %s\n",
           words, bad, expected, actual, bad ? "FAIL" : "PASS");
    return bad != 0;
}

static long number(const char *s, long min, long max) {
    char *end;
    long n = strtol(s, &end, 10);
    return *s && !*end && n >= min && n <= max ? n : -1;
}

int main(int argc, char **argv) {
    int compare = argc > 1 && !strcmp(argv[argc - 1], "--compare");
    argc -= compare;
    long mib = argc > 2 ? number(argv[2], 1, 64) : 64;
    long selected = argc > 3 && strcmp(argv[3], "all") ? number(argv[3], 0, VK_MAX_MEMORY_TYPES - 1) : -1;
    if (argc < 2 || argc > 4 || mib < 0 || (argc > 3 && strcmp(argv[3], "all") && selected < 0)) {
        fprintf(stderr, "usage: %s libvulkan_virtio.dylib [MiB 1-64 [all|type-index]] [--compare]\n", argv[0]);
        return 2;
    }
    unsigned eax, ebx, ecx, edx;
    if (compare && (!__get_cpuid(1, &eax, &ebx, &ecx, &edx) || !(edx & bit_SSE2))) {
        fprintf(stderr, "SSE2 unavailable\n");
        return 1;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    const size_t size = (size_t)mib << 20;
    uint32_t *source = malloc(size), *readback = malloc(size);
    void *ram = malloc(size);
    if (!source || !readback || !ram) {
        fprintf(stderr, "CPU allocation failed\n");
        return 1;
    }
    for (size_t i = 0; i < size / sizeof(*source); i++) {
        source[i] = (uint32_t)i * UINT32_C(2654435761) ^ UINT32_C(0xc0ffee42);
    }
    // Pre-touch the copy destination so first faults do not inflate read times.
    memset(readback, 0xff, size);
    printf("pid=%ld memory=ordinary_RAM bytes=%zu\n", (long)getpid(), size);
    int failed = compare ? exercise_copy(ram, source, readback, size, 0) : exercise(ram, source, readback, size);
    free(ram);
    if (compare) {
        ram = malloc(size);
        if (!ram) {
            fprintf(stderr, "CPU allocation failed\n");
            return 1;
        }
        failed |= exercise_copy(ram, source, readback, size, 1);
        free(ram);
    }

    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return 1;
    }
    PFN_negotiate negotiate = (PFN_negotiate)dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
    PFN_resource_id resource_id = (PFN_resource_id)dlsym(lib, "vn_macos_device_memory_res_id");
    uint32_t version = 5;
    if (!negotiate || !gipa || !resource_id || negotiate(&version) != VK_SUCCESS) {
        fprintf(stderr, "missing or failed Venus ICD entry point\n");
        return 1;
    }
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "vkmem",
                             .apiVersion = VK_API_VERSION_1_3};
    VkInstanceCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    VkInstance instance;
    VkResult result = ((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(&ici, NULL, &instance);
    if (result != VK_SUCCESS) {
        fprintf(stderr, "vkCreateInstance: %d\n", result);
        return 1;
    }
#define IGET(name) PFN_##name name = (PFN_##name)gipa(instance, #name)
    IGET(vkEnumeratePhysicalDevices);
    IGET(vkGetPhysicalDeviceProperties);
    IGET(vkGetPhysicalDeviceMemoryProperties);
    IGET(vkGetPhysicalDeviceQueueFamilyProperties);
    IGET(vkGetPhysicalDeviceFeatures2);
    IGET(vkCreateDevice);
    IGET(vkGetDeviceProcAddr);
    IGET(vkDestroyInstance);

    VkPhysicalDevice devices[8], gpu = VK_NULL_HANDLE;
    uint32_t count = 8;
    result = vkEnumeratePhysicalDevices(instance, &count, devices);
    if (result < 0) {
        fprintf(stderr, "vkEnumeratePhysicalDevices: %d\n", result);
        return 1;
    }
    VkPhysicalDeviceProperties props;
    for (uint32_t i = 0; i < count; i++) {
        vkGetPhysicalDeviceProperties(devices[i], &props);
        if (props.deviceType != VK_PHYSICAL_DEVICE_TYPE_CPU) {
            gpu = devices[i];
            break;
        }
    }
    if (!gpu || props.apiVersion < VK_API_VERSION_1_3) {
        fprintf(stderr, "no Vulkan 1.3 hardware device\n");
        return 1;
    }
    printf("device=%s vendor=0x%04x device_id=0x%04x driver=0x%x\n",
           props.deviceName, props.vendorID, props.deviceID, props.driverVersion);
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(gpu, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        uint32_t heap = mp.memoryTypes[i].heapIndex;
        printf("type=%u flags=0x%x heap=%u heap_bytes=%" PRIu64 "\n",
               i, mp.memoryTypes[i].propertyFlags, heap, (uint64_t)mp.memoryHeaps[heap].size);
    }
    uint32_t nq = 0, family = UINT32_MAX;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &nq, NULL);
    VkQueueFamilyProperties *queues = calloc(nq, sizeof(*queues));
    if (!queues) {
        return 1;
    }
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &nq, queues);
    const VkQueueFlags graphics_compute = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT;
    for (uint32_t i = 0; i < nq; i++) {
        if (queues[i].queueCount && (queues[i].queueFlags & graphics_compute) == graphics_compute) {
            family = i;
        }
    }
    free(queues);
    if (family == UINT32_MAX) {
        fprintf(stderr, "no graphics+compute queue\n");
        return 1;
    }
    VkPhysicalDeviceVulkan12Features available = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES};
    VkPhysicalDeviceFeatures2 features = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &available};
    vkGetPhysicalDeviceFeatures2(gpu, &features);
    VkBool32 bda = available.bufferDeviceAddress && access("/Library/GPUBundles/VirtioGPUMetal-nobda", F_OK) != 0;
    VkPhysicalDeviceVulkan12Features enabled = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
                                               .bufferDeviceAddress = bda};
    float priority = 1;
    VkDeviceQueueCreateInfo qci = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = family,
                                   .queueCount = 1, .pQueuePriorities = &priority};
    VkDeviceCreateInfo dci = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &enabled,
                             .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci};
    VkDevice dev;
    result = vkCreateDevice(gpu, &dci, NULL, &dev);
    if (result != VK_SUCCESS) {
        fprintf(stderr, "vkCreateDevice: %d\n", result);
        return 1;
    }
#define DGET(name) PFN_##name name = (PFN_##name)vkGetDeviceProcAddr(dev, #name)
    DGET(vkCreateBuffer);
    DGET(vkGetBufferMemoryRequirements);
    DGET(vkAllocateMemory);
    DGET(vkBindBufferMemory);
    DGET(vkMapMemory);
    DGET(vkUnmapMemory);
    DGET(vkDestroyBuffer);
    DGET(vkFreeMemory);
    DGET(vkDestroyDevice);

    // Match vg_buffer_create's general-purpose buffer flags. Large buffers are
    // individually allocated; no suballocator or staging pool in this test.
    VkBufferCreateInfo bci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size,
        .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
                 VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT |
                 VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_VERTEX_BUFFER_BIT |
                 VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
    if (bda) {
        bci.usage |= VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    }
    printf("queue_family=%u buffer_usage=0x%x bda=%u\n", family, bci.usage, bda);
    const VkMemoryPropertyFlags required = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    // No protected memory, lazy memory or deviceCoherentMemory AMD feature enabled.
    const VkMemoryPropertyFlags excluded = VK_MEMORY_PROPERTY_PROTECTED_BIT |
        VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT | VK_MEMORY_PROPERTY_DEVICE_COHERENT_BIT_AMD |
        VK_MEMORY_PROPERTY_DEVICE_UNCACHED_BIT_AMD;
    unsigned tested = 0;
    uint32_t tested_types[2] = {0, 0};
    for (unsigned pass = 0; pass < (compare ? 2u : 1u); pass++) {
        if (compare) {
            printf("comparison_pass=%s\n", pass ? "sse2" : "libc");
        }
        for (uint32_t type = 0; type < mp.memoryTypeCount; type++) {
            if (selected >= 0 && type != (uint32_t)selected) {
                continue;
            }
            VkMemoryPropertyFlags flags = mp.memoryTypes[type].propertyFlags;
            if ((flags & required) != required || (flags & excluded)) {
                printf("skip type=%u flags=0x%x reason=unsupported_properties\n", type, flags);
                continue;
            }
            VkBuffer buf;
            result = vkCreateBuffer(dev, &bci, NULL, &buf);
            if (result != VK_SUCCESS) {
                printf("vkCreateBuffer: %d\n", result);
                failed = 1;
                break;
            }
            VkMemoryRequirements req;
            vkGetBufferMemoryRequirements(dev, buf, &req);
            uint32_t heap = mp.memoryTypes[type].heapIndex;
            if (!(req.memoryTypeBits & (1u << type)) || req.size > mp.memoryHeaps[heap].size) {
                printf("skip type=%u reason=buffer_requirements mask=0x%x\n", type, req.memoryTypeBits);
                vkDestroyBuffer(dev, buf, NULL);
                continue;
            }
            VkMemoryAllocateFlagsInfo fi = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO,
                                            .flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT};
            VkMemoryAllocateInfo mai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                        .pNext = bda ? &fi : NULL, .allocationSize = req.size, .memoryTypeIndex = type};
            VkDeviceMemory mem = VK_NULL_HANDLE;
            void *map = NULL;
            printf("memory=Venus type=%u flags=0x%x heap=%u mask=0x%x allocation=%" PRIu64 "\n",
                   type, flags, heap, req.memoryTypeBits, (uint64_t)req.size);
            uint64_t start = now_ns();
            result = vkAllocateMemory(dev, &mai, NULL, &mem);
            printf("allocate_result=%d ns=%" PRIu64 "\n", result, now_ns() - start);
            int allocated = result == VK_SUCCESS;
            if (allocated) {
                result = vkBindBufferMemory(dev, buf, mem, 0);
                printf("bind_result=%d\n", result);
            }
            if (result == VK_SUCCESS) {
                start = now_ns();
                result = vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, &map);
                printf("map_result=%d ns=%" PRIu64 "\n", result, now_ns() - start);
            }
            if (result == VK_SUCCESS && map) {
                printf("resource_id=%u\n", resource_id(dev, mem));
                failed |= compare ? exercise_copy(map, source, readback, size, pass)
                                  : exercise(map, source, readback, size);
                tested++;
                tested_types[pass] |= 1u << type;
                vkUnmapMemory(dev, mem);
            } else {
                failed = 1;
            }
            vkDestroyBuffer(dev, buf, NULL);
            if (allocated) {
                vkFreeMemory(dev, mem, NULL);
            }
        }
    }
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(instance, NULL);
    dlclose(lib);
    free(source);
    free(readback);
    if (compare && tested_types[0] != tested_types[1]) {
        printf("comparison_type_masks libc=0x%x sse2=0x%x FAIL\n", tested_types[0], tested_types[1]);
        failed = 1;
    }
    printf("%s=%u %s\n", compare ? "mappings_tested" : "types_tested", tested,
           failed || !tested ? "FAIL" : "PASS");
    return failed || !tested;
}
