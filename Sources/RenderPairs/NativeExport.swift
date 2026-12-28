import CoreGraphics
import Foundation
import Grain

// Explicit as-shot diagnostic, independent of the catalogue and Apple RAW.
enum NativeExport {
    enum Mode: String {
        case q3Profile = "--q3-profile"
        case q3SDR = "--q3-sdr"
        case q3Import = "--q3-import"
        case q3ImportDetail = "--q3-import-detail"
        case q3ResponsePair = "--q3-response-pair"
        case iphoneSDR = "--iphone-sdr"
        case iphoneImport = "--iphone-import"
        case gr3SDR = "--gr3-sdr"
        case gr3Import = "--gr3-import"
        case gr3ImportDetail = "--gr3-import-detail"
        case r6SDR = "--r6-sdr"
        case r6Lens = "--r6-lens"
        case eos5d4SDR = "--5d4-sdr"
        case eos5d4ColorDetail = "--5d4-color-detail"
        case eos5d4Import = "--5d4-import"
        case zrSDR = "--zr-sdr"
        case zrImport = "--zr-import"
        case a7ivImport = "--a7iv-import"
        case a7ivImportNoise = "--a7iv-import-noise"
        case a7ivSDR = "--a7iv-sdr"
        case a7ivSDRNoise = "--a7iv-sdr-noise"
        case a7ivMonoNoise = "--a7iv-mono-noise"

        var isPhone: Bool { self == .iphoneSDR || self == .iphoneImport }
        var isZR: Bool { self == .zrSDR || self == .zrImport }
        var isGR3Import: Bool { self == .gr3Import || self == .gr3ImportDetail }
        var isGR3: Bool { self == .gr3SDR || isGR3Import }
        var is5D4: Bool { self == .eos5d4SDR || self == .eos5d4ColorDetail || self == .eos5d4Import }
        var isA7IVImport: Bool { self == .a7ivImport || self == .a7ivImportNoise }
        var signedSony: Bool { self == .a7ivSDRNoise || self == .a7ivMonoNoise || self == .a7ivImportNoise }
        var isA7IV: Bool { self == .a7ivSDR || self == .a7ivImport || signedSony }
        var isImport: Bool {
            self == .iphoneImport || self == .q3Import || self == .q3ImportDetail || self == .q3ResponsePair ||
                isGR3Import || self == .eos5d4Import || isA7IVImport || self == .zrImport
        }
        var body: ProfileCamera {
            if self == .r6SDR || self == .r6Lens { return .r6 }
            if isPhone { return .iphone }
            if isZR { return .zr }
            if is5D4 { return .canon5d4 }
            if isA7IV { return .a7iv }
            return isGR3 ? .gr3 : .q3
        }

        var camera: String { isPhone ? "iPhone 18 Pro" : body == .q3 ? "Q3" : body.title }

        var original: String {
            if isZR { return "ORIGINAL.NEF" }
            return isA7IV ? "ORIGINAL.ARW" : is5D4 ? "ORIGINAL.CR2" : "ORIGINAL.dng"
        }
    }

