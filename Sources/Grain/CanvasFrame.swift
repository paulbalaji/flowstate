import CoreImage
import GrainZig
import Metal

// Immutable after publication. The command buffer retains the texture through
// presentation, even if another edit replaces this frame in the meantime.
package final class CanvasFrame: @unchecked Sendable {
    package let texture: MTLTexture
    let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    package let outdated: Bool
    package var width: Int { texture.width }
    package var height: Int { texture.height }

    final class Renderer {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState

        init() throws {
            guard let ptr = sg_metal_library(),
                  let library = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? MTLLibrary,
                  let queue = library.device.makeCommandQueue() else { throw Failure("Metal is unavailable.") }
            self.queue = queue
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "photoVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "photoFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try library.device.makeRenderPipelineState(descriptor: descriptor)
        }
    }

    init(renderer: Renderer, context: CIContext, image: CIImage, outdated: Bool) throws {
        self.outdated = outdated
        (queue, pipeline) = (renderer.queue, renderer.pipeline)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(image.extent.width), height: Int(image.extent.height), mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let texture = queue.device.makeTexture(descriptor: descriptor),
              let command = queue.makeCommandBuffer() else { throw Failure("Could not create the preview.") }
        self.texture = texture
        // Core Image's origin is bottom left. The canvas samples from the top.
        let upright = image.transformed(by: CGAffineTransform(translationX: 0, y: image.extent.height).scaledBy(x: 1, y: -1))
        context.render(upright, to: texture, commandBuffer: command, bounds: image.extent, colorSpace: Imaging.rgb)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw Failure("Could not draw the preview.") }
    }

    package func draw(to target: MTLTexture, clipping: Bool) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var flag: UInt32 = clipping ? 1 : 0
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&flag, length: MemoryLayout.size(ofValue: flag), index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return command
    }
}

// Only Imaging accesses this mutable preview. Source identity changes on
// re-decode, including replacement of an original at the same URL.
final class PicturePreview {
    let source: CIImage
    private let handle: OpaquePointer
    private let width, height: Int
    let opaque: Bool

    init(_ source: CIImage, samples: [UInt16], nativeEdge: Int) throws {
        self.source = source
        width = Int(source.extent.width)
        height = Int(source.extent.height)
        var input: UnsafeMutablePointer<Float>?
        guard let prepared = sg_preview_prepare(width, height, max(nativeEdge, width, height), nil, &input) else {
            throw Failure("Could not prepare the preview.")
        }
        handle = prepared
        opaque = sg_preview_decode(input, samples, width, height)
    }

    deinit { sg_preview_release(handle) }

    func render(_ edits: Edits, device: MTLDevice) throws -> CIImage {
        try edits.withEngineSettings(edge: 2048) { develop in
            var w = 0, h = 0
            guard sg_develop_size(width, height, develop, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let space = Imaging.proPhotoSpace(), let target = device.makeTexture(descriptor: descriptor) else {
                throw Failure("Could not create the preview.")
            }
            let ok = edits.withPictureSettings(develop) { settings in
                sg_rgb_texture(handle, &settings, Unmanaged.passUnretained(target as AnyObject).toOpaque())
            }
            guard ok, let image = CIImage(mtlTexture: target, options: [.colorSpace: space]) else {
                throw Failure("Could not draw the preview.")
            }
            return image.transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(h)).scaledBy(x: 1, y: -1))
        }
    }
}
