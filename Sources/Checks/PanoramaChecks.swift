import Foundation
@testable import Grain

extension Checks {
    /// Which photos of a selection make a panorama, and what stops one before it starts.
    static func panoramaChecks(_ root: URL) async throws {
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
        // Stop puts the finished file in the Trash, whatever it holds by now. What is clearly another file stays.
        let manager = FileManager.default, trash = root.appending(path: "Trash")
        var thrown = [String]()
        for (what, known) in [("nothing else", .trashed), ("another version with its time", .trashed), ("a longer version", .left), ("a later version", .left), ("a file", .unknown), ("a link", .unknown), ("a folder", .unknown),
                              ("another folder", .left), ("another folder and another file where it went", .unknown), ("no Trash", .left), ("no file", .gone), ("no way in", .unknown)] as [(String, PublishedFile.Place)] {
            let folder = root.appending(path: "Stopped with \(what)"), file = folder.appending(path: "Panorama.dng"), aside = root.appending(path: "Aside")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("panorama".utf8).write(to: file)
            let handle = try FileHandle(forUpdating: file), stamp = try FileStamp(descriptor: handle.fileDescriptor)
            let made = try PublishedFile(file, in: DestinationDirectory(folder), descriptor: handle.fileDescriptor, written: .init(digest: "", stem: ""))
            if what.contains("version") { try handle.write(contentsOf: Data((what == "a longer version" ? "PANORAMA+" : "PANORAMA").utf8)) }
            let time = timespec(tv_sec: stamp.seconds + (what == "a later version" ? 3 : 0), tv_nsec: stamp.nanos)
            guard futimens(handle.fileDescriptor, [time, time]) == 0 else { throw Failure("Could not set the time") }
            if what == "no way in" { chmod(folder.path, 0) }
            if what.hasPrefix("another folder") {
                try manager.moveItem(at: folder, to: aside)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                if what != "another folder" { try Data("somebody".utf8).write(to: aside.appending(path: "Panorama.dng"), options: .atomic) }
            } else if ["a file", "a link", "a folder", "no file"].contains(what) { try manager.moveItem(at: file, to: aside) }
            if what == "a file" || what.hasPrefix("another folder") { try Data("somebody".utf8).write(to: file) }
            if what == "a link" { try manager.createSymbolicLink(at: file, withDestinationURL: aside) }
            if what == "a folder" { try manager.createDirectory(at: file, withIntermediateDirectories: true) }
            if what == "no Trash" { setenv("FLOWSTATE_HOME", file.path, 1) }
            let place = await made.takeBack()
            setenv("FLOWSTATE_HOME", root.path, 1)
            chmod(folder.path, 0o755)
            if known == .trashed { thrown.append(what.contains("version") ? "PANORAMA" : "panorama") }
            let kept = ["Panorama.dng", "Panorama-2.dng"].compactMap { try? String(contentsOf: trash.appending(path: $0), encoding: .utf8) }
            try expect(place == known && manager.fileExists(atPath: file.path) == (known == .left || known == .unknown) && kept == thrown,
                       "Stop with \(what) in the place of its panorama: \(place), \(kept) in the Trash")
            try? manager.removeItem(at: aside)
        }

        let full = WriteLocation(root).mergeFailure(POSIXError(.ENOSPC))
        try expect(full.hasSuffix(" is full. Free up space and try again. Originals are safe. No partial file was saved."), "a full drive says so")
    }
}
