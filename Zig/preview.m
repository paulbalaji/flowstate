#import <Metal/Metal.h>
#include "preview.h"
#include <stdatomic.h>
#include <string.h>

// Zig plans the passes and owns the lifetime of the picture. All offsets,
// dimensions and byte counts are for tightly packed buffers.
typedef struct {
    const char *name;
    uint32_t features, width, height, slots[4], secondOffset, table;
    uint32_t parameters[64], origin[2], extent[2];
} Pass;

@class SGCamera;
@interface SGPreview : NSObject {
@public
    id<MTLBuffer> buffers[23];
    SGCamera *original;
    id<MTLCommandQueue> queue;
}
@end
@implementation SGPreview
@end

// Both planes are immutable. The filtered result only needs its own samples.
@interface SGCamera : NSObject {
@public
    id<MTLBuffer> samples, means;
    // Unowned contents between reductions. The system can reclaim the pages.
    id<MTLBuffer> scratch[11];
}
@end
@implementation SGCamera
@end

static id<MTLLibrary> library;
// Keep the number of competing queues independent of the export worker count.
static id<MTLCommandQueue> nativeQueue, canvasQueue;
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

// Grid must not wait for the library to compile at launch.
static atomic_bool ready;

bool sg_metal_ready(void) {
    return atomic_load(&ready);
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
            nativeQueue = [device newCommandQueue];
            canvasQueue = [device newCommandQueue];
            pipelines = [NSCache new];
            pipelines.countLimit = 128;
            atomic_store(&ready, library && nativeQueue);
        });
        return (__bridge void *)library;
    }
}

enum { unbent = 1u << 16 };

// Compile the fixed spatial passes and both halves of the default RAW
// slider plan. Other colour combinations depend on the photograph's edits.
bool sg_metal_warm(void) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        const uint32_t canvas = 1u << 28;
        const Pass passes[] = {
            // For the photos without rebuilt light.
            {"bayerGreen", unbent}, {"bayerGreen", unbent | 1}, {"bayerGreen", unbent | 2}, {"bayerGreen", unbent | 3},
            {"bayerVotes", unbent}, {"bayerColour", unbent}, {"bayerColour", unbent | 1}, {"cameraCrop", unbent}, {"bayerRatios", unbent},
            {"cameraMeans", unbent}, {"cameraMeans", unbent | 1}, {"cameraReduce", unbent}, {"cameraReduce", unbent | 1},
            {"cameraRestore", unbent}, {"cameraRestore", unbent | 1},
            {"bayerGreen", 1}, {"bayerColour", 1}, {"bayerVotes"}, {"cameraCrop"},
            {"bayerGreen"}, {"bayerColour"}, {"bayerRatios"}, {"copyBayer"},
            {"clearMeter"}, {"sumMeter"}, {"groupMeter"}, {"finishMeter"},
            {"cameraReduce"}, {"cameraReduce", 1}, {"cameraCurve"},
            {"cameraMeans"}, {"cameraMeans", 1}, {"cameraRatios"}, {"cameraCoarse"}, {"cameraRestore"},
            {"cameraRatios", 1}, {"cameraResidual"}, {"cameraDetail"}, {"cameraJoint"}, {"cameraRestore", 1},
            {"exportRGB"}, {"nativeProfile"}, {"colour", canvas | 3}, {"colour", canvas | 1}, {"colour", 2}, {"colour"},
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
            {"deliver", canvas | 1}, {"deliver", canvas | 2}, {"deliver", canvas | 3}, {"deliver", canvas | 6}, {"deliver", canvas | 7},
            {"bayerGreen", 2}, {"bayerGreen", 3},
            {"cleanRead"}, {"cleanSearch"}, {"cleanBorder"}, {"cleanClear"}, {"cleanDetail"}, {"cleanAdd"},
            {"cleanDown"}, {"cleanBlur"}, {"cleanGreens"}, {"cleanWrite"},
            {"mixCamera"}, {"mixCamera", 2}, {"mixCamera", 3}, {"mixCamera", 4}, {"mixCamera", 6}, {"mixCamera", 7},
            {"mixStages"}, {"mixStages", 4}, {"mixBand"}, {"mixBand", 2}, {"mixBand", 3}, {"mixBand", unbent}, {"mixBand", unbent | 2}, {"mixBand", unbent | 3},
            {"glowSource"}, {"glowGate"}, {"glowGate", 1}, {"glowGate", 2}, {"glowGate", 3}, {"glowReduce"}, {"glowExpand"},
            {"glowTrail"}, {"glowTrail", 1}, {"glowTrail", 2}, {"glowTrail", 3}, {"glowTrail", 4}, {"glowTrail", 5},
            {"glowRestore"}, {"glowRestore", 1}, {"glowAccumulate"}, {"glowAccumulate", 1}, {"glowFinish"}, {"glowFinish", 1},
            // First drag on a RAW gradient, before any other adjustments.
            {"colour", canvas | 3 | (1u << 17)}, {"colour", canvas | 3 | (1u << 18) | 8192},
        };
        bool complete = true;
        for (size_t i = 0; i < sizeof(passes) / sizeof(*passes); ++i)
            if (!pipeline(&passes[i])) complete = false;
        return complete;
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
    if (NSRoundUpToMultipleOfPageSize(size) > library.device.maxBufferLength) return nil;
    return [library.device newBufferWithBytesNoCopy:data
                                            length:NSRoundUpToMultipleOfPageSize(size)
                                           options:MTLResourceStorageModeShared
                                       deallocator:nil];
}

