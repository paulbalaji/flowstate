import Foundation
import GrainZig

extension Edits {
    package func lightroomSettings(width: Int, height: Int, orientation: Int) throws -> Data {
        try withEngineSettings(edge: 0, includeDormant: true) { develop in
            var raw = sg_raw_settings()
            raw.exposure_ev = exposure
            raw.develop = develop
            if let white {
                raw.custom_white = true
                raw.temperature = white.temperature
                raw.tint = white.tint
            }
            var size = 0
            guard let rotation = UInt32(exactly: orientation),
                  let bytes = sg_lightroom_xmp(&raw, Int64(width), Int64(height), rotation, &size) else {
                throw Failure("Cannot transfer the crop, orientation or Develop settings to Lightroom.")
            }
            defer { sg_bytes_free(bytes, size) }
            return Data(bytes: bytes, count: size)
        }
    }
}