    static func run(_ arguments: [String], mode: Mode) async throws {
        let response = mode == .q3ResponsePair
        let sdr = mode != .q3Profile
        let embedded = mode == .iphoneImport
        let perturbed = sdr && !mode.isImport && arguments.last == "--perturbed"
        let arguments = arguments.dropLast(perturbed ? 1 : 0)
        let valid = !arguments.contains { $0.hasPrefix("--") }
        if response {
            guard arguments.count == 4, valid else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.dng PROFILE.dcp NEW_FOLDER COLOR.xmp")
            }
        } else if mode == .r6Lens {
            guard !perturbed, (3...4).contains(arguments.count),
                  valid,
                  URL(fileURLWithPath: arguments[0]).pathExtension.lowercased() == "cr3" else {
                throw Failure("Expected --r6-lens ORIGINAL.CR3 PROFILE.dcp NEW.tif [COLOR.xmp]")
            }
        } else if mode == .r6SDR {
            guard arguments.count == 4 || arguments.count == 3,
                  valid,
                  ["cr3", "dng"].contains(URL(fileURLWithPath: arguments[0]).pathExtension.lowercased()) else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.CR3|CONVERTED.DNG PROFILE.dcp NEW.tif [PROFILE.xmp] [--perturbed]")
            }
        } else if embedded {
            guard arguments.count == 2 && valid else {
                throw Failure("Expected --iphone-import ORIGINAL.DNG NEW.tif")
            }
        } else if mode.isA7IVImport {
            guard arguments.count == 5 && valid else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.ARW PROFILE.dcp NEW.tif COLOR.xmp PROFILE.lcp")
            }
        } else if mode == .eos5d4ColorDetail {
            guard arguments.count == 4 && valid else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.CR2 PROFILE.dcp NEW.tif COLOR.xmp [--perturbed]")
            }
        } else if mode == .a7ivSDRNoise {
            guard (3...4).contains(arguments.count) && valid else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.ARW PROFILE.dcp NEW.tif [COLOR.xmp] [--perturbed]")
            }
        } else if mode == .a7ivMonoNoise {
            guard arguments.count == 4 && valid else {
                throw Failure("Expected \(mode.rawValue) ORIGINAL.ARW PROFILE.dcp NEW.tif MONO.xmp [--perturbed]")
            }
        } else if mode.isImport {
            guard arguments.count == 4, valid else {
                throw Failure("Expected \(mode.rawValue) \(mode.original) PROFILE.dcp NEW.tif COLOR.xmp")
            }
        } else if sdr {
            guard (3...4).contains(arguments.count) && valid else {
                throw Failure("Expected \(mode.rawValue) \(mode.original) PROFILE.dcp NEW.tif [PROFILE.xmp] [--perturbed]")
            }
        } else if arguments.count != 3 || !valid {
            throw Failure("Expected --q3-profile ORIGINAL.dng PROFILE.dcp NEW.tif|NEW.jpg")
        }
        let output = URL(fileURLWithPath: arguments[embedded ? 1 : 2])
        let destination = response ? output.appending(path: "import.tif") : output
        let jpeg: Bool
        switch destination.pathExtension.lowercased() {
        case "tiff", "tif": jpeg = false
        default:
            guard !sdr else { throw Failure("SDR comparisons require a TIFF.") }
            guard ["jpg", "jpeg"].contains(destination.pathExtension.lowercased()) else {
                throw Failure("Choose a new TIFF or JPEG file.")
            }
            jpeg = true
        }
        if FileManager.default.fileExists(atPath: output.path) ||
            (try? FileManager.default.destinationOfSymbolicLink(atPath: output.path)) != nil {
            throw Failure("Destination already exists.")
        }
        let file = arguments.count >= 4 ? try ProfileFile(Imaging.readCameraFile(URL(fileURLWithPath: arguments[3]), limit: 1 << 20)) : nil
        if mode.isImport && !embedded && file?.name != "Adobe Color" {
            throw Failure("\(mode.camera) import requires Adobe Color.")
        }
        if mode == .eos5d4ColorDetail && file?.name != "Adobe Color" {
            throw Failure("\(mode.rawValue) requires Adobe Color.")
        }
        if mode == .a7ivSDRNoise || mode == .r6Lens, let file, file.name != "Adobe Color" {
            throw Failure("\(mode.rawValue) accepts only neutral or Adobe Color.")
        }
        if mode == .a7ivMonoNoise && file?.monochrome != true {
            throw Failure("\(mode.rawValue) requires Adobe Monochrome.")
        }
        let lens = mode.isA7IVImport ? try Imaging.readCameraFile(URL(fileURLWithPath: arguments[4]), limit: 1 << 20) : nil
        let raw = try Imaging.readCameraFile(URL(fileURLWithPath: arguments[0]), limit: 256 << 20)
        let dcp = embedded ? nil : try Imaging.readCameraFile(URL(fileURLWithPath: arguments[1]), limit: 64 << 20)
        let shading = try lens.map(SonyShading.init)
        if response {
            guard (try? mode.body.profileName(for: raw, imported: true)) != nil else {
                throw Failure("Expected a supported full-size Q3 DNG at ISO 100–500.")
            }
        }
        let image = embedded ? try Imaging.renderProRAW(raw) :
            try Imaging.renderProfileTIFF(raw, camera: mode.body, dcp: dcp, profile: file, imported: mode.isImport,
                                          detail: mode == .gr3ImportDetail || mode == .eos5d4ColorDetail ||
                                              mode == .q3ImportDetail || mode == .a7ivSDRNoise,
                                          perturbed: perturbed, r6Lens: mode == .r6Lens, sonyShading: shading,
                                          signedNoise: mode == .a7ivMonoNoise || mode == .a7ivImportNoise, srgb: !sdr)
        let companion = response ? try Imaging.renderProfileTIFF(raw, camera: mode.body, dcp: dcp, profile: file) : nil
        if response {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        }
        let engine = Imaging(previews: destination.deletingLastPathComponent())
        if jpeg {
            var options = ExportOptions()
            options.quality = 1
            try await engine.writeRenderedJPEG(image, to: destination, options: options)
        } else {
            try await engine.writeRenderedTIFF(image, to: destination)
            if let companion {
                try await engine.writeRenderedTIFF(companion, to: output.appending(path: "color.tif"))
            }
        }
        let interpolation = switch mode {
        case .iphoneSDR, .iphoneImport: "linear DNG"
        case .q3ImportDetail: "relative + import detail"
        case .gr3ImportDetail: "directional + ISO 500 detail"
        case .eos5d4ColorDetail: "directional + high-ISO colour detail"
        case .r6Lens: "relative + lens profile · automatic CA off"
        case .q3SDR, .r6SDR: "relative"
        case .eos5d4SDR, .eos5d4Import: "directional (adaptive on qualifying upright ISO 100 scenes)"
        case .q3Import: "relative (import detail with Adobe Standard v2 at ISO 100–500)"
        case .q3ResponsePair: "relative"
        case .zrSDR, .zrImport: "directional + relative"
        case .a7ivSDRNoise, .a7ivMonoNoise, .a7ivImportNoise: "signed reconstruction"
        case .gr3SDR: "edge-aware green"
        case .gr3Import: "Bayer"
        case .q3Profile, .a7ivSDR, .a7ivImport: "directional"
        }
        let exposure = perturbed ? " · +1 EV" : ""
        let treatment = switch mode {
        case .iphoneImport: "embedded profile · ProPhoto RGB · Apple ProRaw"
        case .q3Profile: "fitted SDR · sRGB"
        default: "fitted SDR · ProPhoto RGB · " + (file?.name ?? "neutral")
        }
        let note: String
        if response {
            note = " · color.tif controlled Adobe Color · import.tif untouched import"
        } else if mode.isImport {
            note = " · untouched import"
        } else if file?.monochrome != true {
            note = ""
        } else if (mode == .iphoneSDR || mode == .r6SDR) {
            note = " · approximates +8 Clarity"
        } else if mode == .q3SDR {
            note = " · approximates +8 Clarity at ISO 100–500"
        } else if mode == .a7ivSDR {
            note = " · approximates +8 Clarity on compressed ISO 100–250 and lossless ISO 100–6400"
        } else if mode == .eos5d4SDR {
            note = " · approximates +8 Clarity on upright ISO 100 CR2s"
        } else if mode == .gr3SDR {
            note = " · approximates +8 Clarity at ISO 320–500"
        } else if mode == .zrSDR {
            note = " · approximates +8 Clarity at ISO 100–400"
        } else {
            note = " · omits +8 Clarity"
        }
        print("\(mode.camera) \(interpolation)\(exposure) · \(treatment)\(note) · \(image.width) × \(image.height)")
    }
}
