// VirtioGPUMetal.bundle: the Metal driver plugin for VirtioGPUAccel (stage 4a: the device appears, nothing runs yet).
//
// Metal finds it through the accelerator's MetalPluginName / MetalPluginClassName (published at run time by the
// late arm, `acceltest arm`), allocates VGMTLDevice and calls -initWithAcceleratorPort:. MTLIOAccelDevice (Metal's
// private base class) opens the family's user clients itself. We add the Vulkan side: Mesa's Venus ICD
// (Contents/Resources/libvulkan_virtio.dylib, loaded directly, no Vulkan loader) on the host's GPU.
//
// Who gets a device: WindowServer only when the accelerator says so (VirtioGPUWindowServer = true, published by the
// kext's own arm at vgpuaccel=4, never by the late arm) and the list has no "-WindowServer" line; every app (a process
// running from an .app bundle, and WebKit's rendering processes) by default since 5d; the background services that draw for the
// screen (kServices) since 0.1.2; other daemons only when listed.
// /Library/GPUBundles/VirtioGPUMetal-allow.txt: one process name per line, `*` = all, `-name` = never, `apps-off` = no
// apps by default, `services-off` = none of kServices; mtlprobe is always allowed; VGMTL_ENABLE=1 in the environment
// allows the process.
//
// Shape after nullmoth/nvidia-macos-driver's NVMTLDevice (plugin/NVMTLDevice.m): the refusal before super's init and
// the initLimits call are theirs.
#import "objects.h"
#import "VGIOKit.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdio.h>
#import <string.h>
#import <sys/utsname.h>


@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
- (id<MTLSharedEvent>)newSharedEvent;
@end

// MTLAddDevice asserts the conformance. Most of the protocol is answered by MTLIOAccelDevice / _MTLDevice; what isn't
// yet lands in -doesNotRecognizeSelector: below (and its log line says which).
@interface VGMTLDevice : MTLIOAccelDevice <MTLDevice>
@end

// ---- log: os_log (subsystem local.homelab.VirtioGPUMetal), stderr when VGMTL_LOG=1, /var/tmp/VirtioGPUMetal.log
// when the process can write it (4 MB, then .log.1) -------------------------------------------------------------------

static os_log_t vglog_handle(void) {
    static os_log_t h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = os_log_create("local.homelab.VirtioGPUMetal", "plugin"); });
    return h;
}

void vglog(const char *fmt, ...) {
    char line[600];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    os_log(vglog_handle(), "%{public}s", line);
    const char *e = getenv("VGMTL_LOG");
    if (e && e[0] == '1') {
        fprintf(stderr, "VirtioGPUMetal[%d %s]: %s\n", getpid(), getprogname(), line);
    }
    // The file only while it can be had (5d): a sandboxed process (Safari's GPU process) is refused it, and each refusal
    // is a sandbox report of its own.
    static _Atomic int noFile;
    if (noFile) {
        return;
    }
    FILE *f = fopen("/var/tmp/VirtioGPUMetal.log", "a");
    if (f) {
        fprintf(f, "[%d %s] %s\n", getpid(), getprogname(), line);
        long size = ftell(f);
        fclose(f);
        if (size > 4 << 20) {   // 4 MB, then one older file (0.1.2: it grew without end)
            rename("/var/tmp/VirtioGPUMetal.log", "/var/tmp/VirtioGPUMetal.log.1");
        }
    } else {
        noFile = 1;
    }
}

BOOL vg_calltrace(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("VGMTL_CALLS");
        on = (e && e[0] == '1') || access("/Library/GPUBundles/VirtioGPUMetal-calls", R_OK) == 0;
    }
    return on;
}

// Surface sync log (flag file VirtioGPUMetal-synclog, empty or naming this process): every pull of a surface's CPU
// bytes into its image, and every surface written on the GPU with no write-back, with its id, size and seeds -- for
// pieces of old frames on screen (round 21). Rechecked every 2 s, so it can be turned on in a running WindowServer.
BOOL vg_synclog(void) {
    static int on = -1;
    static uint64_t checked;
    uint64_t now = vg_now();
    if (on < 0 || now - checked > 2000000000ull) {
        on = vg_debug_flag("synclog");
        checked = now;
    }
    return on == 1;
}

// A debugging flag file in /Library/GPUBundles: on when it exists and is empty or names this process (one name a line).
BOOL vg_debug_flag(const char *name) {
    char path[256];
    snprintf(path, sizeof(path), "/Library/GPUBundles/VirtioGPUMetal-%s", name);
    NSString *s = [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:NULL];
    if (!s) {
        return NO;
    }
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return !s.length || [[s componentsSeparatedByString:@"\n"] containsObject:@(getprogname())];
}

