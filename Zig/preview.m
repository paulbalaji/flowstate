#import <Metal/Metal.h>
#include "preview.h"

// Zig plans the passes and owns the lifetime of the picture. All offsets,
// dimensions and byte counts are for tightly packed buffers.
typedef struct {
    const char *name;
    uint32_t features, width, height, slots[4], guideOffset;
    uint32_t parameters[64];
} Pass;

@interface SGPreview : NSObject {
@public
    id<MTLBuffer> buffers[11];
    id<MTLCommandQueue> queue;
}
@end
@implementation SGPreview
@end

static id<MTLLibrary> library;
static NSCache<NSString *, id<MTLComputePipelineState>> *pipelines;

static id<MTLComputePipelineState> pipeline(const Pass *pass) {
    NSString *name = [NSString stringWithUTF8String:pass->name];
    NSString *key = [NSString stringWithFormat:@"%@/%u", name, pass->features];
    id<MTLComputePipelineState> state = [pipelines objectForKey:key];
    if (state) return state;
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    [constants setConstantValue:&pass->features type:MTLDataTypeUInt atIndex:0];
    NSError *error = nil;
    id<MTLFunction> function = [library newFunctionWithName:name constantValues:constants error:&error];
    if (function) state = [library.device newComputePipelineStateWithFunction:function error:&error];
    if (!state) {
        NSLog(@"Develop preview %@ failed: %@", name, error);
        return nil;
    }
    [pipelines setObject:state forKey:key];
    return state;
}

bool sg_metal_available(void) {
    @autoreleasepool { return MTLCreateSystemDefaultDevice() != nil; }
}

void *sg_metal_library(void) {
    @autoreleasepool {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (!device) return;
            NSError *error = nil;
#ifdef METAL_SOURCE
            MTLCompileOptions *options = [MTLCompileOptions new];
            // The language of macOS 14, so every Mac compiles the same shader.
            options.languageVersion = MTLLanguageVersion3_1;
            if (@available(macOS 15, *)) {
                options.mathMode = MTLMathModeSafe;
                options.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            } else {
                options.fastMathEnabled = NO;
            }
            NSString *text = [[NSString alloc] initWithBytes:shader length:shader_len encoding:NSUTF8StringEncoding];
            library = [device newLibraryWithSource:text options:options error:&error];
#else
            dispatch_data_t data = dispatch_data_create(shader, shader_len, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            library = [device newLibraryWithData:data error:&error];
#endif
            if (!library) NSLog(@"Develop preview failed: %@", error);
            pipelines = [NSCache new];
            pipelines.countLimit = 128;
        });
        return (__bridge void *)library;
    }
}

// Compile the fixed spatial passes and both halves of the default RAW
// slider plan. Other colour combinations depend on the photograph's edits.
bool sg_metal_warm(void) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        const uint32_t canvas = 1u << 28;
        const Pass passes[] = {
            {"nativeProfile"}, {"colour", canvas | 3}, {"colour", canvas | 1}, {"colour", 2}, {"colour"},
            {"sceneRows"}, {"sceneKey"}, {"sceneKey", 1}, {"reduceGuide"}, {"reduceGuide", 1},
            {"expandGuide"}, {"expandGuide", 1}, {"expandGuide", 2}, {"deliver", canvas},
            {"measureMap"}, {"measureMap", 1}, {"measureMap", 2}, {"clarityDetail"},
            {"blurMap"}, {"blurMap", 1}, {"erode"}, {"erode", 1},
            {"adjustMap"}, {"adjustMap", 1}, {"adjustMap", 2},
            {"adjustMap", 4}, {"adjustMap", 5}, {"adjustMap", 6},
            {"noiseFloor"}, {"noiseFloor", 1}, {"sharpenRows"}, {"sharpenColumns"}, {"sharpenColumns", 1},
            {"across"}, {"across", 1}, {"across", 4}, {"down"}, {"down", 1}, {"down", 4},
            {"applyWindow"}, {"applyWindow", 1}, {"applyWindow", 4},
            {"resample"}, {"geometry"}, {"geometry", 1}, {"geometry", 2}, {"geometry", 3},
            {"falloff"}, {"falloff", 1}, {"shade"}, {"soften"}, {"soften", 1}, {"grainField"},
            {"deliver", canvas | 1}, {"deliver", canvas | 2}, {"deliver", canvas | 3},
        };
        for (size_t i = 0; i < sizeof(passes) / sizeof(*passes); ++i)
            if (!pipeline(&passes[i])) return false;
        return true;
    }
}

