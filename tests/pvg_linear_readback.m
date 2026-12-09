/* Run inside the macOS guest:
   clang -fobjc-arc -framework Metal -framework Foundation tests/pvg_linear_readback.m -o /tmp/linear-readback
   /tmp/linear-readback */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static BOOL completed(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusCompleted)
        return YES;
    fprintf(stderr, "GPU error: %s\n", cb.error.localizedDescription.UTF8String ?: "incomplete");
    return NO;
}

static int checkRow(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, NSUInteger row,
                    NSUInteger controlPitch) {
    const NSUInteger n = 102;
    MTLSize size = MTLSizeMake(n, n, 1);
    MTLOrigin origin = MTLOriginMake(0, 0, 0);
    id<MTLBuffer> mem = [device newBufferWithLength:n * row options:MTLResourceStorageModeShared];
    id<MTLBuffer> other = [device newBufferWithLength:n * controlPitch options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:n
                                                                                   height:n
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [mem newTextureWithDescriptor:desc offset:0 bytesPerRow:row];
    if (!mem || !t || !other) {
        printf("resource creation failed for pitch %lu\n", (unsigned long)row);
        return 1;
    }
    uint32_t *center = (uint32_t *)((uint8_t *)mem.contents + 51 * row) + 51;
    uint32_t *out = (uint32_t *)((uint8_t *)other.contents + 51 * controlPitch) + 51;
    int failures = 0;
    for (unsigned color = 1; color <= 2; color++) {
        uint32_t expected = color == 1 ? 0xff227ad8 : 0xff26b85f;
        *center = expected;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:t
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:origin
                          sourceSize:size
                            toBuffer:other
                   destinationOffset:0
              destinationBytesPerRow:controlPitch
            destinationBytesPerImage:0];
        [b endEncoding];
        if (!completed(cb) || *out != expected)
            failures++;
        printf("pitch=%lu readback expected=%08x actual=%08x\n", (unsigned long)row, expected, *out);
    }
    /* A blit to the texture must precede a later write to its backing buffer. */
    memset(other.contents, 0x33, other.length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:other
               sourceOffset:0
          sourceBytesPerRow:controlPitch
        sourceBytesPerImage:0
                 sourceSize:size
                  toTexture:t
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:origin];
    [b fillBuffer:mem range:NSMakeRange(51 * row + 4 * 51, 4) value:0x55];
    [b endEncoding];
    if (!completed(cb) || *center != 0x55555555 || center[-1] != 0x33333333)
        failures++;
    printf("pitch=%lu ordered write expected=55555555/33333333 actual=%08x/%08x\n", (unsigned long)row, *center, center[-1]);
    /* A fragment store must reach the backing buffer before the following blit. */
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> writable = [mem newTextureWithDescriptor:desc offset:0 bytesPerRow:row];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> attachment = [device newTextureWithDescriptor:desc];
    if (!writable || !attachment || !pipeline)
        return failures + 1;
    memset(mem.contents, 0x11, mem.length);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = attachment;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:pass];
    [render setRenderPipelineState:pipeline];
    [render setFragmentTexture:writable atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    id<MTLBlitCommandEncoder> readback = [cb blitCommandEncoder];
    [readback copyFromBuffer:mem sourceOffset:51 * row + 51 * 4 toBuffer:other destinationOffset:0 size:4];
    [readback endEncoding];
    if (!completed(cb) || *center != 0xff00ff00 || center[-1] != 0xff00ff00 || *(uint32_t *)other.contents != 0xff00ff00)
        failures++;
    printf("fragment -> buffer copy expected=ff00ff00 actual=%08x\n", *(uint32_t *)other.contents);
    printf("pitch=%lu fragment write expected=ff00ff00/ff00ff00 actual=%08x/%08x\n", (unsigned long)row, *center, center[-1]);
    return failures;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q)
            return 2;
        NSUInteger alignment = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm];
        if (!alignment)
            return 2;
        NSUInteger negotiated = ((408 + alignment - 1) / alignment) * alignment;
        NSUInteger control = ((512 + alignment - 1) / alignment) * alignment;
        printf("BGRA8 alignment=%lu buffer alignment=%lu row=%lu control=%lu\n", (unsigned long)alignment,
               (unsigned long)[dev minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm],
               (unsigned long)negotiated, (unsigned long)control);
        NSError *err = nil;
        NSString *src = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "vertex float4 vs(uint i [[vertex_id]]) {"
                         "    float2 p[3] = {float2(-1,-1), float2(3,-1), float2(-1,3)};"
                         "    return float4(p[i], 0, 1);"
                         "}"
                         "fragment float4 fs(float4 p [[position]], texture2d<float,access::write> t [[texture(0)]]) {"
                         "    t.write(float4(0,1,0,1), uint2(p.xy));"
                         "    return float4(1);"
                         "}";
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "library %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipeline) {
            fprintf(stderr, "pipeline %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        int a = checkRow(dev, q, pipeline, negotiated, control);
        int b = checkRow(dev, q, pipeline, control, control);
        return a || b;
    }
}