void vg_callstack(const char *what) {
    if (!vg_calltrace()) {
        return;
    }
    NSArray<NSString *> *frames = [NSThread callStackSymbols];
    NSMutableString *line = [NSMutableString stringWithFormat:@"STACK %s:", what];
    for (NSUInteger i = 2; i < frames.count && i < 10; i++) {
        // "N  Image  0xaddr  symbol + off" -> "symbol+off"
        NSArray *parts = [frames[i] componentsSeparatedByString:@" "];
        NSMutableArray *words = [NSMutableArray array];
        for (NSString *p in parts) {
            if (p.length) {
                [words addObject:p];
            }
        }
        if (words.count >= 6) {
            [line appendFormat:@" | %@+%@", words[3], words[5]];
        }
    }
    vglog("%s", line.UTF8String);
}

BOOL vg_tracing(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("VGMTL_TRACE");
        on = e && e[0] == '1';
    }
    return on;
}

// ---- allow-list ------------------------------------------------------------------------------------------------

// One line of the allow-list file is exactly `line` (or `*` when star is YES).
static BOOL vg_allow_file_has(const char *name, BOOL star) {
    FILE *f = fopen("/Library/GPUBundles/VirtioGPUMetal-allow.txt", "r");
    if (!f) {
        return NO;
    }
    char line[256];
    BOOL ok = NO;
    while (!ok && fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = 0;
        ok = (star && !strcmp(line, "*")) || !strcmp(line, name);
    }
    fclose(f);
    return ok;
}

static BOOL vg_accel_allows_windowserver(mach_port_t port) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(port, CFSTR("VirtioGPUWindowServer"), kCFAllocatorDefault, 0);
    BOOL yes = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)v);
    if (v) {
        CFRelease(v);
    }
    return yes;
}

// For the guard's fallback (VGMTLCAHook.m): would WindowServer be refused? Asked before any device exists, so it finds
// the accelerator itself.
BOOL vg_windowserver_refused(void) {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("VirtioGPUAccel"));
    if (!s) {
        return NO;   // no accelerator: Metal won't load us anyway
    }
    BOOL allowed = vg_accel_allows_windowserver(s) && !vg_allow_file_has("-WindowServer", NO);
    IOObjectRelease(s);
    return !allowed;
}

// The background services that draw what's on screen, on the driver by default (0.1.2). Each one asked for Metal and
// was turned away on VM 107 in a day's use, and drew on the CPU instead: icons for Finder, the Dock and every open
// panel (iconservicesagent: ~7 s of CPU for one new folder), the cursor's own views, video calls' effects and the
// photo library's analysis. Each costs one Venus context on the host (~58 MB).
// The login window (loginwindow, SecurityAgent) is here since 0.1.10: Tahoe draws its user pictures and its wallpaper
// snapshot through VFX, which has nothing to draw with without a device (no pictures, a black background). They were
// kept off before for fear a driver fault would lock the user out; "-loginwindow" / "-SecurityAgent" in the list (it
// can be written from Recovery, on the Data volume) keeps them off.
static const char *const kServices[] = {"iconservicesagent", "CursorUIViewService", "avconferenced", "mediaanalysisd",
                                        "loginwindow", "SecurityAgent"};

static BOOL vg_process_allowed(mach_port_t port) {
    const char *me = getprogname();
    if (!strcmp(me, "WindowServer")) {
        BOOL accel = vg_accel_allows_windowserver(port), denied = vg_allow_file_has("-WindowServer", NO);
        vglog("WindowServer asks: accelerator %s, allow-list %s", accel ? "allows it (vgpuaccel=4)" : "does not allow it",
              denied ? "says -WindowServer" : "has no -WindowServer");
        return accel && !denied;
    }
    if (!strcmp(me, "mtlprobe")) {
        return YES;
    }
    const char *e = getenv("VGMTL_ENABLE");
    if (e && e[0] == '1') {
        return YES;
    }
    char deny[260];
    snprintf(deny, sizeof(deny), "-%s", me);
    if (vg_allow_file_has(deny, NO)) {
        return NO;
    }
    if (vg_allow_file_has(me, YES)) {
        return YES;
    }
    // 5d, the default: apps. A process running from an .app bundle (and the GPU process WebKit starts for one) gets
    // the device; background daemons (Spotlight's, photo and media analysis...) don't, unless the list names them:
    // there a driver gap would cost without anyone seeing it. The list's "apps-off" line turns the default off.
    if (vg_allow_file_has("apps-off", NO)) {
        return NO;
    }
    if (!strncmp(me, "com.apple.WebKit.GPU", 20)) {
        return YES;
    }
    // Safari 16.6 creates its WebGL contexts in WebContent, even with a separate GPU process for Canvas.
    if (!strcmp(me, "com.apple.WebKit.WebContent") && NSProcessInfo.processInfo.operatingSystemVersion.majorVersion <= 13) {
        return YES;
    }
    for (size_t i = 0; i < sizeof(kServices) / sizeof(kServices[0]); i++) {
        if (!strcmp(me, kServices[i])) {
            return !vg_allow_file_has("services-off", NO);
        }
    }
    // An app extension is an app's UI too, also one that a framework carries rather than an app: the Memoji editor
    // (AvatarUI.framework's AvatarPickerMemojiPicker.appex, Setup Assistant's and System Settings' account picture)
    // drew its Memoji for a moment from its host's pictures, then nothing, without a device of its own.
    NSString *bp = [[NSBundle mainBundle] bundlePath];
    return [bp hasSuffix:@".app"] || [bp containsString:@".app/"] || [bp hasSuffix:@".appex"];
}

