/* Run inside the macOS guest:
   clang -fobjc-arc -framework Metal -framework Foundation tests/pvg_linear_readback.m -o /tmp/linear-readback
   /tmp/linear-readback */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static BOOL check(id<MTLDevice> device, id<MTLCommandQueue> queue, NSUInteger row) {
    const NSUInteger width = 102, height = 102, outputRow = 512;
    const uint32_t colors[] = {0xff227ad8, 0xff26b85f};
    id<MTLBuffer> source = [device newBufferWithLength:row * height options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [device newBufferWithLength:outputRow * height options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                   width:width height:height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [source newTextureWithDescriptor:desc offset:0 bytesPerRow:row];
    if (!texture || !output) {
        fprintf(stderr, "Could not create the test resources for row %lu\n", (unsigned long)row);
        return NO;
    }
    BOOL passed = YES;
    for (size_t i = 0; i < sizeof(colors) / sizeof(*colors); i++) {
        for (NSUInteger y = 0; y < height; y++) {
            uint32_t *line = (uint32_t *)((uint8_t *)source.contents + y * row);
            for (NSUInteger x = 0; x < width; x++) line[x] = colors[i];
        }
        memset(output.contents, 0, output.length);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(width, height, 1) toBuffer:output destinationOffset:0
        destinationBytesPerRow:outputRow destinationBytesPerImage:0];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "Metal readback failed: %s\n", cb.error.localizedDescription.UTF8String ?: "command did not complete");
            return NO;
        }
        uint32_t pixel;
        memcpy(&pixel, (uint8_t *)output.contents + (height / 2) * outputRow + (width / 2) * sizeof(pixel), sizeof(pixel));
        printf("row=%lu expected=%08x actual=%08x\n", (unsigned long)row, colors[i], pixel);
        if (pixel != colors[i]) passed = NO;
    }
    return passed;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) return 1;
        BOOL copied = check(device, queue, 416);
        BOOL direct = check(device, queue, 512);
        return copied && direct ? 0 : 1;
    }
}
