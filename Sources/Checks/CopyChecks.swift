import Foundation
import ImageIO
import os
@testable import Grain

extension Checks {
    /// Vary the folders and the contents independently. Only the files on disk decide whether the estimate held.
    static func copyChecks(_ root: URL, engine: Imaging, jpeg: Data) async throws {
        let seed: UInt64 = 37191, manager = FileManager.default
        let undated = NSMutableData()
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let target = CGImageDestinationCreateWithData(undated, "public.jpeg" as CFString, 1, nil) else { throw Failure("No JPEG") }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw Failure("No undated JPEG") }
        var state = seed
        func draw(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1
            return Int(state >> 32) % limit
        }
        var failures = [String: String]()
        try await checkEstimateReads(root, engine: engine, jpeg: jpeg)
        try await checkEstimateUnknown(root, engine: engine, jpeg: jpeg)
        try checkSettled()
        try await checkEstimateAfterListing(root, engine: engine, jpeg: jpeg)
        for trial in 0..<240 {
            let base = root.appending(path: "Copies \(trial)")
            defer { try? manager.removeItem(at: base) }
            let card = base.appending(path: "Card"), drives = ["First", "Second"].map { base.appending(path: $0) }
            let destinations = drives.map { $0.appending(path: ["Day1", "Day2", ""][draw(3)], directoryHint: .isDirectory) }
            let dated = draw(2) == 0, pair = draw(3) == 0
            let formats = pair ? ["jpg", "dng", "xmp"] : ["jpg"]
            let files = formats.map { card.appending(path: "C." + $0) }
            let sources = Array(files.prefix(pair ? 2 : 1))
            let bytes = [dated ? jpeg : undated as Data, Data(repeating: 4, count: 256), Data([5])]
            func write(_ file: URL, _ data: Data) throws {
                try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            for (file, data) in zip(files, bytes) { try write(file, data) }
            var project = [Photo](), audit = OriginalAudit.Receipts()
            let present = draw(4)
            var complete = [false, false], sameHeader = [false, false], mirrored = Set<String>()
            // On a later import the two drives can change places.
            let order = trial.isMultiple(of: 2) ? [0, 1] : [1, 0]
            for side in order {
                try manager.createDirectory(at: destinations[side], withIntermediateDirectories: true)
                guard present & (1 << side) != 0 else { continue }
                let other = draw(4) == 0, copies = 1 + draw(2)
                for index in 0..<copies {
                    let old = drives[side].appending(path: index > 0 ? "Again" : other ? "Old" : "Day1")
                    let missing = pair && draw(3) == 0 ? draw(3) : -1
                    let changed = draw(5) == 0, edited = pair && draw(4) == 0
                    let lost = (trial + index + side) % 5 == 1 ? 0 : -1
                    if !changed && !edited && missing < 0 && lost < 0 {
                        complete[side] = true
                        if side == order[0] { mirrored.insert(old.lastPathComponent) }
                    }
                    for i in files.indices where i != missing {
                        let target = old.appending(path: files[i].lastPathComponent)
                        var data = bytes[i]
                        if changed || edited && i == 2 { data[data.count - 1] ^= 1 }
                        try write(target, data)
                        if i == 0, dated, changed, i != lost, let original = ImportEstimate.readHeader(files[i]),
                           let copy = ImportEstimate.readHeader(target), original.compared(to: copy) == .same { sameHeader[side] = true }
                        if i == 2 { continue }
                        let hash = try Imaging.digest(target)
                        if i == lost { try manager.removeItem(at: target) }
                        // A backup can be in the selected tree or the matching shoot without a project entry.
                        if side == order[1] && (mirrored.contains(old.lastPathComponent) || destinations[side].path == drives[side].path) { continue }
                        project.append(Photo(url: target, digest: hash, width: 900, height: 600, camera: "Test Camera", lens: "",
                                             capture: dated ? "2026:04:20 05:12:09" : "", settings: "", correctable: false))
                        if let stamp = try FileStamp(target) { audit[target] = (stamp, hash) }
                    }
                }
            }
            func contents(_ drive: URL) throws -> [URL: Data] {
                var found = [URL: Data]()
                guard let walk = manager.enumerator(at: drive, includingPropertiesForKeys: [.isRegularFileKey]) else { throw Failure("Missing drive") }
                for case let file as URL in walk where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    found[file] = try Data(contentsOf: file)
                }
                return found
            }
            let before = try drives.map(contents)
            let estimate = ImportEstimate()
            let known = try await ImportedPhotos.find(sources, in: project, audit: OriginalAudit(cache: base, receipts: audit), estimate: estimate,
                                                       onCard: { _ in false }) { _, _ in }.known
            try await CardImport.$testDrives.withValue([card] + drives) {
                let preview = await estimate.space(sources, selected: sources, first: destinations[0], second: destinations[1], photographer: nil,
                                                      known: known, library: project, engine: engine)
                let first = try await ImportBatch(engine: engine, destination: destinations[0], photographer: "", library: project)
                let second = try await ImportBatch(engine: engine, destination: destinations[1], photographer: "", library: project)
                let plan = try await first.plan(sources, second: second)
                for item in plan.items {
                    let result = try await first.copy(item, second: second)
                    guard result.failures.isEmpty else { throw Failure("Seed \(seed), trial \(trial): \(result.failures)") }
                    if let digest = result.item?.digest, project.contains(where: { $0.digest == digest && (try? Imaging.digest($0.url)) == digest }) {
                        failures["second entry"] = "trial \(trial)"
                    }
                }
                for side in drives.indices {
                    let after = try contents(drives[side])
                    let written = after.filter { before[side][$0.key] == nil }
                    let added = written.values.reduce(Int64(0)) { $0 + Int64($1.count) }
                    guard let estimate = preview[destinations[side]] else { throw Failure("No estimate for seed \(seed), trial \(trial)") }
                    let final = side == 0 ? plan.first : plan.second
                    let count = written.keys.count { $0.pathExtension != "xmp" }
                    let detail = "trial \(trial) side \(side) \(destinations.map(\.lastPathComponent)) dated \(dated) pair \(pair)"
                        + " complete \(complete) known \(known.count) estimated \(estimate.bytes) wrote \(added)"
                    func fail(_ why: String) { if failures[why] == nil { failures[why] = detail } }
                    if final.bytes != added || final.count != count { fail("preflight") }
                    let shots = pair ? min(1, count) : count
                    if !sameHeader[side], added > estimate.bytes || shots > estimate.count { fail("under") }
                    if !estimate.upper && (added < estimate.bytes || shots < estimate.count) { fail("over") }
                    if complete[side] && added > 0 { fail("duplicate") }
                    for photo in project where written[photo.url] != nil {
                        if try Imaging.digest(photo.url) != photo.digest { fail("wrong restoration") }
                    }
                    if !before[side].allSatisfy({ after[$0.key] == $0.value }) { fail("replaced") }
                    let whole = after.keys.contains { url in
                        files.indices.allSatisfy { after[url.deletingPathExtension().appendingPathExtension(formats[$0])] == bytes[$0] }
                    }
                    if !whole { fail("missing") }
                }
            }
        }
        // A missing original owns its spelling and takes precedence over an identical, earlier name on the card.
        for (index, names) in [["C.JPG"], ["A.jpg", "C.jpg"]].enumerated() {
            let base = root.appending(path: "Recover \(index)"), card = base.appending(path: "Card")
            let first = base.appending(path: "First"), spare = base.appending(path: "Spare"), target = first.appending(path: "C.jpg")
            defer { try? manager.removeItem(at: base) }
            for folder in [card, first, spare] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
            let sources = names.map { card.appending(path: $0) }
            for file in sources { try jpeg.write(to: file) }
            let photo = Photo(url: target, digest: try Imaging.digest(sources[0]), width: 900, height: 600, camera: "Test Camera",
                              lens: "", capture: "2026:04:20 05:12:09", settings: "", correctable: false)
            let batch = try await ImportBatch(engine: engine, destination: first, photographer: "", library: [photo])
            let backup = try await ImportBatch(engine: engine, destination: spare, photographer: "", library: [photo])
            for item in try await batch.plan(sources, second: backup).items {
                let result = try await batch.copy(item, second: backup)
                if result.item != nil || !result.failures.isEmpty { failures[names.joined()] = "extra project entry or failed copy" }
            }
            let saved = try manager.contentsOfDirectory(atPath: first.path)
            if (try? Data(contentsOf: target)) != jpeg || saved != ["C.jpg"] {
                failures[names.joined()] = "lost photo stayed offline"
            }
        }
        if !failures.isEmpty { throw Failure("Seed \(seed): \(failures)") }
        print("PASS 240 two-drive imports, seed \(seed): preflight covers every byte and complete shots are never copied twice")
    }

    /// The estimate never says less than Copy then writes. Where the card and the folder don't both know a detail, it says "Up to".
    private static func checkEstimateUnknown(_ root: URL, engine: Imaging, jpeg: Data) async throws {
        var twin = jpeg
        twin[twin.count - 1] ^= 1
        let note = Data("<x a='1'/>".utf8), other = Data("<x a='2'/>".utf8)
        // Serial number and fraction of the second on the card and in the folder, whether the photo and its XMP are the same.
        let cases: [(name: String, card: (String?, String?), folder: (String?, String?), photo: Data, note: Data?, upper: Bool, count: Int)] = [
            ("everything known", ("7", "100"), ("7", "100"), jpeg, nil, false, 0),
            ("the next photo of a burst", ("7", "500"), ("7", "100"), twin, nil, false, 1),
            ("only the card has the fraction", ("7", "100"), ("7", nil), twin, nil, true, 1),
            ("only the folder has the fraction", ("7", nil), ("7", "100"), twin, nil, true, 1),
            ("no serial number, another photo", (nil, nil), (nil, nil), twin, nil, true, 1),
            ("no serial number, the same photo", (nil, nil), (nil, nil), jpeg, nil, true, 1),
            ("the same XMP", ("7", nil), ("7", nil), jpeg, note, false, 0),
            ("another XMP of the same size", ("7", nil), ("7", nil), jpeg, other, false, 1),
        ]
        var failures = [String]()
        for (index, test) in cases.enumerated() {
            let base = root.appending(path: "Unknown \(index)"), card = base.appending(path: "Card"), shoot = base.appending(path: "Shoot")
            defer { try? FileManager.default.removeItem(at: base) }
            for folder in [card, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            let file = card.appending(path: "A.jpg")
            try test.photo.write(to: file)
            try jpeg.write(to: shoot.appending(path: "A.jpg"))
            if let sidecar = test.note {
                try sidecar.write(to: card.appending(path: "A.xmp"))
                try note.write(to: shoot.appending(path: "A.xmp"))
            }
            let estimate = ImportEstimate { url in
                guard let data = try? Data(contentsOf: url), var photo = Imaging.details(url, bytes: data) else { return nil }
                let (serial, fraction) = url.deletingLastPathComponent().path == card.path ? test.card : test.folder
                photo.exif = CameraSettings(serial: serial, focalLength: nil, aperture: nil, iso: nil, shutter: nil)
                photo.exif?.subsecond = fraction
                return ImportEstimate.Header(photo)
            }
            guard let space = await estimate.space([file], selected: [file], first: shoot, second: nil, photographer: nil, known: [:], library: [],
                                                   engine: engine)[shoot] else { throw Failure("No estimate for \(test.name)") }
            let batch = try await ImportBatch(engine: engine, destination: shoot, photographer: "", library: [])
            let written = try await batch.plan([file]).first.count
            if space.count != test.count || space.upper != test.upper || written > space.count || written < space.count && !space.upper {
                failures.append("\(test.name): \(space.upper ? "up to " : "")\(space.count), Copy writes \(written)")
            }
        }
        guard failures.isEmpty else { throw Failure("Import estimates: \(failures.joined(separator: "; "))") }
        print("PASS the estimate never says less than Copy writes, in \(cases.count) ways to know too little")
    }

    /// Every answer of the headers with every answer of the listing.
    private static func checkSettled() throws {
        typealias Answer = ImportEstimate.Header.Answer
        let rows: [(headers: Answer, listing: [(Answer?, Answer)])] = [
            (.same, [(nil, .same), (.same, .same), (.different, .different), (.unknown, .unknown)]),
            (.different, [(nil, .different), (.same, .different), (.different, .different), (.unknown, .different)]),
            (.unknown, [(nil, .unknown), (.same, .same), (.different, .different), (.unknown, .unknown)]),
        ]
        for row in rows {
            for (listing, expected) in row.listing {
                let answer = ImportEstimate.Header.settle(headers: row.headers, listing: listing)
                guard answer == expected else {
                    throw Failure("Headers \(row.headers), listing \(listing.map { "\($0)" } ?? "silent"): \(answer), not \(expected)")
                }
            }
        }
        print("PASS a contradiction wins in the estimate, in 12 combinations")
    }

    /// Somebody changes a photo in place and with the same size, on the card or in the project, before Import lists the card or after it.
    private static func checkEstimateAfterListing(_ root: URL, engine: Imaging, jpeg: Data) async throws {
        enum Change: String, CaseIterable { case nothing, timeOnCard = "the time on the card", timeInProject = "the time in the project", pixels = "pixels on the card",
                                                touched = "pixels in the project before the listing", checked = "the same, and flowstate has checked the project since",
                                                other = "pixels on the card before the listing" }
        let numbered = NSMutableData()
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let target = CGImageDestinationCreateWithData(numbered, "public.jpeg" as CFString, 1, nil) else { throw Failure("No JPEG") }
        CGImageDestinationAddImageFromSource(target, source, 0, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifBodySerialNumber: "7"]] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw Failure("No JPEG with a serial number") }
        let time = Data("2026:04:20 05:12:09".utf8), later = Data("2026:04:20 05:12:08".utf8)
        var failures = [String](), count = 0
        // The project, its drive and the card can spell one name differently. Most Macs take them for the same file.
        var spellings = [(project: "Snap.jpg", drive: "Snap.jpg", card: "Snap.jpg")]
        if try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            for (small, large) in [("jpg", "JPG"), ("arw", "ARW")] {
                spellings += [("Snap." + small, "Snap." + small, "Snap." + large), ("Snap." + large, "Snap." + large, "Snap." + small),
                              ("Snap." + large, "Snap." + large, "SNAP." + large), ("snap." + large, "Snap." + large, "Snap." + large)]
            }
        }
        for (serial, bytes) in [(nil, jpeg), ("7", numbered as Data)] {
            // With everything known and equal nobody reads the pixels, so a change there goes unnoticed.
            let changes = Change.allCases.filter { serial == nil || $0 != .pixels && $0 != .other }
            for (name, what) in spellings.flatMap({ name in changes.map { (name, $0) } }) {
                count += 1
                let base = root.appending(path: "Listed \(count)"), card = base.appending(path: "Card"), shoot = base.appending(path: "Shoot")
                defer { try? FileManager.default.removeItem(at: base) }
                for folder in [card, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                let file = card.appending(path: name.card), original = shoot.appending(path: name.project)
                for url in [file, shoot.appending(path: name.drive)] { try bytes.write(to: url) }
                var photo = Photo(url: original, digest: try Imaging.digest(original), width: 900, height: 600, camera: "Test Camera", lens: "",
                                  capture: "2026:04:20 05:12:09", settings: "", correctable: false)
                photo.exif = CameraSettings(serial: serial, focalLength: nil, aperture: nil, iso: nil, shutter: nil)
                var receipts = try [original: (stamp: FileStamp(original)!, hash: photo.digest)]
                let estimate = ImportEstimate()
                func change(_ url: URL, _ edit: (inout Data) -> Void) throws {
                    var next = bytes
                    edit(&next)
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.write(contentsOf: next)
                    try handle.close()
                }
                func pixel(_ data: inout Data) { data[data.count - 1] ^= 1 }
                func clock(_ data: inout Data) { while let place = data.range(of: time) { data.replaceSubrange(place, with: later) } }
                switch what {
                case .touched: try change(original, pixel)
                case .checked:
                    try change(original, pixel)
                    receipts = try [original: (stamp: FileStamp(original)!, hash: Imaging.digest(original))]
                case .other: try change(file, pixel)
                case .nothing, .timeOnCard, .timeInProject, .pixels: break
                }
                let before = [.touched, .checked, .other].contains(what)
                let known = try await ImportedPhotos.find([file], in: [photo], audit: OriginalAudit(cache: base, receipts: receipts), estimate: estimate,
                                                          onCard: { _ in false }) { _, _ in }.known
                guard (known[file] == nil) == before else { throw Failure("The listing: \(what.rawValue), serial number \(serial ?? "none"), \(name)") }
                switch what {
                case .nothing, .touched, .checked, .other: break
                case .timeOnCard: try change(file, clock)
                case .timeInProject: try change(original, clock)
                case .pixels: try change(file, pixel)
                }
                guard let space = await estimate.space([file], selected: [file], first: shoot, second: nil, photographer: nil, known: known, library: [photo],
                                                       engine: engine)[shoot] else { throw Failure("No estimate: \(what.rawValue)") }
                let written = try await ImportBatch(engine: engine, destination: shoot, photographer: "", library: [photo]).plan([file]).first.count
                if space.count != written || space.upper != (what == .pixels || what == .touched) || written != (what == .nothing ? 0 : 1) {
                    failures.append("\(name.project), \(name.drive), \(name.card), \(what.rawValue), serial number \(serial ?? "none"): \(space.upper ? "up to " : "")\(space.count), Copy writes \(written)")
                }
            }
        }
        guard failures.isEmpty else { throw Failure("Import estimates after the listing: \(failures.joined(separator: "; "))") }
        print("PASS the estimate notices what changed before or after the listing, in \(count) cases and \(spellings.count) spellings")
    }

    private static func checkEstimateReads(_ root: URL, engine: Imaging, jpeg: Data) async throws {
        let base = root.appending(path: "Estimate"), card = base.appending(path: "Card"), shoot = base.appending(path: "Shoot")
        defer { try? FileManager.default.removeItem(at: base) }
        for folder in [card, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let files = try ["A.jpg", "B.jpg"].map { name in
            let file = card.appending(path: name)
            try jpeg.write(to: file)
            var copy = jpeg
            if name == "B.jpg" {
                // The same second and file size are not enough. The camera also has to match.
                guard let model = copy.range(of: Data("Test Camera".utf8)) else { throw Failure("No camera in the test JPEG") }
                copy.replaceSubrange(model, with: Data("Next Camera".utf8))
            }
            try copy.write(to: shoot.appending(path: name))
            return file
        }
        let bytes = OSAllocatedUnfairLock(initialState: 0)
        let estimate = ImportEstimate { url in
            guard let data = try? Data(contentsOf: url), var photo = Imaging.details(url, bytes: data) else { return nil }
            photo.exif = CameraSettings(serial: "7", focalLength: nil, aperture: nil, iso: nil, shutter: nil)
            if url.deletingLastPathComponent().path == card.path { bytes.withLock { $0 += data.count } }
            return ImportEstimate.Header(photo)
        }
        func preview(_ selected: [URL]) async -> CardImport.Space? {
            await estimate.space(files, selected: selected, first: shoot, second: nil, photographer: nil, known: [:], library: [], engine: engine)[shoot]
        }
        let first = await preview([files[0]])
        let initial = bytes.withLock { $0 }
        // The numbers still work with the whole card out of reach. A tick cannot reopen it.
        try FileManager.default.moveItem(at: card, to: base.appending(path: "Away"))
        let next = await preview(files)
        guard initial == 2 * jpeg.count, first?.count == 0, next?.count == 1, next?.bytes == Int64(jpeg.count), next?.upper == false,
              bytes.withLock({ $0 }) == initial else { throw Failure("Changing the ticks reread the card or lost the matches") }
        print("PASS changing one tick reads 0 more bytes from the card")
    }
}