// The input and destination are disjoint page allocations. Only green
// and the optional half-resolution direction votes live between passes.
typedef struct {
    uint32_t width, height;
    int32_t black, white;
    float red, blue, iso, strength, chroma;
    uint32_t shared, low, knee;
    int32_t top;
    float shot, readNoise, weight;
    int32_t nearClip;
} Sensor;

// Scalar kernels take a single row. Each pipeline has its own thread limit.
static MTLSize groupSize(id<MTLComputePipelineState> state, NSUInteger rows) {
    NSUInteger limit = state.maxTotalThreadsPerThreadgroup;
    NSUInteger width = MIN(state.threadExecutionWidth, limit);
    return MTLSizeMake(width, MIN(rows == 1 ? 1 : 4, limit / width), 1);
}

static bool completed(id<MTLCommandBuffer> command, const char *pass) {
    // Queues can run concurrently. Let the current draw finish before
    // another native command competes for the GPU. Take one snapshot so
    // a continuous drag cannot starve the next band.
    static id<MTLCommandBuffer> drawing;
    const bool canvas = command.commandQueue == canvasQueue;
    if (command.commandQueue == nativeQueue) {
        id<MTLCommandBuffer> current;
        @synchronized (canvasQueue) { current = drawing; }
        [current waitUntilCompleted];
    }
    [command commit];
    if (canvas) @synchronized (canvasQueue) { drawing = command; }
    [command waitUntilCompleted];
    if (canvas) @synchronized (canvasQueue) {
        if (drawing == command) drawing = nil;
    }
    if (command.status == MTLCommandBufferStatusCompleted) return true;
    NSLog(@"Metal %s failed (status %lu): %@", pass, (unsigned long)command.status, command.error);
    return false;
}

// All passes use absolute sensor coordinates. Only their intermediates
// are relative to the band and its neighbourhood.
typedef struct { uint32_t row, green, vote; } BayerBand;

