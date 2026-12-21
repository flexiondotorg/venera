// VGMTL_ENABLE=1 ./mtlhandoff
// VGMTL_ENABLE=1 ./mtlhandoff --publication-faults
// Scheduling is not completion. Probe early, but only score reads after the writer has finished.
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#include <poll.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { W = 896, H = 480, Rounds = 16, Burst = 3 };

static uint32_t colour(int frame) {
    return 0xff000000u | ((frame * 53 + 3) & 255) << 16 | ((frame * 91 + 7) & 255) << 8 | ((frame * 37 + 11) & 255);
}

static int sample_status(id<MTLCommandQueue> q, id<MTLTexture> texture, id<MTLBuffer> out, int frame,
                         const char *phase, MTLCommandBufferStatus *status) {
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
    if (status) *status = cb.status;
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"frame=%d phase=%s read status=%lu error=%@", frame, phase, (unsigned long)cb.status, cb.error);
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

static int sample(id<MTLCommandQueue> q, id<MTLTexture> texture, id<MTLBuffer> out, int frame, const char *phase) {
    return sample_status(q, texture, out, frame, phase, NULL);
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

static id<MTLCommandBuffer> encode_colour(id<MTLCommandQueue> q, id<MTLTexture> texture, int frame) {
    uint32_t c = colour(frame);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(((c >> 16) & 255) / 255.0,
                                                            ((c >> 8) & 255) / 255.0, (c & 255) / 255.0, 1);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:pass];
    if (!render) return nil;
    [render endEncoding];
    return cb;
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
            id<MTLCommandBuffer> cb = commands[i] = encode_colour(q, texture, frame);
            if (!cb) return 2;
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

// Fault modes use the real publication key format, but control its lifetime via
// pipes instead of relying on the duration of GPU work or a racing sleep.
static BOOL receive(int fd, char expected, int timeout_ms) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    char token;
    return poll(&p, 1, timeout_ms) == 1 && read(fd, &token, 1) == 1 && token == expected;
}

static BOOL set_publication(IOSurfaceRef surface, NSString *key, uint64_t started) {
    NSNumber *value = @(started);
    IOSurfaceSetValue(surface, (__bridge CFStringRef)key, (__bridge CFNumberRef)value);
    return [CFBridgingRelease(IOSurfaceCopyValue(surface, (__bridge CFStringRef)key)) isEqual:value];
}

static void paint_rows(IOSurfaceRef surface, int frame, int first, int end) {
    uint8_t *base = IOSurfaceGetBaseAddress(surface);
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    for (int y = first; y < end; y++) {
        uint32_t *row = (uint32_t *)(base + y * stride);
        for (int x = 0; x < W; x++) row[x] = colour(frame);
    }
}

static BOOL surface_matches(IOSurfaceRef surface, int frame) {
    IOSurfaceLockOptions options = kIOSurfaceLockReadOnly | kIOSurfaceLockAvoidSync;
    if (IOSurfaceLock(surface, options, NULL) != KERN_SUCCESS) return NO;
    const uint8_t *base = IOSurfaceGetBaseAddress(surface);
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    BOOL matches = YES;
    for (int y = 0; y < H && matches; y++) {
        const uint32_t *row = (const uint32_t *)(base + y * stride);
        for (int x = 0; x < W; x++) {
            if (row[x] != colour(frame)) {
                matches = NO;
                break;
            }
        }
    }
    return IOSurfaceUnlock(surface, options, NULL) == KERN_SUCCESS && matches;
}

static BOOL write_colour(id<MTLCommandQueue> q, id<MTLTexture> texture, int frame) {
    id<MTLCommandBuffer> cb = encode_colour(q, texture, frame);
    if (!cb) return NO;
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusCompleted) return YES;
    NSLog(@"write failed: %@", cb.error);
    return NO;
}

