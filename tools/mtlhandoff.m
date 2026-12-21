// VGMTL_ENABLE=1 ./mtlhandoff
// Scheduling is not completion. Probe early, but only score reads after the writer has finished.
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#include <poll.h>
#include <unistd.h>

enum { W = 896, H = 480, Rounds = 16, Burst = 3 };

static uint32_t colour(int frame) {
    return 0xff000000u | ((frame * 53 + 3) & 255) << 16 | ((frame * 91 + 7) & 255) << 8 | ((frame * 37 + 11) & 255);
}

static int sample(id<MTLCommandQueue> q, id<MTLTexture> texture, id<MTLBuffer> out, int frame, const char *phase) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return -1;
    uint32_t before = IOSurfaceGetSeed(texture.iosurface);
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:0
     destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"read failed: %@", cb.error);
        return -1;
    }
    uint32_t after = IOSurfaceGetSeed(texture.iosurface), want = colour(frame);
    const uint32_t *pixels = out.contents;
    int rows = 0, first = -1, last = -1;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            int i = y * W + x;
            if (pixels[i] != want) {
                if (rows == 0) first = i;
                rows++;
                last = y;
                break;
            }
        }
    }
    fprintf(stderr, "frame=%d phase=%s seed=%u->%u expected=%08x different_rows=%d", frame, phase, before, after, want, rows);
    if (rows) fprintf(stderr, " first=%d,%d actual=%08x last_row=%d", first % W, first / W, pixels[first], last);
    fputc('\n', stderr);
    memset(out.contents, 0, out.length);
    return rows;
}

static int reader(id<MTLCommandQueue> q, id<MTLTexture> texture) {
    id<MTLBuffer> out = [q.device newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
    if (!out.contents) return 2;
    int failed = 0, frame = -1;
    for (int round = 0; round < Rounds; round++) @autoreleasepool {
        // Acknowledge after both reads. The producer cannot reuse this surface until then.
        uint32_t oldSeed = IOSurfaceGetSeed(texture.iosurface);
        if (write(STDOUT_FILENO, "R", 1) != 1) return 2;
        frame += round < Rounds / 2 ? 1 : Burst;
        char token;
        if (round) {
            if (read(STDIN_FILENO, &token, 1) != 1 || token != 'S') return 2;
            struct pollfd done = {.fd = STDIN_FILENO, .events = POLLIN};
            // On a single commit, target the seed change at IOSurfaceLock. A blit of
            // the previous frame can otherwise finish after the entire write-back.
            if (round < Rounds / 2) {
                for (int i = 0; i < 250 && IOSurfaceGetSeed(texture.iosurface) == oldSeed; i++) {
                    if (poll(&done, 1, 1) != 0) break;
                }
            }
            // Keep sampling while the producer is active. Each blit waits for its own GPU completion.
            do {
                if (sample(q, texture, out, frame, "scheduled") < 0) return 2;
            } while (poll(&done, 1, 0) == 0);
        }
        if (read(STDIN_FILENO, &token, 1) != 1 || token != 'C') return 2;
        for (int i = 0; i < 2; i++) {
            int rows = sample(q, texture, out, frame, i ? "cached" : "completed");
            if (rows < 0) return 2;
            failed += rows != 0;
        }
    }
    fprintf(stderr, "mtlhandoff: %s (%d stale reads after completion)\n", failed ? "FAIL" : "PASS", failed);
    return failed != 0;
}

static int writer(id<MTLCommandQueue> q, id<MTLTexture> texture, int publish, int ready) {
    int frame = 0;
    for (int round = 0; round < Rounds; round++) @autoreleasepool {
        char token;
        if (read(ready, &token, 1) != 1 || token != 'R') return 2;
        // First a synchronised control, then single frames, then consecutive commits on one queue.
        int count = round < Rounds / 2 ? 1 : Burst;
        id<MTLCommandBuffer> commands[Burst];
        for (int i = 0; i < count; i++, frame++) {
            uint32_t c = colour(frame);
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = texture;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(((c >> 16) & 255) / 255.0,
                                                                    ((c >> 8) & 255) / 255.0, (c & 255) / 255.0, 1);
            id<MTLCommandBuffer> cb = commands[i] = [q commandBuffer];
            id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:pass];
            if (!render) return 2;
            [render endEncoding];
            if (round && i == count - 1) {
                [cb addScheduledHandler:^(id<MTLCommandBuffer> scheduled) {
                    if (write(publish, "S", 1) != 1) exit(2);
                }];
            }
            [cb commit];
        }
        [commands[count - 1] waitUntilScheduled];
        for (int i = 0; i < count; i++) {
            [commands[i] waitUntilCompleted];
            if (commands[i].status != MTLCommandBufferStatusCompleted) {
                NSLog(@"write failed: %@", commands[i].error);
                return 2;
            }
        }
        if (write(publish, "C", 1) != 1) return 2;
    }
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // Only synthetic colours are shared by ID. Each process keeps its own Metal texture throughout.
        IOSurfaceRef s = argc == 2 ? IOSurfaceLookup((IOSurfaceID)strtoul(argv[1], NULL, 10)) :
            IOSurfaceCreate((__bridge CFDictionaryRef) @{
                (id)kIOSurfaceWidth : @(W), (id)kIOSurfaceHeight : @(H), (id)kIOSurfaceBytesPerElement : @4,
                (id)kIOSurfaceBytesPerRow : @(W * 4), (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA'),
                (id)kIOSurfaceIsGlobal : @YES
            });
        if (!s || IOSurfaceGetWidth(s) != W || IOSurfaceGetHeight(s) != H) {
            fprintf(stderr, "mtlhandoff: cannot share IOSurface\n");
            return 2;
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:W height:H mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d iosurface:s plane:0];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!texture || !q) {
            fprintf(stderr, "mtlhandoff: cannot create Metal texture or queue\n");
            return 2;
        }
        fprintf(stderr, "%s pid=%d surface=%u device=%s\n", argc == 2 ? "reader" : "writer",
                getpid(), IOSurfaceGetID(s), dev.name.UTF8String);
        if (argc == 2) {
            int status = reader(q, texture);
            CFRelease(s);
            return status;
        }
        NSTask *task = [NSTask new];
        task.executableURL = NSBundle.mainBundle.executableURL;
        task.arguments = @[@(IOSurfaceGetID(s)).stringValue];
        NSPipe *publish = [NSPipe pipe], *ready = [NSPipe pipe];
        task.standardInput = publish;
        task.standardOutput = ready;
        NSError *error = nil;
        if (![task launchAndReturnError:&error]) {
            NSLog(@"cannot launch reader: %@", error);
            return 2;
        }
        int status = writer(q, texture, publish.fileHandleForWriting.fileDescriptor, ready.fileHandleForReading.fileDescriptor);
        [publish.fileHandleForWriting closeFile];
        [task waitUntilExit];
        CFRelease(s);
        return status || task.terminationReason != NSTaskTerminationReasonExit ? 2 : task.terminationStatus;
    }
}
