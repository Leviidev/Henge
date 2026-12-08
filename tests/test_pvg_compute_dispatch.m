/* Exercise the guest command decoder without depending on a particular GPU's compiler limits. */
#import "../devices/pvg_metal.m"
#include <assert.h>

@interface TestState : NSObject
@property NSUInteger maxTotalThreadsPerThreadgroup;
@end
@implementation TestState
@end

@interface TestDevice : NSObject
@property NSUInteger compiles, compiledLimit;
@end
@implementation TestDevice
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }
- (id)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)desc options:(MTLPipelineOption)options
                                reflection:(MTLComputePipelineReflection **)reflection error:(NSError **)error {
    self.compiles++;
    assert(desc.maxTotalThreadsPerThreadgroup == 1024);
    if (!self.compiledLimit) return nil;
    TestState *state = [TestState new];
    state.maxTotalThreadsPerThreadgroup = self.compiledLimit;
    return state;
}
@end

@interface TestEncoder : NSObject
@property (strong) id state;
@property NSUInteger binds, groups, grids;
@end
@implementation TestEncoder
- (void)setComputePipelineState:(id)state { self.state = state; self.binds++; }
- (void)dispatchThreadgroups:(MTLSize)grid threadsPerThreadgroup:(MTLSize)group {
    assert(grid.width == 3 && group.width == 32);
    self.groups++;
}
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)group {
    assert(grid.width == 65 && group.width == 32);
    self.grids++;
}
@end

@interface TestReplay : HvReplay
@property (strong) HvObject *fixture;
@end
@implementation TestReplay
- (HvObject *)object:(uint32_t)ref task:(uint32_t)task { return self.fixture; }
@end

static void bindPipeline(TestReplay *replay, TestEncoder *enc, NSUInteger limit) {
    TestState *base = [TestState new];
    base.maxTotalThreadsPerThreadgroup = limit;
    HvObject *pipeline = [HvObject new];
    pipeline->object = base;
    pipeline->compute_descriptor = [MTLComputePipelineDescriptor new];
    replay.fixture = pipeline;
    uint32_t ref = 1;
    [replay compute:(id)enc tag:208 rec:(Rec){(const uint8_t *)&ref, sizeof ref} task:1];
}

static void dispatchGroup(TestReplay *replay, TestEncoder *enc, uint32_t tag, NSUInteger height) {
    MTLSize args[] = {MTLSizeMake(tag == 200 ? 3 : 65, 1, 1), MTLSizeMake(32, height, 1)};
    [replay compute:(id)enc tag:tag rec:(Rec){(const uint8_t *)args, sizeof args} task:1];
}

int main(void) { @autoreleasepool {
    TestReplay *replay = [TestReplay new];
    TestDevice *device = [TestDevice new];
    TestEncoder *enc = [TestEncoder new];
    replay->device = (id)device;
    replay->complaints = [NSMutableSet set];
    bindPipeline(replay, enc, 512);
    id base = enc.state;
    dispatchGroup(replay, enc, 200, 1);
    assert(enc.state == base && enc.binds == 1 && enc.groups == 1 && !device.compiles);

    dispatchGroup(replay, enc, 200, 32); /* compiler temporarily unavailable */
    assert(enc.state == base && enc.groups == 1 && replay->skipped_compute == 1);
    device.compiledLimit = 1024;
    dispatchGroup(replay, enc, 200, 32);
    id wide = enc.state;
    assert(wide != base && enc.groups == 2 && device.compiles == 2);
    dispatchGroup(replay, enc, 202, 1);
    assert(enc.state == base && enc.grids == 1);
    dispatchGroup(replay, enc, 202, 32);
    assert(enc.state == wide && enc.grids == 2 && device.compiles == 2);

    bindPipeline(replay, enc, 1024); /* independent guest pipeline */
    id next = enc.state;
    dispatchGroup(replay, enc, 200, 32);
    assert(enc.state == next && next != wide && enc.groups == 3 && device.compiles == 2);
    bindPipeline(replay, enc, 512);
    device.compiledLimit = 768; /* host returned a state with a lower hard limit */
    dispatchGroup(replay, enc, 200, 32);
    dispatchGroup(replay, enc, 200, 32);
    assert(enc.groups == 3 && replay->skipped_compute == 3 && device.compiles == 3);
    puts("PVG compute dispatch: selection, recovery, cache and rebind passed");
    return 0;
}}
