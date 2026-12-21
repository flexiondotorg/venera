#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

static NSString *const source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "vertex float4 vs(uint i [[vertex_id]]) {\n"
     "    float2 p[3] = {float2(-0.75, -0.75), float2(0, 0.75), float2(0.75, -0.75)};\n"
     "    return float4(p[i], 0, 1);\n"
     "}\n"
     "fragment float4 fs() { return float4(1, 0, 0, 1); }\n";

static int draw(id<MTLDevice> device) {
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:[MTLCompileOptions new] error:&error];
    if (!library) {
        printf("MSL compilation failed: %s\n", error.description.UTF8String ?: "(no error detail)");
        return 1;
    }
    MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
    pipeline.vertexFunction = [library newFunctionWithName:@"vs"];
    pipeline.fragmentFunction = [library newFunctionWithName:@"fs"];
    pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
    if (!state) {
        printf("Render pipeline failed: %s\n", error.description.UTF8String ?: "(no error detail)");
        return 1;
    }

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:64 height:64 mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [device newTextureWithDescriptor:desc];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (!target || !commands) {
        puts("Failed to create the render target or command buffer");
        return 1;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
    if (!render) {
        puts("Failed to create render encoder");
        return 1;
    }
    [render setRenderPipelineState:state];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    if (!blit) {
        puts("Failed to create blit encoder");
        return 1;
    }
    [blit synchronizeResource:target];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.status != MTLCommandBufferStatusCompleted) {
        printf("Command buffer failed: %s\n", commands.error.description.UTF8String ?: "(no error detail)");
        return 1;
    }

    uint8_t pixels[64][64][4] = {0};
    [target getBytes:pixels bytesPerRow:sizeof pixels[0] fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
    const uint8_t *inside = pixels[32][32], *outside = pixels[2][2];
    const uint8_t red[] = {255, 0, 0, 255}, blue[] = {0, 0, 255, 255};
    printf("Inside (32,32) RGBA: %u %u %u %u\n", inside[0], inside[1], inside[2], inside[3]);
    printf("Outside (2,2) RGBA: %u %u %u %u\n", outside[0], outside[1], outside[2], outside[3]);
    BOOL ok = !memcmp(inside, red, sizeof red) && !memcmp(outside, blue, sizeof blue);
    puts(ok ? "Triangle PASS" : "Triangle FAIL: expected red inside and blue outside");
    return ok ? 0 : 1;
}

static int checkDevice(const char *selector, NSUInteger index, id<MTLDevice> device) {
    if (!device) {
        printf("selector=%s status=NONE\n", selector);
        return 1;
    }
    printf("selector=%s index=%lu name=%s\n", selector, (unsigned long)index, device.name.UTF8String ?: "(unnamed)");
    @try {
        printf("registryID=%llu\n", (unsigned long long)device.registryID);
    } @catch (NSException *exception) {
        printf("registryID unavailable: %s\n", exception.description.UTF8String);
    }
    int failed = 1;
    @try {
        failed = draw(device);
    } @catch (NSException *exception) {
        printf("Exception: %s\n", exception.description.UTF8String);
    }
    printf("selector=%s index=%lu status=%s\n", selector, (unsigned long)index, failed ? "FAIL" : "PASS");
    return failed;
}

static int compareDevices(void) {
    puts("MTLCreateSystemDefaultDevice");
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    puts("MTLCopyAllDevices");
    NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
    printf("count=%lu\n", (unsigned long)all.count);
    int failed = checkDevice("default", 0, device);
    if (!all.count) {
        puts("selector=explicit status=NONE");
        failed = 1;
    }
    for (NSUInteger i = 0; i < all.count; i++) {
        failed |= checkDevice("explicit", i, all[i]);
    }
    printf("probe_exit=%d\n", failed);
    return failed;
}

@interface TriangleApp : NSObject <NSApplicationDelegate>
@end

@implementation TriangleApp
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 360, 120)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreBuffered defer:NO];
    window.title = @"Metal device comparison";
    [window makeKeyAndOrderFront:nil];
    exit(compareDevices());
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *path = NSBundle.mainBundle.bundlePath;
        BOOL app = [path hasSuffix:@".app"];
        if (app && (argc < 2 || !freopen(argv[argc - 1], "wx", stdout) ||
                    dup2(fileno(stdout), STDERR_FILENO) < 0)) return 2;
        setvbuf(stdout, NULL, _IOLBF, 0);
        printf("context=%s VGMTL_ENABLE=%s\n", app ? "app" : "cli", getenv("VGMTL_ENABLE") ?: "unset");
        printf("pid=%d bundle=%s\n", getpid(), path.UTF8String);
        if (!app) return compareDevices();
        NSApplication *application = [NSApplication sharedApplication];
        [application setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) TriangleApp *delegate = [TriangleApp new];
        application.delegate = delegate;
        [application run];
        return 2;
    }
}