bool sg_metal_bayer(const uint16_t *raw, uint16_t *rgb, const Sensor *sensor, uint32_t mode) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        id<MTLDevice> device = library.device;
        const NSUInteger w = sensor->width, h = sensor->height;
        const NSUInteger bytes = w * h * sizeof(uint16_t);
        // CR2 omits masked rows at the start of the decoded pages.
        const NSUInteger start = (uintptr_t)raw % NSPageSize();
        id<MTLBuffer> input = borrowed((void *)((uintptr_t)raw - start), bytes + start);
        id<MTLBuffer> output = borrowed(rgb, 3 * bytes);
        const NSUInteger bandRows = 512;
        // Colour reads one neighbouring green row on each side. Green
        // interpolation with shared directions also needs two vote rows.
        const NSUInteger greenBytes = w * MIN(h, bandRows + 2) * sizeof(uint16_t);
        const NSUInteger voteBytes = sensor->shared ? ((w + 1) / 2) * MIN(h, bandRows + 6) * sizeof(float) : sizeof(float);
        id<MTLBuffer> green = [device newBufferWithLength:greenBytes options:MTLResourceStorageModePrivate];
        id<MTLBuffer> votes = [device newBufferWithLength:voteBytes options:MTLResourceStorageModePrivate];
        id<MTLCommandQueue> queue = nativeQueue;
        if (!input || !output || !green || !votes || !queue) return false;
        const uint32_t bit = sensor->knee == 65535 ? unbent : 0;
        const Pass passes[] = {{"bayerVotes", bit}, {"bayerGreen", mode | bit}, {"bayerColour", (mode == 1) | bit}};
        const unsigned firstPass = sensor->shared ? 0 : 1;
        id<MTLComputePipelineState> states[3];
        for (unsigned i = firstPass; i < 3; ++i) {
            states[i] = pipeline(&passes[i]);
            if (!states[i]) return false;
        }
        for (unsigned attempt = 0; attempt < 2; ++attempt) {
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
            if (!encoder) continue;
            [encoder setBuffer:input offset:start atIndex:0];
            [encoder setBuffer:output offset:0 atIndex:1];
            [encoder setBuffer:green offset:0 atIndex:2];
            [encoder setBuffer:votes offset:0 atIndex:3];
            [encoder setBytes:sensor length:sizeof(*sensor) atIndex:4];
            for (NSUInteger row = 0; row < h; row += bandRows) {
                const NSUInteger end = MIN(h, row + bandRows);
                const NSUInteger firstGreen = row > 0 ? row - 1 : 0;
                const NSUInteger lastGreen = MIN(h, end + 1);
                const NSUInteger firstVote = firstGreen > 2 ? firstGreen - 2 : 0;
                const NSUInteger rows[] = {MIN(h, lastGreen + 2) - firstVote, lastGreen - firstGreen, end - row};
                const NSUInteger starts[] = {firstVote, firstGreen, row};
                for (unsigned i = firstPass; i < 3; ++i) {
                    const BayerBand band = {(uint32_t)starts[i], (uint32_t)firstGreen, (uint32_t)firstVote};
                    [encoder setBytes:&band length:sizeof(band) atIndex:5];
                    [encoder setComputePipelineState:states[i]];
                    const NSUInteger columns = i < 2 ? (w + 1) / 2 : (w + 3) / 4;
                    [encoder dispatchThreads:MTLSizeMake(columns, rows[i], 1)
                       threadsPerThreadgroup:groupSize(states[i], rows[i])];
                }
            }
            [encoder endEncoding];
            if (completed(command, "Bayer")) return true;
        }
        return false;
    }
}

// Each band reads the original mosaic and only stores the two green
// estimates. The last pass needs three neighbours, each needing three more.
typedef struct {
    uint32_t width, height, black, white;
    float neutral[3];
    uint8_t cfa[36];
    float transmission[9];
    uint8_t neighbours[2][36][9][2];
    uint8_t sites[2][36][8][2];
    int16_t stroke_filters[7][25];
} XTrans;

bool sg_metal_xtrans(uint16_t *raw, uint16_t *rgb, const XTrans *sensor, const float *lateral) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        const NSUInteger w = sensor->width, h = sensor->height, band = 250;
        const NSUInteger bytes = w * h * sizeof(uint16_t);
        id<MTLBuffer> input = borrowed((void *)raw, bytes);
        id<MTLBuffer> output = borrowed(rgb, 3 * bytes);
        // Every step consumes three rows of halo. Reuse the direction
        // buffer for the aligned mosaic once green is complete.
        const NSUInteger scratch = w * (band + 36) * sizeof(float);
        id<MTLBuffer> axes = [library.device newBufferWithLength:8 * scratch options:MTLResourceStorageModePrivate];
        id<MTLBuffer> seed = [library.device newBufferWithLength:scratch options:MTLResourceStorageModePrivate];
        id<MTLBuffer> green = [library.device newBufferWithLength:scratch options:MTLResourceStorageModePrivate];
        if (!input || !output || !axes || !seed || !green || !nativeQueue) return false;
        const Pass passes[] = {{"xtransAxes"}, {"xtransSeed"}, {"xtransGreen"}, {"xtransAlign"}, {"xtransColour"}};
        id<MTLComputePipelineState> states[5];
        for (unsigned i = 0; i < 5; ++i) {
            if (i == 3 && !lateral) continue;
            states[i] = pipeline(&passes[i]);
            if (!states[i]) return false;
        }
        id<MTLCommandBuffer> command = [nativeQueue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return false;
        [encoder setBuffer:input offset:0 atIndex:0];
        [encoder setBuffer:output offset:0 atIndex:1];
        [encoder setBytes:sensor length:sizeof(*sensor) atIndex:4];
        [encoder setBuffer:axes offset:0 atIndex:6];
        if (lateral) [encoder setBytes:lateral length:18 * sizeof(float) atIndex:7];
        for (NSUInteger top = 0; top < h; top += band) {
            const NSUInteger margin = lateral ? 18 : 15;
            const uint32_t first = top > margin ? top - margin : 0;
            for (unsigned pass = 0; pass < 7; ++pass) {
                if (pass == 5 && !lateral) continue;
                const unsigned i = pass < 2 ? pass : pass <= 4 ? 2 : pass - 2;
                // The middle refinement writes back into the seed plane.
                [encoder setBuffer:pass == 3 ? green : seed offset:0 atIndex:2];
                [encoder setBuffer:pass == 3 ? seed : green offset:0 atIndex:3];
                const NSUInteger halo = pass == 6 ? 0 : margin - 3 * pass;
                const uint32_t start = top > halo ? top - halo : 0;
                const NSUInteger rows = MIN(h, top + band + halo) - start;
                const uint32_t origin[] = {start, first, pass == 6 ? lateral != NULL : pass > 2, pass == 4};
                [encoder setBytes:origin length:sizeof(origin) atIndex:5];
                [encoder setComputePipelineState:states[i]];
                [encoder dispatchThreads:MTLSizeMake(w, rows, 1) threadsPerThreadgroup:groupSize(states[i], rows)];
            }
        }
        [encoder endEncoding];
        return completed(command, "X-Trans");
    }
}

