#import <Metal/Metal.h>

@interface Pano : NSObject {
@public
    id<MTLBuffer> buffers[3];
}
@property id<MTLComputePipelineState> pipeline;
@property id<MTLCommandQueue> queue;
@end
@implementation Pano
@end

void *prepare(const char *source, size_t input, size_t output, size_t labels) {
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
        if (!p.queue) return NULL;
        size_t sizes[] = {input, output, labels};
        for (int i = 0; i < 3; ++i) {
            p->buffers[i] = [device newBufferWithLength:sizes[i] options:MTLResourceStorageModeShared];
            if (!p->buffers[i]) return NULL;
        }
        return (__bridge_retained void *)p;
    }
}

void *buffer(void *handle, uint32_t index) {
    return ((__bridge Pano *)handle)->buffers[index].contents;
}

bool render(void *handle, const void *canvas, const void *camera, const void *tiles, uint32_t count) {
    @autoreleasepool {
        Pano *p = (__bridge Pano *)handle;
        id<MTLCommandBuffer> command = [p.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return false;
        [encoder setComputePipelineState:p.pipeline];
        for (int i = 0; i < 3; ++i) [encoder setBuffer:p->buffers[i] offset:0 atIndex:i];
        [encoder setBytes:canvas length:56 atIndex:3];
        [encoder setBytes:camera length:52 atIndex:4];
        [encoder setBytes:tiles length:count*8 atIndex:5];
        [encoder dispatchThreads:MTLSizeMake(256, 256, count) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        return command.status == MTLCommandBufferStatusCompleted;
    }
}

void release(void *handle) { CFRelease(handle); }