// A refusal before [super initWithAcceleratorPort:] must not free the object: under ARC returning nil releases self,
// and -[_MTLDevice dealloc] then releases dispatch objects only super's init creates (NV measured the crash inside
// MTLCopyAllDevices). Keep the uninitialized object instead; after super's init a plain nil is safe.
static id vg_refuse_before_init(id obj) {
    (void)CFBridgingRetain(obj);
    return nil;
}

// ---- the device ----------------------------------------------------------------------------------------------------

id vg_compute_reflection(id<MTLFunction> fn);   // VGMTLReflection.m

// Monterey WebContent cannot signal an IOSurface event from the CPU. ANGLE uses the event within
// one process to wait for a canvas frame. Keep the same completion point, after surface write-back.
@interface VGMTLLocalEvent : NSObject <MTLSharedEvent> {
    uint64_t _value;
    NSMutableArray *_pending;
}
@property(readonly) id<MTLDevice> device;
@property(atomic, copy) NSString *label;
@end

@implementation VGMTLLocalEvent
- (instancetype)initWithDevice:(id<MTLDevice>)device {
    if ((self = [super init])) {
        _device = device;
        _pending = [NSMutableArray array];
    }
    return self;
}
- (uint64_t)signaledValue {
    @synchronized (self) {
        return _value;
    }
}
- (void)setSignaledValue:(uint64_t)value {
    @synchronized (self) {
        if (value <= _value) return;
        _value = value;
        for (NSUInteger i = 0; i < _pending.count;) {
            NSArray *entry = _pending[i];
            if ([entry[0] unsignedLongLongValue] > value) {
                i++;
                continue;
            }
            [_pending removeObjectAtIndex:i];
            MTLSharedEventListener *listener = entry[1];
            MTLSharedEventNotificationBlock block = entry[2];
            dispatch_async(listener.dispatchQueue, ^{ block(self, value); });
        }
    }
}
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)target
                 block:(MTLSharedEventNotificationBlock)block {
    @synchronized (self) {
        uint64_t value = _value;
        if (value < target) {
            [_pending addObject:@[ @(target), listener, [block copy] ]];
        } else {
            // ANGLE registers with its condition mutex held. Never invoke the callback inline.
            dispatch_async(listener.dispatchQueue, ^{ block(self, value); });
        }
    }
}
- (MTLSharedEventHandle *)newSharedEventHandle {
    vglog("event: cannot export a process-local completion");
    return nil;
}
@end

@implementation VGMTLDevice
// Properties the base class implements (NV's list, NVMTLDevice.m): no ivars or accessors of ours.
@dynamic depth24Stencil8PixelFormatSupported, headless, location, locationNumber, lowPower,
    maxArgumentBufferSamplerCount, maxTransferRate, peerCount, peerGroupID, peerIndex, registryID, removable,
    sparseTileSizeInBytes;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
@dynamic supportsPlacementSparse;
#endif

+ (void)load {
    // MTLAddDevice asserts MTLDeviceSPI too, Metal's private protocol (no header): adopt the runtime's own object.
    Protocol *spi = objc_getProtocol("MTLDeviceSPI");
    BOOL added = spi && class_addProtocol(self, spi);
    vglog("VGMTLDevice +load (MTLDeviceSPI %s)", spi ? (added ? "adopted" : "already adopted") : "NOT FOUND");
}

- (instancetype)initWithAcceleratorPort:(mach_port_t)port {
    vglog("initWithAcceleratorPort:%u", port);
    if (!port || !IOObjectConformsTo(port, "VirtioGPUAccel")) {
        vglog("  not a VirtioGPUAccel: no device");
        return vg_refuse_before_init(self);
    }
    if (!vg_process_allowed(port)) {
        vglog("  not allow-listed: no device for %s", getprogname());
        return vg_refuse_before_init(self);
    }
    self = [super initWithAcceleratorPort:port];
    if (!self) {
        vglog("  -[MTLIOAccelDevice initWithAcceleratorPort:] returned nil");
        return nil;
    }
    vglog("  MTLIOAccelDevice init -> %p", (__bridge void *)self);
    if (vg_vulkan_init()) {
        vglog("  Venus didn't come up: no device");
        return nil;
    }
    SEL il = sel_registerName("initLimits");
    if ([self respondsToSelector:il]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(self, il);
            vglog("  initLimits done");
        } @catch (NSException *e) {
            vglog("  initLimits threw %s: %s", e.name.UTF8String, e.reason.UTF8String);
            return nil;
        }
    } else {
        vglog("  no -initLimits: table-served limits stay 0");
    }
    // Catalina through Sonoma need CoreGraphics loaded to select the default device after enumeration.
    // The process policy above also admits clients without VGMTL_ENABLE.
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    BOOL needsCG = (os.majorVersion == 10 && os.minorVersion == 15) || (os.majorVersion >= 11 && os.majorVersion <= 14);
    if (os.majorVersion == 10 && os.minorVersion == 16) {
        // Older SDK clients see 10.16 on Big Sur and later. Keep the same upper bound in compatibility mode.
        struct utsname host;
        int darwin = uname(&host) == 0 ? atoi(host.release) : 0;
        needsCG = darwin >= 20 && darwin <= 23;
    }
    if (needsCG) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            if (!dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL)) {
                vglog("CoreGraphics unavailable for default device selection: %s", dlerror());
            }
        });
    }
    return self;
}

