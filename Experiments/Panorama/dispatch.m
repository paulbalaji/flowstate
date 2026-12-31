#import <Metal/Metal.h>

@interface Pano : NSObject
@property id<MTLComputePipelineState> pipeline;
@property id<MTLCommandQueue> queue;
@property id<MTLBuffer> input, output;
@end
@implementation Pano
@end

void *prepare(const char *source, const void *pixels, size_t length, size_t capacity) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:@(source) options:nil error:&error];
        Pano *p = [Pano new];
        if (lib) p.pipeline = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"stitch"] error:&error];
        if (!p.pipeline) {
            if (error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            return NULL;
        }
        p.queue = [device newCommandQueue];
        p.input = [device newBufferWithBytes:pixels length:length options:MTLResourceStorageModeShared];
        p.output = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
        if (!p.queue || !p.input || !p.output) return NULL;
        return (__bridge_retained void *)p;
    }
}

const void *render(void *handle, const uint32_t *canvas, const void *views, uint32_t first, uint32_t rows) {
    @autoreleasepool {
        Pano *p = (__bridge Pano *)handle;
        id<MTLCommandBuffer> command = [p.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return NULL;
        [encoder setComputePipelineState:p.pipeline];
        [encoder setBuffer:p.input offset:0 atIndex:0];
        [encoder setBuffer:p.output offset:0 atIndex:1];
        [encoder setBytes:canvas length:24 atIndex:2];
        [encoder setBytes:views length:canvas[0] * 52 atIndex:3];
        [encoder setBytes:&first length:sizeof(first) atIndex:4];
        [encoder dispatchThreads:MTLSizeMake(canvas[1], rows, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        return command.status == MTLCommandBufferStatusCompleted ? p.output.contents : NULL;
    }
}

void release(void *handle) { CFRelease(handle); }