// As clean::Strip. Rows are rows of blocks of two by two sites.
typedef struct {
    uint32_t width, height;
    int32_t black, white;
    float a[4], b[4];
    uint32_t first, rows, top, core, kept, down, shift[2];
    uint32_t knee;
    int32_t most, unused[2];
} Strip;

static bool cleanPass(id<MTLComputeCommandEncoder> encoder, const Strip *strip, const char *name, NSArray<id<MTLTexture>> *planes, uint32_t columns, uint32_t rows) {
    id<MTLComputePipelineState> state = pipeline(&(Pass){name});
    if (!state) return false;
    [encoder setComputePipelineState:state];
    [encoder setBytes:strip length:sizeof(*strip) atIndex:2];
    for (NSUInteger i = 0; i < planes.count; ++i) [encoder setTexture:planes[i] atIndex:i];
    [encoder dispatchThreads:MTLSizeMake(columns, rows, 1) threadsPerThreadgroup:groupSize(state, rows)];
    return true;
}

// Cleans the mosaic in place, in strips of at most that many rows. Each
// needs rows around it that it doesn't change, for the search and the wide
// average.
bool sg_metal_clean(uint16_t *raw, const Strip *mosaic, uint32_t most) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        id<MTLDevice> device = library.device;
        enum { border = 16, support = 32 };
        const uint32_t w = mosaic->width / 2, h = mosaic->height / 2;
        const NSUInteger start = (uintptr_t)raw % NSPageSize(), line = 2 * mosaic->width * sizeof(uint16_t);
        id<MTLBuffer> samples = borrowed((void *)((uintptr_t)raw - start), (NSUInteger)mosaic->width * mosaic->height * 2 + start);
        // The next strip also reads its own mirrored border from the rows above.
        // They all have to come from one strip. Strips start on a multiple of
        // four, like the steps of the wide average.
        const uint32_t above = support + border + 2;
        const uint32_t strips = (h + most - 1) / most, core = (MAX(above, (h + strips - 1) / strips) + 3) & ~3u;
        id<MTLBuffer> kept = [device newBufferWithLength:above * line options:MTLResourceStorageModePrivate];
        const uint32_t wide = (w + 2 * border + 3) & ~3u, high = (MIN(h, core + 2 * support) + 2 * border + 3) & ~3u;
        id<MTLTexture> (^plane)(MTLPixelFormat, uint32_t) = ^(MTLPixelFormat format, uint32_t scale) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:wide / scale height:high / scale mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            d.storageMode = MTLStorageModePrivate;
            return [device newTextureWithDescriptor:d];
        };
        id<MTLTexture> light = plane(MTLPixelFormatRGBA16Float, 1);
        id<MTLTexture> out = plane(MTLPixelFormatRGBA16Float, 1), back = plane(MTLPixelFormatRGBA16Float, 1);
        id<MTLTexture> across = plane(MTLPixelFormatR16Float, 1);
        id<MTLTexture> low = plane(MTLPixelFormatRGBA16Float, 4), blurred = plane(MTLPixelFormatRGBA16Float, 4);
        if (!light || !out || !back || !across || !low || !blurred) return false;
        if (!samples || !kept || !nativeQueue) return false;
        for (uint32_t begin = 0; begin < h; begin += core) {
            Strip strip = *mosaic;
            strip.first = begin > support ? begin - support : 0;
            strip.top = begin - strip.first;
            strip.core = MIN(core, h - begin);
            strip.rows = MIN(h, begin + strip.core + support) - strip.first;
            strip.kept = MIN(begin, above);
            const uint32_t tall = (strip.rows + 2 * border + 3) & ~3u;
            id<MTLCommandBuffer> command = [nativeQueue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
            if (!encoder) return false;
            bool ready = true;
            [encoder setBuffer:samples offset:start atIndex:0];
            [encoder setBuffer:kept offset:0 atIndex:1];
            ready &= cleanPass(encoder, &strip, "cleanRead", @[light], wide, tall);
            if (begin + strip.core < h) {
                // This strip has read what it needs. Save what it will change.
                [encoder endEncoding];
                id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                const uint32_t save = MIN(begin + strip.core, above);
                [blit copyFromBuffer:samples sourceOffset:start + (begin + strip.core - save) * line toBuffer:kept destinationOffset:0 size:save * line];
                [blit endEncoding];
                encoder = [command computeCommandEncoder];
                if (!encoder) return false;
                [encoder setBuffer:samples offset:start atIndex:0];
            }
            ready &= cleanPass(encoder, &strip, "cleanSearch", @[light, out], (w + 1) / 2, (strip.rows + 1) / 2);
            ready &= cleanPass(encoder, &strip, "cleanBorder", @[out], wide, tall);
            ready &= cleanPass(encoder, &strip, "cleanClear", @[back], wide, tall);
            for (uint32_t i = 0; i < 16; ++i) {
                strip.shift[0] = i % 4;
                strip.shift[1] = i / 4;
                ready &= cleanPass(encoder, &strip, "cleanDetail", @[light, out, back], (w + 3) / 4 + 1, (strip.rows + 3) / 4 + 1);
            }
            ready &= cleanPass(encoder, &strip, "cleanAdd", @[back, out], wide, tall);
            ready &= cleanPass(encoder, &strip, "cleanBorder", @[back], wide, tall);
            ready &= cleanPass(encoder, &strip, "cleanDown", @[light, back, low], wide / 4, tall / 4);
            ready &= cleanPass(encoder, &strip, "cleanBlur", @[low, blurred], wide / 4, tall / 4);
            strip.down = 1;
            ready &= cleanPass(encoder, &strip, "cleanBlur", @[blurred, low], wide / 4, tall / 4);
            ready &= cleanPass(encoder, &strip, "cleanGreens", @[back, across], wide, tall);
            ready &= cleanPass(encoder, &strip, "cleanWrite", @[back, across, low], w, strip.core);
            [encoder endEncoding];
            if (!ready || !completed(command, "Clean")) return false;
        }
        return true;
    }
}

