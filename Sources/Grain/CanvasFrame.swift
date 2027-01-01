import CoreImage
import GrainZig
import Metal

// Immutable after publication. The command buffer retains the texture through
// presentation, even if another edit replaces this frame in the meantime.
package final class CanvasFrame: @unchecked Sendable {
    package let texture: MTLTexture
    let renderer: Renderer
    let context: CIContext
    private var queue: MTLCommandQueue { renderer.queue }
    package let source: Imaging.Preview.Source
    package let nativeSize: CGSize?
    package var width: Int { texture.width }
    package var height: Int { texture.height }

    // Frames share the queue and pipeline states. Each draw makes its own command buffer.
    final class Renderer: Sendable {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
        let histogram: MTLComputePipelineState

        init() throws {
            guard let ptr = sg_metal_library(),
                  let library = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? MTLLibrary,
                  let function = library.makeFunction(name: "photoHistogram"),
                  let queue = library.device.makeCommandQueue() else { throw Failure("Metal is unavailable.") }
            self.queue = queue
            histogram = try library.device.makeComputePipelineState(function: function)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "photoVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "photoFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try library.device.makeRenderPipelineState(descriptor: descriptor)
        }
    }

    init(renderer: Renderer, context: CIContext, image: CIImage, source: Imaging.Preview.Source = .rendered, nativeSize: CGSize? = nil,
         previous: CanvasFrame? = nil, region: sg_brush_region = .init()) throws {
        self.nativeSize = nativeSize
        self.source = source
        self.renderer = renderer
        self.context = context
        let queue = renderer.queue
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(image.extent.width), height: Int(image.extent.height), mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let texture = queue.device.makeTexture(descriptor: descriptor),
              let command = queue.makeCommandBuffer() else { throw Failure("Could not create the preview.") }
        self.texture = texture
        // Core Image's origin is bottom left. The canvas samples from the top.
        let upright = image.transformed(by: CGAffineTransform(translationX: 0, y: image.extent.height).scaledBy(x: 1, y: -1))
        if let previous, region.right > region.x, region.bottom > region.y {
            // Publish a new immutable texture even if the previous frame is
            // still being presented. Only convert the newly rendered pixels.
            let x = Int(region.x), y = Int(region.y)
            let w = Int(region.right) - x, h = Int(region.bottom) - y
            descriptor.width = w
            descriptor.height = h
            guard let patch = queue.device.makeTexture(descriptor: descriptor) else { throw Failure("Could not create the preview.") }
            context.render(upright, to: patch, commandBuffer: command,
                           bounds: CGRect(x: x, y: y, width: w, height: h), colorSpace: Imaging.rgb)
            guard let copy = command.makeBlitCommandEncoder() else { throw Failure("Could not copy the preview.") }
            copy.copy(from: previous.texture, to: texture)
            copy.copy(from: patch, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: MTLSizeMake(w, h, 1), to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOriginMake(x, y, 0))
            copy.endEncoding()
        } else {
            context.render(upright, to: texture, commandBuffer: command, bounds: image.extent, colorSpace: Imaging.rgb)
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw Failure("Could not draw the preview.") }
    }

    /// The same pixels for the Crop tool, which moves and turns them in the interface.
    package func image() throws -> CGImage {
        let stride = width * 4
        guard let pixels = queue.device.makeBuffer(length: stride * height, options: .storageModeShared),
              let command = queue.makeCommandBuffer(), let encoder = command.makeBlitCommandEncoder() else { throw Failure("Could not draw the preview.") }
        encoder.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                     sourceSize: MTLSize(width: width, height: height, depth: 1),
                     to: pixels, destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard command.status == .completed,
              let provider = CGDataProvider(data: Data(bytes: pixels.contents(), count: stride * height) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride, space: Imaging.rgb,
                                  bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { throw Failure("Could not draw the preview.") }
        return image
    }

    package func histogram() throws -> [UInt32] {
        let count = 3 * 256
        guard let bins = queue.device.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModeShared),
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { throw Failure("Could not build the histogram.") }
        let values = bins.contents().bindMemory(to: UInt32.self, capacity: count)
        values.initialize(repeating: 0, count: count)
        encoder.setComputePipelineState(renderer.histogram)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(bins, offset: 0, index: 0)
        let groups = min(512, (width * height + 255) / 256)
        encoder.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw Failure("Could not build the histogram.") }
        return withExtendedLifetime(bins) { Array(UnsafeBufferPointer(start: values, count: count)) }
    }

    package func draw(to target: MTLTexture, clipping: Bool, viewport: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                      canvas: CGSize = CGSize(width: 1, height: 1), detail: CanvasFrame? = nil, region: CGRect = .zero,
                      detailOpacity: Float = 1) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var flag: UInt32 = clipping ? 1 : 0
        encoder.setRenderPipelineState(renderer.pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentTexture(detail?.texture ?? texture, index: 1)
        var coordinates = (SIMD4<Float>(Float(viewport.minX), Float(viewport.minY), Float(viewport.width), Float(viewport.height)),
                           SIMD4<Float>(Float(canvas.width), Float(canvas.height), Float(region.minX), Float(region.minY)),
                           SIMD4<Float>(Float(region.width), Float(region.height), detailOpacity, 0))
        encoder.setFragmentBytes(&coordinates, length: MemoryLayout.size(ofValue: coordinates), index: 1)
        encoder.setFragmentBytes(&flag, length: MemoryLayout.size(ofValue: flag), index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return command
    }
}

