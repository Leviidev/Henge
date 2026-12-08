/* Run inside the macOS 27 guest:
   xcrun clang -fobjc-arc -framework Metal -framework Foundation tests/test_pvg_guest_shadow_blur.m -o /tmp/test_shadow_blur
   /tmp/test_shadow_blur
   Exercises the installed compositor library through PVG. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

enum { width = 80, height = 72, rowBytes = 768 };

static float sourceValue(int x, int y, int channel) {
    if (x < 0 || y < 0 || x >= width || y >= height) return 0;
    return ((3 * x + 5 * y + channel) % 32) / 32.0f;
}

static int verify(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipeline,
                  int taps, BOOL horizontal) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                   width:width height:height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> src = [device newTextureWithDescriptor:desc];
    id<MTLTexture> dst = [device newTextureWithDescriptor:desc];
    id<MTLBuffer> input = [device newBufferWithLength:rowBytes * height options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [device newBufferWithLength:rowBytes * height options:MTLResourceStorageModeShared];
    if (!src || !dst || !input || !output) return 1;
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++)
            for (int c = 0; c < 4; c++) ((__fp16 *)input.contents)[y * rowBytes / 2 + 4 * x + c] = sourceValue(x, y, c);
    memset(output.contents, 0x55, output.length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    MTLOrigin origin = MTLOriginMake(0, 0, 0);
    MTLSize size = MTLSizeMake(width, height, 1);
    [blit copyFromBuffer:input sourceOffset:0 sourceBytesPerRow:rowBytes sourceBytesPerImage:0 sourceSize:size
               toTexture:src destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit copyFromBuffer:output sourceOffset:0 sourceBytesPerRow:rowBytes sourceBytesPerImage:0 sourceSize:size
               toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit endEncoding];

    int radius = taps / 2;
    uint16_t uniforms[10] = {(uint16_t)(horizontal ? -radius : 0), (uint16_t)(horizontal ? 0 : -radius), 0, 0,
                            horizontal ? 32 : 0, horizontal ? 0 : 32, 32, 32, horizontal ? 1 : 0, 0x3800}; /* RGB scale 0.5 */
    __fp16 weights[28] = {0};
    weights[0] = 0.25f; weights[radius] = 0.5f; weights[taps - 1] = 0.25f;
    id<MTLBuffer> params = [device newBufferWithBytes:uniforms length:sizeof uniforms options:MTLResourceStorageModeShared];
    id<MTLBuffer> kernel = [device newBufferWithBytes:weights length:sizeof weights options:MTLResourceStorageModeShared];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pipeline];
    [enc setTexture:src atIndex:0]; [enc setTexture:dst atIndex:1];
    [enc setBuffer:params offset:0 atIndex:0]; [enc setBuffer:kernel offset:0 atIndex:1];
    [enc setImageblockWidth:32 height:32];
    [enc dispatchThreadgroups:MTLSizeMake((width + 31) / 32, (height + 31) / 32, 1) threadsPerThreadgroup:MTLSizeMake(32, 32, 1)];
    [enc endEncoding];
    blit = [cb blitCommandEncoder];
    [blit copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size toBuffer:output
         destinationOffset:0 destinationBytesPerRow:rowBytes destinationBytesPerImage:0];
    [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { NSLog(@"%@", cb.error); return 1; }

    int bad = 0;
    for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) for (int c = 0; c < 4; c++) {
        int dx = horizontal ? radius : 0, dy = horizontal ? 0 : radius;
        float expected = (sourceValue(x-dx,y-dy,c) + 2 * sourceValue(x,y,c) + sourceValue(x+dx,y+dy,c)) * 0.25f;
        if (c < 3) expected *= 0.5f;
        float actual = ((__fp16 *)output.contents)[y * rowBytes / 2 + 4 * x + c];
        if (actual != expected) {
            if (!bad) printf("first mismatch at %d,%d channel %d: %.6f vs %.6f\n", x,y,c,actual,expected);
            bad++;
        }
    }
    printf("taps=%d axis=%c mismatches=%d/%d\n", taps, horizontal ? 'X' : 'Y', bad, width * height * 4);
    return bad != 0;
}

int main(void) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [d newCommandQueue];
    NSError *error = nil;
    NSURL *url = [NSURL fileURLWithPath:@"/System/Library/Frameworks/QuartzCore.framework/Resources/default.metallib"];
    id<MTLLibrary> lib = [d newLibraryWithURL:url error:&error];
    if (!lib || !q) { NSLog(@"%@", error); return 2; }
    int failures = 0;
    for (NSNumber *n in @[@5, @7, @11, @15, @19, @23, @27]) { @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"compute_simd_blur_%@", n];
        id<MTLFunction> f = [lib newFunctionWithName:name];
        if (!f) { NSLog(@"missing %@", name); return 2; }
        id<MTLComputePipelineState> state = [d newComputePipelineStateWithFunction:f error:&error];
        if (!state) { NSLog(@"%@", error); return 2; }
        failures += verify(d, q, state, n.intValue, NO);
        failures += verify(d, q, state, n.intValue, YES);
    }}
    return failures != 0;
}}
