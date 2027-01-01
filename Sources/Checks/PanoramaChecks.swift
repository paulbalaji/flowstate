import Foundation
@testable import Grain

extension Checks {
    /// Which photos of a selection make a panorama, and what stops one before it starts.
    static func panoramaChecks(_ root: URL) throws {
        func photo(_ name: String, _ time: String, _ camera: String = "ILCE-7M4", digest: String? = nil) -> Photo {
            Photo(url: URL(filePath: "/Shoot/" + name), digest: digest ?? name, width: 6000, height: 4000, camera: camera, lens: "",
                  capture: "2026:05:0" + time, settings: "", correctable: false)
        }
        let first = photo("b.ARW", "1 10:00:00"), second = photo("a.ARW", "1 10:00:02"), jpeg = photo("a.JPG", "1 10:00:02")
        let chosen = [second, jpeg, first.copyVersion(), first, photo("b 2.ARW", "1 10:00:00", digest: "b.ARW")], shots = Panorama.shots(chosen)
        try expect(shots.map(\.name) == ["b.ARW", "a.ARW"], "a panorama takes each shot once, in the order it was taken")
        try expect((0..<24).allSatisfy { _ in Panorama.shots(chosen.shuffled()) == [first, second] }, "photos chosen in any order make the same panorama")
        // Someone corrected the clock of the copy and turned it.
        for seconds in [-3600, 0, 1, 3600] {
            var copy = first.copyVersion()
            copy.edits.turns = 1
            TimeCorrection.shift(seconds: seconds).apply(to: &copy)
            try expect([[copy, second, first], [first, second, copy], [second, copy, first]].allSatisfy { Panorama.shots($0) == [first, second] },
                       "a photo stands for its virtual copy, \(seconds) s apart")
            try expect(Panorama.shots([second, copy]) == (seconds > 2 ? [second, copy] : [copy, second]), "a virtual copy chosen without its photo counts, \(seconds) s apart")
        }
        try expect(Panorama.refusal(shots) == nil, "two RAWs of one camera can make a panorama")
        try expect(Panorama.refusal(Panorama.shots([first, first.copyVersion()])) == "Choose at least two different photos.",
                   "a photo and its copy are no panorama")
        try expect(Panorama.refusal([first, jpeg]) == "a.JPG isn’t a RAW photo. A panorama needs RAW photos.", "a JPEG is refused by its name")
        try expect(Panorama.refusal([photo("c.NEF", "1 09:00:00", "NIKON ZR"), first, second]) == "c.NEF is from another camera. Choose photos from one camera.",
                   "another camera is refused by its photo")
        try expect(Panorama.refusal((0..<33).map { photo("\($0).ARW", "1 10:00:00") }) == "Choose up to 32 photos.", "33 photos are too many")

        let five = ["a", "b", "c", "d", "e"]
        for (apart, sentence) in [(0b00100 as UInt32, "c doesn’t overlap enough with its neighbours. Leave it out, or add a photo between them."),
                                  (0b01010, "This is more than one panorama. b and d belong together. Merge them on their own, or add a photo between them and the rest."),
                                  (0b11100, "This is more than one panorama. c to e belong together. Merge them on their own, or add a photo between them and the rest.")] {
            try expect(Panorama.gap(five, apart: apart) == sentence, "photos that don’t join the others: \(sentence)")
        }
        try expect(Panorama.gap(["a", "b"], apart: 0b10) == "a and b don’t overlap enough.", "two photos that don’t join")

        let row = CGSize(width: 16_375, height: 3_203), large = CGSize(width: 21_000, height: 8_200)
        try expect(Panorama.tooLarge(row, memory: 8 << 30) == nil, "five photos in a row fit a Mac with 8 GB")
        try expect(Panorama.tooLarge(large, memory: 48 << 30) == nil && Panorama.tooLarge(large, memory: 8 << 30)
                   == "This panorama would have about 173 megapixels. This Mac can open about 66. Choose fewer photos.",
                   "a panorama that this Mac could not open is refused before the merge")
        try expect(Panorama.tooLarge(CGSize(width: 16_100, height: 4_184), memory: 8 << 30)
                   == "This panorama would have about 68 megapixels. This Mac can open about 66. Choose fewer photos.",
                   "a panorama just over the limit doesn’t read as if it fits")
        for memory: UInt64 in [8, 16, 24, 48] {
            let side = min(17_888, (Double(PhotoBudget.limit(memory << 30)) / 36).squareRoot())
            func allows(_ scale: Double) -> Bool { Panorama.tooLarge(CGSize(width: side * scale, height: side * scale), memory: memory << 30) == nil }
            try expect(allows(0.97) && !allows(1.02), "the largest panorama for \(memory) GB is the largest that opens again")
        }
        // Stop takes back the finished file, but never what somebody has put in its place.
        for (what, stays) in [("nothing", nil), ("a file", "Panorama.dng"), ("a folder", "Panorama.dng"), ("a link", "Panorama.dng"), ("a longer version", "Panorama.dng"),
                              ("another version", "Panorama.dng"), ("another folder", "Panorama.dng"), ("a locked folder", "Panorama.dng"), ("a read-only folder", "Panorama.dng")] as [(String, String?)] {
            let folder = root.appending(path: "Stopped \(what)"), file = folder.appending(path: "Panorama.dng"), manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("panorama".utf8).write(to: file)
            let handle = try FileHandle(forUpdating: file)
            let made = try PublishedFile(file, in: DestinationDirectory(folder), descriptor: handle.fileDescriptor)
            let aside = root.appending(path: "Aside \(what)")
            switch what {
            case "nothing": break
            case "a longer version":
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("+".utf8))
            case "another version":
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Data("PANORAMA".utf8))
            case "a locked folder": chmod(folder.path, 0)
            case "a read-only folder": chmod(folder.path, 0o555)
            case "another folder":
                try manager.moveItem(at: folder, to: aside)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("somebody".utf8).write(to: file)
            default:
                try manager.moveItem(at: file, to: aside)
                if what == "a file" { try Data("somebody".utf8).write(to: file) }
                if what == "a link" { try manager.createSymbolicLink(at: file, withDestinationURL: aside) }
                if what == "a folder" { try manager.createDirectory(at: file, withIntermediateDirectories: true) }
            }
            let removal = made.remove(), known: PublishedFile.Removal = what == "a locked folder" || what == "a read-only folder" ? .unknown : stays == nil || what == "another folder" ? .removed : .left
            chmod(folder.path, 0o755)
            try expect(manager.contentsOfDirectory(atPath: folder.path) == (stays.map { [$0] } ?? []) && removal == known, "Stop with \(what) in the place of its panorama: \(removal)")
            if what == "another folder" { try expect(manager.contentsOfDirectory(atPath: aside.path) == [], "Stop finds its panorama in a folder that was moved") }
            else if manager.fileExists(atPath: aside.path) { try expect(Data(contentsOf: aside) == Data("panorama".utf8), "a panorama that somebody moved stays") }
        }

        let unknown = root.appending(path: "Unknown.dng")
        try Data("panorama".utf8).write(to: unknown)
        try expect(PublishedFile(unknown, in: DestinationDirectory(root), descriptor: -1).remove() == .left && FileManager.default.fileExists(atPath: unknown.path),
                   "a finished panorama that can’t be checked stays, and that’s no error")

        // A drive keeps a time in steps and can forget the rest once the file is closed. Ours
        // is the same after that, and a version written in its place a moment later never is.
        for (drive, step) in [("an APFS drive", 1), ("an exFAT card", 10_000_000), ("a FAT card", 2_000_000_000)] {
            for rewritten in [false, true] {
                let file = root.appending(path: "\(drive) \(rewritten).dng")
                try Data("panorama".utf8).write(to: file)
                let handle = try FileHandle(forUpdating: file)
                PublishedFile.setTime(handle.fileDescriptor)
                let made = try PublishedFile(file, in: DestinationDirectory(root), descriptor: handle.fileDescriptor)
                if rewritten { try handle.write(contentsOf: Data("PANORAMA".utf8)) }
                let stamp = try FileStamp(descriptor: handle.fileDescriptor), time = (stamp.seconds * 1_000_000_000 + stamp.nanos) / step * step
                let kept = timespec(tv_sec: time / 1_000_000_000, tv_nsec: time % 1_000_000_000)
                guard futimens(handle.fileDescriptor, [kept, kept]) == 0 else { throw Failure("Could not set the time") }
                try expect(made.remove() == (rewritten ? .left : .removed) && FileManager.default.fileExists(atPath: file.path) == rewritten,
                           "Stop on \(drive) \(rewritten ? "leaves a version that somebody wrote in place" : "takes back its panorama")")
            }
        }

        let full = WriteLocation(root).panoramaFailure(POSIXError(.ENOSPC))
        try expect(full.hasSuffix(" is full. Free up space and try again. Originals are safe. No partial file was saved."), "a full drive says so")
    }
}