// Only Imaging accesses this mutable preview. Source identity changes on
// re-decode, including replacement of an original at the same URL.
final class PicturePreview {
    // Zig borrows camera averages until sg_preview_release. Retain the
    // owner even if the frame is evicted while this preview is current.
    let camera: EngineFrame?
    let source: CIImage?
    // Only a finished picture is repaired on the way in.
    let repairs: RepairRecord?
    let handle: OpaquePointer
    let width, height: Int
    private var brushTarget: MTLTexture?
    let opaque: Bool

    init(_ camera: EngineFrame, region: CGRect) throws {
        self.camera = camera
        source = nil
        repairs = nil
        (width, height) = (Int(region.width), Int(region.height))
        let rect = sg_region(x: Int(region.minX), y: Int(region.minY), width: width, height: height)
        guard let prepared = sg_preview_region(camera.handle, rect) else {
            throw Failure("Could not prepare the full-size preview.")
        }
        handle = prepared
        opaque = true
    }

    init(_ camera: EngineFrame) throws {
        self.camera = camera
        source = nil
        repairs = nil
        (width, height) = (camera.width, camera.height)
        var input: UnsafeMutablePointer<Float>?
        guard let prepared = sg_preview_prepare(width, height, camera.nativeEdge, camera.handle, &input) else {
            throw Failure("Could not prepare the preview.")
        }
        handle = prepared
        opaque = true
    }