#ifdef CHECK_METAL
int main(void) {
    return sg_metal_available() && !sg_metal_warm();
}
#endif

// The caller lends complete page allocations until the last command retires.
static id<MTLBuffer> borrowed(void *data, size_t size) {
    if ((uintptr_t)data % NSPageSize()) return nil;
    return [library.device newBufferWithBytesNoCopy:data
                                            length:NSRoundUpToMultipleOfPageSize(size)
                                           options:MTLResourceStorageModeShared
                                       deallocator:nil];
}

void *sg_metal_prepare(size_t bytes, size_t tables, void *samples, size_t sharedBytes, void *linear,
                       void **pixels, void **output, void **data) {
    @autoreleasepool {
        if (!sg_metal_library()) return NULL;
        SGPreview *picture = [SGPreview new];
        picture->queue = [library.device newCommandQueue];
        const size_t sizes[] = {bytes, bytes / 3 * 2, tables};
        if (samples) {
            picture->buffers[0] = borrowed(samples, sharedBytes);
            if (!picture->buffers[0]) return NULL;
        }
        if (linear) {
            picture->buffers[1] = borrowed(linear, bytes);
            if (!picture->buffers[1]) return NULL;
        }
        for (unsigned i = 0; i < 3; ++i) {
            if (picture->buffers[i]) continue;
            picture->buffers[i] = [library.device newBufferWithLength:sizes[i] options:MTLResourceStorageModeShared];
            if (!picture->buffers[i]) return NULL;
        }
        if (!picture->queue) return NULL;
        *pixels = picture->buffers[0].contents;
        *output = picture->buffers[1].contents;
        *data = picture->buffers[2].contents;
        return (__bridge_retained void *)picture;
    }
}

bool sg_metal_render(void *handle, const size_t *sizes, const Pass *passes, size_t count, const void *masks, size_t maskBytes, double *seconds, void *target) {
    @autoreleasepool {
        SGPreview *picture = (__bridge SGPreview *)handle;
        id<MTLTexture> texture = (__bridge id<MTLTexture>)target;
        if (texture && (count == 0 || texture.width != passes[count - 1].width ||
                        texture.height != passes[count - 1].height ||
                        texture.pixelFormat != MTLPixelFormatRGBA16Unorm ||
                        !(texture.usage & MTLTextureUsageShaderWrite))) return false;
        for (unsigned i = 3; i < 11; ++i) {
            if (sizes[i] <= picture->buffers[i].length) continue;
            picture->buffers[i] = [library.device newBufferWithLength:sizes[i] options:MTLResourceStorageModePrivate];
            if (!picture->buffers[i]) return false;
        }
        id<MTLBuffer> selection = nil;
        if (maskBytes) {
            selection = [library.device newBufferWithBytes:masks length:maskBytes options:MTLResourceStorageModeShared];
            if (!selection) return false;
        }
        id<MTLCommandBuffer> command = [picture->queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return false;
        if (selection) [encoder setBuffer:selection offset:0 atIndex:6];
        else {
            const uint32_t empty[20] = {0};
            [encoder setBytes:empty length:sizeof(empty) atIndex:6];
        }
        [encoder setBuffer:picture->buffers[2] offset:0 atIndex:4];
        for (size_t i = 0; i < count; ++i) {
            const Pass *pass = &passes[i];
            id<MTLComputePipelineState> state = pipeline(pass);
            if (!state) {
                [encoder endEncoding];
                return false;
            }
            if (texture && i == count - 1) [encoder setTexture:texture atIndex:0];
            [encoder setComputePipelineState:state];
            for (unsigned j = 0; j < 4; ++j)
                [encoder setBuffer:picture->buffers[pass->slots[j]] offset:(j == 1 ? pass->guideOffset : 0) atIndex:j];
            [encoder setBytes:pass->parameters length:sizeof(pass->parameters) atIndex:5];
            [encoder dispatchThreads:MTLSizeMake(pass->width, pass->height, 1)
                threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        }
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted) return false;
        *seconds = command.GPUEndTime - command.GPUStartTime;
        return true;
    }
}

void sg_metal_release(void *handle) {
    CFBridgingRelease(handle);
}