static int publication_reader(id<MTLCommandQueue> q, id<MTLTexture> texture) {
    id<MTLBuffer> out = [q.device newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
    if (!out.contents || write(STDOUT_FILENO, "R", 1) != 1 || !receive(STDIN_FILENO, 'C', 30000)) return 2;
    if (sample(q, texture, out, 0, "warm") != 0) return 2;
    if (write(STDOUT_FILENO, "R", 1) != 1 || !receive(STDIN_FILENO, 'T', 30000)) return 2;

    MTLCommandBufferStatus status = MTLCommandBufferStatusNotEnqueued;
    int rows = sample_status(q, texture, out, 1, "timeout", &status);
    // A pending partial frame must not produce a successful stale or mixed read.
    // A reader which waits until the watchdog releases the write can succeed.
    BOOL timeoutPassed = (status == MTLCommandBufferStatusError) || (status == MTLCommandBufferStatusCompleted && rows == 0);
    if (write(STDOUT_FILENO, "T", 1) != 1 || !receive(STDIN_FILENO, 'C', 30000)) return 2;
    int recovered = sample(q, texture, out, 1, "timeout-recovered");
    fprintf(stderr, "publication timeout: %s\n", timeoutPassed && recovered == 0 ? "PASS" : "FAIL");

    if (write(STDOUT_FILENO, "R", 1) != 1 || !receive(STDIN_FILENO, 'D', 30000)) return 2;
    uint32_t seed = IOSurfaceGetSeed(texture.iosurface);
    status = MTLCommandBufferStatusNotEnqueued;
    rows = sample_status(q, texture, out, 2, "orphan-first", &status);
    BOOL first = status == MTLCommandBufferStatusError || (status == MTLCommandBufferStatusCompleted && rows == 0);
    NSNumber *invalid = CFBridgingRelease(IOSurfaceCopyValue(texture.iosurface, CFSTR("VeneraInvalidSeed")));
    fprintf(stderr, "orphan cleanup: current seed=%u, invalid seed=%s\n", seed, invalid ? invalid.stringValue.UTF8String : "none");
    int retry = sample(q, texture, out, 2, "orphan-retry");
    BOOL orphanPassed = first && retry == 0 && seed == IOSurfaceGetSeed(texture.iosurface);
    fprintf(stderr, "publication orphan: %s\n", orphanPassed ? "PASS" : "FAIL");
    return !(timeoutPassed && recovered == 0 && orphanPassed);
}

static int publication_writer(id<MTLCommandQueue> q, id<MTLTexture> texture, int publish, int ready) {
    IOSurfaceRef surface = texture.iosurface;
    if (!receive(ready, 'R', 30000) || !write_colour(q, texture, 0) || write(publish, "C", 1) != 1 ||
        !receive(ready, 'R', 30000)) return 2;

    // Publish then change the seed, but copy only half the new pixels. The
    // remainder is written after the sample or after a five-second watchdog.
    NSString *held = [NSString stringWithFormat:@"VeneraWriting.%d.999999", getpid()];
    uint32_t before = IOSurfaceGetSeed(surface);
    if (!set_publication(surface, held, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) return 2;
    if (IOSurfaceLock(surface, kIOSurfaceLockAvoidSync, NULL) != KERN_SUCCESS) return 2;
    paint_rows(surface, 1, 0, H / 2);
    BOOL advanced = IOSurfaceGetSeed(surface) != before;
    BOOL notified = advanced && write(publish, "T", 1) == 1;
    BOOL acknowledged = notified && receive(ready, 'T', 5000);
    paint_rows(surface, 1, H / 2, H);
    kern_return_t unlocked = IOSurfaceUnlock(surface, kIOSurfaceLockAvoidSync, NULL);
    IOSurfaceRemoveValue(surface, (__bridge CFStringRef)held);
    if (!notified || unlocked != KERN_SUCCESS || (!acknowledged && !receive(ready, 'T', 30000))) return 2;
    if (!surface_matches(surface, 1)) return 2;
    if (write(publish, "C", 1) != 1 || !receive(ready, 'R', 30000)) return 2;

    // An abandoned submission never touched the surface. A healthy producer
    // subsequently writes a new seed, which cleanup must not poison.
    NSTask *dead = [NSTask new];
    dead.executableURL = [NSURL fileURLWithPath:@"/usr/bin/true"];
    NSError *error = nil;
    if (![dead launchAndReturnError:&error]) return 2;
    pid_t pid = dead.processIdentifier;
    [dead waitUntilExit];
    if (dead.terminationStatus || kill(pid, 0) != -1 || errno != ESRCH) return 2;
    NSString *orphan = [NSString stringWithFormat:@"VeneraWriting.%d.0", pid];
    before = IOSurfaceGetSeed(surface);
    if (!set_publication(surface, orphan, 0) || !write_colour(q, texture, 2) || IOSurfaceGetSeed(surface) == before ||
        !surface_matches(surface, 2)) return 2;
    if (write(publish, "D", 1) != 1) return 2;
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL faults = argc >= 2 && !strcmp(argv[1], "--publication-faults");
        BOOL child = faults ? argc == 3 : argc == 2;
        if ((!faults && argc > 2) || (faults && argc > 3)) return 2;
        // Only synthetic colours are shared by ID. Each process keeps its own Metal texture throughout.
        IOSurfaceRef s = child ? IOSurfaceLookup((IOSurfaceID)strtoul(argv[faults ? 2 : 1], NULL, 10)) :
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
        if (faults && ![dev.name containsString:@"Virtio-GPU Venus"]) {
            fprintf(stderr, "publication faults require the Venera Metal renderer\n");
            return 2;
        }
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:W height:H mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d iosurface:s plane:0];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!texture || !q) {
            fprintf(stderr, "mtlhandoff: cannot create Metal texture or queue\n");
            return 2;
        }
        fprintf(stderr, "%s pid=%d surface=%u device=%s\n", child ? "reader" : "writer",
                getpid(), IOSurfaceGetID(s), dev.name.UTF8String);
        if (child) {
            int status = faults ? publication_reader(q, texture) : reader(q, texture);
            CFRelease(s);
            return status;
        }
        NSTask *task = [NSTask new];
        task.executableURL = NSBundle.mainBundle.executableURL;
        NSString *surfaceID = @(IOSurfaceGetID(s)).stringValue;
        task.arguments = faults ? @[@"--publication-faults", surfaceID] : @[surfaceID];
        NSPipe *publish = [NSPipe pipe], *ready = [NSPipe pipe];
        task.standardInput = publish;
        task.standardOutput = ready;
        NSError *error = nil;
        if (![task launchAndReturnError:&error]) {
            NSLog(@"cannot launch reader: %@", error);
            return 2;
        }
        int publishFD = publish.fileHandleForWriting.fileDescriptor, readyFD = ready.fileHandleForReading.fileDescriptor;
        int status = faults ? publication_writer(q, texture, publishFD, readyFD) : writer(q, texture, publishFD, readyFD);
        [publish.fileHandleForWriting closeFile];
        [task waitUntilExit];
        CFRelease(s);
        return status || task.terminationReason != NSTaskTerminationReasonExit ? 2 : task.terminationStatus;
    }
}