    init(_ source: CIImage, samples: [UInt16], nativeEdge: Int, repairs: RepairRecord? = nil) throws {
        camera = nil
        self.repairs = repairs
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

    // The part on screen at 100%, wherever crop and Transform have moved it.
    // Reading the same mask again gives it a new revision in Zig. Keep
    // the parsed gradients with the preview that borrows them. A brush
    // or a range limit has inputs outside the record and its own owner.
    private var gradients: (json: String, set: MaskSet)?
    private var painted: PaintedFit?
    var paintedMaskOwner: ObjectIdentifier? { painted.map { ObjectIdentifier($0.owner) } }

    private final class PaintedFit {
        let source: Photo.RenderID
        let turns: Int
        let owner: MaskSet
        let bytes: UInt64

        init(photo: Photo, owner: MaskSet, bytes: UInt64) {
            source = photo.renderID
            turns = photo.edits.turns
            self.owner = owner
            self.bytes = bytes
            PhotoBudget.detail(from: 0, to: bytes)
        }

        deinit { PhotoBudget.detail(from: bytes, to: 0) }
    }

    // Apply the current mask record to previously rasterised heads.
    // Only the screen preview borrows these planes.
    func paintedMask(_ record: MaskRecord, photo: Photo, guide: () throws -> BrushGuide?) throws -> MaskSet? {
        matchPaintedMask(to: photo)
        guard !record.incomplete, !record.limited, let book = record.book else { return nil }
        let set = try MaskSet(record)
        let w = UInt32(width), h = UInt32(height)
        if let painted {
            guard sg_brush_borrow_fit(set.handle, painted.owner.handle) else { return nil }
            return set
        }
        painted = nil
        let bytes = sg_brush_fit_bytes(book.handle, w, h)
        guard bytes <= 64 << 20 else { return nil }
        guard let source = try guide() else { return nil }
        guard source.withPixels({ sg_brush_bind_fit(set.handle, book.handle, w, h, UInt32(source.width), UInt32(source.height), $0) }) else {
            throw Failure("Could not draw the saved masks.")
        }
        painted = PaintedFit(photo: photo, owner: set, bytes: bytes)
        return set
    }

    func discardPaintedMask() { painted = nil }

    func matchPaintedMask(to photo: Photo) {
        guard let painted else { return }
        guard painted.source == photo.renderID, painted.turns == photo.edits.turns, !photo.edits.cropped,
              let record = photo.edits.masks, !record.limited, !record.incomplete, let book = record.book,
              sg_brush_fit_matches(painted.owner.handle, book.handle) else {
            discardPaintedMask()
            return
        }
    }

    private func maskInput(_ record: MaskRecord?, _ prepared: MaskSet?) throws -> MaskSet? {
        guard prepared == nil, let record, !record.needsPlane, record.brushFailure == nil else {
            gradients = nil
            return prepared
        }
        if let gradients, gradients.json.utf8.elementsEqual(record.json.utf8) { return gradients.set }
        let set = try MaskSet(record)
        guard !set.newer else { throw Failure("This photo’s masks were made in a newer version of flowstate.") }
        gradients = (record.json, set)
        return set
    }

    // Nil when the edits need the whole photo. Glow takes its light from the photo at Fit.
    func section(_ edits: Edits, light: PicturePreview?, device: MTLDevice, prepared: MaskSet? = nil) throws -> CIImage? {
        guard let camera else { return nil }
        var settings = camera.settings(edits)
        let wanted = camera.wanted(edits)
        return try edits.withEngineSettings(edge: 0, raw: true, mixed: wanted.mix != nil, prepared: maskInput(edits.masks, prepared)) { develop in
            // Saved brushes and Subject need coverage from the full image.
            if prepared == nil, develop.pointee.masks != nil, edits.masks?.needsPlane == true { return nil }
            guard sg_preview_local(develop) else { return nil }
            settings.develop = develop
            return try Self.image(device, width: width, height: height) { target in
                if camera.noise == wanted { return sg_preview_section(handle, &settings, light?.handle, nil, target) }
                return camera.withCleaned { clean in
                    guard wanted.mix == nil || clean != nil else { return false }
                    var noise = sg_noise(edits, clean: wanted.mix == nil ? nil : clean, masks: wanted.mix?.masks ?? 0 == 0 ? nil : develop.pointee.masks)
                    return sg_preview_section(handle, &settings, light?.handle, &noise, target)
                }
            }
        }
    }

    func render(_ edits: Edits, edge: Int, device: MTLDevice, prepared: MaskSet? = nil,
                keepBrushTarget: Bool = false, reuse: UnsafeMutablePointer<sg_brush_region>? = nil) throws -> CIImage {
        try edits.withEngineSettings(edge: edge, raw: camera != nil, mixed: camera?.noise.mix != nil, prepared: maskInput(edits.masks, prepared)) { develop in
            var w = 0, h = 0
            guard sg_develop_size(width, height, develop, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
            guard let image = try Self.image(device, width: w, height: h, target: reuse == nil ? nil : brushTarget, save: { if keepBrushTarget { self.brushTarget = $0 } }, draw: { texture in
                if let camera {
                    var settings = camera.settings(edits)
                    settings.develop = develop
                    return sg_preview_texture(handle, &settings, texture)
                }
                return edits.withPictureSettings(develop) { sg_rgb_texture(handle, &$0, texture, reuse) }
            }) else { throw Failure("Could not draw the preview.") }
            return image
        }
    }

    static func image(_ device: MTLDevice, width w: Int, height h: Int,
                      target previous: MTLTexture? = nil, save: (MTLTexture) -> Void = { _ in },
                      draw: (UnsafeMutableRawPointer) -> Bool) throws -> CIImage? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: w, height: h, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let space = Imaging.proPhotoSpace(), let target = previous ?? device.makeTexture(descriptor: descriptor) else {
            throw Failure("Could not create the preview.")
        }
        let texture = Unmanaged.passUnretained(target as AnyObject).toOpaque()
        save(target)
        guard draw(texture) else { return nil }
        guard let image = CIImage(mtlTexture: target, options: [.colorSpace: space]) else {
            throw Failure("Could not draw the preview.")
        }
        return image.transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(h)).scaledBy(x: 1, y: -1))
    }
}
