import CoreImage
import Foundation
import GrainZig

package enum ProfileCamera: String, Sendable {
    // Stable identifiers returned by sg_raw_camera.
    case canon5d4, r6, gr3, a7iv, zr, iphone, q3

    package var title: String {
        switch self {
        case .canon5d4: "5D Mark IV"
        case .r6: "R6 Mark III"
        case .gr3: "GR III"
        case .a7iv: "Sony α7 IV"
        case .zr: "Nikon ZR"
        case .iphone: "iPhone"
        case .q3: "Leica Q3"
        }
    }

    fileprivate var supportsImportDetail: Bool {
        switch self {
        case .q3, .gr3, .canon5d4, .zr, .a7iv: true
        case .iphone, .r6: false
        }
    }

    // Check everything the file itself can decide before profiles are read.
    package func profileName(for raw: Data, imported: Bool = false) throws -> String {
        func check(_ supported: (UnsafePointer<UInt8>?, Int) -> Bool) -> Bool {
            raw.withUnsafeBytes { supported($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        }
        switch self {
        case .canon5d4:
            guard check({ sg_5d4_profile_supported($0, $1, imported) }) else {
                let scope = imported ? "upright at ISO 100" : "upright or rotated left at ISO 100–6400"
                throw Failure("Expected a full-size 5D Mark IV CR2, \(scope).")
            }
            return "Canon EOS 5D Mark IV Adobe Standard"
        case .r6:
            var width = 0, height = 0
            guard check({ sg_r6_dimensions($0, $1, &width, &height) }) else { throw Failure(Self.invalidR6) }
            return "Canon EOS R6 Mark III Adobe Standard"
        case .gr3:
            guard check({ sg_gr3_profile_supported($0, $1, imported) }) else {
                throw Failure("Expected a supported full-size GR III DNG.")
            }
            return "RICOH GR III Adobe Standard"
        case .q3:
            guard check({ sg_q3_profile_supported($0, $1, imported) }) else {
                let maximum = imported ? 500 : 50000
                throw Failure("Expected a supported 60 MP Leica Q3 DNG at ISO 100–\(maximum).")
            }
            return "LEICA Q3 Adobe Standard v2"
        case .a7iv:
            guard check({ sg_a7iv_profile_supported($0, $1, imported) }) else {
                throw Failure("Expected an upright Sony α7 IV ARW, compressed at ISO 100–250 or lossless at ISO 100–6400.")
            }
            guard !imported || check({ sg_a7iv_import_lens($0, $1) != 0 }) else {
                throw Failure("Sharpening and noise reduction are not available for this Sony α7 IV lens or capture setting.")
            }
            return "Sony ILCE-7M4 Adobe Standard"
        case .zr:
            guard check({ sg_zr_profile_supported($0, $1, imported) }) else {
                throw Failure("Expected a supported upright lossless Nikon ZR NEF at ISO 100–400.")
            }
            return "Nikon ZR Adobe Standard"
        case .iphone:
            return try raw.withUnsafeBytes { bytes in
                guard let source = bytes.bindMemory(to: UInt8.self).baseAddress,
                      let model = sg_iphone_profile_model(source, bytes.count) else {
                    throw Failure("Expected a supported 48 MP ProRAW DNG from an iPhone 18 Pro.")
                }
                return "Apple " + String(cString: model) + " Adobe Standard"
            }
        }
    }

    fileprivate static let invalidR6 =
        "Expected a lossless R6 Mark III CR3 or converted DNG, upright or rotated left at ISO 100–6400 with a supported RF lens."
    fileprivate static let invalidR6Lens = "Expected an upright ISO 100 R6 Mark III CR3 with a supported RF lens table."
}

package enum ExportProfile: String, Sendable {
    // Scripts pass these values to RenderPairs. Keep them independent of app wording.
    case color, importColor = "import", monochrome = "mono"

    fileprivate static let importUnavailable = Failure("\(importColor.title) is unavailable for this photo.")

    package var profileName: String { self == .monochrome ? "Adobe Monochrome" : "Adobe Color" }
    package var title: String { profileName + (self == .importColor ? " with Sharpening and Noise Reduction" : "") }

    func read(for camera: ProfileCamera, raw: Data, from resources: URL) throws -> (Data, ProfileFile) {
        let name = try camera.profileName(for: raw, imported: self == .importColor)
        do {
            let dcp = try Self.camera(name, from: resources)
            if camera == .q3 {
                let matched = dcp.withUnsafeBytes { bytes in
                    sg_q3_profile_v2(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                }
                guard matched else { throw Failure("Mismatched Q3 profile.") }
            }
            return (dcp, try adobe(from: resources))
        } catch {
            throw Failure("Cannot read matching \(name) and \(profileName) profiles from Lightroom Classic.")
        }
    }

    static func camera(_ name: String, from resources: URL) throws -> Data {
        do {
            return try Imaging.readCameraFile(resources.appending(path: "CameraProfiles/Adobe Standard/\(name).dcp"),
                                              limit: 64 << 20)
        } catch { throw Failure("Cannot read the \(name) camera profile from Lightroom Classic.") }
    }

    private func file(in resources: URL) -> URL {
        resources.appending(path: "Settings/Adobe/Profiles/Adobe Raw/\(profileName).xmp")
    }

    func identity(in resources: URL, version: Data?) -> ProfileIdentity {
        ProfileIdentity(name: profileName, contents: [version, try? Data(contentsOf: file(in: resources))])
    }

    func adobe(from resources: URL) throws -> ProfileFile {
        let xmp = file(in: resources)
        guard let profile = try? ProfileFile(Imaging.readCameraFile(xmp, limit: 1 << 20)), profile.name == profileName else {
            throw Failure("Cannot read the \(profileName) profile from Lightroom Classic.")
        }
        return profile
    }
}

extension Photo {
    package var exportProfiles: [ExportProfile] {
        guard let camera = profileCamera else { return [] }
        let offerImport = switch camera {
        case .q3: (100...500).contains(cameraSettings.iso ?? 0)
        case .gr3: (1...65534).contains(cameraSettings.iso ?? 0)
        case .a7iv: SonyShading.supports(self)
        case .zr: cameraSettings.iso == 100
        case .canon5d4: cameraSettings.iso == 100 && originalOrientation == 1
        default: camera.supportsImportDetail
        }
        return offerImport ? [.color, .importColor, .monochrome] : [.color, .monochrome]
    }

    // Menu hint only. Recheck the layout and ISO on the verified original.
    package var profileCamera: ProfileCamera? {
        switch (format, camera.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case ("CR2", "Canon EOS 5D Mark IV") where (100...6400).contains(cameraSettings.iso ?? 0): .canon5d4
        case (let type, "Canon EOS R6 Mark III") where (type == "CR3" || type == "DNG") && (100...6400).contains(cameraSettings.iso ?? 0): .r6
        case ("DNG", "RICOH GR III"): .gr3
        case ("DNG", "LEICA Q3") where (100...50000).contains(cameraSettings.iso ?? 0): .q3
        case _ where proRAWCandidate: .iphone
        case ("ARW", "ILCE-7M4") where (100...6400).contains(cameraSettings.iso ?? 0): .a7iv
        case ("NEF", "NIKON ZR") where (100...400).contains(cameraSettings.iso ?? 0): .zr
        default: nil
        }
    }
}

extension Imaging {
    package func exportProfileTIFF(_ photo: Photo, profile: ExportProfile, resources: URL, to destination: URL) throws {
        try Task.checkCancellation()
        guard let camera = photo.profileCamera else { throw Failure("Select one original from a supported camera.") }
        guard photo.exportProfiles.contains(profile) else {
            throw ExportProfile.importUnavailable
        }
        try exportOriginalTIFF(photo, to: destination) { raw in
            try Self.renderProfile(profile, raw: raw, camera: camera, resources: resources)
        }
    }

    private static func renderProfile(_ profile: ExportProfile, raw: Data, camera: ProfileCamera,
                                      resources: URL) throws -> CGImage {
        let (dcp, file) = try profile.read(for: camera, raw: raw, from: resources)
        let imported = profile == .importColor
        let shading = camera == .a7iv && imported ? try SonyShading.read(for: raw, from: resources) : nil
        return try renderProfileTIFF(raw, camera: camera, dcp: dcp, profile: file, imported: imported,
                                     sonyShading: shading)
    }

    // Every edit at full size, from the engine that drew the preview.
    func engineExport(_ photo: Photo, edge: Int, format: CIFormat, outputSpace: CGColorSpace) throws -> CGImage {
        try Task.checkCancellation()
        // A retained frame never substitutes for a missing or changed original.
        let bytes = try Self.verifiedOriginal(photo)
        let frame = try engine.fullFrame(photo.digest) ?? EngineFrame(bytes, lightroom: lightroom)
        return try develop(frame, edits: photo.edits, edge: edge, format: format, outputSpace: outputSpace)
    }

    package static func renderProfileTIFF(_ raw: Data, camera: ProfileCamera, dcp: Data?, profile: ProfileFile?,
                                          imported: Bool = false, detail: Bool = false, perturbed: Bool = false,
                                          r6Lens: Bool = false, sonyShading: SonyShading? = nil,
                                          signedNoise: Bool = false, srgb: Bool = false) throws -> CGImage {
        try Task.checkCancellation()
        var input = sg_raw_input()
        input.imported = imported
        input.lens = r6Lens
        input.detail = detail
        input.signed_noise = signedNoise
        input.srgb = srgb
        input.zoom = sonyShading?.zoom ?? false
        var frame: OpaquePointer?
        var width = 0, height = 0
        let prepared = raw.withUnsafeBytes { bytes in
            (sonyShading?.samples ?? []).withUnsafeBufferPointer { samples in
                input.shading_rows = samples.isEmpty ? nil : samples.baseAddress
                input.row_count = samples.count / 5
                return sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                      &input, &frame, &width, &height)
            }
        }
        func check(_ status: Int32) throws {
            switch status {
            case 0: return
            case 1 where r6Lens: throw Failure(ProfileCamera.invalidR6Lens)
            case 1 where camera == .r6: throw Failure(ProfileCamera.invalidR6)
            case 1 where camera == .iphone: throw Failure("Expected a supported 48 MP ProRAW DNG from an iPhone 18 Pro.")
            case 1 where camera == .a7iv: throw Failure("Expected a supported upright full-size α7 IV ARW.")
            case 1 where camera == .zr: throw Failure("Expected a supported upright lossless Nikon ZR NEF.")
            case 1 where camera == .canon5d4: throw Failure("Expected a supported full-size 5D Mark IV CR2.")
            case 1 where camera == .q3: throw Failure("Expected a supported full-size Q3 DNG.")
            case 1: throw Failure("Expected a supported full-size \(camera.title) DNG.")
            case 4 where camera == .iphone: throw Failure("Unsupported or mismatched iPhone 18 Pro camera profile.")
            case 4 where camera == .r6: throw Failure("Unsupported R6 Mark III camera profile.")
            case 4: throw Failure("Unsupported or mismatched \(camera.title) camera profile.")
            case 5: throw Failure("Could not process this \(camera.title) photo. The file may be damaged.")
            case 8: throw Failure("The Adobe profile is not supported or does not match the camera profile.")
            case 9 where camera == .canon5d4 && detail:
                throw Failure("5D Mark IV colour detail requires ISO 2500–8000 and high optical black levels.")
            case 9 where camera == .a7iv: throw Failure("Expected a lossless α7 IV ARW at ISO 12800.")
            case 9 where camera == .q3 && detail: throw Failure("Q3 import detail requires ISO 100 to 500 or 3200 to 12500.")
            case 9 where detail: throw Failure("GR III detail requires a supported ISO 500 DNG.")
            case 9: throw Failure("This \(camera.title) photo needs a valid ISO in its EXIF data.")
            case 10: throw Failure("The Sony lens profile is invalid or does not match this photo.")
            default: throw Failure("Could not export this \(camera.title) photo (code \(status)).")
            }
        }
        try check(prepared)
        defer { sg_raw_release(frame) }
        guard let frame, String(cString: sg_raw_camera(frame)) == camera.rawValue else {
            throw Failure("Expected a \(camera.title) original.")
        }
        try Task.checkCancellation()
        var settings = sg_raw_settings()
        settings.exposure_ev = perturbed ? 1 : 0
        settings.monochrome = profile?.monochrome ?? false
        var pixels = Data(count: width * height * 8)
        let status = pixels.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            (dcp ?? Data()).withUnsafeBytes { bytes in
                (profile?.table ?? []).withUnsafeBufferPointer { table in
                    (profile?.points ?? []).withUnsafeBytes { curve in
                        sg_raw_render(frame, dcp == nil ? nil : bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                      output.bindMemory(to: UInt16.self).baseAddress, width, height, output.count, width * 8,
                                      table.baseAddress, table.count, curve.bindMemory(to: UInt8.self).baseAddress,
                                      curve.count, &settings)
                    }
                }
            }
        }
        try check(status)
        try Task.checkCancellation()
        return try wrapCameraRGB16(pixels, width: width, height: height, proPhoto: !srgb)
    }
}