- (NSString *)name {
    if (gVk.state > 0) {
        return [NSString stringWithFormat:@"%s (VirtioGPUMetal)", gVk.props.deviceName];
    }
    return @"Virtio-GPU (VirtioGPUMetal)";
}

// ---- stage 4b: the objects compute needs (VGMTLCompute.m, VGMTLLibrary.m) ----

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return vg_new_buffer(self, length, options, NULL);
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options {
    return vg_new_buffer(self, length, options, bytes);
}
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
                               deallocator:(void (^)(void *, NSUInteger))deallocator {
    return vg_new_buffer_nocopy(self, pointer, length, options, deallocator);
}
- (id<MTLCommandQueue>)newCommandQueue { return vg_new_queue(self); }
- (id<MTLSharedEvent>)newSharedEvent {
    const char *name = getprogname();
    if (name && !strcmp(name, "com.apple.WebKit.WebContent") &&
        NSProcessInfo.processInfo.operatingSystemVersion.majorVersion == 12) {
        static dispatch_once_t once;
        static BOOL local;
        dispatch_once(&once, ^{
            id<MTLSharedEvent> probe = [super newSharedEvent];
            probe.signaledValue = 1;
            uint64_t value = probe.signaledValue;
            local = probe && value == 0;
            vglog("event: native %s CPU signal 1 read %llu, using %s events",
                  probe ? object_getClassName(probe) : "nil", value, local ? "local" : "native");
        });
        if (local) return [[VGMTLLocalEvent alloc] initWithDevice:self];
    }
    return [super newSharedEvent];
}
- (BOOL)supportsSampleCount:(NSUInteger)count {   // 5d: what the host renders color and depth with
    return count == 1 || (gVk.props.limits.framebufferColorSampleCounts & gVk.props.limits.framebufferDepthSampleCounts & count);
}
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n { return vg_new_queue(self); }
- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)d { return vg_new_queue(self); }
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
    return vg_new_library(self, (NSData *)data, error);   // dispatch_data_t is an NSData on macOS
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error {
    NSData *d = [NSData dataWithContentsOfURL:url options:0 error:error];
    return d ? vg_new_library_from_url(self, d, url, error) : nil;
}
// Metal shading language source (5d: ANGLE, i.e. WebGL in Safari and Chrome, writes its shaders as source at run time).
// Apple's base class compiles it (MTLCompilerService) into an Apple library; its container (libraryDataContents, the
// same metallib a file holds) goes through our own loader. After nullmoth/nvidia-macos-driver's
// nvmtlBridgeAppleLibrary (NVMTLDevice.m).
- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options error:(NSError **)error {
    if (error) {
        *error = nil;
    }
    struct objc_super sup = {self, class_getSuperclass(object_getClass(self))};
    uint64_t t0 = vg_now();
    id apple = ((id(*)(struct objc_super *, SEL, id, id, NSError **))objc_msgSendSuper)(
        &sup, @selector(newLibraryWithSource:options:error:), source, options, error);
    if (!apple) {
        vglog("newLibraryWithSource: Apple's compiler failed: %s",
              error && *error ? (*error).localizedDescription.UTF8String : "(no reason)");
        return nil;
    }
    SEL contents = sel_registerName("libraryDataContents");
    NSData *container = [apple respondsToSelector:contents] ? ((id(*)(id, SEL))objc_msgSend)(apple, contents) : nil;
    if (![container isKindOfClass:[NSData class]] || container.length < 4) {
        vglog("newLibraryWithSource: Apple's %s has no metallib container", object_getClassName(apple));
        if (error) {
            *error = [NSError errorWithDomain:@"VirtioGPUMetal" code:1
                                     userInfo:@{NSLocalizedDescriptionKey : @"newLibraryWithSource: no metallib container"}];
        }
        return nil;
    }
    if (error) {
        *error = nil;   // a warning from Apple's compiler isn't a failure of ours
    }
    id<MTLLibrary> mine = vg_new_library(self, container, error);
    vg_library_set_dylibs(mine, options.libraries);   // its externs link against these (5d: Core Image)
    vglog("newLibraryWithSource: %lu chars -> %lu B container in %.1f ms -> %s", (unsigned long)source.length,
          (unsigned long)container.length, (vg_now() - t0) / 1e6, mine ? "ours" : "FAILED");
    return mine;
}
// ---- stitching and Core Image's linker (5d) -------------------------------------------------------------------------
// SwiftUI's shader effects (RenderBox) and Core Image combine visible functions with Metal's stitcher. Apple's stitcher
// and linker read Apple's own function objects, so each of our libraries gets an Apple "twin" (Apple's base class
// loading the same metallib), the call goes to the base class with the twins' functions, and the library Apple makes
// comes back through our loader. After nullmoth/nvidia-macos-driver's newLibraryWithStitchedDescriptor bridge.
static char kVGTwinKey;
- (id<MTLLibrary>)vgAppleTwinOf:(id)lib {
    if (![lib respondsToSelector:@selector(vgRaw)]) {
        return nil;
    }
    @synchronized(lib) {
        id t = objc_getAssociatedObject(lib, &kVGTwinKey);
        if (t) {
            return t == [NSNull null] ? nil : t;
        }
        NSData *raw = [lib performSelector:@selector(vgRaw)];
        struct objc_super sup = {self, class_getSuperclass(object_getClass(self))};
        NSError *e = nil;
        // a real dispatch_data_t (Apple's loader reads it as one; an NSData read as "unexpected end of file")
        dispatch_data_t dd = raw ? dispatch_data_create(raw.bytes, raw.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT) : nil;
        id apple = dd ? ((id(*)(struct objc_super *, SEL, id, NSError **))objc_msgSendSuper)(
                            &sup, @selector(newLibraryWithData:error:), dd, &e)
                      : nil;
        if (!apple) {
            vglog("stitching: no Apple twin of a %lu-byte library: %s", (unsigned long)raw.length,
                  e.localizedDescription.UTF8String ?: "(no reason)");
        }
        objc_setAssociatedObject(lib, &kVGTwinKey, apple ?: [NSNull null], OBJC_ASSOCIATION_RETAIN);
        return apple;
    }
}
- (NSArray *)vgAppleFunctions:(NSArray *)fns what:(const char *)what {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:fns.count];
    for (id f in fns) {
        if (![f respondsToSelector:@selector(vgLibrary)]) {
            [out addObject:f];
            continue;
        }
        id<MTLLibrary> twin = [self vgAppleTwinOf:[f performSelector:@selector(vgLibrary)]];
        id<MTLFunction> af = [twin newFunctionWithName:[(id<MTLFunction>)f name]];
        if (!af) {
            vglog("%s: no Apple twin function for %s", what, [(id<MTLFunction>)f name].UTF8String);
            return nil;
        }
        [out addObject:af];
    }
    return out;
}
- (id<MTLLibrary>)vgBridge:(id)apple what:(const char *)what error:(NSError **)error {
    if (!apple) {
        return nil;
    }
    SEL contents = sel_registerName("libraryDataContents");
    NSData *c = [apple respondsToSelector:contents] ? ((id(*)(id, SEL))objc_msgSend)(apple, contents) : nil;
    if (![c isKindOfClass:[NSData class]] || c.length < 4) {
        vglog("%s: Apple's %s has no metallib container", what, object_getClassName(apple));
        if (error) {
            *error = [NSError errorWithDomain:@"VirtioGPUMetal" code:1
                                     userInfo:@{NSLocalizedDescriptionKey : @"no metallib container to load"}];
        }
        return nil;
    }
    if (error) {
        *error = nil;
    }
    id<MTLLibrary> mine = vg_new_library(self, c, error);
    // Every entry must translate now, or the caller gets an error while it can still take another way: Core Image
    // falls back to compiling its kernels from source, which our translator handles where its stitched modules
    // sometimes aren't (lanczos: "owned Load violates its pointer-pointee contract").
    for (NSString *n in mine.functionNames) {
        id f = [mine newFunctionWithName:n];
        NSString *st = [f respondsToSelector:@selector(vgStage)] ? [f performSelector:@selector(vgStage)] : nil;
        if (![st isEqual:@"kernel"] && ![st isEqual:@"vertex"] && ![st isEqual:@"fragment"]) {
            continue;
        }
        NSString *why = nil;
        if (!vg_translate([f performSelector:@selector(vgLL)], st.UTF8String, nil, NULL, 0, &why)) {
            vglog("%s: %s doesn't translate (%s): refused, so the caller can take another way", what, n.UTF8String,
                  why.UTF8String ?: "?");
            if (error) {
                *error = [NSError errorWithDomain:@"VirtioGPUMetal" code:2
                                         userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"%@ doesn't translate", n]}];
            }
            return nil;
        }
    }
    vglog("%s: Apple's library (%lu B) -> %s", what, (unsigned long)c.length, mine ? "ours" : "FAILED");
    return mine;
}
static void vg_stitch_log(MTLStitchedLibraryDescriptor *d, const char *stage) {
    vglog("stitchlog %s: %lu graphs, %lu functions", stage, (unsigned long)d.functionGraphs.count,
          (unsigned long)d.functions.count);
    unsigned long i = 0;
    for (MTLFunctionStitchingGraph *g in d.functionGraphs) {
        vglog("stitchlog %s graph[%lu]=%s", stage, i, g.functionName.UTF8String ?: "<nil>");
        unsigned long j = 0;
        for (MTLFunctionStitchingFunctionNode *node in g.nodes) {
            NSString *name = [node respondsToSelector:@selector(name)] ? node.name : @"<no selector>";
            vglog("stitchlog %s graph[%lu].node[%lu] %s=%s", stage, i, j++, object_getClassName(node),
                  name.UTF8String ?: "<nil>");
        }
        i++;
    }
    i = 0;
    for (id<MTLFunction> f in d.functions) {
        vglog("stitchlog %s function[%lu] %s=%s", stage, i++, object_getClassName(f), f.name.UTF8String ?: "<nil>");
    }
}
- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)desc error:(NSError **)error {
    BOOL trace = vg_debug_flag("stitchlog");
    if (trace) {
        vg_stitch_log(desc, "input");
    }
    NSArray *fns = [self vgAppleFunctions:desc.functions what:"stitching"];
    if (!fns) {
        if (error) {
            *error = [NSError errorWithDomain:@"VirtioGPUMetal" code:1
                                     userInfo:@{NSLocalizedDescriptionKey : @"stitching: a function has no Apple twin"}];
        }
        return nil;
    }
    MTLStitchedLibraryDescriptor *d = [desc copy];
    if (trace) {
        vg_stitch_log(d, "copy");
    }
    d.functions = fns;
    if (trace) {
        vg_stitch_log(d, "twins");
    }
    struct objc_super sup = {self, class_getSuperclass(object_getClass(self))};
    id apple = ((id(*)(struct objc_super *, SEL, id, NSError **))objc_msgSendSuper)(
        &sup, @selector(newLibraryWithStitchedDescriptor:error:), d, error);
    if (!apple) {
        vglog("stitching: Apple's stitcher failed: %s", error && *error ? (*error).localizedDescription.UTF8String : "?");
        if (trace) {
            NSArray<NSString *> *frames = [NSThread callStackSymbols];
            for (NSUInteger i = 1; i < frames.count && i < 9; i++) {
                vglog("stitchlog caller: %s", frames[i].UTF8String);
            }
        }
    }
    return [self vgBridge:apple what:"stitching" error:error];
}
- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)desc
                       completionHandler:(MTLNewLibraryCompletionHandler)handler {
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithStitchedDescriptor:desc error:&e];
    if (handler) {
        handler(lib, lib ? nil : e);
    }
}
- (id)vgLinkCI:(SEL)s functions:(NSArray *)fns info:(const void *)info error:(NSError **)error {
    NSArray *apple = [self vgAppleFunctions:fns what:sel_getName(s)] ?: fns;
    struct objc_super sup = {self, class_getSuperclass(object_getClass(self))};
    id lib = ((id(*)(struct objc_super *, SEL, id, const void *, NSError **))objc_msgSendSuper)(&sup, s, apple, info, error);
    if (!lib) {
        vglog("%s: Apple's linker failed: %s", sel_getName(s), error && *error ? (*error).localizedDescription.UTF8String : "?");
        return nil;
    }
    // On Sonoma the SPI calls back through newLibraryWithCIFilters: on this device.
    // That call already translated the library. Only Apple's object has libraryDataContents.
    if ([lib respondsToSelector:@selector(vgSelf)]) {
        if (error) {
            *error = nil;
        }
        return lib;
    }
    return [self vgBridge:lib what:sel_getName(s) error:error];
}
- (id)newLibraryWithCIFilters:(id)fns imageFilterFunctionInfo:(const void *)info error:(NSError **)error {
    return [self vgLinkCI:_cmd functions:fns info:info error:error];
}
- (id)newLibraryWithImageFilterFunctionsSPI:(id)fns imageFilterFunctionInfo:(const void *)info error:(NSError **)error {
    return [self vgLinkCI:_cmd functions:fns info:info error:error];
}

