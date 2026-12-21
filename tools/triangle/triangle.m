#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

static NSString *const source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "vertex float4 vs(uint i [[vertex_id]]) {\n"
     "    float2 p[3] = {float2(-0.75, -0.75), float2(0, 0.75), float2(0.75, -0.75)};\n"
     "    return float4(p[i], 0, 1);\n"
     "}\n"
     "fragment float4 fs() { return float4(1, 0, 0, 1); }\n";

int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        printf("Metal device: %s\n", device ? device.name.UTF8String : "(none)");
        if (!device) return 1;

        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:[MTLCompileOptions new] error:&error];
        if (!library) {
            NSLog(@"MSL compilation failed: %@", error);
            return 1;
        }
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"vs"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"fs"];
        pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        if (!state) {
            NSLog(@"Render pipeline failed: %@", error);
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
        [render setRenderPipelineState:state];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit synchronizeResource:target];
        [blit endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted) {
            NSLog(@"Command buffer failed: %@", commands.error);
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
}