bool sg_metal_lens(const uint16_t *source, size_t bytes, uint16_t *target, size_t columns, size_t rows,
                   const void *map, size_t mapBytes, uint32_t features, bool *valid) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        id<MTLDevice> device = library.device;
        id<MTLBuffer> input = borrowed((void *)source, bytes);
        id<MTLBuffer> output = borrowed(target, columns * rows * 6);
        id<MTLBuffer> invalid = [device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue = nativeQueue;
        id<MTLComputePipelineState> state = pipeline(&(Pass){"cameraCrop", features});
        if (!state || !input || !output || !invalid || !queue) return false;
        for (unsigned attempt = 0; attempt < 2; ++attempt) {
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
            if (!encoder) continue;
            *(uint32_t *)invalid.contents = 0;
            [encoder setBuffer:input offset:0 atIndex:0];
            [encoder setBuffer:output offset:0 atIndex:1];
            [encoder setBytes:map length:mapBytes atIndex:2];
            [encoder setBuffer:invalid offset:0 atIndex:3];
            [encoder setComputePipelineState:state];
            [encoder dispatchThreads:MTLSizeMake(columns, rows, 1) threadsPerThreadgroup:groupSize(state, rows)];
            [encoder endEncoding];
            if (completed(command, "cameraCrop")) {
                *valid = *(uint32_t *)invalid.contents == 0;
                return true;
            }
        }
        return false;
    }
}