// Dynamic libraries (5d: Core Image's ci_stdlib).
- (BOOL)supportsDynamicLibraries { return YES; }
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)d error:(NSError **)error {
    return vg_new_binary_archive(self, d, error);
}
- (BOOL)supportsRenderDynamicLibraries { return YES; }
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)error {
    return vg_new_dynamic_library(library, error);
}
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error {
    id<MTLLibrary> l = [self newLibraryWithURL:url error:error];
    return l ? vg_new_dynamic_library(l, error) : nil;
}
- (void)newLibraryWithSource:(NSString *)source
                     options:(MTLCompileOptions *)options
           completionHandler:(MTLNewLibraryCompletionHandler)handler {
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:source options:options error:&e];
    if (handler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          handler(lib, lib ? nil : e);
        });
    }
}
// An app's own shaders (5d: Maps/VectorKit): the bundle's default.metallib through our loader. Apple's base class
// made an Apple library of it, whose functions no pipeline of ours can take.
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error {
    NSURL *u = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!u) {
        if (error) {
            *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorFileNotFound
                                     userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"%@ has no default.metallib", bundle.bundlePath]}];
        }
        return nil;
    }
    return [self newLibraryWithURL:u error:error];
}
- (id<MTLLibrary>)newDefaultLibrary {
    return [self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:NULL];
}
- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)error {
    return [self newLibraryWithURL:[NSURL fileURLWithPath:path] error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f error:(NSError **)error {
    return vg_new_compute_pipeline(self, f, error);
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f
                                                           options:(MTLPipelineOption)o
                                                        reflection:(MTLAutoreleasedComputePipelineReflection *)r
                                                             error:(NSError **)error {
    id<MTLComputePipelineState> p = vg_new_compute_pipeline(self, f, error);
    if (r) {
        *r = p ? vg_compute_reflection(f) : nil;
    }
    return p;
}
// The two-argument form Core Animation's luma pass uses (5c: with transparency on, WindowServer aborted on
// "function=compute_average_luma": MTLIOAccelDevice's own version returned nil without an error).
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
                                                               error:(NSError **)error {
    return vg_new_compute_pipeline_sd(self, d.computeFunction, d.stageInputDescriptor, error);
}
// Completion-handler forms, answered synchronously (the base class's would not reach our pipelines either).
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)f
                          completionHandler:(MTLNewComputePipelineStateCompletionHandler)handler {
    NSError *e = nil;
    id<MTLComputePipelineState> p = vg_new_compute_pipeline(self, f, &e);
    handler(p, e);
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)f
                                    options:(MTLPipelineOption)o
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler {
    NSError *e = nil;
    id<MTLComputePipelineState> p = vg_new_compute_pipeline(self, f, &e);
    handler(p, nil, e);
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
                                      options:(MTLPipelineOption)o
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler {
    NSError *e = nil;
    id<MTLComputePipelineState> p = vg_new_compute_pipeline_sd(self, d.computeFunction, d.stageInputDescriptor, &e);
    handler(p, nil, e);
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d
                           completionHandler:(MTLNewRenderPipelineStateCompletionHandler)handler {
    NSError *e = nil;
    id<MTLRenderPipelineState> p = [self newRenderPipelineStateWithDescriptor:d error:&e];
    handler(p, e);
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d
                                     options:(MTLPipelineOption)o
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)handler {
    NSError *e = nil;
    MTLAutoreleasedRenderPipelineReflection r = nil;
    id<MTLRenderPipelineState> p = [self newRenderPipelineStateWithDescriptor:d options:o reflection:&r error:&e];
    handler(p, r, e);
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
                                                             options:(MTLPipelineOption)o
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)r
                                                               error:(NSError **)error {
    id<MTLComputePipelineState> p = vg_new_compute_pipeline_sd(self, d.computeFunction, d.stageInputDescriptor, error);
    if (r) {
        *r = p ? vg_compute_reflection(d.computeFunction) : nil;
    }
    return p;
}

// ---- stage 4c: textures and rendering (VGMTLTexture.m, VGMTLRender.m) ----

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d { return vg_new_texture(self, d); }
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)s plane:(NSUInteger)p {
    return vg_new_surface_texture(self, d, s, p);
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d { return vg_new_sampler(self, d); }
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d {
    return vg_new_depth_stencil(self, d);
}
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d { return vg_new_heap(self, d); }
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d { return vg_heap_texture_size(d); }
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)o {
    return vg_heap_buffer_size(length);
}
// OpenGL (5d, VGMTLGL.m): a pipeline of Apple GL functions is built from our lowering of them, and its reflection
// carries what the lowering returned.
MTLRenderPipelineDescriptor *vg_gl_rewrite_descriptor(id<MTLDevice> device, MTLRenderPipelineDescriptor *d, NSError **err);
void vg_gl_tag_reflection(id r, MTLRenderPipelineDescriptor *d);
id vg_render_reflection(MTLRenderPipelineDescriptor *d);   // VGMTLReflection.m
id vg_compute_reflection(id<MTLFunction> fn);
// A stage with linked visible functions is linked with them first (5d, VGMTLLibrary.m).
id<MTLFunction> vg_function_with_linked(id<MTLFunction> f, MTLLinkedFunctions *lf, NSError **error);
static MTLRenderPipelineDescriptor *vg_link_descriptor(MTLRenderPipelineDescriptor *d, NSError **error) {
    MTLLinkedFunctions *vl = [d respondsToSelector:@selector(vertexLinkedFunctions)] ? d.vertexLinkedFunctions : nil;
    MTLLinkedFunctions *fl = [d respondsToSelector:@selector(fragmentLinkedFunctions)] ? d.fragmentLinkedFunctions : nil;
    BOOL any = vl.functions.count || vl.privateFunctions.count || vl.groups.count || fl.functions.count ||
               fl.privateFunctions.count || fl.groups.count;
    if (!any) {
        return d;
    }
    id<MTLFunction> v = vg_function_with_linked(d.vertexFunction, vl, error);
    id<MTLFunction> f = d.fragmentFunction ? vg_function_with_linked(d.fragmentFunction, fl, error) : nil;
    if (!v || (d.fragmentFunction && !f)) {
        return nil;
    }
    MTLRenderPipelineDescriptor *c = [d copy];
    c.vertexFunction = v;
    c.fragmentFunction = f;
    return c;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error {
    d = vg_link_descriptor(d, error);
    d = d ? vg_gl_rewrite_descriptor(self, d, error) : nil;
    return d ? vg_new_render_pipeline(self, d, error) : nil;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d
                                                           options:(MTLPipelineOption)o
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)r
                                                             error:(NSError **)error {
    if (r) {
        *r = nil;
    }
    d = vg_link_descriptor(d, error);
    d = d ? vg_gl_rewrite_descriptor(self, d, error) : nil;
    if (!d) {
        return nil;
    }
    id<MTLRenderPipelineState> p = vg_new_render_pipeline(self, d, error);
    if (p && r) {   // 5d: reflection of our own (arguments, struct members), with OpenGL's plugin data when it has any
        *r = vg_render_reflection(d);
        vg_gl_tag_reflection(*r, d);
    }
    return p;
}

// The vendor of the GPU underneath (5d): Apple's OpenGL-on-Metal renderer takes a device profile by vendor name and
// asserts on one it doesn't know ("Virtio" crashed every OpenGL app in GLDDeviceRec::initWithDisplayMask).
- (NSString *)vendorName {
    switch (gVk.props.vendorID) {
    case 0x8086: return @"Intel";
    case 0x1002: return @"AMD";
    case 0x10de: return @"NVIDIA";
    default: return @"Virtio";
    }
}

// Metal's compute limit, from Vulkan's (Metal's own ceiling is 1024 threads per threadgroup).
- (MTLSize)maxThreadsPerThreadgroup {
    if (gVk.state <= 0) {
        return MTLSizeMake(1, 1, 1);
    }
    const VkPhysicalDeviceLimits *l = &gVk.props.limits;
    return MTLSizeMake(MIN(l->maxComputeWorkGroupSize[0], 1024u), MIN(l->maxComputeWorkGroupSize[1], 1024u),
                       MIN(l->maxComputeWorkGroupSize[2], 1024u));
}

// What -[_MTLDevice initLimits] and the base class ask a vendor device (the values NV's NVMTLDevice_contract.m gives).
- (NSUInteger)featureProfile {
    // Before Ventura, initLimits recognises Mac2 (10001) but leaves maxColorAttachments at zero for 10002.
    return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 13 ? 10001 : 10002;
}
// Core Animation's capability questions (CA::OGL::new_metal_context), answered here rather than by the base class:
// in WindowServer the base class claimed tile shaders, and CA's calculate_average_luma took its Apple-GPU tile path and
// aborted (5b). We are a Mac2 / Metal3 GPU without tile shading, memoryless targets, framebuffer reads (fetch is
// emulated by copies, slowly) or raster order groups.
static void vg_cap_asked(const char *what, BOOL answer) {
    static NSMutableSet *asked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ asked = [NSMutableSet set]; });
    @synchronized(asked) {
        NSString *k = @(what);
        if ([asked containsObject:k]) {
            return;
        }
        [asked addObject:k];
    }
    vglog("capability %s asked: %s", what, answer ? "YES" : "NO");
}
- (BOOL)supportsTileShaders { vg_cap_asked("supportsTileShaders", NO); return NO; }
- (BOOL)supportsMemorylessRenderTargets { vg_cap_asked("supportsMemorylessRenderTargets", NO); return NO; }
- (BOOL)isFramebufferReadSupported { vg_cap_asked("isFramebufferReadSupported", NO); return NO; }
- (BOOL)supportsRasterOrderGroups { vg_cap_asked("supportsRasterOrderGroups", NO); return NO; }
- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)supportsSIMDShuffleAndFill { return NO; }
- (BOOL)supportsYCBCRFormats12 { return NO; }
- (BOOL)supportsYCBCRPackedFormats12 { return NO; }
- (NSUInteger)doubleFPConfig { return 0; }
- (NSUInteger)halfFPConfig { return 0; }
- (NSUInteger)singleFPConfig { return 0; }
- (NSUInteger)getTimestampFrequency { return 1000000000ULL; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return YES; }
- (BOOL)metalAssertionsEnabled { return NO; }
- (void)setMetalAssertionsEnabled:(BOOL)on { }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format { return 256; }
- (NSUInteger)resourcePatchingTypeForResourceType:(NSUInteger)type { return 0; }
- (void)receive:(id)what { }
- (void)reserveResourceIndicesForResourceType:(NSUInteger)type indices:(NSUInteger *)indices indexCount:(NSUInteger)count { }

// Anything else the base class or a caller sends that we don't answer yet: logged once per selector, then the normal
// unrecognized-selector exception.
- (void)doesNotRecognizeSelector:(SEL)sel {
    vglog("  unanswered selector: %s", sel_getName(sel));
    [super doesNotRecognizeSelector:sel];
}

@end
