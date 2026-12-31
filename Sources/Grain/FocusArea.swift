import Foundation
import GrainZig

extension Photo {
    // An area belongs to the original frame. A click, crop or transform
    // already tells us more about where the photographer wants to look.
    package var focusFrame: RenderID? {
        guard virtualCopy == nil, !needsDetails, format == "CR2" || format == "CR3",
              width > 0, height > 0, (exifOrientation ?? orientationRead) == 1,
              edits.turns == 0, !edits.cropped else { return nil }
        if let f = edits.finishing, f.perspective != nil || f.vertical != 0 || f.horizontal != 0 ||
            f.rotation != 0 || f.aspect != 0 || f.scale != 100 || f.offsetX != 0 || f.offsetY != 0 ||
            f.distortion != 0 { return nil }
        return renderID
    }

    // Read only while at Fit. Never wait for a drive on the zoom gesture.
    package func focusArea() async -> CGPoint? {
        try? await PhotoBudget.reading(url) { () -> CGPoint? in
            let stamp = try FileStamp.original(at: url)
            let file = try FolderDiscovery.openLocal(url)
            defer { try? file.close() }
            guard try FileStamp(descriptor: file.fileDescriptor) == stamp,
                  let bytes = try file.read(upToCount: 64 * 1024), !bytes.isEmpty,
                  try FileStamp(url) == stamp else { return nil }
            var x = 0.0, y = 0.0
            guard bytes.withUnsafeBytes({ sg_focus_area($0.bindMemory(to: UInt8.self).baseAddress,
                                                         bytes.count, width, height, &x, &y) }) else { return nil }
            return CGPoint(x: x, y: y)
        }
    }
}