void *sg_metal_prepare(size_t bytes, size_t tables, void *samples, size_t sharedBytes, void *linear,
                       void **pixels, void **output, void **data, void *camera) {
    @autoreleasepool {
        if (!sg_metal_library()) return NULL;
        SGPreview *picture = [SGPreview new];
        picture->queue = (linear || samples) ? nativeQueue : [library.device newCommandQueue];
        const size_t sizes[] = {bytes, bytes / 3 * 2, tables};
        if (samples) {
            SGCamera *source = (__bridge SGCamera *)camera;
            picture->buffers[0] = source ? source->samples : borrowed(samples, sharedBytes);
            if (source) picture->buffers[11] = source->means;
            if (source && source->means && linear) picture->original = source;
            if (picture->buffers[0].contents != samples || picture->buffers[0].length < sharedBytes) return NULL;
        }
        if (linear) {
            picture->buffers[1] = borrowed(linear, bytes);
            if (!picture->buffers[1]) return NULL;
            if (!samples) picture->buffers[0] = picture->buffers[1];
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

static id<MTLBuffer> coverage(void *handle);

bool sg_metal_render(void *handle, const size_t *sizes, const Pass *passes, size_t count, const void *masks, size_t maskBytes, void *const *brushes, size_t brushCount, double *seconds, void *target, const void *film, size_t filmBytes) {
    @autoreleasepool {
        SGPreview *picture = (__bridge SGPreview *)handle;
        id<MTLTexture> texture = (__bridge id<MTLTexture>)target;
        if (texture && (count == 0 || texture.width != passes[count - 1].width ||
                        texture.height != passes[count - 1].height ||
                        texture.pixelFormat != MTLPixelFormatRGBA16Unorm ||
                        !(texture.usage & MTLTextureUsageShaderWrite))) return false;
        // Concurrent reductions need separate scratch. Take the buffers
        // until completion, then let the system discard their contents.
        SGCamera *camera = picture->original;
        if (camera && count && !strcmp(passes[0].name, "cameraRatios")) {
            @synchronized (camera) {
                for (unsigned i = 3; i < 11; ++i) {
                    if (!sizes[i] || !camera->scratch[i]) continue;
                    picture->buffers[i] = camera->scratch[i];
                    camera->scratch[i] = nil;
                    [picture->buffers[i] setPurgeableState:MTLPurgeableStateNonVolatile];
                }
            }
        } else camera = nil;
        for (unsigned i = 3; i < 23; ++i) {
            if (i == 11) continue; // Lent by the camera or a Fit preview.
            if (sizes[i] <= picture->buffers[i].length) continue;
            picture->buffers[i] = [library.device newBufferWithLength:sizes[i] options:MTLResourceStorageModePrivate];
            if (!picture->buffers[i]) return false;
        }
        id<MTLBuffer> selection = nil;
        if (maskBytes) {
            selection = [library.device newBufferWithBytes:masks length:maskBytes options:MTLResourceStorageModeShared];
            if (!selection) return false;
        }
        // A live draw must not wait for earlier exports on the native queue.
        id<MTLCommandBuffer> command = [(texture && canvasQueue ? canvasQueue : picture->queue) commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return false;
        for (size_t i = 0; i < brushCount; ++i)
            [encoder useResource:coverage(brushes[i]) usage:MTLResourceUsageRead];
        if (selection) [encoder setBuffer:selection offset:0 atIndex:6];
        else {
            // A full Selection header, even for kernels that only read its flags.
            const uint32_t empty[5 + 17 + 2] = {0};
            [encoder setBytes:empty length:sizeof(empty) atIndex:6];
        }
        // The Swift owner keeps the page-aligned table alive until completion.
        id<MTLBuffer> print = film ? borrowed((void *)film, filmBytes) : picture->buffers[2];
        if (!print) return false;
        [encoder setBuffer:print offset:0 atIndex:8];
        for (size_t i = 0; i < count; ++i) {
            const Pass *pass = &passes[i];
            id<MTLComputePipelineState> state = pipeline(pass);
            // noiseFloor sorts 1,024 samples together, eight per thread.
            const bool noise = strcmp(pass->name, "noiseFloor") == 0;
            if (!state || (noise && state.maxTotalThreadsPerThreadgroup < 128)) {
                [encoder endEncoding];
                return false;
            }
            if (texture && i == count - 1) [encoder setTexture:texture atIndex:0];
            [encoder setComputePipelineState:state];
            for (unsigned j = 0; j < 4; ++j)
                [encoder setBuffer:picture->buffers[pass->slots[j]] offset:(j == 1 ? pass->secondOffset : 0) atIndex:j];
            [encoder setBuffer:picture->buffers[2] offset:pass->table atIndex:4];
            [encoder setBytes:pass->parameters length:sizeof(pass->parameters) atIndex:5];
            [encoder setBytes:pass->origin length:sizeof(pass->origin) atIndex:7];
            [encoder dispatchThreads:MTLSizeMake(pass->extent[0], pass->extent[1], 1)
                threadsPerThreadgroup:noise ? MTLSizeMake(32, 4, 1) : groupSize(state, pass->extent[1])];
        }
        [encoder endEncoding];
        if (!completed(command, count ? passes[0].name : "Develop")) return false;
        if (camera) {
            @synchronized (camera) {
                for (unsigned i = 3; i < 11; ++i) {
                    if (!sizes[i]) continue;
                    [picture->buffers[i] setPurgeableState:MTLPurgeableStateVolatile];
                    camera->scratch[i] = picture->buffers[i];
                }
            }
        }
        *seconds = command.GPUEndTime - command.GPUStartTime;
        return true;
    }
}

// The light of the whole photo, for a section of it.
void sg_metal_lend(void *handle, void *whole) {
    ((__bridge SGPreview *)handle)->buffers[11] = ((__bridge SGPreview *)whole)->buffers[8];
}

// The photo's cleaned frame beside its own, with its means.
void sg_metal_pair(void *handle, void *clean) {
    SGPreview *picture = (__bridge SGPreview *)handle;
    SGCamera *camera = (__bridge SGCamera *)clean;
    picture->buffers[12] = camera->samples;
    picture->buffers[13] = camera->means;
}

// Keep the 8 × 8 means from metering for changes to colour noise.
void *sg_metal_camera(void *handle, bool filtered) {
    SGPreview *picture = (__bridge SGPreview *)handle;
    SGCamera *camera = [SGCamera new];
    camera->samples = picture->buffers[filtered ? 1 : 0];
    if (!filtered) camera->means = picture->buffers[7];
    return (__bridge_retained void *)camera;
}

void sg_metal_release(void *handle) {
    CFBridgingRelease(handle);
}

// One upright coverage buffer shared by CPU Develop and the Metal kernels.
// The immutable guide can be absent for ordinary painting.
@interface SGBrush : NSObject {
@public
    id<MTLBuffer> source, mask;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> paint;
    id<MTLCommandBuffer> command;
    id<MTLComputeCommandEncoder> encoder;
    NSMutableArray<id<MTLBuffer>> *scratch;
    NSMutableData *slots;
    uint32_t active, used, width, height;
}
@end
@implementation SGBrush
// A failed replay can leave an unsubmitted batch. End it without painting
// a partial stroke. A submitted batch has already cleared its encoder.
- (void)dealloc { [encoder endEncoding]; }
@end

enum { side = 128 };
void *sg_brush_buffer(uint32_t w, uint32_t h, const void *guide, uint16_t **pixels, uint64_t *address, const void **source) {
    @autoreleasepool {
        if (!sg_metal_library()) return NULL;
        SGBrush *b = [SGBrush new];
        b->width = w;
        b->height = h;
        b->queue = [library.device newCommandQueue];
        b->paint = pipeline(&(Pass){.name = "paint"});
        b->scratch = [NSMutableArray array];
        b->slots = [NSMutableData dataWithLength:sizeof(uint32_t) * ((w + side - 1) / side) * ((h + side - 1) / side)];
        size_t count = (size_t)w * h;
        if (guide) b->source = [library.device newBufferWithBytes:guide length:4 * count options:MTLResourceStorageModeShared];
        b->mask = [library.device newBufferWithLength:2 * count options:MTLResourceStorageModeShared];
        if (!b->queue || !b->paint || !b->slots || !b->mask || (guide && !b->source)) return NULL;
        *pixels = b->mask.contents;
        *address = b->mask.gpuAddress;
        *source = b->source.contents;
        return (__bridge_retained void *)b;
    }
}

void sg_brush_free(void *handle) { CFBridgingRelease(handle); }

bool sg_brush_encode(void *handle, const uint32_t *pass, size_t size, uint32_t stroke, bool dab) {
    @autoreleasepool {
        SGBrush *b = (__bridge SGBrush *)handle;
        if (!b->encoder) {
            b->command = [b->queue commandBuffer];
            b->encoder = [b->command computeCommandEncoder];
            if (!b->encoder) return false;
            [b->encoder setComputePipelineState:b->paint];
            if (b->source) [b->encoder setBuffer:b->source offset:0 atIndex:0];
            else [b->encoder setBytes:&stroke length:4 atIndex:0];
            [b->encoder setBuffer:b->mask offset:0 atIndex:1];
        }
        id<MTLComputeCommandEncoder> e = b->encoder;
        [e setBytes:pass length:size atIndex:2];
        if (stroke != b->active) {
            b->active = stroke;
            b->used = 0;
            memset(b->slots.mutableBytes, 0, b->slots.length);
        }
        uint32_t *indices = b->slots.mutableBytes;
        for (uint32_t y = pass[3] / side; y * side < pass[3] + pass[5]; y++) {
            for (uint32_t x = pass[2] / side; x * side < pass[2] + pass[4]; x++) {
                uint32_t *slot = indices + y * ((b->width + side - 1) / side) + x;
                uint32_t tile[] = {x * side, y * side, *slot == 0, dab};
                if (!*slot) *slot = ++b->used;
                if (*slot > b->scratch.count) {
                    id<MTLBuffer> base = [library.device newBufferWithLength:2 * side * side options:MTLResourceStorageModePrivate];
                    if (!base) return false;
                    [b->scratch addObject:base];
                }
                [e setBuffer:b->scratch[*slot - 1] offset:0 atIndex:3];
                [e setBytes:tile length:sizeof(tile) atIndex:4];
                MTLSize extent = MTLSizeMake(MIN(side, b->width - x * side), MIN(side, b->height - y * side), 1);
                [e dispatchThreads:extent threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            }
        }
        return true;
    }
}

bool sg_brush_submit(void *handle) {
    @autoreleasepool {
        SGBrush *b = (__bridge SGBrush *)handle;
        if (!b->encoder) return true;
        [b->encoder endEncoding];
        [b->command commit];
        [b->command waitUntilCompleted];
        bool ok = b->command.status == MTLCommandBufferStatusCompleted;
        b->command = nil;
        b->encoder = nil;
        return ok;
    }
}

static id<MTLBuffer> coverage(void *handle) { return ((__bridge SGBrush *)handle)->mask; }

// The guide lock serialises draws. Only these private buffers can be
// reused. A published coverage plane may still be on screen or exporting.
@interface SGRangeWork : NSObject {
@public
    id<MTLBuffer> guide, weights, fits;
}
@end
@implementation SGRangeWork
@end

bool sg_limit_render(uint32_t w, uint32_t h, void **cached, const void *rgba, uint32_t threshold,
                     const void *settings, size_t bytes, uint32_t columns, uint32_t rows,
                     void **handle, const uint8_t **pixels, uint64_t *address) {
    @autoreleasepool {
        if (!sg_metal_library()) return false;
        size_t area = (size_t)w * h;
        SGRangeWork *work = (__bridge SGRangeWork *)*cached;
        if (!work) {
            work = [SGRangeWork new];
            work->guide = [library.device newBufferWithLength:4 * area options:MTLResourceStorageModePrivate];
            work->weights = [library.device newBufferWithLength:2 * area options:MTLResourceStorageModePrivate];
            work->fits = [library.device newBufferWithLength:16ull * columns * rows options:MTLResourceStorageModePrivate];
            if (!work->guide || !work->weights || !work->fits) return false;
        }
        SGBrush *b = [SGBrush new];
        b->mask = [library.device newBufferWithLength:area options:MTLResourceStorageModeShared];
        if (!b->mask) return false;
        id<MTLCommandBuffer> command = [nativeQueue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return false;
        uint32_t size[] = {w,h}, grid[] = {columns,rows};
        const char *names[] = {"rangeGuide", "rangeWeights", "rangeFit", "rangeRefine"};
        for (int i = *cached ? 1 : 0; i < 4; i++) {
            id<MTLComputePipelineState> state = pipeline(&(Pass){.name = names[i]});
            if (!state) { [encoder endEncoding]; return false; }
            [encoder setComputePipelineState:state];
            MTLSize count = MTLSizeMake(w, h, 1), group = MTLSizeMake(16, 16, 1);
            if (!i) {
                // The guide lends its pages until waitUntilCompleted below.
                id<MTLBuffer> source = borrowed((void *)rgba, 4 * area);
                if (!source) source = [library.device newBufferWithBytes:rgba length:4 * area options:MTLResourceStorageModeShared];
                if (!source) { [encoder endEncoding]; return false; }
                [encoder setBuffer:source offset:0 atIndex:0];
                [encoder setBuffer:work->guide offset:0 atIndex:1];
                [encoder setBytes:&threshold length:sizeof(threshold) atIndex:2];
            } else {
                [encoder setBuffer:work->guide offset:0 atIndex:0];
                [encoder setBuffer:i == 3 ? b->mask : work->weights offset:0 atIndex:1];
                if (i == 1) {
                    count = MTLSizeMake(area, 1, 1);
                    group = MTLSizeMake(256, 1, 1);
                    [encoder setBytes:settings length:bytes atIndex:2];
                } else {
                    if (i == 2) count = MTLSizeMake(columns, rows, 1);
                    [encoder setBuffer:work->fits offset:0 atIndex:2];
                    [encoder setBytes:i == 2 ? size : grid length:sizeof(grid) atIndex:3];
                }
            }
            [encoder dispatchThreads:count threadsPerThreadgroup:group];
        }
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted) return false;
        if (!*cached) *cached = (__bridge_retained void *)work;
        *pixels = b->mask.contents;
        *address = b->mask.gpuAddress;
        *handle = (__bridge_retained void *)b;
        return true;
    }
}
