import Foundation
import GrainZig
import os

package struct Failure: LocalizedError {
    static let unreadableOriginal = Failure("Can’t read the original. Reconnect the drive or locate the original in Library.")
    package static let changedOriginal = Failure("Original changed since import. Locate the original file in Library.")
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

/// Work on a photo that opened didn’t end. It says nothing about the original, so editing goes on.
struct Unfinished: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

package enum Crop: String, CaseIterable, Codable, Sendable {
    case original = "Original", square = "1:1"
    case classic = "3:2", classicPortrait = "2:3"
    case portrait = "4:5", landscape = "5:4"
    case wide = "16:9", tall = "9:16"

    package var swapped: Crop {
        switch self {
        case .original, .square: self
        case .classic: .classicPortrait
        case .classicPortrait: .classic
        case .portrait: .landscape
        case .landscape: .portrait
        case .wide: .tall
        case .tall: .wide
        }
    }

    package var ratio: Double? {
        switch self {
        case .original: nil
        case .square: 1
        case .classic: 3.0 / 2
        case .classicPortrait: 2.0 / 3
        case .portrait: 4.0 / 5
        case .landscape: 5.0 / 4
        case .wide: 16.0 / 9
        case .tall: 9.0 / 16
        }
    }
}

// Top-left normalised rectangle in the orientation shown by ImageIO, after
// straightening about its centre. Keep the framing independent of preview size.
package struct CropFraming: Codable, Hashable, Sendable {
    package let rect: [Double]
    package let angle: Double

    // Only axis-aligned imports need the original axes for pixel rounding.
    let sensorOrientation: Int?

    package init?(rect: [Double], angle: Double, sensorOrientation: Int? = nil) {
        if let sensorOrientation {
            guard angle == 0, (1...8).contains(sensorOrientation) else { return nil }
        }
        self.sensorOrientation = sensorOrientation
        guard rect.count == 4, rect.allSatisfy({ (0...1).contains($0) }),
              rect[0] < rect[2], rect[1] < rect[3], (-45...45).contains(angle) else { return nil }
        self.rect = rect
        self.angle = angle
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let valid = try Self(rect: fields.decode([Double].self, forKey: .rect),
                                   angle: fields.decode(Double.self, forKey: .angle),
                                   sensorOrientation: fields.decodeIfPresent(Int.self, forKey: .sensorOrientation)) else {
            throw DecodingError.dataCorruptedError(forKey: .rect, in: fields, debugDescription: "Invalid crop framing.")
        }
        self = valid
    }

    package static func fromSensor(rect: [Double], angle: Double, width: Int, height: Int,
                                   orientation: Int) -> Self? {
        guard rect.count == 4 else { return nil }
        var input = sg_render_bounds(left: rect[0], top: rect[1], right: rect[2], bottom: rect[3])
        var output = sg_render_bounds()
        guard sg_render_framing(&input, angle, Int64(width), Int64(height), Int64(orientation), &output) == 0 else { return nil }
        return Self(rect: [output.left, output.top, output.right, output.bottom],
                    angle: sg_exif_mirrored(Int64(orientation)) ? -angle : angle, sensorOrientation: angle == 0 ? orientation : nil)
    }
}

// Temp and Tint as Lightroom stores them, in Kelvin and tint units.
package struct WhiteBalance: Codable, Hashable, Sendable {
    package var temperature, tint: Double
    package init(_ temperature: Double, _ tint: Double) { (self.temperature, self.tint) = (temperature, tint) }

    package static let presets = [
        ("Daylight", WhiteBalance(5500, 10)), ("Cloudy", WhiteBalance(6500, 10)), ("Shade", WhiteBalance(7500, 10)),
        ("Tungsten", WhiteBalance(2850, 0)), ("Fluorescent", WhiteBalance(3800, 21)), ("Flash", WhiteBalance(5500, 0)),
    ]
}

package struct Edits: Codable, Hashable, Sendable {
    package var basic: BasicEdits?
    package var curves: CurveEdits?
    package var colour: ColourEdits?
    package var finishing: FinishingEdits?
    package var masks: MaskRecord?
    package var glow: GlowList?
    package var repairs: RepairRecord?
    package var exposure = 0.0
    package var contrast = 1.0
    package var saturation = 1.0
    // Finished photos store a shift from neutral. RAW photos store an
    // absolute white balance, where nil means As Shot.
    package var warmth = 0.0
    package var tint: Double?
    package var white: WhiteBalance?
    package var vibrance: Double?
    package var crop = Crop.original
    package var framing: CropFraming?
    package var centerX = 0.5
    package var centerY = 0.5
    package internal(set) var turns = 0
    package var lens = true
    package init() {}
}

extension Edits {
    package static let neutralGroups: Edits = {
        var value = Edits()
        value.basic = BasicEdits()
        value.colour = ColourEdits()
        value.curves = CurveEdits()
        value.finishing = FinishingEdits()
        return value
    }()
}

package enum Flag: String, Codable, Sendable {
    case none, pick, reject
}

// Swift String equality treats different Unicode spellings as the same text.
// A project key must compare exactly like SQLite and the Zig path index.
package struct PathKey: Hashable, Codable, Sendable {
    package let value: String
    package init(_ value: String) { self.value = value }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        var text = value
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

/// Leaves a value out of the saved record.
@propertyWrapper package struct Unsaved: Equatable, Codable, Sendable {
    package var wrappedValue: Int?
    package init(wrappedValue: Int?) { self.wrappedValue = wrappedValue }
}

extension KeyedEncodingContainer {
    mutating func encode(_: Unsaved, forKey _: Key) throws {}
}

extension KeyedDecodingContainer {
    func decode(_: Unsaved.Type, forKey _: Key) throws -> Unsaved { Unsaved(wrappedValue: nil) }
}

package struct Photo: Equatable, Identifiable, Codable, Sendable {
    // A grid snapshot copies a list of references. Swift's copy-on-write
    // array gives each changed photo its own record, including across tasks.
    private var record: [Record]

    private struct Record: Equatable, Codable, Sendable {
        var stack: Stack?
        var virtualCopy: String?
        var copyName: String?
        // Independent of file paths, including after Locate Original.
        var classicID: String?
        var classicNote: Preset.Effect?
        var snapshots: [Snapshot]?
        var picture: Data?
        var url: URL
        var pending: Pending?
        var digest: String
        var dngDigest: String?
        var width, height: Int
        var exifOrientation: Int?
        /// Asked from the original after opening. The file could be another one by now, so this is never saved.
        @Unsaved var orientationRead: Int?
        var camera, lens, capture, settings: String
        var exif: CameraSettings?
        var correctedCapture: String?
        var correctable: Bool
        var requiresLensWarp: Bool?
        var nefWarpChecked: Bool?
        /// The file's photos had their colour noise reduced before they were merged.
        var noiseReduced: Bool?
        var recipe: DoubleExposure.Recipe?
        var written: Written?
        var edits = Edits()
        // Nil in projects from before versions existed. Read renderingVersion.
        var rendering: Rendering?
        var flag = Flag.none
        var rating = 0
        var photographer = ""
        var copyright: String?
        var creditKeywords: Keywords?
        var albums = Set<String>()
    }

    init(url: URL, digest: String, width: Int, height: Int, camera: String, lens: String,
         capture: String, settings: String, correctable: Bool) {
        record = [Record(url: url, digest: digest, width: width, height: height, camera: camera,
                         lens: lens, capture: capture, settings: settings, correctable: correctable)]
    }

    package init(from decoder: Decoder) throws { record = [try Record(from: decoder)] }
    package func encode(to encoder: Encoder) throws { try record[0].encode(to: encoder) }

    // Versions share source bytes and preview storage, but edit independently.
    // An absolute path always starts with /, so a version cannot shadow a master.
    package struct Stack: Codable, Equatable, Sendable {
        package let id: UUID
        package var shot: UInt32
    }
    package var stack: Stack? { get { record[0].stack } set { record[0].stack = newValue } }
    package var virtualCopy: String? { get { record[0].virtualCopy } set { record[0].virtualCopy = newValue } }
    package var copyName: String? { get { record[0].copyName } set { record[0].copyName = newValue } }
    var classicID: String? { get { record[0].classicID } set { record[0].classicID = newValue } }
    package var classicNote: Preset.Effect? { get { record[0].classicNote } set { record[0].classicNote = newValue } }
    package struct Snapshot: Equatable, Codable, Identifiable, Sendable {
        package let id: UUID
        package var name: String
        var edits: Edits

        package init(name: String, edits: Edits) {
            self.id = UUID()
            self.name = name
            self.edits = edits
        }
    }
    package var snapshots: [Snapshot]? { get { record[0].snapshots } set { record[0].snapshots = newValue } }
    var picture: Data? { get { record[0].picture } set { record[0].picture = newValue } }

    package func copyVersion() -> Photo {
        var copy = self
        copy.virtualCopy = UUID().uuidString
        copy.copyName = nil
        copy.snapshots = nil
        copy.stack = nil
        copy.classicID = nil
        return copy
    }

    package func rejoining(_ original: Photo) -> Photo {
        precondition(original.virtualCopy == nil)
        var copy = caughtUp(with: original)
        copy.url = original.url
        copy.digest = original.digest
        copy.dngDigest = original.dngDigest
        copy.exifOrientation = original.exifOrientation
        copy.orientationRead = original.orientationRead
        return copy
    }

    package var id: PathKey { PathKey(projectKey) }
    var projectKey: String {
        guard let virtualCopy else { return url.path }
        return "version:\(virtualCopy.utf8.count):\(virtualCopy):\(url.path)"
    }
    fileprivate func checkedKey() throws -> String {
        let key = projectKey
        guard url.isFileURL, !key.utf8.contains(0) else { throw Failure("Invalid photo key.") }
        return key
    }

    package fileprivate(set) var url: URL { get { record[0].url } set { record[0].url = newValue } }
    // Classic imports can start offline. An interrupted Add always has a stamp.
    struct Pending: Equatable, Codable, Sendable {
        let stamp: FileStamp?
        let credit: String
        let capture: String?
    }
    var pending: Pending? { get { record[0].pending } set { record[0].pending = newValue } }
    package var pendingStamp: FileStamp? { pending?.stamp }
    package var needsDetails: Bool { pending != nil }
    package var hasPendingEdits: Bool {
        guard let pending else { return false }
        return classicID != nil || hasSavedSettings || flag != .none || rating != 0 || !albums.isEmpty
            || correctedCapture != nil || photographer != pending.credit || copyright != nil || !keywords.isEmpty
    }
    package internal(set) var digest: String { get { record[0].digest } set { record[0].digest = newValue } }
    package internal(set) var dngDigest: String? { get { record[0].dngDigest } set { record[0].dngDigest = newValue } }
    package fileprivate(set) var width: Int { get { record[0].width } set { record[0].width = newValue } }
    package fileprivate(set) var height: Int { get { record[0].height } set { record[0].height = newValue } }
    var exifOrientation: Int? { get { record[0].exifOrientation } set { record[0].exifOrientation = newValue } }
    package internal(set) var orientationRead: Int? { get { record[0].orientationRead } set { record[0].orientationRead = newValue } }
    package fileprivate(set) var camera: String { get { record[0].camera } set { record[0].camera = newValue } }
    package fileprivate(set) var lens: String { get { record[0].lens } set { record[0].lens = newValue } }
    package fileprivate(set) var capture: String { get { record[0].capture } set { record[0].capture = newValue } }
    package fileprivate(set) var settings: String { get { record[0].settings } set { record[0].settings = newValue } }
    package var exif: CameraSettings? { get { record[0].exif } set { record[0].exif = newValue } }
    package var cameraSettings: CameraSettings { exif ?? CameraSettings(legacy: settings) }
    var correctedCapture: String? { get { record[0].correctedCapture } set { record[0].correctedCapture = newValue } }
    package var displayCapture: String { correctedCapture ?? capture }
    package fileprivate(set) var correctable: Bool { get { record[0].correctable } set { record[0].correctable = newValue } }
    package var requiresLensWarp: Bool? { get { record[0].requiresLensWarp } set { record[0].requiresLensWarp = newValue } }
    var nefWarpChecked: Bool? { get { record[0].nefWarpChecked } set { record[0].nefWarpChecked = newValue } }
    var noiseReduced: Bool? { get { record[0].noiseReduced } set { record[0].noiseReduced = newValue } }
    /// How a double exposure was made.
    package internal(set) var recipe: DoubleExposure.Recipe? { get { record[0].recipe } set { record[0].recipe = newValue } }
    /// A file that this project merged itself: its checksum then, and its name without a number.
    package struct Written: Codable, Equatable, Sendable { package let digest, stem: String }
    package var written: Written? { get { record[0].written } set { record[0].written = newValue } }
    package var edits: Edits { get { record[0].edits } set { record[0].edits = newValue } }
    package internal(set) var rendering: Rendering? { get { record[0].rendering } set { record[0].rendering = newValue } }
    package typealias Mark = (rating: Int, flag: Flag)
    package var mark: Mark {
        get { (rating, flag) }
        set { (rating, flag) = newValue }
    }

    package var flag: Flag { get { record[0].flag } set { record[0].flag = newValue } }
    package var rating: Int { get { record[0].rating } set { record[0].rating = newValue } }
    package var photographer: String { get { record[0].photographer } set { record[0].photographer = newValue } }
    package var copyright: String? { get { record[0].copyright } set { record[0].copyright = newValue } }
    var creditKeywords: Keywords? { get { record[0].creditKeywords } set { record[0].creditKeywords = newValue } }
    package var albums: Set<String> { get { record[0].albums } set { record[0].albums = newValue } }
    package var name: String { url.lastPathComponent }
    package var uncheckedDNG: Bool { format == "DNG" && !sg_camera_tuned(camera, format) }
    package var displayCamera: String {
        let model = camera.trimmingCharacters(in: .whitespacesAndNewlines)
        switch model.uppercased() {
        case "RICOH GR III": return "Ricoh GR III"
        case "ILCE-7": return "Sony α7"
        case "ILCE-7M4": return "Sony α7 IV"
        case "LEICA Q3": return "Leica Q3"
        case "NIKON ZR": return "Nikon ZR"
        default: return model
        }
    }
    package var format: String { url.pathExtension.uppercased() }

    // Relinking can change the source URL between an edit and its undo or redo.
    package func restoringChanges(from snapshot: Photo) -> Photo {
        var restored = snapshot
        if snapshot.needsDetails {
            // Keep all edits from the snapshot. Only the source details can
            // have become known between a provisional edit and its Undo.
            restored.pending = pending
            restored.takeDetails(from: self)
            if snapshot.pending?.credit == "", snapshot.photographer.isEmpty, let artist = exif?.artist {
                restored.photographer = artist
            }
            // Where its Colour Noise starts only shows once the file is read.
            if restored.edits.finishing == snapshot.initialEdits.finishing { restored.edits.finishing = initialEdits.finishing }
            restored.rendering = rendering
        } else {
            precondition(virtualCopy == snapshot.virtualCopy)
            restored = snapshot.caughtUp(with: self)
        }
        restored.exifOrientation = exifOrientation
        restored.orientationRead = orientationRead
        restored.url = url
        restored.digest = digest
        restored.dngDigest = dngDigest
        return restored
    }

    /// What only the file says.
    private mutating func takeDetails(from other: Photo) {
        (width, height, camera, lens) = (other.width, other.height, other.camera, other.lens)
        (capture, settings, exif, picture) = (other.capture, other.settings, other.exif, other.picture)
        (correctable, requiresLensWarp, nefWarpChecked) = (other.correctable, other.requiresLensWarp, other.nefWarpChecked)
        (noiseReduced, recipe, written) = (other.noiseReduced, other.recipe, other.written)
    }

    /// The same photo in the file that Update has written for it. Its edits stay.
    package func updated(from file: Photo) -> Photo {
        var photo = self
        let size = uprightSize
        photo.takeDetails(from: file)
        (photo.url, photo.digest, photo.dngDigest) = (file.url, file.digest, file.dngDigest)
        (photo.exifOrientation, photo.orientationRead) = (file.exifOrientation, file.orientationRead)
        photo.edits = edits.fitted(from: size, to: photo.uprightSize)
        photo.snapshots = snapshots?.map { snapshot in
            var next = snapshot
            next.edits = snapshot.edits.fitted(from: size, to: photo.uprightSize)
            return next
        }
        return photo
    }

    // Undo can bring back a photo from before Update wrote its file again.
    private func caughtUp(with now: Photo) -> Photo { now.recipe != nil && !now.sameOriginal(as: self) ? updated(from: now) : self }

    package func matches(_ query: String) -> Bool {
        PhotoModel.matches(self, filter: SavedFilter(name: "", search: query))
    }
}

// A scan only proposes candidates. Identical copies remain distinct choices.
package struct RelinkIndex {
    private var byDigest: [String: [URL]] = [:]

    package init(files: [URL]) throws {
        var seen = Set<URL>()
        for file in files {
            try Task.checkCancellation()
            let url = file.standardizedFileURL.resolvingSymlinksInPath()
            guard url.isFileURL, seen.insert(url).inserted,
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            byDigest[try Imaging.digest(url), default: []].append(url)
        }
    }

    package func matches(for photo: Photo) -> [URL] {
        (byDigest[photo.digest] ?? []).filter { $0.pathExtension.uppercased() == photo.format }
    }
}

// One portable JSON record per original or virtual version.
// Zig/project.zig owns the connection, schema and transactions.
package final class Project {
    private let db: OpaquePointer
    private let location: WriteLocation
    @MainActor package private(set) lazy var saves = Saves(self)

    func saveBatch(_ changes: ArraySlice<Saves.Change>, token: String, retry: Bool) throws {
        guard let first = changes.first else { return }
        var name = first.name
        do {
            guard let openedIdentity, (try? FileStamp(file))?.identity == openedIdentity else {
                throw Failure("The project was moved or disconnected.")
            }
            let result = sg_project_begin_batch(db, retry ? token : nil)
            guard result >= 0 else { throw failure() }
            defer { sg_project_cancel_batch(db) }
            guard (try? FileStamp(file))?.identity == openedIdentity, atOriginalPath else {
                throw Failure("The project was moved or disconnected.")
            }
            if result == 1 { return }
            for change in changes {
                name = change.name
                try change.write(self)
            }
            try check(sg_project_saved(db, token))
        } catch {
            throw Failure("Couldn’t save \(name). " + error.localizedDescription)
        }
    }

    private var closeInBackground = false
    package var atOriginalPath: Bool { sg_project_at_path(db) }
    package let previews: URL

    package let file: URL
    private(set) var openedIdentity: FileStamp.Identity?
    private let rendering: Int

    // A restored backup can have the same path and photos but is a different file.
    package var positionKey: String? { positionKey(for: rendering) }

    package func positionKey(for version: Int) -> String? {
        guard let identity = openedIdentity, let volume = location.uuid else { return nil }
        return "position.\(volume).\(identity.inode).\(version)"
    }

    private var schemaBackup: URL?
    // A project can lose or gain photos while the notice is pending.
    // Only the open workspace uses positions and camera counts.
    package struct UpdateNotice: Codable {
        // Locate Original preserves the row, even for identical files. A later
        // connection can reuse a deleted row, so check its contents or copy UUID too.
        struct Member: Codable, Hashable {
            let row: Int64
            let source: String
        }
        let previous: Int
        let affected, rawReview: Set<Member>
        let backup: URL
    }

    fileprivate typealias UpdatePhoto = (id: UpdateNotice.Member, photo: Photo)

    package struct Upgrade {
        package let previous: Int
        package private(set) var slots = Set<Int>()
        package private(set) var rawReview = Set<Int>()
        package private(set) var changedRAW = [String: Int]()
        package private(set) var uncertainRAW = [String: Int]()
        package let backup: URL
        package var count: Int { slots.count }

        package let backupLabel: String

        fileprivate init(_ notice: UpdateNotice, photos: [UpdatePhoto]) {
            previous = notice.previous
            backup = notice.backup
            let date = try? backup.resourceValues(forKeys: [.creationDateKey]).creationDate
            backupLabel = "Backup before update" + (date.map { " · " + $0.formatted(date: .long, time: .shortened) } ?? "")
            for (slot, (id, photo)) in photos.enumerated() {
                if notice.rawReview.contains(id) {
                    rawReview.insert(slot)
                    let camera = photo.displayCamera
                    uncertainRAW[camera.isEmpty ? "Unknown camera" : camera, default: 0] += 1
                }
                if notice.affected.contains(id) {
                    slots.insert(slot)
                    if photo.isRaw, !rawReview.contains(slot) {
                        changedRAW[photo.displayCamera, default: 0] += 1
                    }
                }
            }
        }
    }
    package private(set) var upgrade: Upgrade?

    package func dismissUpgrade() throws {
        // The notice read at open cannot tell us whether a batch committed.
        // Deleting it again after a rollback is safe.
        try check(sg_project_dismiss_update(db))
    }

    /// A disposable project shared by checks and local tools.
    package static func fixture(at root: URL) throws -> Project {
        let file = root.appending(path: "Shoot.flowstate")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try open(file, cache: root, create: !FileManager.default.fileExists(atPath: file.path))
    }

    // Tests stand in for the build with the next renderer through rendering.
    package static func open(_ file: URL, cache: URL, create: Bool = false, rendering: Int = Rendering.current) throws -> Project {
        guard file.isFileURL, file.pathExtension.lowercased() == "flowstate" else {
            throw Failure("Choose a .flowstate project file.")
        }
        if create {
            // Publish a complete, closed database. Never open an existing destination as a new project.
            let temporary = file.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            _ = try Project(file: temporary, cache: cache, create: true, rendering: rendering)
            try Task.checkCancellation()
            try publishProject(temporary, to: file)
        }
        return try Project(file: file, cache: cache, create: false, rendering: rendering)
    }

    private init(file: URL, cache: URL, create: Bool, rendering: Int) throws {
        self.file = file
        self.rendering = rendering
        // Projects share these previews. PreviewKey names each file.
        previews = cache.appending(path: "Previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        location = WriteLocation(file.deletingLastPathComponent())
        var handle: OpaquePointer?
        guard sg_project_open(file.path, create, Int64(rendering), &handle) == 0, let handle else {
            // A failed open still hands over its message and must be closed. deinit does not run here.
            defer { sg_project_close(handle) }
            throw location.projectFailure(handle)
        }
        db = handle
        let pending = sg_project_pending(db)
        let updatingPhotos = pending ? try verifyBackupRecords() : false
        // The provisional schema makes old rows readable for validation.
        // Drop the write lock for the backup, then reject intervening edits.
        if pending { sg_project_rollback(db) }
        guard let identity = try FileStamp(file)?.identity, atOriginalPath else {
            throw Failure("The project moved while opening.")
        }
        openedIdentity = identity
        if pending {
            schemaBackup = try backupBeforeUpdate(to: rendering)
            try check(sg_project_resume_schema(db))
            // Keep the schema in the same transaction as loadUpdated's photo writes.
            if !updatingPhotos { try check(sg_project_commit(db)) }
        }
    }

    /// For reading a file that isn't open.
    private init(reading file: URL, cache: URL) throws {
        guard !Self.needsRecovery(file) else { throw Failure("Close this project in flowstate before reading it. If it was interrupted, reopen it in flowstate first.") }
        self.file = file
        rendering = Rendering.current
        previews = cache.appending(path: "Previews")
        location = WriteLocation(file.deletingLastPathComponent())
        var handle: OpaquePointer?
        let status = sg_project_read(file.path, Int64(rendering), &handle)
        guard status == 0, let handle else {
            defer { sg_project_close(handle) }
            if status == -2 { throw Failure("This project needs a newer version of flowstate.") }
            throw location.projectFailure(handle)
        }
        db = handle
    }

    /// The photos of a project that isn't open, as an earlier version may have left them.
    /// Nothing changes on its drive.
    package static func read(_ file: URL, cache: URL) throws -> [Photo] {
        var photos = [Photo]()
        try Project(reading: file, cache: cache).readPhotos { photo, _, _ in
            try Task.checkCancellation()
            photos.append(photo)
        }
        return photos
    }

    package static func isNewer(_ file: URL) -> Bool {
        guard !needsRecovery(file) else { return false }
        var handle: OpaquePointer?
        defer { sg_project_close(handle) }
        return sg_project_read(file.path, Int64(Rendering.current), &handle) == -2
    }

    static func needsRecovery(_ file: URL) -> Bool {
        ["-journal", "-wal", "-shm"].contains { suffix in
            var info = stat()
            return lstat(file.path + suffix, &info) == 0
        }
    }

    deinit {
        // A project can live on a removable drive. Transfer sole ownership
        // of its final close so a stalled filesystem cannot hold the window.
        if closeInBackground && Thread.isMainThread {
            nonisolated(unsafe) let handle = db
            DispatchQueue.global(qos: .utility).async { sg_project_close(handle) }
        } else { sg_project_close(db) }
    }

    private func failure() -> Failure { location.projectFailure(db) }

    /// Nothing can save while another project takes over, and never again once it has.
    package func hold(_ held: Bool) throws { try check(sg_project_hold(db, held)) }

    package func revision() throws -> Int64 {
        let current = sg_project_revision(db)
        guard current >= 0 else { throw failure() }
        return current
    }

    private func check(_ status: Int32) throws {
        guard status == 0 else { throw failure() }
    }

    private func next(_ rows: OpaquePointer) throws -> Data? {
        var record: UnsafePointer<CChar>?
        var length = 0
        let status = sg_project_next(db, rows, &record, &length)
        if status == 0 { return nil }
        guard status == 1, let record else { throw failure() }
        return Data(bytes: record, count: length)
    }

    package func load() throws -> [Photo] {
        var photos = [Photo]()
        try readPhotos { photo, _, _ in photos.append(photo) }
        return photos
    }

    // Keep the unmapped treatment in the snapshot. Two of the old profiles
    // now decode to Monochrome but used different white balance controls.
    package func loadUpdated() throws -> [Photo] {
        defer {
            schemaBackup = nil
            if sg_project_pending(db) { sg_project_rollback(db) }
        }
        upgrade = nil
        var photos = [UpdatePhoto](), changes = [Photo]()
        var previous = 1
        var affected = Set<UpdateNotice.Member>(), rawReview = Set<UpdateNotice.Member>()
        var formerPairs = Set<PathKey>()
        try readPhotos { original, record, row in
            var photo = original
            let id = UpdateNotice.Member(row: row, source: photo.virtualCopy ?? photo.digest)
            if photo.renderingVersion < rendering {
                previous = max(previous, photo.renderingVersion)
                var profile: String?
                if photo.renderingVersion < 3 && rendering >= 3 {
                    if photo.isRaw {
                        let model = photo.camera.trimmingCharacters(in: .whitespacesAndNewlines)
                        if photo.format != "DNG" && !sg_camera_tuned(model, photo.format) {
                            rawReview.insert(id)
                        }
                    }
                    let fields = try JSONSerialization.jsonObject(with: record) as? [String: Any]
                    let edits = fields?["edits"] as? [String: Any]
                    // A zero amount once let users turn off the decoder's default.
                    // Keep this evidence in the upgrade review, never in new edits.
                    if photo.isRaw, let detail = edits?["finishing"] as? [String: Any],
                       ["disableRawSharpening", "disableRawLuminanceNoiseReduction", "disableRawColorNoiseReduction"]
                        .contains(where: { detail[$0] as? Bool == true }), photo.virtualCopy == nil {
                        formerPairs.insert(ImportedPhotos.family(photo.url))
                    }
                    profile = (edits?["basic"] as? [String: Any])?["profile"] as? String ?? "Standard"
                }
                if try Rendering.changes(photo, profile: profile, record: record, to: rendering) {
                    affected.insert(id)
                }
                photo.updateRendering(to: rendering, previousProfile: profile)
                changes.append(photo)
            }
            photos.append((id, photo))
        }
        if !changes.isEmpty {
            if !formerPairs.isEmpty {
                for (id, item) in photos where item.virtualCopy == nil && item.isJPEG &&
                    formerPairs.contains(ImportedPhotos.family(item.url)) {
                    affected.insert(id)
                }
            }
            let backup = try schemaBackup ?? backupBeforeUpdate(to: rendering)
            let notice = UpdateNotice(previous: previous, affected: affected, rawReview: rawReview, backup: backup)
            try save(changes, notice: notice)
            upgrade = Upgrade(notice, photos: photos)
        } else {
            guard let rows = sg_project_update_notice(db) else { throw failure() }
            defer { sg_project_rows_close(rows) }
            if let data = try next(rows), let notice = try? JSONDecoder().decode(UpdateNotice.self, from: data) {
                upgrade = Upgrade(notice, photos: photos)
            }
        }
        closeInBackground = true
        return photos.map(\.photo)
    }

    private typealias PhotoRow = (Photo, Data, Int64)

    private func readPhotos(_ visit: (Photo, Data, Int64) throws -> Void) throws {
        guard let rows = sg_project_query_photos(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        typealias Page = Result<[PhotoRow], Error>
        let queue = DispatchQueue.global(qos: .userInitiated)
        var pending = [(DispatchWorkItem, OSAllocatedUnfairLock<Page?>)]()
        var done = false
        // Only this thread steps SQLite. Overlap the next read with decoding,
        // waiting only for the oldest page to preserve row and error order.
        while !done || !pending.isEmpty {
            if !done && pending.count < 4 {
                var count = 0
                guard let page = sg_project_page(db, rows, &count, &done) else { throw failure() }
                let bytes = Data(bytesNoCopy: page, count: count, deallocator: .custom { sg_bytes_free($0.assumingMemoryBound(to: UInt8.self), $1) })
                let result = OSAllocatedUnfairLock<Page?>(initialState: nil)
                let decode = DispatchWorkItem {
                    let value = Result { try Self.decodePage(bytes) }
                    result.withLock { $0 = value }
                }
                pending.append((decode, result))
                queue.async(execute: decode)
            } else {
                let (decode, result) = pending.removeFirst()
                decode.wait()
                for (original, record, row) in try result.withLock({ $0! }).get() {
                    var photo = original
                    restoreMasks(in: &photo)
                    try visit(photo, record, row)
                }
            }
        }
    }

    // Photo and export records store brush references in JSON.
    // Resolve their nodes from this project before displaying or saving.
    package func restoreMasks(in photo: inout Photo) {
        restoreMasks(in: &photo.edits)
        if let count = photo.snapshots?.count {
            for index in 0..<count { restoreMasks(in: &photo.snapshots![index].edits) }
        }
        photo.rendering?.earlier?.edits.masks?.readBrushes(db)
    }

    package func restoreMasks(in edits: inout Edits) {
        if edits.masks?.book == nil { edits.masks?.readBrushes(db) }
    }

    private static func decodePage(_ page: Data) throws -> [PhotoRow] {
        let decoder = JSONDecoder()
        var photos = [PhotoRow]()
        photos.reserveCapacity(256)
        var offset = 0
        while offset < page.count {
            let row = page.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int64.self) }
            offset += MemoryLayout<Int64>.size
            let end = page[offset...].firstIndex(of: 0)!
            let key = page[offset..<end]
            offset = end + 1
            let stop = page[offset...].firstIndex(of: 0)!
            let photo = try decoder.decode(Photo.self, from: page[offset..<stop])
            guard photo.url.isFileURL, key.elementsEqual(photo.projectKey.utf8) else {
                throw Failure("A photo does not match its project entry.")
            }
            photos.append((photo, page[offset..<stop], row))
            offset = stop + 1
        }
        return photos
    }

    @discardableResult
    func verifyBackupRecords() throws -> Bool {
        var updatingPhotos = false
        try readPhotos { photo, _, _ in
            try Task.checkCancellation()
            if photo.renderingVersion < rendering { updatingPhotos = true }
            for case let mask? in [photo.edits.masks, photo.rendering?.earlier?.edits.masks] + (photo.snapshots ?? []).map({ $0.edits.masks }) {
                if let reason = mask.brushFailure ?? mask.maskWarning { throw Failure(reason) }
            }
        }
        _ = try savedFilters()
        _ = try trackedFolders()
        return updatingPhotos
    }

    package struct Snapshot: Codable {
        package let version: Int
        package let photos: [Photo]
        package let filters: [SavedFilter]
    }

    // An explicit, private export including source paths and Develop settings.
    package static func exportMetadata(_ photos: [Photo], filters: [SavedFilter], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Snapshot(version: 1, photos: photos, filters: filters))
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
        try Task.checkCancellation()
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    package struct Removal {
        fileprivate let rows: [String]
        fileprivate let classic: Bool
    }

    /// With `forgetting`, a tracked folder may offer the photos again.
    package func remove(_ photos: [Photo], undoClassic: Bool = false, restoringEdits: [Photo] = [], forgetting: Bool = false) throws -> Removal {
        // A whole library can exceed SQLite's limit for a single JSON value.
        // Keep Undo in pages, all under one transaction.
        try check(sg_project_begin_removal(db))
        defer { sg_project_rollback(db) }
        var pages = [String]()
        let size = undoClassic ? 1024 : max(photos.count, 1)
        for start in stride(from: 0, to: photos.count, by: size) {
            let page = photos[start...].prefix(size)
            let keys = try JSONEncoder().encode(page.map(\.projectKey))
            var length = 0
            guard let rows = sg_project_remove(db, String(decoding: keys, as: UTF8.self), page.count, &length, undoClassic) else { throw failure() }
            defer { sg_bytes_free(rows, length) }
            pages.append(String(decoding: UnsafeBufferPointer(start: rows, count: length), as: UTF8.self))
        }
        for photo in restoringEdits { try writeClassicEdits(photo, undo: true) }
        if !undoClassic && !forgetting { try setRemoved(Self.contents(photos), true) }
        try check(sg_project_commit(db))
        return Removal(rows: pages, classic: undoClassic)
    }

    package func restore(_ removal: Removal, as photos: [Photo], reapplyingEdits: [Photo] = []) throws {
        let targets = removal.classic ? Data() : try JSONEncoder().encode(photos.map { [$0.projectKey, $0.url.absoluteString, $0.digest, $0.dngDigest] })
        try check(sg_project_begin_removal(db))
        defer { sg_project_rollback(db) }
        for page in removal.rows {
            try check(sg_project_restore(db, page, String(decoding: targets, as: UTF8.self), removal.classic))
        }
        for photo in reapplyingEdits { try writeClassicEdits(photo, undo: false) }
        try setRemoved(Self.contents(photos), false)
        try check(sg_project_commit(db))
    }

    private static func contents(_ photos: [Photo]) -> [String] { photos.filter { $0.virtualCopy == nil && !$0.needsDetails }.map(\.digest) }

    private func setRemoved(_ digests: [String], _ removed: Bool) throws {
        try check(sg_project_set_removed(db, String(decoding: JSONEncoder().encode(digests), as: UTF8.self), removed))
    }

    /// The contents of originals that were removed from this project.
    package func removedOriginals() throws -> Set<String> {
        guard let rows = sg_project_removed(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        guard let data = try next(rows) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: data)
    }

    private var importOrder = [Photo.ID: Int64]()

    package func reserveOrder(_ listed: [Photo]) throws {
        guard !listed.isEmpty else { return }
        let first = sg_project_reserve(db, Int64(listed.count))
        guard first > 0 else { throw failure() }
        for (i, photo) in listed.enumerated() { importOrder[photo.id] = first + Int64(i) }
    }

    package func finishAdding() { importOrder.removeAll() }

    /// `unread` when only the camera's picture has been read so far, not the RAW's own pixels.
    package func admit(_ photo: Photo, unread: Bool = false) throws {
        try save([photo], admission: "", unread: unread ? photo.digest : nil)
    }

    /// The contents of copied RAWs whose own pixels nobody has read yet, with an empty reason, or that can’t be read.
    package func unreadOriginals() throws -> [String: String] {
        guard let rows = sg_project_unread(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        guard let data = try next(rows) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    package func pixelsRead(_ digest: String, failure reason: String?) throws { try check(sg_project_pixels_read(db, digest, reason)) }

    package func saveMarks(_ marks: [Photo.Mark], in photos: [Photo]) throws {
        precondition(marks.count == photos.count)
        try check(sg_project_begin_marks(db))
        defer { sg_project_rollback(db) }
        for (photo, mark) in zip(photos, marks) {
            let key = try photo.checkedKey()
            try check(sg_project_put_mark(db, key, Int64(mark.rating), mark.flag.rawValue))
        }
        try check(sg_project_commit(db))
    }

    package func save(_ photos: [Photo], admission pending: String? = nil, notice: UpdateNotice? = nil, unread: String? = nil) throws {
        let encoder = JSONEncoder()
        var data = [UInt8]()
        var books = [OpaquePointer?]()
        for photo in photos {
            // The node table is append-only. Undo, History, copies and exports can
            // still use a chain after its last visible brush has been reset.
            var records = [photo.edits.masks, photo.rendering?.earlier?.edits.masks]
            if let snapshots = photo.snapshots { records += snapshots.map { $0.edits.masks } }
            for case let masks? in records {
                if let reason = masks.brushFailure { throw Failure(reason) }
                if let book = masks.book {
                    guard photo.renderingVersion >= sg_brush_version() else { throw Failure("Update this project before painting.") }
                    books.append(book.handle)
                } else if let set = try? MaskSet(masks) {
                    _ = try set.saved(nil)
                }
            }
            let key = try photo.checkedKey()
            data.append(contentsOf: key.utf8)
            data.append(0)
            // An unedited provisional row lives only in the grid. Undo
            // withdraws its earlier edit without losing the in-flight read.
            if !photo.needsDetails || photo.hasPendingEdits {
                data.append(contentsOf: try encoder.encode(photo))
            }
            data.append(0)
        }
        let defaults = Array(try encoder.encode(Edits.neutralGroups))
        let order = importOrder.isEmpty ? [] : photos.map { importOrder[$0.id] ?? 0 }
        let edited = photos.compactMap { $0.classicID != nil && $0.hasSavedSettings ? $0.classicID : nil }
        let ids = edited.isEmpty ? nil : String(decoding: try encoder.encode(edited), as: UTF8.self)
        let message = try notice.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        try order.withUnsafeBufferPointer { rows in
            try withExtendedLifetime(photos) {
                try check(sg_project_save(db, data, data.count, defaults, defaults.count, pending,
                                          rows.isEmpty ? nil : rows.baseAddress, books, books.count, ids, message, unread))
            }
        }
    }

    @discardableResult
    nonisolated(nonsending) package func relink(_ photo: Photo, to file: URL) async throws -> [Photo] {
        try await commitRelinks(VerifiedMove.verify([(photo, file)])).families[photo.url]!
    }

    @MainActor package func relinkInWorkspace(_ matches: [FolderMatch]) async throws -> [URL: [Photo]] {
        let requests = try matches.map { match -> (Photo, URL) in
            guard match.canReconnect, let destination = match.candidates.first else {
                throw Failure("Select only unique matches.")
            }
            return (match.photo, destination)
        }
        return try await reconnect(requests).families
    }

    @MainActor package func relinkInWorkspace(_ photo: Photo, to file: URL) async throws -> [Photo] {
        try await reconnect([(photo, file)], requireDirect: false).families[photo.url]!
    }

    package typealias RelinkResult = (families: [URL: [Photo]], folders: [URL])

    @MainActor package func relocateFolder(_ review: FolderRelocation, selected: [FolderMatch]) async throws -> RelinkResult {
        try await reconnect(review.requests(for: selected), relocation: review)
    }

    // Only the workspace actor uses the live connection. Edits saved while
    // the file reads are in progress are included in the transaction below.
    @MainActor private func reconnect(_ requests: [(Photo, URL)], relocation: FolderRelocation? = nil,
                                      requireDirect: Bool = true) async throws -> RelinkResult {
        let moves = try await Self.verify(requests, relocation: relocation, requireDirect: requireDirect)
        // An edit may save during the final stats. In that case collect the
        // latest families and recheck, without keeping a transaction open.
        while true {
            try Task.checkCancellation()
            try await saves.drain()
            let revision = sg_project_changes(db)
            let records = try relinkRecords(moves, relocation: relocation)
            try await Self.checkFiles(moves, relocation: relocation)
            try Task.checkCancellation()
            try await saves.drain()
            guard revision == sg_project_changes(db) else { continue }
            // A gesture can start during verification. Finish it under the old
            // keys, then read the saved families again if it submitted an edit.
            var moving = Set<Photo.ID>()
            for move in moves where move.photo.url != move.destination {
                if let family = records.families[move.photo.url] { moving.formUnion(family.map(\.id)) }
            }
            if !moving.isEmpty { try saves.beforeRelink?(moving) }
            if saves.hasPendingChanges { continue }
            return try writeRelinks(moves, records: records, relocation: relocation)
        }
    }

    @concurrent private static func verify(_ requests: [(Photo, URL)], relocation: FolderRelocation?,
                                            requireDirect: Bool) async throws -> [VerifiedMove] {
        try relocation?.checkDestination()
        if relocation?.matches.isEmpty == true { return [] }
        return try await VerifiedMove.verify(requests, requireDirect: requireDirect)
    }

    @concurrent private static func checkFiles(_ moves: [VerifiedMove], relocation: FolderRelocation?) async throws {
        try relocation?.checkDestination()
        for move in moves { try await move.checkUnchanged() }
    }

    nonisolated(nonsending) package func commitRelinks(_ moves: [VerifiedMove]) async throws -> RelinkResult {
        let records = try relinkRecords(moves, relocation: nil)
        for move in moves { try await move.checkUnchanged() }
        return try writeRelinks(moves, records: records, relocation: nil)
    }

    /// Update has written a double exposure again, as another file. The photo and its virtual copies go there in one
    /// save, with everything that it says. A tracked folder must not offer the file that they leave.
    @MainActor package func move(_ family: [Photo], to moved: [Photo]) throws {
        precondition(!saves.running && !saves.hasPendingChanges)
        try saveBatch([.init(name: moved[0].name) { project in
            try project.check(sg_project_begin_relink(project.db))
            defer { sg_project_rollback(project.db) }
            for (old, new) in zip(family, moved) {
                try project.check(sg_project_relink_photo(project.db, old.projectKey, new.projectKey, new.url.absoluteString, ""))
            }
            try project.check(sg_project_commit(project.db))
            try project.save(moved)
            try project.hide(family[0].digest)
            try project.hide(moved[0].digest, false)
        }], token: UUID().uuidString, retry: false)
    }

    /// Keeps tracked folders from offering these contents as a new photo.
    package func hide(_ digest: String, _ hidden: Bool = true) throws {
        try check(sg_project_begin_removal(db))
        defer { sg_project_rollback(db) }
        try setRemoved([digest], hidden)
        try check(sg_project_commit(db))
    }

    private func relinkRecords(_ moves: [VerifiedMove], relocation: FolderRelocation?) throws -> RelinkResult {
        let sources = Set(moves.map { $0.photo.url })
        // An explicitly confirmed, unfinished original can be back at its own path.
        let destinations = Set(moves.filter { $0.destination != $0.photo.url }.map(\.destination))
        var families = [URL: [Photo]]()
        var linked = Set<URL>()
        let root = relocation?.source.path
        // Check the whole batch against the original state. In particular a
        // destination cannot be a path that another move would vacate.
        try readPhotos { photo, _, _ in
            try Task.checkCancellation()
            if let root, sg_folder_contains(root, photo.url.path) { linked.insert(photo.url) }
            guard !destinations.contains(photo.url) else {
                throw Failure("A destination is already in this project.")
            }
            if sources.contains(photo.url) {
                families[photo.url, default: []].append(photo)
            }
        }
        var folders = [URL]()
        if let relocation {
            guard linked == Set(relocation.matches.map({ $0.photo.url })) else {
                throw Failure("The photos in this folder changed. Search again.")
            }
            folders = try relocation.updatedFolders(trackedFolders())
            try validateFolders(folders)
        }
        return (families, folders)
    }

    private func writeRelinks(_ moves: [VerifiedMove], records: RelinkResult, relocation: FolderRelocation?) throws -> RelinkResult {
        var families = records.families
        let folders = records.folders
        try check(sg_project_begin_relink(db))
        defer { sg_project_rollback(db) }
        var revised = [[String]]()
        for move in moves {
            let original = move.photo
            guard var family = families[original.url],
                  family.contains(where: { $0.id == original.id }),
                  family.allSatisfy({ $0.digest == original.digest }) else {
                throw Failure("An original changed. Search again.")
            }
            for i in family.indices {
                try Task.checkCancellation()
                let oldID = family[i].projectKey
                family[i].url = move.destination
                if family[i].needsOrientation { family[i].takeOrientation(from: original) }
                var completed = ""
                if let details = move.details {
                    family[i] = details.restoringChanges(from: family[i])
                    completed = String(decoding: try JSONEncoder().encode(family[i]), as: UTF8.self)
                } else if let digest = move.revisedDigest {
                    // Accept the verified DNG rewrite with the move. Keep the
                    // imported time and every edit, including concurrent ones.
                    family[i].digest = digest
                    let fields = ["url": move.destination.absoluteString, "digest": digest]
                    completed = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
                }
                try check(sg_project_relink_photo(db, oldID, family[i].projectKey, move.destination.absoluteString, completed))
            }
            if family[0].digest != original.digest { revised.append([original.digest, family[0].digest]) }
            families[original.url] = family
        }
        try moveUnread(revised)
        if relocation != nil {
            let json = String(decoding: try JSONEncoder().encode(folders), as: UTF8.self)
            try check(sg_project_relink_folders(db, json))
        }
        try Task.checkCancellation()
        try check(sg_project_commit(db))
        return (families, folders)
    }

    package func savedFilters() throws -> [SavedFilter] {
        guard let rows = sg_project_query_filters(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        guard let data = try next(rows) else { return [] }
        return try JSONDecoder().decode([SavedFilter].self, from: data)
    }

    package func saveFilters(_ filters: [SavedFilter]) throws {
        let json = String(decoding: try JSONEncoder().encode(filters), as: UTF8.self)
        try check(sg_project_begin_filters(db))
        defer { sg_project_rollback(db) }
        try check(sg_project_put_filters(db, json))
        try check(sg_project_commit(db))
    }

    package func importDestinations() throws -> [String: CardImport.Destination] {
        guard let rows = sg_project_import_destinations(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        guard let data = try next(rows) else { return [:] }
        return try JSONDecoder().decode([String: CardImport.Destination].self, from: data)
    }

    package func remember(_ destination: CardImport.Destination, for credit: String) throws {
        let record = String(decoding: try JSONEncoder().encode(destination), as: UTF8.self)
        try check(sg_project_save_destination(db, credit.projectText, record))
    }

    package func trackedFolders() throws -> [URL] {
        guard let rows = sg_project_query_tracked_folders(db) else { throw failure() }
        defer { sg_project_rows_close(rows) }
        guard let data = try next(rows) else { return [] }
        let folders = try JSONDecoder().decode([URL].self, from: data)
        try validateFolders(folders)
        return folders
    }

    package func saveTrackedFolders(_ folders: [URL]) throws {
        try validateFolders(folders)
        let json = String(decoding: try JSONEncoder().encode(folders), as: UTF8.self)
        try check(sg_project_save_tracked_folders(db, json))
    }

    // A volume can be offline while the project is opened or restored.
    private func validateFolders(_ folders: [URL]) throws {
        for folder in folders {
            guard folder.isFileURL, (folder.host ?? "").isEmpty,
                  folder.path.hasPrefix("/"), !folder.path.utf8.contains(0),
                  folder.query == nil, folder.fragment == nil else {
                throw Failure("Tracked folders must be local file URLs.")
            }
        }
    }
}

// A fingerprint can match several exports, including identical copies.
// Keep the identity and edit at delivery, even if the original later moves.
package struct ExportRecord: Decodable, Sendable {
    package struct Source: Codable, Sendable {
        package let url: URL
        package let virtualCopy: String?
        package let digest: String
        package let filename: String
        package let bytes: Int
        let picture: Data?
    }
    let owner: String
    let ownerDigest: String?
    package let photo: Source
    package internal(set) var edits: Edits
    package let settings: ExportOptions
    package let rendering: Int
    package let finished: Int64
}

extension Project {
    @MainActor package final class Journal {
        let project: Project
        package private(set) var pending = Set<String>()
        private var closed = false
        package init(_ project: Project) { self.project = project }

        func started(_ name: String) { pending.insert(name) }
        func finished(_ name: String) { pending.remove(name) }
        package func close() { closed = true }

        private var originals: OriginalFiles?
        private var revision: Int64 = -1

        private var keys: Data?

        func beginExport(_ planned: OriginalFiles?) {
            originals = planned
            keys = nil
            revision = -1
        }

        @concurrent private static func inspect(_ keys: Data, using originals: OriginalFiles, replacing: Bool) async throws -> OriginalFiles {
            try await originals.checking(keys.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }, replacing: replacing)
        }

        func isOriginal(_ url: URL, replacing: FileStamp.Identity? = nil) async throws -> Bool {
            let folder = url.deletingLastPathComponent()
            while true {
                guard !closed else { throw CancellationError() }
                let current = try await project.saves.perform { try $0.revision() }
                guard !closed else { throw CancellationError() }
                let cached = originals?.folder == folder
                if cached, revision == current, let originals {
                    let name = url.lastPathComponent, key = OriginalFiles.fold(name)
                    if replacing == nil, originals.deferred[key] == nil { return originals.names.contains(key) }
                    let checked = if let replacing { try await originals.refreshed(protecting: replacing) }
                    else { try await originals.reserving([name]) }
                    guard !closed else { throw CancellationError() }
                    guard try await project.saves.perform({ try $0.revision() }) == current else { continue }
                    self.originals = checked
                    return checked.names.contains(key)
                }
                let snapshot = try await project.saves.perform { db in
                    guard let rows = sg_project_query_originals(db.db) else { throw db.failure() }
                    defer { sg_project_rows_close(rows) }
                    guard let bytes = try db.next(rows) else { throw db.failure() }
                    return bytes
                }
                // Ratings and edits leave the paths unchanged. Only regroup
                // originals when project keys change.
                if !cached || snapshot != keys {
                    let base = originals.flatMap { $0.folder == folder ? $0 : nil } ?? OriginalFiles(in: folder)
                    originals = try await Self.inspect(snapshot, using: base, replacing: replacing != nil)
                    keys = snapshot
                }
                revision = current
            }
        }

        func hasExported(_ digest: String) async -> Bool {
            (try? await project.saves.perform { try !$0.records(digest: digest).isEmpty }) == true
        }

        func record(_ source: Photo, options: ExportOptions, digest: Data,
                    filename: String, bytes: Int, picture: Data?) async throws {
            // A published file still needs its receipt if the edits queue filled.
            while project.saves.paused { try await project.saves.drain() }
            guard !closed else { throw CancellationError() }
            try project.saves.submit("the record for " + filename) { project in
                try project.recordExport(source, options: options, digest: digest, filename: filename, bytes: bytes, picture: picture)
            }
            try await project.saves.drain()
        }
    }

    private func recordExport(_ source: Photo, options: ExportOptions, digest: Data,
                              filename: String, bytes: Int, picture: Data?) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let photo = ExportRecord.Source(url: source.url, virtualCopy: source.virtualCopy, digest: source.digest,
                                        filename: filename, bytes: bytes, picture: picture)
        defer { withExtendedLifetime(source.edits.masks?.book) {} }
        try digest.withUnsafeBytes { raw in
            try check(sg_project_record_export(db, source.projectKey, json(photo), json(source.edits), json(options),
                                                         Int64(Rendering.current), raw.bindMemory(to: UInt8.self).baseAddress, source.edits.masks?.book?.handle))
        }
    }

    func records(digest: String? = nil, picture: Picture? = nil) throws -> [ExportRecord] {
        let cells = picture?.cells ?? []
        let cursor = cells.withUnsafeBufferPointer { sg_project_exports(db, digest, $0.baseAddress) }
        guard let rows = cursor else { throw failure() }
        defer { sg_project_rows_close(rows) }
        var results = [ExportRecord]()
        while let bytes = try next(rows) {
            var record = try JSONDecoder().decode(ExportRecord.self, from: bytes)
            restoreMasks(in: &record.edits)
            results.append(record)
        }
        return results
    }
}

extension Project {
    fileprivate func acceptOrientation(_ update: OriginalAudit.Orientation, for family: [Photo]) throws {
        let keys = try JSONEncoder().encode(family.map(\.projectKey))
        try check(sg_project_orientation(db, String(decoding: keys, as: UTF8.self), update.digest, String(update.value)))
    }
}

extension Project.Saves {
    package func orientation(_ update: OriginalAudit.Orientation, for family: [Photo]) throws -> [Photo] {
        try submit(update.url.lastPathComponent) { try $0.acceptOrientation(update, for: family) }
        return family.map { photo in
            var result = photo
            result.exifOrientation = update.value
            result.orientationRead = nil
            return result
        }
    }
    // The audit may have finished while the writer was busy. Recheck the
    // file before accepting its digest, then treat a disconnect like any
    // other original going offline after an edit.
    @concurrent package static func verifiedDNG(_ updates: [URL: OriginalAudit.Update]) async -> [URL: OriginalAudit.Update] {
        updates.filter { _, update in
            guard let stamp = update.stamp else { return true }
            // Leave missing or changed files for the next folder check.
            return (try? FileStamp.original(at: update.url)) == stamp
        }
    }

    package func dng(_ updates: [URL: OriginalAudit.Update], for family: [Photo]) throws -> [Photo] {
        guard let first = family.first else { return [] }
        let changes = try Project.updated(updates, family)
        try submit(first.name) { try $0.writeDNG(updates, family) }
        return changes
    }
}

extension Project {
    fileprivate static func checkFiles(_ updates: [URL: OriginalAudit.Update]) throws {
        for update in updates.values {
            if let stamp = update.stamp, try FileStamp.original(at: update.url) != stamp { throw Failure.changedOriginal }
        }
    }

    fileprivate static func updated(_ updates: [URL: OriginalAudit.Update], _ family: [Photo]) throws -> [Photo] {
        try family.map { photo in
            guard let update = updates[photo.url], photo.digest == update.old, !photo.needsDetails,
                  update.new == update.old || photo.dngDigest == update.picture else { throw Failure.changedOriginal }
            var result = photo
            result.digest = update.new
            result.dngDigest = update.picture
            return result
        }
    }

    /// The old and the new contents of files with new metadata, before the commit.
    private func moveUnread(_ moved: [[String]]) throws {
        guard !moved.isEmpty else { return }
        try check(sg_project_move_unread(db, String(decoding: JSONEncoder().encode(moved), as: UTF8.self)))
    }

    package func acceptDNGUpdates(_ updates: [URL: OriginalAudit.Update], for family: [Photo]) throws -> [Photo] {
        let changes = try Self.updated(updates, family)
        try Self.checkFiles(updates)
        try writeDNG(updates, family)
        return changes
    }

    fileprivate func writeDNG(_ updates: [URL: OriginalAudit.Update], _ family: [Photo]) throws {
        try check(sg_project_begin_dng(db))
        defer { sg_project_rollback(db) }
        for photo in family {
            guard let update = updates[photo.url] else { throw Failure.changedOriginal }
            try check(sg_project_update_dng(db, photo.projectKey, update.old, update.new, update.picture))
        }
        try moveUnread(updates.values.filter { $0.old != $0.new }.map { [$0.old, $0.new] })
        try check(sg_project_commit(db))
        for update in updates.values where update.old != update.new {
            NSLog("DNG metadata %@ %@ -> %@", Date().description, update.old, update.new)
        }
    }

    @MainActor package func reviewClassic(_ file: URL, existing: [Photo]) async throws -> ClassicImport {
        try await saves.beginExclusive()
        defer { saves.endExclusive() }
        guard let rows = sg_project_classic_ids(db) else { throw failure() }
        struct Entry: Decodable {
            let id: String
            let edited: Int
        }
        let decoder = JSONDecoder()
        var known = [String: Bool]()
        do {
            defer { sg_project_rows_close(rows) }
            while let data = try next(rows) {
                let entry = try decoder.decode(Entry.self, from: data)
                known[entry.id] = entry.edited != 0
                if known.count % 2048 == 0 {
                    await Task.yield()
                    try Task.checkCancellation()
                }
            }
        }
        let reader = Task.detached(priority: .userInitiated) { [known] in
            try ClassicImport.read(file, known: known, existing: existing)
        }
        return try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
    }

    private func writeClassicEdits(_ photo: Photo, undo: Bool) throws {
        guard let source = photo.classicID else { throw Failure("Missing Lightroom photo identifier.") }
        let encoder = JSONEncoder()
        let edits = String(decoding: try encoder.encode(photo.edits), as: UTF8.self)
        let note = String(decoding: try encoder.encode(photo.classicNote), as: UTF8.self)
        try check(sg_project_classic_edits(db, photo.projectKey, source, edits, note, undo))
    }

    @MainActor package func importClassic(_ plan: ClassicImport, progress: (Int) -> Void) async throws {
        try Task.checkCancellation()
        try await saves.beginExclusive()
        defer { saves.endExclusive() }
        let count = Int64(plan.photos.count)
        guard plan.count > 0 else { return }
        try check(sg_project_begin_classic(db, count))
        defer { sg_project_rollback(db) }
        let encoder = JSONEncoder()
        for (index, photo) in plan.photos.enumerated() {
            guard let source = photo.classicID else { throw Failure("Missing Lightroom photo identifier.") }
            let data = try encoder.encode(photo)
            try check(sg_project_put_classic(db, photo.projectKey, String(decoding: data, as: UTF8.self), source, photo.classicNote?.applied == true))
            if index % 256 == 0 {
                progress(index + 1)
                await Task.yield()
                try Task.checkCancellation()
            }
        }
        for (index, photo) in plan.updates.enumerated() {
            try writeClassicEdits(photo, undo: false)
            if index % 256 == 0 {
                progress(plan.photos.count + index + 1)
                await Task.yield()
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        try check(sg_project_commit(db))
    }
}
