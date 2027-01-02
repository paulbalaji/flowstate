import Foundation
import CryptoKit
import CoreImage
import Metal
@testable import Flowstate
@testable import Grain
import GrainZig
import SwiftUI
import SQLite3
import os

extension Project {
    @MainActor func afterSaves() throws -> Project {
        try waitFor("Project saves") { !saves.running }
        if let error = saves.failure { throw Failure(error) }
        return self
    }

    @MainActor func savedPhotos() throws -> [Photo] { try afterSaves().load() }
}

// Keep the main actor running while background work publishes its result.
// Send each action once and fail if the expected state never arrives.
@MainActor func waitFor(_ failure: @autoclosure () -> String, _ ready: () throws -> Bool) throws {
    // A suspended process can miss an entire deadline between turns. Charge
    // at most one second per turn, as for the blocked replacement below.
    var remaining = Duration.seconds(30)
    var previous = ContinuousClock.now, turns = 0
    Watchdog.shared.moved()
    while try !ready() {
        Watchdog.shared.moved()
        turns += 1
        let now = ContinuousClock.now
        remaining -= min(previous.duration(to: now), .seconds(1))
        guard remaining > .zero else { throw Failure("Timed out after 30 s and \(turns) turns: \(failure())") }
        previous = now
        // Return on the first input source, including a completed main queue task.
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
}

// While the folder watch runs the same item is Stop Checking Originals.
@MainActor func pressCheckOriginals(_ lib: Library, using press: (String) throws -> Void) throws {
    try waitFor("Still checking originals") { !lib.checkingOriginals }
    try press("Check Originals")
}

@MainActor func result<T: Sendable>(_ name: String, _ work: @escaping @MainActor () async throws -> T) throws -> T {
    var result: Result<T, Error>?
    Task { do { result = .success(try await work()) } catch { result = .failure(error) } }
    try waitFor(name) { result != nil }
    guard let result else { throw Failure(name) }
    return try result.get()
}

extension Project {
    @MainActor func relinkForCheck(_ photo: Photo, to file: URL) throws -> [Photo] {
        try result("Locating the original") { try await self.relinkInWorkspace(photo, to: file) }
    }
}

// For negative assertions, let the queued callback run before checking its effect.
@MainActor func nextTurn(_ failure: String) throws {
    var reached = false
    DispatchQueue.main.async { reached = true }
    try waitFor(failure) { reached }
}

// The slowest ordinary panorama checks take 25 seconds in CI and a third more on a slow Mac.
// Allow 45 seconds. These longer journeys need the same window or import history from start to finish.
private let longerChecks = [
    "Export after Projects, Done, Library, Escape, Close and Develop with ⇧⌘E, ⌥⇧⌘E, Return and arrows": "Repeated visits test which page still owns the shortcuts.",
    "more photos take turns under the pointer, never a rejected one, and nothing moves or goes on when it shouldn’t": "Each hover must reach the next photo and stop at the right time.",
    "Bursts from Add, Copy, a later import and one after Stop become a stack only on request": "Each import must see the stacks left by the last one.",
    "One click or key says who took the photos, and nobody is chosen without one": "The next import must retain only a confirmed credit.",
    "Cancel and Stop end a panorama at any moment, and other apps don’t": "Each read of a preview and of a merge is a moment of its own, and the next one follows at once.",
    "Edit Double Exposure opens it as it was, and Update moves the photo with its edits to a new file": "Every Update starts from the file that the one before left.",
    "A crash right before or after Update saves leaves a whole double exposure, and no folder offers the other file": "The app starts twice for each step, to end there and to open what is left.",
]

// Exercise the app and its native bridges without opening
// the user's projects, restoring windows or starting the import observers.
@MainActor func checkMacHost(controls: Bool, packaged: URL? = nil, recipes: Bool = false) -> Int32 {
    reportCrashesHere()
    Watchdog.shared.start()
    OriginalMonitor.settling = .milliseconds(50)
    setvbuf(stdout, nil, _IOLBF, 0) // A log shows each line at its own time, also when a check gets stuck.
    do {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func saved() -> NSDictionary {
            CFPreferencesCopyMultiple(nil, "com.paulbalaji.flowstate" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        guard keepSettings(in: root) else { throw Failure("Cannot keep the settings of a test run apart") }
        guard checkAppearanceSetting() else { return 1 }
        // Projects that a check opens belong on a list of their own.
        setenv("FLOWSTATE_HOME", root.appending(path: "Home").path, 1)
        let before = saved()
        let marker = "checkProcess"
        guard UserDefaults.standard.string(forKey: marker) == nil else { throw Failure("Two checks share their settings") }
        UserDefaults.standard.set(root.lastPathComponent, forKey: marker)
        UserDefaults.standard.set(5, forKey: "canvasShade")
        UserDefaults.standard.synchronize()
        guard AppStorage(wrappedValue: "", marker).wrappedValue == root.lastPathComponent,
              CFPreferencesCopyAppValue("canvasShade" as CFString, checkIdentifier(getpid()) as CFString) as? Int == 5, saved() == before else {
            throw Failure("A test run saves its settings in the user's")
        }
        print("PASS a test run has its own writable settings")
        if controls {
            if !recipes {
                Watchdog.shared.begin("Held controls")
                print(try checkHeldControls(root))
            }
            if try recipes || part().index == 0 {
                Watchdog.shared.begin("Develop recipes")
                print(try checkHeldControls(root.appending(path: "Recipes"), recipes: true))
            }
            return 0
        }
        // Each of these says what it found, so one run shows every failure.
        var failures = 0
        func check(_ name: String, _ body: () throws -> Bool) {
            Watchdog.shared.begin(name)
            menuLaunch = .zero
            let start = ContinuousClock.now
            do {
                // These checks drive the run loop themselves. Drain each one's closed windows before the next.
                guard try autoreleasepool(invoking: body) else { throw Failure("This Mac cannot run it") }
                let took = start.duration(to: .now) - menuLaunch
                if took > .seconds(45), ProcessInfo.processInfo.environment["CI"] != nil, longerChecks[name] == nil {
                    throw Failure("Took \(took.components.seconds) s, over the 45 s limit")
                }
                if took > .seconds(10) { print("SLOW \(took.components.seconds) s · \(name)") }
                print("PASS " + name)
            } catch { failures += 1; print("FAIL \(name) · \(error.localizedDescription)") }
        }
        let third = try part()
        guard [1, 3].contains(third.count) else { throw Failure("The workspace checks have three parts, not \(third.count)") }
        guard third.index == 0 else {
            try (third.index == 1 ? checkSecondPart : checkThirdPart)(root, check)
            return failures == 0 ? 0 : 1
        }
        try checkPresetLocations(root)
        print("PASS a test home reads only its own presets")
        try checkPhotoMemory(root)
        let library = try Library(project: Project.fixture(at: root))
        func key(_ input: String) throws {
            guard let action = WorkspaceShortcut.resolve(input, develop: library.develop,
                single: library.develop || library.loupe, cropping: library.cropTool),
                library.send(action) else { throw Failure("Unhandled key \(input)") }
        }
        try key("d")
        guard library.develop, !sg_mark_selection(library.workspace) else { throw Failure("Develop") }
        try key("r")
        guard library.cropTool, library.workspace.inspector else { throw Failure("Crop") }
        try key("w")
        guard library.sampling, !library.cropTool else { throw Failure("White balance") }
        try key("y")
        guard library.compare, library.send(.panels(all: true)),
              !library.workspace.strip, !library.workspace.sidebar else { throw Failure("Compare and panels") }
        try key("g")
        guard !library.develop, !library.sampling, !library.compare,
              sg_mark_selection(library.workspace), !library.send(.copy) else { throw Failure("Grid") }
        print("PASS packaged Zig workspace, macOS shortcuts and temporary SQLite catalogue")
        if let packaged {
            try checkPackage(packaged, root)
            print("PASS the packaged app opens its window, keeps to its own home and quits")
        }
        check("an interrupted update keeps the backup, notice, selection and target") { try checkInterruptedUpdate(root); return true }
        try checkUpdatedPhotos(root)
        print("PASS upgrade review lists only changed edits and protects unreadable originals")
        // 449 starts with virtual copy, export and Undo. 6 also exercises Redo.
        for seed: UInt64 in [449, 6] { try checkSequence(root, seed: seed, jpeg: workspaceJPEG()) }
        print("PASS seeded catalogue edits, Undo, imports and export receipts")
        try checkVersions(root)
        try checkProjectPosition(root)
        try checkReopenedRAW(root)
        print("PASS reopen the selected copy, keep removed or hidden photos out of Develop")
        try checkRestoration(root)
        try checkFindOriginal(root)
        print("PASS recover a renamed export as a snapshot or virtual copy without replacing the current edit")
        print("PASS offline copies, snapshots, filtering, batch edits, pairing, removal and Undo")
        try checkCredits(root)
        print("PASS mixed credit and keyword edits, catalogue save and Undo")
        check("Add keeps pending edits, Undo, Redo and open Sync, Copy Settings and Export dialogues") {
            try checkReferenceEdits(root)
            return true
        }
        check("Stop and a disconnected drive during Add keep only completed photos and pending edits") {
            try checkAddInterruption(root)
            return true
        }
        check("Copy keeps Export and a reselected photo on the Library selection") { try checkImportSelection(root) }
        check("Add keeps ratings, flags, edits, Undo and range selection on the chosen photos") { try checkAddOrder(root) }
        check("Locate matches a rated photo after stopping a paused Add") { try checkPausedImport(root, copy: false) }
        check("Quit excludes the first copy while the next pair waits") { try checkPausedImport(root, copy: true) }
        try checkImportCulling(root)
        print("PASS Add and Copy keep the next rating on the chosen photo")
        check("Track Folder waits for review, rejects a changed file, undoes a batch without touching originals and offers nothing twice") {
            try checkTrackedImport(root)
            return true
        }
        check("Stop, drive loss and swapped copies agree with the saved photos") { try checkCopyInterruptions(root); return true }
        check("Copy keeps a rating across card removal and retry") { try checkEarlyCopy(root) }
        check("Copied RAWs are still read after their drive was away") { try checkUnreadCopies(root, .drive) }
        check("Copied RAWs are still read after another project was open") { try checkUnreadCopies(root, .project) }
        check("Copied RAWs are still read after Quit") { try checkUnreadCopies(root, .quit) }
        check("Stop in the middle of a copy says what it leaves, and the next one uses it") {
            try checkStoppedCopy(root)
            return true
        }
        check("a new photographer starts in the last folder and a returning one keeps their own destination") {
            try checkImportDestinations(root)
            return true
        }
        try checkCopyRetry(root)
        print("PASS interrupted Copy opens a shared destination once")
        try checkCopyFamilies(root)
        print("PASS repeated names and sidecars stay together on retry")
        try checkSecondCopy(root)
        print("PASS second copy checks physical drives including mounted images")
        try checkCopyFirst(root)
        print("PASS unreadable card originals copied and reported")
        try checkPendingSearch(root)
        print("PASS Select All and rating during first search and refresh")
        try checkMixedDeliveries(root)
        print("PASS 200 mixed RAW and JPEG selections as JPEG, TIFF and Original RAW")
        try checkPhotoKeys(root)
        print("PASS distinct filenames through Auto Sync, Undo, export and collection removal")
        try checkCompare(root)
        print("PASS Compare candidates, burst selection, marks, advance, Swap and Undo after reordering")
        try checkImportConflicts(root)
        print("PASS all import conflicts reported and originals preserved")
        try checkBasicReset(root)
        print("PASS Basic group resets, Auto Sync, Undo and Redo")
        try checkDetailReset(root)
        print("PASS RAW detail resets, Auto Sync, Undo and Redo")
        try checkMixers(root)
        print("PASS Colour Mixer and B&W Mix targets, profile changes and resets")
        try checkFilmTiles(root)
        print("PASS Film tiles, Strength reset, V, Undo and folding")
        try checkTilesAtRest(root)
        print("PASS Film tiles keep their pictures and wait while somebody works")
        try checkTileWork(root)
        print("PASS Fourteen film tiles are less than half the work of the photo once")
        try checkTileColours(root)
        print("PASS No slider changes the colour of a film tile because its picture is small")
        try checkProfiles(root)
        print("PASS Profiles through V, Copy, Paste, Sync, Undo and Redo")
        try checkAutoTarget(root)
        print("PASS Auto respects selection changes and slider edits while metering")
        try checkSettings(root)
        print("PASS named subsets, selective Copy, Paste, Sync and Previous across cameras, Undo and Redo")
        try checkCrop(root)
        check("Copy, Paste and Sync add selected repairs once and keep other repairs") {
            try checkLocalCopies(root)
            return true
        }
        try checkTools(root)
        print("PASS Crop and Heal open, close, keep and undo alike")
        try checkHeal(root)
        print("PASS Heal drag cancellation, current edits, rotation, Undo, Redo and reopening")
        if hasSession {
            check("+ and - follow the glow on show to the next photo") {
                try checkGlowTarget(root)
                return true
            }
        }
        if hasSession {
            check("Command and Shift clicks select photos and a double-click opens Loupe") {
                try checkGridClicks(root)
                return true
            }
            check("a double-click resets a glow") {
                try checkGlowClicks(root)
                return true
            }
        }
        if try checkGlow(root) { print("PASS Glow rows select, hide, delete and undo one step at a time") }
        print("PASS Crop opens without a change, Undo per drag, Cancel, Return, selection, Auto Sync and Undo")
        check("a file that claims an impossible size gets no picture in Import") {
            let photo = root.appending(path: "photo.jpg"), damaged = root.appending(path: "damaged.jpg")
            for file in [photo, damaged] { try workspaceJPEG().write(to: file) }
            // A petabyte that takes no room.
            guard truncate(damaged.path, 1 << 50) == 0 else { throw Failure("Cannot stretch the file") }
            defer { try? FileManager.default.removeItem(at: damaged) }
            var shown: [Bool]?
            Task {
                let previews = ImportPreviews()
                shown = [await previews.thumbnail(photo) != nil, await previews.thumbnail(damaged) != nil]
            }
            try waitFor("No answer for the damaged file") { shown != nil }
            guard shown == [true, false] else { throw Failure("Pictures for the whole and the damaged file: \(String(describing: shown))") }
            return true
        }
        check("Undo a command separately from the held edit") {
            try checkHeldEdits(root)
            return true
        }
        check("A glow slider with Auto Sync leaves the other glows alone") {
            try checkSyncedGlow(root)
            return true
        }
        check("A subject that arrives behind a dialogue is part of what it confirms") {
            try checkLateSubject(root)
            return true
        }
        check("A change that arrives during a drag outlives it") {
            try checkLateChange(root)
            return true
        }
        check("Copy, step and Export Again finish strokes without a preview") {
            try checkImmediateStroke(root)
            return true
        }
        check("A repaired spot stays repaired while painting a mask") {
            try checkBrushRepair(root)
            return true
        }
        check("Holding a brush stroke still never starts the settled picture") {
            try checkPausedStroke(root)
            return true
        }
        check("A photo is drawn once its size is known, even one pixel wide") {
            try checkFirstDrawing(root)
            return true
        }
        check("A photo that cannot be drawn in full comes to rest") {
            try checkFailedFit(root)
            return true
        }
        check("A photo has its shape and takes a click before its first picture") {
            try checkEmptyPhoto(root)
            return true
        }
        check("An edit in Loupe keeps the picture until the next one") {
            try checkLoupeEdit(root)
            return true
        }
        check("Brush and Subject survive snapshots, export recovery and presets in another catalogue") {
            try checkSavedMasks(root)
            return true
        }
        try checkMasks(root)
        print("PASS Masks drags, sliders, keys, Copy, Previous, Auto Sync, newer records and Undo")
        let walks = CropWalks(root: root)
        check("Undo after a mark leaves Crop") { try checkUndoAfterCrop(root) }
        check("Leaving Crop with Auto Sync") { try checkCropSelection(root, changingTargets: false) }
        check("Changing Auto Sync targets in Crop") { try checkCropSelection(root, changingTargets: true) }
        check("a turn with Auto Sync leaves the other crops alone") { try walks.turnWithAutoSync() }
        check("Esc puts a dragged angle back") { try walks.escapeInAngle() }
        check("Export waits for a crop that could not be saved") { try walks.refusedCrop() }
        check("crops for photos of unknown orientation never hold up the window") { try walks.unknownOrientation() }
        check("a silent drive leaves its photos unchanged") { try walks.silentDrive() }
        check("generated edits keep Undo, the saved project and other photos intact") {
            // 40 switches off Auto Sync in Crop. 60071 repeats a mark.
            try runEditSequences(count: 13, seed: 1) == 0 && runEditSequences(count: 1, seed: 40) == 0 &&
                runEditSequences(count: 1, seed: 60071) == 0
        }
        check("generated Adds, exports and project changes keep edits and never stand still") { try runOrderSequences(count: 10, seed: 1) == 0 }
        check("a late drive reply keeps the edit notice") { try checkSilentOriginals(root); return true }
        check("leaving an unchanged crop keeps Redo") { try walks.redoAfterCrop() }
        check("a queued crop keeps Undo and Redo through refusal and retry") { try walks.failedCropKeepsRedo() }
        check("Quit retries a crop that couldn’t be saved when switching collections") { try walks.retryCropAfterCollectionChange() }
        check("A RAW read resumes after two drive interruptions") { try walks.interruptedRAW(cancelRetry: false) }
        check("A RAW read resumes after cancelling a retry") { try walks.interruptedRAW(cancelRetry: true) }
        check("Check Originals restores a RAW and Paste skips it while its balance is pending") { try walks.restoredRAW(locate: false) }
        check("Grid pastes after Locate Original returns to a formerly replaced RAW") { try walks.restoredRAW(locate: true) }
        check("A replaced RAW stops repeated reads and skips Exposure") { try walks.replacedRAW() }
        check("Locate Original leaves another photo’s crop cancellable") { try walks.locateDuring(.cancel) }
        check("Locate Original closes Crop on the Auto Sync source") { try walks.locateDuring(.source) }
        check("Locate Original closes Crop when an Auto Sync recipient moves") { try walks.locateDuring(.recipient) }
        check("Locate Original saves the Auto Sync source after another photo replaced the RAW") { try walks.locateDuring(.source, raw: true, junk: false) }
        check("Locate Original saves the Auto Sync recipient after another photo replaced the RAW") { try walks.locateDuring(.recipient, raw: true, junk: false) }
        check("Locate Original saves the Auto Sync source after rubbish replaced the RAW") { try walks.locateDuring(.source, raw: true, junk: true) }
        check("Locate Original saves the Auto Sync recipient after rubbish replaced the RAW") { try walks.locateDuring(.recipient, raw: true, junk: true) }
        check("Locate Original saves the Auto Sync source after rubbish replaced the JPEG") { try walks.locateDuring(.source, raw: false, junk: true) }
        check("Locate Original saves the Auto Sync recipient after rubbish replaced the JPEG") { try walks.locateDuring(.recipient, raw: false, junk: true) }
        check("Locate Original keeps the crop targets for later Auto Sync") { try walks.locateDuring(.syncLater) }
        check("Locate Original leaves a number on another photo open") { try walks.locateDuring(.typing) }
        check("A photo leaving the folder leaves Exposure open on its neighbour") { try walks.locateDuring(.typing, leavingFolder: true) }
        check("Finishing a slider held through the RAW read keeps the resolved white balance") { try walks.keepBalanceThroughRead(snapshot: false) }
        check("A snapshot made before the RAW read keeps the resolved white balance") { try walks.keepBalanceThroughRead(snapshot: true) }
        check("Redo keeps a warm RAW resolved and Undo lets a cold RAW resolve when opened") { try walks.reopenBalanceAfterUndo() }
        check("Try Again keeps the resolved RAW balance on disk, in the list and in Undo") { try walks.retryBalanceSave() }
        check("Paste of a balance copied before the read works after Undo removal and restoring History") { try walks.pasteBalanceCopiedBeforeRead() }
        check("Locate Original keeps Crop while RAW white balance is pending") { try walks.locateDuringEdit(crop: true, raw: true) }
        check("Locate Original keeps held Exposure while RAW white balance is pending") { try walks.locateDuringEdit(crop: false, raw: true) }
        check("Locate Original keeps held Exposure after As Shot resolves") { try walks.locateDuringEdit(crop: false, raw: true, readsBeforeLocate: true) }
        check("Locate Original keeps the open crop as one Undo step") { try walks.locateDuringEdit(crop: true) }
        check("Locate Original keeps the held slider as one Undo step") { try walks.locateDuringEdit(crop: false) }
        check("Paste keeps the orientation of a reconnected original and copy") { try walks.movedCrop() }
        check("an edited JPEG keeps priority in a pair without rereading its orientation") { try walks.pairedCrop() }
        check("export keeps the verified orientation on reopening") { try walks.verifiedCrop(export: true) }
        check("Develop keeps the verified orientation on reopening") { try walks.verifiedCrop(export: false) }
        check("a lost destination requires a fresh export") { try walks.lostExportFolder() }
        check("a broken original never decides which way up a photo is") { try walks.brokenOriginal() }
        check("a crop outlives its original going away") { try walks.driveGone() }
        check("Paste, Reset, Previous and presets keep an unfinished crop in Undo") { try walks.replacedCrop() }
        check("a preset crops like Paste") { try walks.presetShape() }
        try checkExposureMatch(root)
        print("PASS Match Total Exposures in Library and Develop, mixed cameras, skips and one-step Undo")
        try checkRelink(library.project, root: root)
        print("PASS tracked folder review, cancellation and selection")
        print("PASS Locate Original preserves undo and redo across moves, reused paths and virtual copies")
        try checkFolders(root: root)
        print("PASS folder tree, scope filters, selection, verified moves and project isolation")
        print(try checkPointer() ? "PASS drag pointers across sliders, release, sheets, focus loss and removal" : "SKIP drag pointers · no macOS GUI session")
        check("Stop and retry a stalled reopen in Develop") { try checkStalledReopen(root) }
        check("Grid retries a JPEG completed during a read") { try checkGridRetry(root, .late) }
        check("Grid retries a failed read of an unchanged JPEG before Paste") { try checkGridRetry(root, .interrupted) }
        check("Grid retries the first interrupted read of a completed JPEG") { try checkGridRetry(root, .both) }
        check("Grid retries an incomplete JPEG when the original returns") { try checkRestoredTile(root) }
        check("Loupe and Grid draw a photo again when its drive is back, a virtual copy keeps a preview that only its tile shows, and Grid saves the tile an edit stops at") { try checkSavedPictures(root) }
        check("Compare import targets") { try checkCompareImport(root) }
        check("Undo after cancelled Add") { try checkInterruptedMarks(root, .cancel) }
        check("Undo after abandoning a stalled Add") { try checkInterruptedMarks(root, .abandon) }
        check("Locate Original after interrupted Add") { try checkInterruptedMarks(root, .move) }
        check("Grain Type, Auto Sync, Undo, crop pixels and reset") { try checkGrain(root) }
        check("presets for this photo, the selection and Auto Sync, and Undo") { try checkPresetReach(root) }
        check("Try with clicks and keys, a disconnected photo, Quit and one Undo") { try checkTrialScreen(root) }
        check("Try reaches the top of a closed stack, every photo of an open one and nothing hidden") { try checkTrialStacks(root) }
        check("flowstate starts with the last project, not with one that crashed it, and makes no catalogue by itself") {
            try checkProjectStart(root)
            return true
        }
        check("the first page asks for an appearance only on a Mac without a trace of any version") { try checkFirstOpen(root) }
        check("first page: clicks, arrows, Tab, Return, VoiceOver and a folder from Finder at 820 × 500") { try checkFirstPage(root) }
        check("A stalled project keeps queued ratings, held edits and names") { try checkQueuedSaves(root) }
        check("Auto Sync keeps a typed number through a failed save and a change of collection") { try checkRetryNumbers(root) }
        try checkQuitSave(root, check)
        check("closing the window while the earlier project moves keeps it on the list, beside one that opens next") {
            try checkEarlierProject(root)
            return true
        }
        check("Projects: open, go back, type a name and use the arrows with real clicks and keys, and nothing opens during an export") {
            try checkWall(root)
        }
        if try pointerVisibleForHover() {
            check("more photos take turns under the pointer, never a rejected one, and nothing moves or goes on when it shouldn’t") { try checkOtherPhotos(root) }
        } else if ProcessInfo.processInfo.environment["CI"] != nil {
            failures += 1
            print("FAIL Projects hover · pointer hidden by typing")
        } else {
            print("NOT RUN: pointer hidden by typing")
        }
        check("Export takes the first letters and Escape cancels just the name") { try checkExportName(root) }
        check("Export keeps the cursor in the prefix from the first letter") { try checkExportPrefix(root) }
        check("The window’s buttons, the project and the four views share one row in every appearance and size") { try checkTopBar(root, .row) }
        check("The project and the four views in the bar answer clicks, also behind a message and a running export") { try checkTopBar(root, .clicks) }
        check("The empty bar drags and double-clicks, and keys keep the window’s buttons clear") { try checkTopBar(root, .empty) }
        check("nothing of a project runs or starts once another opens, Back Up holds the switch, and a rejected photo leaves the tile") {
            try checkSwitching(root)
            return true
        }
        check("work that ends after its project was closed saves nothing, and the last crop is saved before") {
            try checkLateSaves(root)
            return true
        }
        check("a project that only had its picture drawn is not mistaken for another") {
            try checkFirstMeeting(root)
            return true
        }
        check("Fields take the first letters before the next view update") { try checkFirstLetters(root) }
        check("A mask name takes the very next key") { try checkMaskTyping(root) }
        check("Changing photos or leaving Develop saves the mask name") { try checkLeavingName(root) }
        check("An error preserves an unfinished letter in a mask name") { try checkMarkedName(root) }
        check("Import copies from cards and sticks and says where the photos are") { try checkImportSafety() }
        check("View → Close-up, File → Import…, ⌘I and ⌘Z during and after Try") { try checkAppMenu(root) }
        check("New drives leave the destination folder under the pointer") { try checkFolderUnderPointer(root, source: false) }
        check("New drives leave the source folder under the pointer") { try checkFolderUnderPointer(root, source: true) }
        check("Import and Library count both files of a RAW and JPEG as one photo") { try checkImportPairs(root) }
        check("Copy keeps the chosen folder, photographer and ticks across windows") { try checkImportCopy(root) }
        check("Import refuses a copy that does not fit") { try checkImportSpace(root) }
        check("Import opens with unreadable saved destinations") { try checkDamagedDestinations(root) }
        check("A photo without its XMP file or with a changed copy counts as new") { try checkKnownPhotos(root) }
        check("A card that comes back for another folder brings only its new photos") { try checkCardTwice(root) }
        for situation in SecondDrive.allCases {
            check("A second drive " + situation.rawValue) { try checkSecondDrive(root, situation); return true }
        }
        if third.count == 1 {
            try checkSecondPart(root, check)
            try checkThirdPart(root, check)
        }
        return failures == 0 ? 0 : 1
    } catch {
        print("FAIL \(error.localizedDescription)")
        return 1
    }
}

/// Takes as long on GitHub as what comes before it. No check needs what another one leaves behind.
@MainActor private func checkSecondPart(_ root: URL, _ check: (String, () throws -> Bool) -> Void) throws {
    check("Merge to Panorama in the Photo menu joins RAW photos") { try checkPanoramas(root, .merge) }
    check("A panorama rejects unsuitable photos without leaving a file") { try checkPanoramas(root, .trouble) }
    check("A missing, read-only or full drive leaves no partial panorama") { try checkPanoramas(root, .drive) }
    check("Stop and Quit leave no partial panorama") { try checkPanoramas(root, .quitting) }
    check("Cancel and Stop end a panorama at any moment, and other apps don’t") { try checkPanoramas(root, .stops) }
    check("A panorama that is too large is refused before a photo is read, and two can merge at once") { try checkPanoramas(root, .limits) }
    check("A panorama takes edits like its photos") { try checkPanoramas(root, .afterwards) }
    check("A panorama stays out of its own merge and survives Check Originals and Try Again") { try checkPanoramas(root, .retry) }
    check("A panorama follows turns and counts each photo once with virtual copies") { try checkPanoramas(root, .copies) }
    check("A panorama keeps the time that Library shows for its first photo") { try checkPanoramas(root, .time) }
    check("Merge to Double Exposure lays one photo over another by hand and by key, and the file is what the window showed") { try checkDoubles(root, .window) }
    check("A double exposure that can’t be read, saved or finished says so and leaves nothing behind") { try checkDoubles(root, .trouble) }
    check("A double exposure takes edits, snapshots and copies like any photo") { try checkDoubles(root, .afterwards) }
    check("JPEG, HEIC and TIFF make a double exposure, and one over itself looks the same") { try checkDoubles(root, .pictures) }
    check("Edit Double Exposure opens it as it was, and Update moves the photo with its edits to a new file") { try checkDoubles(root, .update) }
    check("The double exposure window shows photos of a few pixels by ten thousand in front") { try checkDoubles(root, .sliversInFront) }
    check("The double exposure window shows photos of a few pixels by ten thousand behind") { try checkDoubles(root, .sliversBehind) }
    check("A double exposure that the app couldn’t open is refused before it’s written and never gets a name") { try checkDoubles(root, .refusals) }
    check("A virtual copy that comes back after Update has the new file’s frame and recipe, and its own edits") { try checkDoubles(root, .removal) }
    check("Copied settings, a held slider and exports follow a double exposure to the file that Update writes") { try checkDoubles(root, .follows) }
    check("Update holds Exposure while the copy’s balance is pending") { try checkDoubles(root, .balance) }
    check("Update keeps held Exposure after As Shot resolves") { try checkDoubles(root, .resolvedBalance) }
    check("Quit during Update keeps the photo and its edits, with the earlier file until the project is saved and the new one from then on") { try checkDoubles(root, .quit) }
    check("A crash right before or after Update saves leaves a whole double exposure, and no folder offers the other file") { try checkDoubles(root, .crash) }
    check("Transform keeps each recipient’s crop through Scale, Paste and Sync") { try checkAppMenu(root, transform: .settings) }
    check("Transform keeps each recipient’s crop through presets and Try") { try checkAppMenu(root, transform: .presets) }
    check("Transform keeps each recipient’s crop through versions, turns, Auto Sync and import") { try checkAppMenu(root, transform: .versions) }
    check("Tab and the next key reach Import and Save Preset on first and later visits") { try checkOpeningKeys(root) }
    check("One click or key says who took the photos, and nobody is chosen without one") { try checkPhotographers(root) }
    check("Import never credits someone whose name isn't ticked") { try checkCredit(root) }
    check("The Lens panel never describes another photo") { try checkLensText(root) }
    check("a closed window reopens, a minimised one stays minimised and the appearance chosen in Settings survives restart") { try checkReopening(root) }
    check("Import waits for its button, Escape leaves nothing behind, and a review outlives its window") { try checkImportScreen(root) }
    check("Bursts from Add, Copy, a later import and one after Stop become a stack only on request") { try checkBurstImport(root) }
    check("No key reaches a photo that a closed stack hides, however it was selected") { try checkHiddenPhotos(root) }
    check("dialogues keep the photos they were opened with") { try checkDialogueTargets(root) }
    check("Photographer filter while some photos have no name") { try checkCreditFilter(root) }
    check("Shift-click in Filters shows the whole ISO range") { try checkFilterRange(root) }
    check("An empty Library says how many photos it looked through") { try checkNothingFound(root) }
    check("first page: readable and lit by its own photo in every appearance, also at 820 × 500") { try checkFirstPageAppearance(root) }
    check("Library panels stay in place and readable in every appearance") { try checkLibraryAppearance(root) }
    check("Develop panels stay in place and readable in every appearance") { try checkDevelopAppearance(root) }
    check("Masks stays readable in Dark and Shell on any photo") { try checkMaskAppearance(root, transparent: true, in: [.dark, .shell]) }
    check("Masks stays readable in Islands and Glow on any photo") { try checkMaskAppearance(root, transparent: true, in: [.islands, .glow]) }
    check("Masks stays readable with Reduce Transparency or Increase Contrast") { try checkMaskAppearance(root, transparent: false, in: WorkspaceAppearance.allCases) }
    check("a changed folder cannot redirect an export or retry") { try checkExportDestination(root, replace: false) }
    check("Undo during removal keeps restored copies with their original") { try checkRemovalAfterUndo(root) }
    check("Find Exported Edit shows the current edit after Undo") { try checkCurrentMatch(root) }
    check("Retry protects a restored original across filename case") { try checkRestoredReplacement(root) }
    check("Replace reports a retained previous file") { try checkExportDestination(root, replace: true) }
    check("Paste on 200 upgraded RAWs and Stop during a blocked replacement") { try checkStalledExport(root) }
    check("Quit during an export or a copy asks first and leaves only whole files") { try checkQuitting(root) }
    check("flowstate Help opens the README on GitHub") {
        guard Flowstate.help.absoluteString == "https://github.com/paulbalaji/flowstate#readme" else { throw Failure("Help opens \(Flowstate.help)") }
        return true
    }
    check("marks for photos an export did not write") { try checkExportMarks(root) }
    check("export reports name collisions and reveals the failed photo") { try checkExportCollisions(root) }
    check("export marks, the summary and VoiceOver match each format") { try checkExportResults(root, .formats) }
    check("export marks match the folder after Replace, Try Again and Stop") { try checkExportResults(root, .conflicts) }
    check("Stop marks only the photos an export did not write") { try checkExportResults(root, .stops) }
    check("Export says how large it will be, follows the drive and asks once when it might not fit") { try checkExportRoom(root) }
    check("After export keeps the chosen app in settings and presets") { try checkAfterExport() }
    check("Return exports from Develop with the name on screen and keeps zoom") { try checkQuickExport(root) }
    check("Original RAW keeps both copies unchanged, Escape saves nothing and Replace keeps the previous file without a Trash") { try checkRawExport(root) }
}

@MainActor private func checkThirdPart(_ root: URL, _ check: (String, () throws -> Bool) -> Void) throws {
    check("Export after Projects, Done, Library, Escape, Close and Develop with ⇧⌘E, ⌥⇧⌘E, Return and arrows") {
        try checkAppMenu(root, export: true)
    }
    check("Mask names survive alerts and a late field never steals the keyboard") { try checkMaskFocus(root) }
    check("Fit follows release, Undo, Escape, another app and another photo during a draw") { try checkHeldFit(root) }
    check("Fit and Navigator keep the photo during a mask drag") { try checkCanvasDuringDrag(root); return true }
    check("Close-up after reopening a limited gradient, reconnecting and reading Fit ahead") { try checkSavedCloseUp(root) }
    check("Close-up follows Exposure before a JPEG drag stops") { try checkMovingCloseUp(root) }
    check("N keeps the close-up with a film, a held slider and a smaller decoded RAW") { try checkCloseUp(root) }
    check("Exposure after stepping to a RAW appears above its saved preview") { try checkOpeningEdit(root) }
    check("A drive disconnects while DNG metadata is being checked") { try checkDNGDisconnect(root) }
    check("Noise on a RAW follows its slider, Undo and a missing original") { try checkNoise(root) }
    check("JPEG Fit follows Exposure while the drive is silent") { try checkSilentFit(root, tiff: false) }
    check("TIFF Fit follows Exposure while the drive is silent") { try checkSilentFit(root, tiff: true) }
    try checkReleasedFit(root, check)
    check("panels and tabs outlive Crop and folding, and VoiceOver reaches the eye") { try checkPanelMemory(root) }
    check("small targets reach into the empty space around them") { try checkTargets() }
    // The figures belong to the normal greys, whatever this Mac has switched on.
    let contrast = Contrast.shared, increased = contrast.increased
    defer { contrast.increased = increased }
    contrast.increased = false
    check("a number typed into a slider reaches the slider and never rates the photo") { try checkLateEntry(); return try checkTypedNumber(root) }
    try checkSliderRail()
    try checkSidebarGrid()
    print(try checkSidebarButtons() ? "PASS heading buttons and chevrons in the left panel reachable by VoiceOver" : "SKIP sidebar accessibility · no macOS GUI session")
    try checkTally(root)
    print("PASS slider drawing for untouched, slightly moved, coloured and disabled sliders")
    try checkContrast(root)
    print("PASS text contrast on every surface, including the filmstrip during export, also with Increase Contrast")
    try checkProfilePlates(root)
    print("PASS profile notice and badge use the photo plate")
    print(try checkSliderKeys(root))
    check("curve and colour wheel drags stay with their photo and give the keyboard back") { try checkPhotoDrags(root) }
    check("panel eyes that always change the photo, and none where nothing would") { try checkPanelPreview(); try checkImportMode(); return true }
    check("held panel eyes through edits, Undo, view changes, other photos, windows and release") { try checkHeldPanel(root) }
    check("only edits beyond the crop mark a photo as developed") { try checkDevelopedMark(root) }
    check("spoken labels for picks, rejects, crops and edits") { try checkMarkLabels() }
    check("every mark on a photo has its own corner and stays readable, whatever the photo and the size") { try checkMarkCorners(root) }
    check("Shell recovers after a failed thumbnail and stops for a missing photo") { try checkLightRecovery() }
    check("Import and Export stay readable in every appearance") { try checkImportExportAppearance(root) }
    check("dialogues stay readable in every appearance, and fields show the keyboard") { try checkAppearanceDialogues(root) }
    check("another appearance keeps a held slider and half a name") { try checkAppearanceSwitch(root) }
    check("a running export finishes across changes of appearance") { try checkAppearanceExport(root) }
    check("a click on the stack count opens and closes the stack, in Grid and the filmstrip and in the smallest window") { try checkStackCount(root) }
    for appearance in WorkspaceAppearance.allCases {
        check("Labels fit the smallest window in " + appearance.rawValue) { try checkLabels(root, appearance: appearance) }
    }
    check("Every dialogue with little in it is as large as that") { try checkDialogueSizes(root, much: false) }
    check("Every dialogue with a lot in it fits the smallest window") { try checkDialogueSizes(root, much: true) }
    check("Nothing in an open dialogue moves away from the pointer") { try checkDialogueStays(root) }
    check("A long folder name never cuts off the count beside it") { try checkLongNames(root) }
    check("Shooting Statistics never shows old rows under a new choice") { try checkStatisticsWait(root) }
}

/// Read the pixels a photographer would. An edit shows in brightness and fill, never in another handle.
/// Names start and numbers, chevrons and buttons end on the same two lines in the narrowest left panel,
/// whatever kind of row they are in.
@MainActor private func checkSidebarGrid() throws {
    let width = 186.0
    func edges(_ view: some View, height: CGFloat) throws -> ClosedRange<Double> {
        let renderer = ImageRenderer(content: view.padding(.horizontal, Style.edge).frame(width: width, height: height).background(Color.panel))
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw Failure("No sidebar image.") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsHigh == Int(height * 2) else { throw Failure("Sidebar row height") }
        let lit = (0..<bitmap.pixelsWide).filter { x in
            (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.32 }
        }
        guard let first = lit.first, let last = lit.last else { throw Failure("Empty sidebar row") }
        return Double(first) / 2...Double(last + 1) / 2
    }
    let long = "Going-to-the-Sun Road and Logan Pass, a name that never fits"
    let name = Style.edge + Style.indent, end = width - Style.edge
    // Letters and digits carry a little room of their own, so each edge has a point and a half of play.
    let rows = [SidebarRow(title: long, count: PhotoCount(files: 8, pairs: 0)) {}, SidebarRow(title: long, count: PhotoCount(files: 12_348, pairs: 0)) {},
                SidebarRow(title: long, count: PhotoCount(files: 8, pairs: 0), note: "Offline") {}, SidebarRow(title: long, count: PhotoCount(files: 8, pairs: 0), open: nil, inset: 0) {}]
    for row in rows {
        let found = try edges(row, height: Style.row)
        guard abs(found.lowerBound - name) < 1.5, abs(found.upperBound - end) < 1.5 else { throw Failure("Sidebar row edges \(found)") }
    }
    let deep = try edges(SidebarRow(title: long, count: PhotoCount(files: 8, pairs: 0), inset: 60) {}, height: Style.row)
    guard abs(deep.lowerBound - name - 60) < 1.5, abs(deep.upperBound - end) < 1.5 else { throw Failure("Deep folder edges \(deep)") }
    for symbol in ["chevron.right", "chevron.down"] {
        let found = try edges(SidebarRow(title: "", open: symbol == "chevron.down") {}, height: Style.row)
        guard found.lowerBound >= Style.edge - 0.5, found.upperBound <= name else { throw Failure("Row chevron edges \(found)") }
    }
    let heading = try edges(DisclosureMark(open: false).frame(maxWidth: .infinity, alignment: .trailing), height: Style.headerHeight)
    let plus = try edges(Button {} label: { Image(systemName: "plus") }.buttonStyle(HeadingButtonStyle(shown: true))
        .frame(maxWidth: .infinity, alignment: .trailing), height: Style.headerHeight)
    guard abs(heading.upperBound - end) <= 1.5, abs(plus.upperBound - end) <= 1.5 else { throw Failure("Heading edges \(heading) \(plus)") }
}

/// A heading button is drawn clear until the pointer or the keyboard is there. It must stay in the
/// accessibility tree all the same.
@MainActor private func checkSidebarButtons() throws -> Bool {
    let labels = try spokenLabels(SidebarGroup("Test group") { SidebarRow(title: "Row", count: PhotoCount(files: 3, pairs: 0), open: false) {} } actions: { shown in
        HeadingMenu(title: "Add something", shown: shown) { _ in EmptyView() }
    }.frame(width: 186), size: CGSize(width: 186, height: 60))
    guard let labels else { return false }
    guard ["Test group", "Add something", "Row", "Open Row"].allSatisfy(labels.contains) else { throw Failure("Sidebar labels: \(labels)") }
    return true
}

/// The numbers on the left follow flags, collections and undo.
@MainActor private func checkTally(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Tally"))
    var photos = try (0..<4).map { try workspacePhoto(root.appending(path: "tally-\($0).CR2"), bytes: Data([UInt8($0 == 3 ? 2 : $0)])) }
    photos[0].flag = .pick
    photos[1].rating = 5
    for i in photos.indices { photos[i].edits.exposure = 1 }
    photos[1].albums = ["Best"]
    try project.save(photos)
    let library = try Library(project: project)
    let undo = UndoManager()
    library.undo = undo
    guard library.tally[.all]?.photos == 4, library.tally[.picks]?.photos == 1, library.tally[.rejects]?.photos == 0, library.tally[.duplicates]?.photos == 2,
          library.tally[.album("Best")]?.photos == 1 else { throw Failure("Sidebar numbers \(library.tally)") }
    library.change([photos[0].id, photos[1].id]) { $0.flag = .reject; $0.albums = ["Best"] }
    guard library.tally[.picks]?.photos == 0, library.tally[.rejects]?.photos == 2, library.tally[.album("Best")]?.photos == 2 else { throw Failure("Sidebar numbers after a change") }
    undo.undo()
    guard library.tally[.picks]?.photos == 1, library.tally[.rejects]?.photos == 0, library.tally[.album("Best")]?.photos == 1 else { throw Failure("Sidebar numbers after undo") }
    // Different prior marks must follow the photos even as a new rating
    // reorders them and a flag filter hides them from the grid.
    library.ordering = .rating
    library.selectAll()
    library.mark { $0.flag = .reject; $0.rating = 3 }
    library.scope = .picks
    guard library.visible.isEmpty, library.tally[.rejects]?.photos == 4 else { throw Failure("Stale pick filter after marking") }
    undo.undo()
    guard library.visible.map(\.id) == [photos[0].id], library.tally[.picks]?.photos == 1, library.tally[.rejects]?.photos == 0,
          try project.savedPhotos().map(\.flag) == photos.map(\.flag) else { throw Failure("Undo lost mixed flags") }
    library.scope = .all
    guard library.visible.first?.id == photos[1].id, try project.savedPhotos().map(\.rating) == [0, 5, 0, 0] else {
        throw Failure("Undo lost rating order")
    }
    undo.redo()
    guard try project.savedPhotos().allSatisfy({ $0.rating == 3 && $0.flag == .reject && $0.edits.exposure == 1 }) else {
        throw Failure("Redo changed an edit or missed a mark")
    }
    // Only the smart collection may look selected while it is on show, and a changed filter ends that.
    library.filter.stars = 3
    library.saveFilter(named: "Three")
    library.recall(library.savedFilters[0])
    guard library.smartCollection?.name == "Three" else { throw Failure("Smart collection on show") }
    library.filter.stars = 4
    guard library.smartCollection == nil else { throw Failure("Changed smart collection") }

    let mixed = try Project.fixture(at: root.appending(path: "Mixed"))
    let pair = try ["A.DNG", "A.JPG", "B.JPG"].enumerated().map { i, name in
        try workspacePhoto(root.appending(path: name), bytes: Data([UInt8(i)]))
    }
    try mixed.save(pair)
    let lib = try Library(project: mixed)
    lib.selectAll()
    lib.mark { $0.flag = .pick }
    guard lib.tally[.picks]?.label == "2 photos, 3 files",
          lib.counts(for: .iso).values.reduce(0, +) == 2,
          ShootingStats(lib.photos, by: .iso).overall.picks == 2 else { throw Failure("Picked counts both files of one photo") }
    lib.mark({ $0.flag = .reject }, on: [pair[1].id])
    guard lib.tally[.picks]?.photos == 2, lib.tally[.rejects]?.photos == 1 else { throw Failure("A lone JPEG lost its flag count") }
    try checkPairStatistics(pair)
}

/// Three files of two photos. However the two files of the first one differ, it has one row and one flag.
private func checkPairStatistics(_ photos: [Photo]) throws {
    func stats(_ flags: [Flag], lengths: [Double?] = [nil, nil, nil], by field: MetadataField = .focalLength) throws -> ShootingStats {
        let photos = try photos.enumerated().map { i, photo in
            var photo = photo
            photo.flag = flags[i]
            photo.exif = try JSONDecoder().decode(CameraSettings.self, from: Data(lengths[i].map { #"{"focalLength":\#($0)}"# }?.utf8 ?? "{}".utf8))
            return photo
        }
        let stats = ShootingStats(photos, by: field), rows = stats.counts.values
        guard stats.size == PhotoCount(files: 3, pairs: 1), stats.overall.total == 2, rows.reduce(0, { $0 + $1.total }) == 2,
              rows.reduce(0, { $0 + $1.picks }) == stats.overall.picks, stats.overall.picks + stats.rejected + stats.unflagged == 2 else {
            throw Failure("Statistics count a photo twice: \(stats)")
        }
        return stats
    }
    for flags in [[Flag.pick, .reject, .pick], [.reject, .pick, .pick]] {
        let divided = try stats(flags)
        guard divided.overall.picks == 2, divided.rejected == 0, divided.overall.keeperRate == 1, divided.divided else { throw Failure("A pick does not win: \(divided)") }
    }
    let raws = try stats([.pick, .none, .pick])
    guard raws.overall.picks == 2, raws.unflagged == 0, !raws.divided else { throw Failure("Picking only the RAW is not enough: \(raws)") }
    guard try stats([.none, .reject, .none]).rejected == 1 else { throw Failure("A rejected JPEG is lost") }
    for (lengths, rows) in [([nil, 35, 50], [35.0, 50]), ([35, nil, 50], [35, 50]), ([28, 35, 50], [28, 50])] as [([Double?], [Double])] {
        let found = try stats([.none, .none, .none], lengths: lengths).counts.keys.sorted()
        guard found == rows.map(MetadataValue.number) else { throw Failure("\(lengths) gives the rows \(found)") }
    }
}

@MainActor private func checkSliderRail() throws {
    func draw(_ position: Double, edited: Bool, colors: [Color] = [], look: ControlLook = ControlLook()) throws -> (Double, Double) -> [Double] {
        let rail = SliderRail(position: position, neutral: 56, edited: edited, colors: colors, look: look).frame(width: 112, height: 20)
        let renderer = ImageRenderer(content: rail.background(Color.panel))
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw Failure("No slider image.") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsWide == 224, bitmap.pixelsHigh == 40 else { throw Failure("Slider image size") }
        return { x, y in
            guard let colour = bitmap.colorAt(x: Int(x * 2), y: Int(y * 2))?.usingColorSpace(.sRGB) else { return [] }
            return [colour.redComponent, colour.greenComponent, colour.blueComponent].map { Double($0) }
        }
    }
    let middle = 10.0, mark = 17.5, shoulder = 6.0
    let rest = try draw(56, edited: false), nudged = try draw(56.2, edited: true), moved = try draw(86, edited: true)
    let colour = try draw(86, edited: true, colors: [.red, .blue]), disabled = try draw(86, edited: true, look: ControlLook(enabled: false))
    let hover = try draw(56, edited: false, look: ControlLook(hovering: true)), focused = try draw(56, edited: false, look: ControlLook(focused: true))
    let panel = rest(1, 1)[0]
    func dark(_ sample: [Double]) -> Bool { abs(sample[0] - panel) < 0.03 }
    // The point aims at the default mark without touching it, and the track is the same on both sides.
    guard rest(56, middle)[0] > panel + 0.3, rest(56, mark)[0] > panel + 0.3, rest(56, 14)[0] > panel + 0.3, dark(rest(56, 16.5)),
          abs(rest(70, middle)[0] - rest(30, middle)[0]) < 0.02, dark(rest(60, shoulder)) else { throw Failure("Untouched slider") }
    guard nudged(56, middle)[0] > rest(56, middle)[0] + 0.1 else { throw Failure("Slightly moved slider") }
    // Edited and untouched handles cover the same pixels to the same degree, with and without a coloured track.
    func outline(_ sample: (Double, Double) -> [Double]) -> [Double] {
        let handle = sample(56, shoulder)[0] - panel
        return stride(from: 3.0, to: 17, by: 0.5).flatMap { y in
            // On the track's own rows only as far as the gap reaches.
            let reach = y >= middle - 1 && y < middle + 1 ? 51.5...60.0 : 48.0...63.5
            return stride(from: reach.lowerBound, through: reach.upperBound, by: 0.5).map { x in (sample(x, y)[0] - panel) / handle }
        }
    }
    let plain = outline(rest)
    for other in [nudged, try draw(56, edited: false, colors: [.gray, .gray]), try draw(56, edited: true, colors: [.gray, .gray])] {
        guard zip(plain, outline(other)).allSatisfy({ abs($0 - $1) < 0.06 }) else { throw Failure("Handles with different outlines") }
    }
    // The gap is there on both sides, also where the fill or a coloured track arrives.
    for (sample, x) in [(rest, 56.0), (nudged, 56), (moved, 86), (colour, 86)] {
        guard dark(sample(x - 4.5, middle)), dark(sample(x + 4, middle)) else { throw Failure("Gap between handle and track") }
    }
    guard moved(70, middle)[0] > 0.65, moved(40, middle)[0] < 0.5, moved(86, middle)[0] > 0.65, moved(56, mark)[0] > panel + 0.3,
          dark(moved(56, 14)) else {
        throw Failure("Moved slider")
    }
    guard colour(2, middle)[0] > colour(2, middle)[2], colour(110, middle)[2] > colour(110, middle)[0], colour(56, mark)[0] > panel + 0.3
    else { throw Failure("Coloured slider") }
    guard disabled(70, middle)[0] < 0.45, disabled(86, middle)[0] < 0.45 else { throw Failure("Disabled slider") }
    // Hover grows without passing for an edit. Focus is a ring with a gap.
    guard abs(hover(56, middle)[0] - rest(56, middle)[0]) < 0.02, hover(60, shoulder)[0] > panel + 0.3 else { throw Failure("Slider under the pointer") }
    guard dark(focused(60.5, shoulder)), focused(62.5, shoulder)[0] > 0.7 else { throw Failure("Focused slider") }
    for sample in [rest(56, middle), rest(30, middle), moved(70, middle), disabled(86, middle), focused(62.5, shoulder)]
    where Set(sample.map { Int(($0 * 255).rounded()) }).count != 1 {
        throw Failure("Slider greys must be neutral")
    }
}

/// Folders are added in place, whatever was open before them.
private func checkImportMode() throws {
    var mode = ImportMode()
    guard !mode.copy else { throw Failure("Import copies by default") }
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Import copies photos from a folder") }
    mode.open(removable: true)
    guard mode.copy else { throw Failure("Import adds photos from a card without copying them") }
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Import still copies after going from a card to a folder") }
    mode.choose(copy: true)
    mode.open(removable: false)
    guard mode.copy else { throw Failure("Import forgets that copies of a folder were asked for") }
    mode.open(removable: true)
    mode.open(removable: false)
    guard mode.copy else { throw Failure("A card makes Import forget the choice for folders") }
    mode.choose(copy: false)
    mode.open(removable: true)
    mode.choose(copy: true)
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Copy on a card counts as a choice for folders") }
    print("PASS Import adds folders in place, copies cards and keeps a chosen Copy")
}

/// Holding a panel's eye must change the photo, or there must be no eye.
@MainActor private func checkPanelPreview() throws {
    var edits = Edits()
    let titles = ["Basic", "Tone Curve", EditGroup.mixer.title, EditGroup.grayMixer.title, "Colour Grading", "Calibration", "Detail",
                  "Lens Corrections", "Transform", "Glow", "Grain", "Effects"]
    guard edits.lens, titles.allSatisfy({ withoutPanel($0, edits) == edits }) else { throw Failure("Panel eye on an untouched photo") }
    var raw = edits
    raw.white = WhiteBalance(4000, 12)
    guard withoutPanel("Lens Corrections", raw) == raw,
          withoutPanel("Basic", raw) == Edits() else { throw Failure("RAW panel preview") }
    edits.finishing = FinishingEdits()
    edits.finishing?.distortion = 20
    guard withoutPanel("Lens Corrections", edits).finishing?.distortion == 0 else { throw Failure("Manual lens preview") }
}

/// Whatever happens while an eye is held, the saved edits stay whole. Only the picture leaves the
/// panel out, and it ends by itself with the workspace, the photo, the window or the mouse button.
@MainActor private func checkHeldPanel(_ root: URL) throws -> Bool {
    let project = try Project.fixture(at: root.appending(path: "Held"))
    var first = try workspacePhoto(root.appending(path: "held-a.CR2"), bytes: Data([1]))
    first.edits.finishing = FinishingEdits()
    first.edits.finishing?.distortion = 15
    first.edits.exposure = 0.5
    var second = try workspacePhoto(root.appending(path: "held-b.CR2"), bytes: Data([2]))
    second.edits.exposure = -1
    second.edits.finishing = first.edits.finishing
    try project.save([first, second])
    guard hasSession else { return false }
    _ = NSApplication.shared
    for panel in ["Lens Corrections", "Basic"] {
        let lib = try Library(project: project.afterSaves())
        let undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        lib.select(second)
        lib.send(.develop)
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        lib.cancelPresentation()
        lib.select(first)
        let original = lib.photos.map(\.edits)

        func hold(_ name: String) throws {
            lib.heldPanel = panel
            guard let active = lib.active, lib.heldPanel == panel, lib.previewPhoto(active).edits == active.edits,
                  lib.cropPreview(active).edits == withoutPanel(panel, active.edits),
                  lib.cropPreview(active).edits != active.edits else { throw Failure("Held eye before \(name)") }
        }
        /// Never clears the state by hand. The step has to.
        func ends(_ name: String, _ action: () throws -> Void) throws {
            try hold(name)
            try action()
            guard lib.heldPanel == nil, lib.photos.allSatisfy({ lib.cropPreview($0).edits == $0.edits }) else { throw Failure("Held eye after \(name)") }
        }
        func edit(_ name: String, _ action: () -> Void) throws {
            try hold(name)
            undo.beginUndoGrouping()
            action()
            undo.endUndoGrouping()
            guard let active = lib.active, lib.error == nil, lib.draft == nil, active.edits.lens,
                  lib.previewPhoto(active).edits == active.edits,
                  try project.savedPhotos().first(where: { $0.id == active.id })?.edits == active.edits else { throw Failure("Saved edits during \(name)") }
        }
        func release() throws {
            guard let up = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else { throw Failure("No mouse event") }
            NSApp.sendEvent(up)
        }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for (name, key) in [("E", WorkspaceShortcut.loupe), ("F", .full), ("Option-Tab", .panels(all: false)), ("G", .grid)] {
            try ends(name) { guard lib.send(key) else { throw Failure("Key \(name)") } }
            lib.send(.develop)
        }
        try ends("the mouse button", release)
        try ends("a second window") { SecondaryPreview().toggle(lib) }
        try ends("losing focus") { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }
        try ends("closing the window") { window.close() }
        try ends("choosing another photo") { lib.select(second) }
        try ends("stepping to another photo") { lib.step(-1) }
        guard lib.current == first.id, lib.photos.map(\.edits) == original else { throw Failure("Edits after an eye was held") }

        guard let guides = Perspective.guided([
            .init(x: 0.2, y: 0, endX: 0.1, endY: 1),
            .init(x: 0.8, y: 0, endX: 0.9, endY: 1)
        ], aspect: 1.5) else { throw Failure("Missing guide correction") }
        try edit("Guides") {
            guard let active = lib.active else { return }
            lib.applyPerspective(guides, to: active)
        }
        guard let saved = lib.active?.edits, saved.finishing?.perspective == guides,
              withoutPanel("Transform", saved) == first.edits else { throw Failure("Guides changed another panel") }
        undo.undo()
        guard lib.photos.map(\.edits) == original else { throw Failure("Undo Guides changed the open photos") }
        guard try project.savedPhotos().map(\.edits) == original else { throw Failure("Undo Guides changed saved edits") }
        try ends("Undo Guides and release", release)

        try edit("rotate") { lib.change(lib.markTargets, editsOnly: true) { $0.edits.turns = 1 } }
        guard lib.heldPanel == panel, lib.active?.edits.turns == 1 else { throw Failure("Rotation while an eye is held") }
        try ends("rotate and release", release)
        try edit("a slider step") {
            guard let active = lib.active else { return }
            var edits = lib.previewPhoto(active).edits
            edits.contrast = 1.2
            lib.commit(active, edits)
        }
        guard lib.heldPanel == panel, lib.active?.edits.turns == 1, lib.active?.edits.exposure == 0.5 else { throw Failure("Slider step while an eye is held") }
        try ends("Before") { lib.before = true }
        lib.before = false
        try edit("Paste") { lib.paste() }
        guard lib.active?.edits.exposure == -1 else { throw Failure("Paste while an eye is held") }
        for _ in 0..<3 {
            try hold("Undo")
            undo.undo()
        }
        guard try project.savedPhotos().map(\.edits) == original else { throw Failure("Undo while an eye is held") }
        try hold("Redo")
        undo.redo()
        guard lib.active?.edits.turns == 1 else { throw Failure("Redo while an eye is held") }
        undo.undo()
        try ends("Undo and release", release)
    }
    return true
}

/// Reopen the settings Add saves for each format. The crop has a mark of its own.
@MainActor private func checkDevelopedMark(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Developed mark")
    let formats = Imaging.raw + ["jpg", "dng"]
    let photos = try formats.enumerated().map { i, ext in
        var photo = try workspacePhoto(folder.appending(path: "\(i).\(ext)"), bytes: Data([UInt8(i)]),
                                       camera: i == formats.count - 1 ? "iPhone 18 Pro" : "")
        photo.edits = photo.initialEdits
        return photo
    }
    try Project.fixture(at: folder).save(photos)
    let saved = try Project.fixture(at: folder).loadUpdated()
    guard saved.count == photos.count else { throw Failure("Lost a photo on reopening") }
    for var photo in saved {
        guard !photo.developed, !photo.frameDescription(issue: nil, export: nil).contains("Developed") else {
            throw Failure("An untouched \(photo.format) is marked as developed")
        }
        photo.edits.crop = .square
        guard !photo.developed else { throw Failure("A crop also gets the Develop mark") }
        var copy = photo.copyVersion()
        if copy.isRaw { copy.edits.finishing?.chroma = 0 }
        else { copy.edits.exposure = 1 }
        guard copy.developed, !photo.developed else { throw Failure("Missing edit on a virtual copy") }
        copy.edits = copy.initialEdits
        guard !copy.developed else { throw Failure("Reset leaves the Develop mark") }
        copy.edits.tint = 0
        copy.edits.vibrance = 0
        copy.edits.basic = BasicEdits()
        copy.edits.curves = CurveEdits()
        copy.edits.colour = ColourEdits()
        copy.edits.colour?.mixer["Blue"] = ColourControl()
        copy.edits.colour?.primaries["Red"] = ColourControl()
        copy.edits.colour?.grading["Global"] = ColourControl()
        copy.edits.colour?.grayMixer = ["Green": 0]
        if !copy.isRaw { copy.edits.finishing = FinishingEdits() }
        copy.edits.glow = GlowList(sg_glow_list())
        copy.edits.masks = MaskRecord(json: #"{"version":1,"masks":[]}"#)
        guard !copy.developed else { throw Failure("Empty settings mark a \(copy.format) as developed") }
        copy.edits.masks = MaskRecord(json: #"{"version":1,"masks":[{"id":"own","components":[]}]}"#)
        guard !copy.developed else { throw Failure("An empty mask marks a photo as developed") }
        copy.edits.masks = MaskRecord(json: """
        {"version":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0,0],"end":[0,1]}}}]}]}
        """)
        guard copy.developed else { throw Failure("A mask alone has no Develop mark") }
    }
    return true
}

/// What VoiceOver finds in the marks around a photo.
@MainActor private func checkMarkLabels() throws -> Bool {
    let labels = try spokenLabels(HStack {
        FlagMark(flag: .pick)
        FlagMark(flag: .reject)
        Glyph(.crop, label: "Cropped")
        Glyph(.adjust, label: "Developed")
        Glyph(.grid)
    }, size: CGSize(width: 200, height: 40))
    guard let labels else { return false }
    guard labels == ["Picked", "Rejected", "Cropped", "Developed"] else { throw Failure("Labels on photo marks: \(labels)") }
    return true
}

/// What VoiceOver finds in a view, or nil without a GUI session.
@MainActor private func spokenLabels(_ view: some View, size: CGSize) throws -> [String]? {
    guard hasSession else { return nil }
    let spoken = try SpokenView(view, size: size)
    defer { spoken.close() }
    return spoken.labels
}

@MainActor private func checkContrast(_ root: URL) throws {
    func luminance(_ colour: Color) -> Double {
        let resolved = colour.resolve(in: EnvironmentValues())
        return 0.2126 * Double(resolved.linearRed) + 0.7152 * Double(resolved.linearGreen) + 0.0722 * Double(resolved.linearBlue)
    }
    func ratio(_ text: Color, _ surface: Color) -> Double {
        let pair = [luminance(text), luminance(surface)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
    let contrast = Contrast.shared
    defer { contrast.increased = false }
    // White is for photographs.
    guard ratio(.active, .panel) < 13, luminance(.activeFill) < luminance(.active) else { throw Failure("Interface greys too bright") }
    for increased in [false, true] {
        contrast.increased = increased
        try checkFilmstrip(root, ratio: ratio)
        let pairs: [(Color, [Color])] = [
            (.quietInk, [.well, .panel, .control]),
            (.restInk, [.well, .panel, .control, .controlHover, .selected]),
            (.ink, [.well, .panel, .control, .controlHover, .selected]),
            (.active, [.panel, .selected, .mount]), (.warning, [.well, .panel, .selected]), (.danger, [.well, .panel])
        ]
        // Marks and lines that carry meaning need three to one.
        for (name, mark, surface) in [("Button that deletes", .mountedDanger, .controlHover), ("Checkbox and field", .controlEdge, .panel), ("Focus ring", .active, .well),
                                      ("Slider track", .rail, .panel), ("Slider track under the pointer", .railHover, .panel)] as [(String, Color, Color)] where ratio(mark, surface) < 3 {
            throw Failure("\(name) below 3 to 1")
        }
        guard luminance(.railHover) > luminance(.rail), luminance(.rail) < luminance(.quietInk) else { throw Failure("Slider track too bright") }
        for (text, surfaces) in pairs where surfaces.contains(where: { ratio(text, $0) < 4.5 }) {
            throw Failure("Text contrast below 4.5 to 1")
        }
    }
    contrast.increased = false
    // An inactive control must not pass for one that is only untouched.
    let usable = ratio(.restInk, .panel), inactive = ratio(.disabledInk, .panel)
    contrast.increased = true
    guard ratio(.restInk, .panel) > usable, usable >= 6, usable > 2.5 * inactive else { throw Failure("Increase Contrast or disabled text") }
}

class PointerWindow: NSWindow {
    convenience init(height: CGFloat) {
        self.init(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: height), styleMask: .borderless, backing: .buffered, defer: false)
    }

    var key = true
    var mouse = CGPoint(x: -10, y: -10)
    /// What macOS says about the button, whether or not the release arrived.
    private var buttonDown = false
    override var isKeyWindow: Bool { key }
    override var mouseLocationOutsideOfEventStream: NSPoint { mouse }

    /// While SwiftUI follows a drag, or could still see a tap, macOS 27 drops every key before a key monitor or
    /// the menu can see it. AppKit is asked right after the press and the answer holds for the whole drag, so each
    /// key counts as one that comes straight after the press. AppKit itself forgets with the first movement sent
    /// from here, but not in the app.
    private(set) var dropsKeys = false
    private static func appKitDropsKeys() -> Bool {
        let name = NSSelectorFromString("_isSuppressingKeyEquivalentsDueToActiveGestureRecognizers")
        guard let method = class_getClassMethod(NSApplication.self, name) else { return false }
        typealias Question = @convention(c) (AnyClass, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Question.self)(NSApplication.self, name)
    }

    /// The button comes up while something else has the mouse, such as an alert, and this window never hears of it.
    func loseRelease() { (buttonDown, dropsKeys) = (false, false) }

    /// Gives a key to the key monitor. False leaves it to the menu or the window. Every check has to come through
    /// here, so that none can rely on a key that never arrives in the app. The key goes straight to the monitor's
    /// handler, so whether macOS 27 really delivers it can only be seen by hand in the app.
    func handles(_ event: NSEvent, in lib: Library) throws -> Bool {
        lib.keyboard.buttonDown = { [weak self] in self?.buttonDown == true }
        guard !dropsKeys else { throw Failure("macOS drops key \(event.keyCode) while this drag is held") }
        return lib.keyboard.view?.handle?(event) == true
    }

    /// Dates the next events later, so that a click counts as one of its own and nobody waits for the time of a double-click.
    private var ahead = 0.0
    func passDoubleClickTime() { ahead += NSEvent.doubleClickInterval + 0.05 }

    /// `count` is what the system says about a click: two for the second one at the same place in quick succession.
    func send(_ type: NSEvent.EventType, at point: CGPoint, count: Int = 1, modifiers: NSEvent.ModifierFlags = []) throws {
        mouse = point
        // Before macOS 26 its press waits for a release that would come only after it.
        if type == .leftMouseDown, contentView?.hitTest(point) is NSButton { throw Failure("macOS draws the button at \(point). Give it a style of the app") }
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime + ahead,
            windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { throw Failure("No mouse event") }
        // The app's own queue makes it the current event, as in the app. On macOS 26 the queue can turn
        // the place in the window into the one on the screen, so the window gets the original.
        NSApp.postEvent(event, atStart: true)
        _ = NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue), until: nil, inMode: .default, dequeue: true)
        guard let current = NSApp.currentEvent, current.type == type, current.windowNumber == windowNumber, current.clickCount == count else {
            throw Failure("The mouse event got lost")
        }
        sendEvent(event)
        if type == .leftMouseDown { (buttonDown, dropsKeys) = (true, Self.appKitDropsKeys()) } else if type == .leftMouseUp { loseRelease() }
    }

    func click(_ point: CGPoint, count: Int = 1, modifiers: NSEvent.ModifierFlags = [], held: () throws -> Void = {}) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            try send(type, at: point, count: count, modifiers: modifiers)
            try nextTurn("The window did not process the click")
            contentView?.layoutSubtreeIfNeeded()
            if type == .leftMouseDown { try held() }
        }
    }

    /// The pointer without a button. SwiftUI only listens after it came in through the view's own tracking area.
    private var entered = false
    func point(_ point: CGPoint) throws {
        mouse = point
        let time = ProcessInfo.processInfo.systemUptime
        // We send straight to the host. Hit-test the new position as the window would before dispatch.
        guard let host = contentView, host.hitTest(point) != nil, let area = host.trackingAreas.first,
              let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: point, modifierFlags: [], timestamp: time, windowNumber: windowNumber, context: nil,
                                                 eventNumber: 0, trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil),
              let move = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: time, windowNumber: windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 0, pressure: 0) else { throw Failure("No pointer") }
        if !entered { host.mouseEntered(with: enter) }
        entered = true
        host.mouseMoved(with: move)
    }

    /// Clicks a slider's name, which gives it the keyboard and + and −. Works however small the window is.
    func clickName(_ row: SliderRow.Place, _ title: String, count: Int = 1, in lib: Library) throws {
        row.scrollToVisible(row.bounds)
        try nextTurn("The panel did not scroll to \(title)")
        contentView?.layoutSubtreeIfNeeded()
        let place = row.convert(row.bounds, to: nil)
        try click(CGPoint(x: place.minX + 40, y: place.midY), count: count)
        // Tab may follow at once, long before the time for a second click is over.
        try waitFor("A click on the name of \(title) at \(place) does not focus it") {
            lib.keyboard.asked == nil && lib.keyboard.panelRows().map { $0.rows[$0.focused] === row } == true
        }
    }
}

// The window is never shown. It only says where the mouse is and whether it is active.
/// Windows need somebody logged in at the screen.
var hasSession: Bool { CGSessionCopyCurrentDictionary() != nil }

@MainActor private func checkPointer() throws -> Bool {
    guard hasSession else { return false }
    _ = NSApplication.shared
    let window = PointerWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: .borderless,
                               backing: .buffered, defer: false)
    func add(_ y: CGFloat) -> PointerView {
        let view = PointerView()
        view.frame = CGRect(x: 0, y: y, width: 80, height: 20)
        window.contentView?.addSubview(view)
        return view
    }
    func expect(_ cursor: NSCursor, _ step: String) throws {
        guard NSCursor.current === cursor else { throw Failure("Pointer after \(step)") }
    }
    let first = add(0), second = add(20), away = window.mouse, event = NSEvent()
    NSCursor.arrow.set()
    first.show(.resizeLeftRight, held: false)
    second.show(.resizeLeftRight, held: false)
    try expect(.arrow, "a view appeared away from the mouse")

    window.mouse = CGPoint(x: 40, y: 10)
    first.mouseEntered(with: event)
    try expect(.resizeLeftRight, "entering a slider")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    first.mouseExited(with: event)
    try expect(.resizeLeftRight, "a late exit from the slider before")
    window.mouse = away
    second.mouseExited(with: event)
    try expect(.arrow, "leaving a slider")

    first.show(.closedHand, held: true)
    first.mouseExited(with: event)
    try expect(.closedHand, "dragging outside")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    try expect(.closedHand, "dragging over another slider")
    window.mouse = away
    first.show(.openHand, held: false)
    try expect(.arrow, "release")

    first.show(.closedHand, held: true)
    first.show(nil, held: false)
    try expect(.arrow, "a sheet disabled the drag")

    first.show(.closedHand, held: true)
    window.key = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    try expect(.arrow, "the window lost focus in a drag")
    first.mouseMoved(with: event)
    try expect(.arrow, "a move in an inactive window")
    window.key = true
    first.mouseMoved(with: event)
    try expect(.closedHand, "the drag resumed")
    first.removeFromSuperview()
    try expect(.arrow, "the view went away in a drag")
    return true
}

func workspacePhoto(_ url: URL, bytes: Data, camera: String = "", width: Int = 1, height: Int = 1,
                    iso: Double? = nil, version: Int = Rendering.current, orientation: Int? = 1, keywords: [String]? = nil) throws -> Photo {
    var record: [String: Any] = [
        "url": url.absoluteString, "digest": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        "width": width, "height": height, "camera": camera, "lens": "", "capture": "2026:04:20 05:12:09", "settings": "",
        "tags": [], "correctable": false, "flag": "none", "rating": 0, "photographer": "",
        "albums": ["Set"], "rendering": ["version": version], "edits": try JSONSerialization.jsonObject(with: JSONEncoder().encode(Edits()))
    ]
    record["creditKeywords"] = keywords
    record["exifOrientation"] = orientation
    if let iso { record["exif"] = ["iso": iso] }
    return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
}

@MainActor private func checkInterruptedUpdate(_ parent: URL) throws {
    let root = parent.appending(path: "Update checks")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let file = root.appending(path: "Interrupted.flowstate")
    let prior = try Project.open(file, cache: root, create: true, rendering: 3)
    let first = try workspacePhoto(root.appending(path: "a.jpg"), bytes: Data([1]), version: 3)
    var second = try workspacePhoto(root.appending(path: "b.jpg"), bytes: Data([2]), width: 3000, height: 2000, version: 3)
    second.edits.finishing = FinishingEdits()
    second.edits.finishing?.grain = 40
    second.albums.insert("Print")
    try prior.save([first, second])
    let before = try Library(project: prior)
    before.select(second)
    before.targetCollection = "Print"
    before.savePosition()
    func open() throws -> Library { try Library(project: Project.open(file, cache: root)) }
    let updated = try open()
    guard updated.upgrade?.slots == [1] else { throw Failure("The update missed the edited photo") }
    // Stop after committing the update, before the user sees the notice.
    let next = try open()
    var lost = [String]()
    if updated.current != second.id || updated.targetCollection != "Print" { lost.append("selection or target") }
    if next.upgrade?.backup != updated.upgrade?.backup || next.upgrade?.slots != [1] { lost.append("notice") }
    guard lost.isEmpty else { throw Failure("Interrupted update lost " + lost.joined(separator: ", ")) }
    // Another build with the same rendering version can remove a photo before dismissal.
    _ = try Project.open(file, cache: root).remove([first])
    let reopened = try open()
    guard reopened.upgrade?.slots == [0] else { throw Failure("Review points to the wrong photo") }
    let stage = try Stage(reopened)
    defer { stage.close() }
    let away = root.appending(path: "Moved.flowstate")
    try FileManager.default.moveItem(at: file, to: away)
    try stage.click("Show photos")
    guard reopened.visible.map(\.id) == [second.id] else { throw Failure("Lost After update") }
    try waitFor("The dismissal missed the save queue") { stage.spoken.contains("Try Again") }
    try FileManager.default.moveItem(at: away, to: file)
    try stage.click("Try Again")
    _ = try reopened.project.afterSaves()
    let restarted = try open()
    guard restarted.upgrade == nil, restarted.current == second.id, restarted.targetCollection == "Print" else {
        throw Failure("Interrupted dismissal lost the previous selection or target, or restored the notice")
    }

    // Locate Original keeps the entry. A duplicate at the old path is a different entry.
    let reuse = root.appending(path: "Reuse.flowstate")
    try Project.open(reuse, cache: root, create: true, rendering: 3).save([second])
    let writer = try Project.open(reuse, cache: root)
    guard let edited = try writer.loadUpdated().first, writer.upgrade?.slots == [0] else {
        throw Failure("Expected an edited photo in After update")
    }
    let moved = root.appending(path: "moved.jpg")
    try Data([2]).write(to: moved)
    _ = try writer.relinkForCheck(edited, to: moved)
    try writer.save([workspacePhoto(second.url, bytes: Data([2]))])
    let located = try Library(project: Project.open(reuse, cache: root))
    guard located.upgrade?.slots == [0], located.photos.first?.url == moved.resolvingSymlinksInPath() else {
        throw Failure("After update did not follow the edited photo through Locate Original")
    }
    // Another connection can reuse a deleted row number.
    _ = try writer.remove(located.photos)
    let replacement = try workspacePhoto(second.url, bytes: Data([99]))
    try Project.open(reuse, cache: root).save([replacement])
    let replaced = try Library(project: Project.open(reuse, cache: root))
    guard replaced.photos.map(\.digest) == [replacement.digest], replaced.upgrade?.slots == [] else {
        throw Failure("After update includes a different photo added at the removed photo’s path")
    }
}

@MainActor private func checkUpdatedPhotos(_ root: URL) throws {
    let db = try Project.fixture(at: root.appending(path: "Upgrade"))
    var negative = try workspacePhoto(root.appending(path: "offline.raf"), bytes: Data([1]), version: 2)
    negative.edits.exposure = 1
    let original = try workspacePhoto(root.appending(path: "untouched.jpg"), bytes: Data([2]), version: 2)
    var copy = original
    copy.virtualCopy = "Proof"
    copy.edits.exposure = 0.5
    var lens = negative
    lens.virtualCopy = "Uncorrected"
    lens.edits = Edits()
    lens.edits.lens = false
    let models = [("Canon EOS 5D Mark IV", "CR2"), ("Canon EOS R6 Mark III", "CR3"), ("LEICA Q3", "DNG"),
                  ("NIKON ZR", "NEF"), ("ILCE-7M4", "ARW"), ("RICOH GR III       ", "DNG"), ("iPhone 18 Pro", "DNG")]
    let untouched = try models.enumerated().map { index, camera in
        try workspacePhoto(root.appending(path: "untouched-\(index).\(camera.1)"), bytes: Data([UInt8(3 + index)]),
                           camera: camera.0, version: 2)
    }
    let online = try workspacePhoto(root.appending(path: "unseen.dng"), bytes: Data([11]), camera: "Unlisted", version: 2)
    try Data([11]).write(to: online.url)
    try db.save([negative, original, copy, lens] + untouched + [online])
    let lib = try Library(project: db)
    guard let upgrade = lib.upgrade, upgrade.count == 11, upgrade.changedRAW.count == 8, online.uncheckedDNG,
          upgrade.rawReview.count == 2, FileManager.default.fileExists(atPath: upgrade.backup.path)
    else { throw Failure("Missing backup or affected photos") }
    lib.showUpdated()
    guard Set(lib.visible.map(\.id)) == Set([negative.id, copy.id, lens.id, online.id] + untouched.map(\.id)) else { throw Failure("Incorrect update selection") }
    lib.scope = .rawReview
    guard Set(lib.visible.map(\.id)) == [negative.id, lens.id] else { throw Failure("Wrong camera review") }
    lib.scope = .all
    var settings = Edits()
    settings.exposure = 2
    lib.showOriginalIssues([negative.url: .offline])
    lib.apply(settings, raw: true, to: [negative.id, lens.id, online.id], groups: [.exposure])
    guard try db.savedPhotos().last?.edits.exposure == 2, lib.photos[0].edits.exposure == 1,
          lib.photos[3].edits == lens.edits, lib.status.contains(PhotoCount(files: 2, pairs: 0).short) else {
        throw Failure("Paste missed a connected RAW before its first thumbnail or changed an offline RAW")
    }
    lib.scope = .updated
    lib.select(negative)
    lib.commit(negative, Edits(), reset: true)
    lib.selected = [negative.id, copy.id]
    lib.change(editsOnly: true) { $0.edits.exposure = -1 }
    lib.change { $0.rating = 4 }
    let next = try Library(project: db.afterSaves())
    guard next.upgrade == nil, next.photos.prefix(4).map(\.edits.exposure) == [1, 0, -1, 0],
          next.photos.prefix(4).map(\.rating) == [4, 0, 4, 0] else { throw Failure("An unreadable original lost its edits") }
}

@MainActor private func checkAddDialogues(_ root: URL, files: [URL]) throws {
    var failures = [String]()
    for sheet in [Sheet.syncSettings, .copySettings, .export] {
        let project = try Project.fixture(at: root.appending(path: UUID().uuidString))
        let lib = try Library(project: project)
        defer { lib.stopMonitoring() }
        lib.ingest(files, destination: nil, photographer: "")
        try waitFor("Add did not list three pending photos") {
            lib.photos.suffix(3).filter(\.needsDetails).count == 3 || lib.job == nil
        }
        let pending = lib.photos.suffix(3)
        guard let source = pending.first, pending.count == 3, pending.allSatisfy(\.needsDetails) else {
            throw Failure("No pending photos for \(sheet)")
        }
        let ids = Set(pending.map(\.id))
        lib.change([source.id], editsOnly: true) { $0.edits.exposure = 1 }
        _ = lib.select(ids, current: source.id)
        lib.sheet = sheet
        let opened = lib.selection
        guard lib.sheet == sheet, Set(opened.map(\.id)) == ids, opened.allSatisfy(\.needsDetails) else {
            throw Failure("Could not open \(sheet) during Add")
        }
        try waitFor("Add did not finish behind \(sheet)") { lib.job == nil }
        guard let verified = lib.active, verified.id == source.id, verified.digest != source.digest,
              lib.selection.count == 3, !lib.selection.contains(where: \.needsDetails) else {
            throw Failure("Add did not verify the three selected photos")
        }
        if sheet == .export {
            let previous = lib.previousExport
            defer { lib.previousExport = previous }
            // Use the photos seen on opening, before Add replaced their temporary digests.
            let folder = root.appending(path: "Export from Add")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let batch = try result("Preparing export during Add") {
                try await lib.worker.prepareExport(opened, project: lib.photos, folder: folder, options: ExportOptions(),
                                                   journal: Project.Journal(project))
            }
            lib.export(batch)
            try waitFor("Export after Add") { lib.job == nil }
            if try FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0.hasSuffix(".jpg") }).count != 3 {
                failures.append("Export lost photos after Add")
            }
        } else {
            let kept = Set(lib.sheetSelection.map(\.id)) == ids && lib.sheetSource?.digest == verified.digest
            lib.confirmSettings([.exposure])
            let applied = sheet == .syncSettings ? lib.selection.allSatisfy { $0.edits.exposure == 1 }
                : lib.copied?.source.digest == verified.digest && lib.copied?.source.edits.exposure == 1
            if !kept || !applied || lib.sheet != nil { failures.append("\(sheet) lost photos after Add") }
        }
    }
    if !failures.isEmpty { throw Failure(failures.joined(separator: ", ")) }
}

@MainActor private func checkReferenceEdits(_ root: URL) throws {
    let folder = root.appending(path: "References")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8,
                                  samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    memset(bitmap.bitmapData!, 80, bitmap.bytesPerRow * 48)
    let bytes = bitmap.representation(using: .jpeg, properties: [:])!
    let files = try (1...30).map { i in
        let file = folder.appending(path: "frame-\(i).jpg")
        try (bytes + Data([UInt8(i)])).write(to: file)
        return file
    }
    let project = try Project.fixture(at: root.appending(path: "ReferencesProject"))
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    let last = files[29]
    let original = try Data(contentsOf: last)
    let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
    lib.ingest(files, destination: nil, photographer: "")
    try waitFor("Add did not publish the pending photos") { lib.visible.count == files.count || lib.job == nil }
    guard let pending = lib.visible.first(where: { $0.id == PathKey(last.path) }), pending.digest != hash else {
        throw Failure("Add finished without an editable pending photo")
    }
    lib.select(pending)
    lib.change {
        $0.rating = 4
        $0.edits.exposure = 1.25
        $0.photographer = "Assistant"
        $0.copyright = "Studio"
        $0.editKeywords("Proof", replacing: [])
    }
    lib.send(.develop)
    lib.preview(.profile(.mono))
    guard let active = lib.active, lib.previewEdits(for: active)?.profile == .mono else { throw Failure("No preview during Add") }
    try waitFor("Add did not finish verifying the edited photo") { lib.job == nil }
    defer { lib.stopMonitoring() }
    _ = try lib.project.afterSaves()
    let saved = try Project.fixture(at: root.appending(path: "ReferencesProject")).load()
    guard lib.current == PathKey(last.path), saved.count == files.count,
          let photo = saved.first(where: { $0.id == PathKey(last.path) }), photo.digest == hash, !photo.needsDetails,
          photo.width == 64, photo.rating == 4, photo.edits.exposure == 1.25,
          photo.photographer == "Assistant", photo.copyright == "Studio", photo.keywords == ["Proof"],
          try FileManager.default.contentsOfDirectory(atPath: folder.path).count == files.count,
          try Data(contentsOf: last) == original else { throw Failure("Add lost a pending photo or its edits") }
    guard saved.map(\.url) == files else { throw Failure("An early rating changed export order after reopening") }
    guard lib.previewEdits(for: photo) == nil else { throw Failure("Add kept a preview of the provisional photo") }
    undo.undo()
    guard lib.active?.rating == 0, lib.active?.keywords == [], lib.active?.copyright == nil, lib.active?.digest == hash, lib.active?.width == 64 else {
        throw Failure("Undo replaced the verified identity with the provisional one")
    }
    let savedCredit = try project.savedPhotos().last?.photographer
    let creditUndone = lib.active?.photographer == "" && savedCredit == ""
    undo.redo()
    guard lib.active?.rating == 4, lib.active?.photographer == "Assistant", lib.active?.keywords == ["Proof"],
          lib.active?.digest == hash else { throw Failure("Redo lost the verified edit") }
    for undoFirst in [false, true] {
        let projectHome = root.appending(path: UUID().uuidString)
        let interrupted = try Library(project: Project.fixture(at: projectHome))
        defer { interrupted.stopMonitoring() }
        let history = UndoManager()
        interrupted.undo = history
        interrupted.ingest(files, destination: nil, photographer: "")
        try waitFor("Add did not publish the last pending photo") { interrupted.photos.last?.url == last || interrupted.job == nil }
        guard let item = interrupted.photos.last, item.url == last, item.needsDetails else { throw Failure("No unfinished photo to cancel") }
        interrupted.select(item)
        interrupted.change { $0.rating = 5 }
        // Stop before the nested run loop can finish reading the last frame.
        interrupted.job?.cancel()
        guard interrupted.job != nil, interrupted.photos.last?.rating == 5 else { throw Failure("Lost an edit during Add") }
        // Only the crash case waits. The other case must send Undo before
        // cancellation can discard unedited placeholders.
        if !undoFirst {
            _ = try interrupted.project.afterSaves()
            guard try Project.fixture(at: projectHome).load().contains(where: { $0.needsDetails && $0.rating == 5 }) else {
                throw Failure("Lost an edit before Add completed")
            }
            // Open a separate copy of the saved project, as after a crash.
            let copy = root.appending(path: UUID().uuidString)
            let saved = try Project.fixture(at: copy)
            let savedFirst = try workspacePhoto(files[0], bytes: Data(contentsOf: files[0]))
            try saved.save([savedFirst] + interrupted.photos.filter(\.hasPendingEdits))
            let prior = try Library(project: saved)
            prior.job?.cancel()
            prior.select(item)
            prior.send(.develop)
            prior.savePosition()
            let reopened = try Library(project: Project.fixture(at: copy))
            defer { reopened.stopMonitoring() }
            guard reopened.job != nil, reopened.develop, reopened.active?.id == item.id,
                  reopened.active?.needsDetails == true else { throw Failure("Missing pending selection on reopen") }
            reopened.select(savedFirst)
            try waitFor("Add did not finish after reopening") { reopened.job == nil }
            guard reopened.current == savedFirst.id, reopened.selected == [savedFirst.id],
                  reopened.cull(.rate(3, advance: false)), try reopened.project.savedPhotos().map(\.rating) == [3, 5],
                  let recovered = try reopened.project.savedPhotos().last, recovered.digest == hash, !recovered.needsDetails else {
                throw Failure("Finishing Add lost a saved rating or changed the restored selection")
            }
            print("PASS finishing Add preserves the next selection while the restored photo loads")
        }
        if undoFirst {
            history.undo()
            _ = try interrupted.project.afterSaves()
            guard try !Project.fixture(at: projectHome).load().contains(where: \.needsDetails) else {
                throw Failure("Undo kept an unedited provisional photo")
            }
        }
        try waitFor("Cancelling Add did not finish") { interrupted.job == nil }
        _ = try interrupted.project.afterSaves()
        let kept = try Project.fixture(at: projectHome).load()
        let unfinished = kept.filter(\.needsDetails)
        guard kept.map(\.id) == interrupted.photos.map(\.id),
              unfinished.map(\.url) == (undoFirst ? [] : [last]) else {
            throw Failure("Cancelling Add lost a saved photo or kept an untouched placeholder")
        }
        if undoFirst {
            guard !history.canRedo else { throw Failure("Redo kept a discarded photo") }
        } else {
            guard unfinished.first?.rating == 5 else { throw Failure("Cancelling Add lost a rating") }
            interrupted.resumeAdding(from: folder)
            try waitFor("Reconnected Add did not finish") { interrupted.job == nil }
            guard interrupted.job == nil, let recovered = try interrupted.project.savedPhotos().last,
                  recovered.digest == hash, recovered.rating == 5, !recovered.needsDetails else {
                throw Failure("Reconnecting did not finish the edited photo")
            }
            history.undo()
            guard try interrupted.project.savedPhotos().last?.rating == 0 else { throw Failure("Lost Undo after reconnection") }
        }
    }
    try checkAddDialogues(root, files: files)
    guard creditUndone else { throw Failure("Undo kept the credit assigned during Add") }
    if let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_CARD"] {
        let card = URL(fileURLWithPath: path)
        guard let dcim = CardImport.cameraFolder(on: card) else { throw Failure("Missing test DCIM") }
        let folder = dcim.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "only.jpg")
        try original.write(to: file, options: .withoutOverwriting)
        func originals() throws -> Set<String> {
            guard let entries = FileManager.default.enumerator(at: card, includingPropertiesForKeys: [.fileSizeKey]) else {
                throw Failure("Cannot check the test volume")
            }
            var matches = Set<String>()
            for case let url as URL in entries where (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == original.count {
                if try Data(contentsOf: url) == original { matches.insert(url.path) }
            }
            return matches
        }
        let before = try originals()
        lib.ingest([file], destination: nil, photographer: "")
        try waitFor("Add from the test card did not finish") { lib.job == nil }
        guard lib.job == nil, try originals() == before, before == [file.path],
              try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["only.jpg"],
              try project.savedPhotos().contains(where: { $0.url == file && $0.digest == hash }) else {
            throw Failure("Add duplicated an original on the volume or lost its reference")
        }
        print("PASS Add left exactly one original in the folder and on the test volume")
    }
}

@MainActor private func checkCompareImport(_ root: URL) throws -> Bool {
    let files = (1...3).map { root.appending(path: "References/frame-\($0).jpg") }
    let folder = root.appending(path: "CompareCopy")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for destination in [nil, folder] {
        let db = try Project.fixture(at: root.appending(path: UUID().uuidString))
        var frames = try files.prefix(2).map { try workspacePhoto($0, bytes: Data(contentsOf: $0)) }
        frames[0].edits.exposure = 1
        try db.save(frames)
        let lib = try Library(project: db)
        defer { lib.stopMonitoring() }
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        guard lib.send(.comparePhotos), let pair = lib.comparison else { throw Failure("Missing comparison") }
        lib.ingest([files[2]], destination: destination, photographer: "")
        try waitFor("Import did not finish in Compare") { lib.job == nil }
        lib.paste()
        lib.sheet = .export
        guard lib.error == nil, lib.comparison === pair, lib.active?.id == frames[1].id,
              lib.sheet == .export, lib.selection.map(\.id) == [frames[1].id], try db.savedPhotos().map(\.edits.exposure) == [1, 1, 0] else {
            throw Failure("Compare pasted or exported a different photo after import")
        }
        lib.sheet = nil
        if destination == nil {
            let broken = root.appending(path: "unreadable.jpg")
            try Data([1]).write(to: broken)
            lib.filter = SavedFilter(name: "", stars: 0, exact: true)
            lib.change { $0.rating = 2 }
            lib.ingest([broken], destination: nil, photographer: "")
            try waitFor("Failed Add did not end") { lib.job == nil }
            guard lib.error != nil, lib.photos.count == 3, lib.comparison === pair, lib.selection.map(\.id) == [frames[1].id] else {
                throw Failure("Discarding an unreadable import lost the filtered candidate")
            }
            lib.cancelPresentation()
            lib.send(.loupe)
            guard lib.loupe, lib.active?.id == frames[1].id else { throw Failure("Loupe lost the candidate") }
            lib.send(.grid)
            guard lib.active?.id == frames[0].id else { throw Failure("Grid kept a hidden selection") }
        }
    }
    return true
}

@MainActor private func checkAddInterruption(_ root: URL) throws {
    let fm = FileManager.default
    let bytes = try Data(contentsOf: root.appending(path: "References/frame-1.jpg"))
    let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    for cancel in [true, false] {
        let folder = root.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let files = try (0..<64).map { index in
            let file = folder.appending(path: "\(index).jpg")
            try bytes.write(to: file)
            return file
        }
        let db = try Project.fixture(at: root.appending(path: UUID().uuidString))
        let lib = try Library(project: db)
        defer { lib.stopMonitoring() }
        lib.ingest(files, destination: nil, photographer: "")
        try waitFor("Add did not start committing photos") {
            lib.incoming?.added.isEmpty == false && lib.photos.last?.needsDetails == true || lib.job == nil
        }
        guard let count = lib.incoming?.added.count, count > 0, count < files.count,
              lib.unfinished?.left == files.count - count, let last = lib.photos.last, last.needsDetails else {
            throw Failure("Add reports \(lib.unfinished?.left ?? -1) left after saving \(lib.incoming?.added.count ?? -1) of \(files.count)")
        }
        lib.mark({ $0.rating = 4 }, on: [last.id])
        // Let reads finish out of order while the project owner is busy.
        if cancel { lib.stopJob() }
        else { try fm.moveItem(at: folder, to: root.appending(path: UUID().uuidString)) }
        try waitFor("Interrupted Add did not finish") { lib.job == nil }
        let saved = try db.savedPhotos()
        guard saved.map(\.id) == lib.photos.map(\.id),
              saved.dropLast().map(\.url) == Array(files.prefix(count)),
              saved.dropLast().allSatisfy({ $0.digest == hash && !$0.needsDetails }),
              saved.last?.id == last.id, saved.last?.needsDetails == true, saved.last?.rating == 4,
              lib.unfinished == nil, cancel ? lib.error == nil : lib.error?.contains("Can’t read the original.") == true else {
            throw Failure(cancel ? "Stop lost an edit or admitted an outstanding read" : "Add accepted a disconnected photo or lost an edit")
        }
    }
}

private enum Interruption { case cancel, abandon, move }

@MainActor private func checkInterruptedMarks(_ root: URL, _ interruption: Interruption) throws -> Bool {
    let db = try Project.fixture(at: root.appending(path: UUID().uuidString))
    let first = try workspacePhoto(root.appending(path: "prior.jpg"), bytes: Data([1]))
    try db.save([first])
    let lib = try Library(project: db)
    defer { lib.stopMonitoring() }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    func rate(_ ids: Set<Photo.ID>, _ stars: Int) {
        undo.beginUndoGrouping()
        lib.mark({ $0.rating = stars }, on: ids)
        undo.endUndoGrouping()
    }
    rate([first.id], 1)
    let files = (1...30).map { root.appending(path: "References/frame-\($0).jpg") }
    let last = files[29], moved = root.appending(path: last.lastPathComponent)
    lib.ingest(files, destination: nil, photographer: "")
    try waitFor("Add did not publish a photo to rate") { lib.photos.last?.url == last || lib.job == nil }
    guard let pending = lib.photos.last, pending.url == last, pending.needsDetails else { throw Failure("Expected an unfinished photo") }
    rate([first.id, pending.id], 5)
    if interruption == .move {
        try FileManager.default.moveItem(at: last, to: moved)
        defer { try? FileManager.default.moveItem(at: moved, to: last) }
        try waitFor("Add did not report the missing file") { lib.job == nil }
        guard lib.error?.contains(last.path) == true,
              let live = lib.photos.last, live.id == pending.id, live.needsDetails, live.rating == 5,
              let saved = try db.savedPhotos().last, saved.id == live.id else { throw Failure("Lost an unfinished rating") }
        _ = try result("Checking the original") { try await VerifiedMove.verify([(saved, moved)]) }
        _ = try result("Checking the original") { try await VerifiedMove.verify([(live, moved)]) }
    } else {
        rate([pending.id], 0)
        if interruption == .abandon {
            // Give up on the drive without depending on JPEG speed.
            lib.abandonJob()
            guard lib.unfinished == nil, !lib.status.contains("drive") else {
                throw Failure("Stopping Add blamed a healthy drive or left stale progress")
            }
        } else { lib.job?.cancel() }
        try waitFor("Add did not stop") { lib.job == nil }
        guard !lib.photos.contains(where: { $0.id == pending.id }) else { throw Failure("Kept a discarded photo") }
        undo.undo()
        guard lib.error == nil, lib.photos.first?.rating == 1 else { throw Failure(lib.error ?? "Undo missed a mixed rating") }
        undo.undo()
        guard !undo.canUndo, lib.photos.first?.rating == 0 else { throw Failure("Undo missed the earlier rating") }
        undo.redo()
        undo.redo()
        guard !undo.canRedo, lib.photos.first?.rating == 5 else { throw Failure("Redo missed the surviving rating") }
    }
    return true
}

@MainActor private func checkImportSelection(_ root: URL) throws -> Bool {
    let base = root.appending(path: "Import selection")
    let out = base.appending(path: "Copies"), delivery = base.appending(path: "Delivery")
    for folder in [out, delivery] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let file = try cardPhoto(base.appending(path: "Selected.jpg"), 0)
    let next = try cardPhoto(base.appending(path: "Next.jpg"), 1)
    let stage = try Stage(base.appending(path: "Project"), photo: file, others: [workspacePhoto(next, bytes: Data(contentsOf: next))])
    let lib = stage.lib, previous = lib.previousExport
    defer { stage.close(); lib.previousExport = previous }
    var plan: Result<DeliveryBatch.Previous, Error>?
    Task {
        do { plan = .success(try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: delivery, options: ExportOptions()).previous) }
        catch { plan = .failure(error) }
    }
    try waitFor("No previous export") { plan != nil }
    lib.previousExport = try plan?.get()
    let incoming = try cardPhoto(base.appending(path: "Incoming.jpg"), 2)
    lib.ingest([incoming], destination: out, photographer: "")
    try stage.sendKey(14, "e", [.shift, .command])
    guard lib.sheet == .export, lib.photos.count == 2 else { throw Failure("Missed Export during Copy") }
    try waitFor("Copy did not finish in Export") { lib.job == nil }
    guard lib.photos.count == 3, lib.selection.map(\.url) == [file] else { throw Failure("Copy replaced the photo in Export: \(stage.state)") }
    // Export holds the background audit. A fresh listing can use Copy's own check.
    let listing = ImportSelection()
    listing.scan([incoming], folderCount: 1, in: lib)
    try waitFor("No listing after Copy") { !listing.scanning }
    guard listing.known.values.first?.url == lib.photos.last?.url, listing.selectedFiles.isEmpty else {
        throw Failure("Import ticked the photo Copy just checked")
    }
    try stage.key(36, "\r")
    try waitFor("Return did not export") { lib.sheet == nil && lib.job == nil }
    guard try FileManager.default.contentsOfDirectory(atPath: delivery.path) == [file.lastPathComponent] else {
        throw Failure("Return did not export the displayed photo")
    }
    let again = try cardPhoto(base.appending(path: "Another.jpg"), 3)
    lib.ingest([again], destination: out, photographer: "")
    try stage.sendKey(124, "\u{f703}")
    guard lib.current != PathKey(file.path) else { throw Failure("Right did not select another photo") }
    try stage.sendKey(123, "\u{f702}")
    try waitFor("Copy did not finish after reselecting") { lib.job == nil }
    guard lib.photos.count == 4, lib.selection.map(\.url) == [file] else { throw Failure("Copy ignored a new selection of the same photo") }
    return true
}

@MainActor private func checkAddOrder(_ root: URL) throws -> Bool {
    let base = root.resolvingSymlinksInPath().appending(path: "Add order")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let files = try (1...3).map { try cardPhoto(base.appending(path: "\($0).jpg"), 4 - $0) }
    let db = try Project.fixture(at: base.appending(path: "Project"))
    let prior = try cardPhoto(base.appending(path: "Existing.jpg"), 0)
    try db.save([workspacePhoto(prior, bytes: Data(contentsOf: prior))])
    let lib = try Library(project: db)
    let stage = try Stage(lib)
    defer { stage.close() }
    lib.ordering = .time
    // Keep the originals queued until the keys and range click have reached
    // the pending rows. Identify the result by the file bytes, even after sorting.
    let digests = try files.map { try workspacePhoto($0, bytes: Data(contentsOf: $0)).digest }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    guard let screen = lib.active else { throw Failure("No prior photo") }
    var release: PhotoBudget.Turn?
    Task { release = await lib.viewer.startPhoto(screen, .screen) }
    try waitFor("No screen reservation") { release != nil }
    defer { release?() }
    lib.ingest(files, destination: nil, photographer: "")
    try waitFor("No pending photos") { lib.visible.count == 4 || lib.job == nil }
    try stage.sendKey(124, "\u{f703}")
    func key(_ code: UInt16, _ text: String) throws {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        try stage.sendKey(code, text)
    }
    try key(23, "5")
    try key(35, "p")
    try key(9, "v")
    try key(7, "x")
    guard lib.active?.flag == .reject, !lib.waitsForProject(redo: false) else { throw Failure("Cannot undo a flag during Add") }
    undo.undo()
    try stage.sendKey(51, "\u{7f}")
    guard lib.job != nil, !lib.canVersion, lib.sheet == nil, lib.active?.flag == .pick,
          let label = stage.spoken.labels.first(where: { $0 == "3.jpg" || $0.hasPrefix("3.jpg · ") }) else {
        throw Failure("Delete or Undo changed the pending selection: \(stage.state)")
    }
    try stage.click(label, modifiers: .shift)
    let range = Set(files.suffix(2).map { PathKey($0.path) })
    guard lib.selected == range else { throw Failure("Shift-click selected another range: \(stage.state)") }
    release?()
    release = nil
    try waitFor("Add did not finish") { lib.job == nil }
    let saved = try db.savedPhotos()
    guard saved.dropFirst().map(\.digest) == digests, saved.map(\.rating) == [0, 0, 5, 0],
          saved.filter({ $0.flag == .pick && $0.edits.profile == .mono }).map(\.digest) == [digests[1]],
          lib.selected == range, lib.visible.map(\.url) == [prior] + files else {
        throw Failure("Verification moved an edit, rating, flag or selection to another photo")
    }
    guard let edited = stage.spoken.labels.first(where: { $0 == "2.jpg" || $0.hasPrefix("2.jpg · ") }) else {
        throw Failure("No edited tile")
    }
    stage.window.passDoubleClickTime()
    try stage.click(edited)
    lib.ordering = .time
    guard lib.visible.map(\.url) == files.reversed() + [prior], lib.active?.url == files[1] else {
        throw Failure("Sorting again lost the selected photo or the capture order")
    }
    let actions = try SpokenView(VStack { ProjectActions(projects: Projects(library: lib), library: lib) },
                                 size: CGSize(width: 400, height: 700))
    defer { actions.close() }
    try actions.press("Remove Photo from Project…")
    try waitFor("Remove did not ask") { stage.spoken.contains("Remove") }
    undo.beginUndoGrouping()
    try stage.click("Remove")
    undo.endUndoGrouping()
    guard try db.savedPhotos().map(\.digest) == saved.filter({ $0.digest != digests[1] }).map(\.digest) else {
        throw Failure("Removal changed the wrong photo")
    }
    undo.undo()
    guard try db.savedPhotos().map(\.digest) == saved.map(\.digest), lib.active?.digest == digests[1],
          lib.active?.flag == .pick, lib.active?.edits.profile == .mono else {
        throw Failure("Undo did not restore the selected edit")
    }
    return true
}

@MainActor private func checkPausedImport(_ root: URL, copy: Bool) throws -> Bool {
    let base = root.resolvingSymlinksInPath().appending(path: copy ? "Paused Copy" : "Paused Add")
    let input = base.appending(path: "Input", directoryHint: .isDirectory), out = base.appending(path: "Output", directoryHint: .isDirectory)
    let dcim = input.appending(path: "DCIM", directoryHint: .isDirectory)
    for folder in [dcim, out] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    // The first JPEG opens alone. The extensions of the following two
    // files put them in the paired queue, which stops before decoding.
    let files = try (1...3).map { i in
        try cardPhoto(dcim.appending(path: "\(i)." + (copy && i > 1 ? "dng" : "jpg")), i)
    }
    let db = try Project.fixture(at: base.appending(path: "Project"))
    let prior = try cardPhoto(base.appending(path: "Existing.jpg"), 0)
    let screen = try workspacePhoto(prior, bytes: Data(contentsOf: prior))
    try db.save([screen])
    let lib = Library(project: db, loaded: [screen], folders: [], filters: [], memory: 24 << 30)
    let stage = try Stage(lib)
    defer { stage.close() }
    try stage.open(input, "Import 3 photos")
    try stage.click(copy ? "Copy" : "Add")
    if copy { lib.importDraft?.picked = out }
    var release: PhotoBudget.Turn?
    Task { release = await lib.viewer.startPhoto(screen, .screen) }
    try waitFor("No screen reservation") { release != nil }
    defer { release?() }
    lib.importDraft?.testDrives = [input, out]
    try stage.click("Import 3 photos")
    try waitFor("Import did not pause: \(stage.state)") { lib.visible.count == (copy ? 2 : 4) && stage.spoken.contains("Stop") && (!copy || lib.status.hasPrefix("Opening")) || lib.job == nil }
    if !copy {
        try stage.sendKey(0, "a", .command)
        try stage.sendKey(23, "5")
    }
    let rated = try db.savedPhotos().last
    let question = lib.unfinished?.question.informativeText, working = lib.workingFile
    try stage.click("Stop")
    try waitFor("Stop did not end import") { lib.job == nil }
    let saved = try db.savedPhotos()
    if copy {
        guard saved.count == 2, question?.hasPrefix("2 of 3 photos") == true, working == files[1].lastPathComponent else {
            throw Failure("After one admission Quit says \(question ?? "nothing") while opening \(working ?? "nothing")")
        }
    } else {
        guard let last = saved.last, let rated, rated.id == last.id, last.url == files[2], last.needsDetails, last.rating == 5 else { throw Failure("Stop lost the last rating: \(stage.state)") }
        let moved = out.appending(path: last.name)
        try FileManager.default.moveItem(at: last.url, to: moved)
        _ = try result("Checking the original") { try await VerifiedMove.verify([(rated, moved)]) }
        _ = try result("Checking the original") { try await VerifiedMove.verify([(last, moved)]) }
    }
    return true
}

@MainActor private func checkImportCulling(_ root: URL) throws {
    // An import can finish between two keystrokes. Keep rating the same burst.
    let files = (1...6).map { root.appending(path: "References/frame-\($0).jpg") }
    let out = root.appending(path: "Card")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
    for destination in [nil, out] {
        let db = try Project.fixture(at: root.appending(path: UUID().uuidString))
        try db.save(files.prefix(2).map { try workspacePhoto($0, bytes: Data(contentsOf: $0)) })
        let lib = try Library(project: db)
        defer { lib.stopMonitoring() }
        // Add has to skip the known path without shifting the next new row.
        let input = destination == nil ? [files[2], files[3], files[0], files[4], files[5]] : [files[2]]
        lib.ingest(input, destination: destination, photographer: "")
        _ = lib.cull(.flag(.pick, advance: true))
        try waitFor("Import did not finish between ratings") { lib.job == nil }
        _ = lib.cull(.rate(5, advance: false))
        let saved = try db.savedPhotos()
        guard lib.job == nil, lib.error == nil, saved.first?.flag == .pick,
              saved.map(\.rating) == (destination == nil ? [0, 5, 0, 0, 0, 0] : [0, 5, 0]) else { throw Failure("Import redirected a rating to another photo") }
        if destination == nil {
            let expected = try files.map { try workspacePhoto($0, bytes: Data(contentsOf: $0)).digest }
            guard saved.map(\.url) == files, saved.map(\.digest) == expected else { throw Failure("Add shifted a photo past a known path") }
        }
    }
}

@MainActor private func checkTrackedImport(_ root: URL) throws {
    let folder = root.resolvingSymlinksInPath().appending(path: "Tracked shoot", directoryHint: .isDirectory)
    let day = folder.appending(path: "Day", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    let files = (1...4).map { day.appending(path: "\($0).jpg") }
    let bytes = try (1...4).map { try Data(contentsOf: root.appending(path: "References/frame-\($0).jpg")) }
    try bytes[0].write(to: files[0])
    let db = try Project.fixture(at: root.appending(path: "Tracked project"))
    let lib = try Library(project: db)
    defer { lib.stopMonitoring() }
    let undo = UndoManager()
    lib.undo = undo
    lib.ingest([files[0]], destination: nil, photographer: "", tracking: folder)
    try waitFor("Initial folder Add") { lib.job == nil }
    guard try db.afterSaves().trackedFolders() == [folder], lib.trackingIncludes(day), lib.photos.count == 1 else {
        throw Failure(lib.error ?? "Add lost the tracked folder")
    }
    for i in 1...3 { try bytes[i].write(to: files[i]) }
    func waitForReview() throws {
        lib.monitor?.resume()
        try waitFor("New files did not reach review") { !lib.scanningFolders && lib.newPhotos.count == 3 }
        guard Set(lib.newPhotos) == Set(files.dropFirst()), lib.photos.map(\.url) == [files[0]] else {
            throw Failure("New files bypassed review or an earlier photo was removed")
        }
    }
    try waitForReview()
    lib.reviewNewPhotos()
    let selected = lib.reviewAdditions
    lib.sheet = nil
    try bytes[3].prefix(20).write(to: files[3], options: .atomic)
    lib.ingest(selected, destination: nil, photographer: "A", reviewing: true)
    try waitFor("Reviewed Add") { lib.job == nil }
    guard let error = lib.error, error.hasSuffix("File changed or is incomplete. Choose Library → Look for New Photos."),
          try db.savedPhotos().map(\.url) == Array(files.prefix(3)), undo.canUndo else {
        throw Failure(lib.error ?? "An incomplete original was accepted")
    }
    lib.cancelPresentation()
    try bytes[3].write(to: files[3], options: .atomic)
    undo.undo()
    try waitForReview()
    guard try db.savedPhotos().map(\.url) == [files[0]], try files.map({ try Data(contentsOf: $0) }) == bytes else {
        throw Failure("Undo changed original files or left part of the batch in the catalogue")
    }
    undo.redo()
    guard try db.savedPhotos().map(\.url) == Array(files.prefix(3)), lib.photos.map(\.photographer) == ["", "A", "A"] else {
        throw Failure(lib.error ?? "Redo lost the reviewed originals or credit")
    }
    // The monitor knows what it has read. A new one would read every original again.
    let monitor = lib.monitor
    lib.stopTracking(folder)
    lib.includeTrackedFolder(folder)
    guard lib.monitor === monitor, lib.trackedFolders == [folder] else { throw Failure("Tracking a folder reads every original again") }
    // One file that cannot be read does not stop the folder from being tracked.
    let mixed = root.resolvingSymlinksInPath().appending(path: "Mixed shoot", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: mixed, withIntermediateDirectories: false)
    let whole = mixed.appending(path: "whole.jpg"), half = mixed.appending(path: "half.jpg")
    try bytes[0].write(to: whole)
    try bytes[1].prefix(20).write(to: half)
    let other = try Library(project: Project.fixture(at: root.appending(path: "Mixed project")))
    defer { other.stopMonitoring() }
    other.ingest([whole, half], destination: nil, photographer: "", tracking: mixed)
    try waitFor("Add of a folder with a damaged file") { other.job == nil }
    guard other.error?.contains("half.jpg") == true, other.photos.map(\.url) == [whole], other.trackedFolders == [mixed] else {
        throw Failure("A damaged file stops the folder from being tracked")
    }
    // A retry can recover one checked destination for two matching sources.
    let destination = root.resolvingSymlinksInPath().appending(path: "Recovered", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let twin = folder.appending(path: "4.jpg"), copy = destination.appending(path: "4.jpg")
    for url in [twin, copy] { try bytes[3].write(to: url) }
    lib.monitor?.resume()
    try waitFor("Duplicate originals did not reach review") {
        !lib.scanningFolders && Set(lib.newPhotos) == Set([files[3], twin])
    }
    lib.ingest(lib.newPhotos, destination: destination, photographer: "B", reviewing: true)
    try waitFor("Reviewed Copy") { lib.job == nil }
    guard lib.error == nil, lib.photos.map(\.url) == Array(files.prefix(3)) + [copy], undo.canUndo else {
        throw Failure(lib.error ?? "Reviewed Copy did not recover exactly one photo")
    }
    undo.undo()
    guard try db.savedPhotos().map(\.url) == Array(files.prefix(3)),
          try [files[3], twin, copy].allSatisfy({ try Data(contentsOf: $0) == bytes[3] }) else {
        throw Failure("Undo of reviewed Copy changed a file or an earlier import")
    }
    func offered(_ lib: Library) throws -> Set<URL> {
        lib.scanFolders()
        try waitFor("The folder was not checked") { !lib.scanningFolders }
        return Set(lib.newPhotos)
    }
    guard try offered(lib) == [files[3], twin] else { throw Failure("Undo of reviewed Copy does not return the photos to review") }
    undo.redo()
    guard try offered(lib).isEmpty else { throw Failure("Copied photos are offered again") }
    // What the photographer removes stays away, also after reopening the project. The import list can still bring it back.
    lib.select(lib.photos[1])
    lib.askToRemove()
    lib.confirmRemoval()
    guard lib.error == nil, lib.photos.map(\.url) == [files[0], files[2], copy] else { throw Failure(lib.error ?? "The photo was not removed") }
    guard try offered(lib).isEmpty else { throw Failure("A removed photo is offered again") }
    let reopened = try Library(project: Project.fixture(at: root.appending(path: "Tracked project")))
    defer { reopened.stopMonitoring() }
    reopened.startMonitoring()
    guard try offered(reopened).isEmpty else { throw Failure("A removed photo is offered again after reopening") }
    reopened.ingest([files[1]], destination: nil, photographer: "")
    try waitFor("Add of a removed photo") { reopened.job == nil }
    guard reopened.error == nil, reopened.photos.last?.url == files[1] else { throw Failure(reopened.error ?? "A removed photo cannot be added again") }
}

/// Starts the app in a process of its own to check its menu bar, which does not exist outside the running app.
let menuCheck = "--check-menu"
@MainActor private var menuLaunch = Duration.zero

@MainActor private func checkAppMenu(_ root: URL, export: Bool = false, transform: TransformRun? = nil) throws -> Bool {
    guard hasSession else { return false }
    let root = root.appending(path: transform?.rawValue ?? (export ? "Export visits" : "Menus"))
    let output = root.appending(path: "Menu.txt"), home = root.appending(path: "Menu"), shoot = root.appending(path: "Menu photos")
    guard let sample = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg") else { throw Failure("No sample photo") }
    for folder in [home, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    // Keep colour for the before/after Monochrome check, at a fraction of the export work.
    let jpeg: Data, width: Int, height: Int
    if transform != nil {
        (jpeg, width, height) = (try workspaceJPEG(), 24, 16)
    } else if export {
        guard let source = CGImageSourceCreateWithURL(sample as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96
              ] as CFDictionary),
              let small = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:]) else { throw Failure("No menu photo") }
        (jpeg, width, height) = (small, image.width, image.height)
    } else { (jpeg, width, height) = (try Data(contentsOf: sample), 1600, 1067) }
    let photos = try (0..<(transform != nil ? TransformCase.allCases.count + 1 : 3)).map { i in
        let mirrored = transform != nil && i == TransformCase.mirrored.rawValue + 1
        let data = try (mirrored ? mirroredJPEG(jpeg) : jpeg) + Data([UInt8(i)])
        let url = shoot.appending(path: "\(i).jpg")
        try data.write(to: url)
        var photo = try workspacePhoto(url, bytes: data, width: width, height: height, orientation: mirrored ? 2 : 1)
        if export, i == 2 { photo.albums.insert("Finalists") }
        return photo
    }
    let shootProject = try Project.fixture(at: home)
    try shootProject.save(photos)
    let other = root.appending(path: "Menu Other.flowstate")
    let second = try Project.open(other, cache: home, create: true)
    if export { try second.save(photos) }
    var listed = ProjectList(home: home)
    _ = listed.opened(other, identity: ProjectIdentity(at: other), bookmark: nil)
    _ = listed.opened(shootProject.file, identity: ProjectIdentity(at: shootProject.file), bookmark: nil)
    try runInApp((transform.map { [$0.rawValue] } ?? (export ? ["Export"] : [])), home: home, output: output)
    if export || transform != nil { return true }
    // It ended like a force quit, long after the project had opened.
    var list = ProjectList(home: home)
    guard list.records.map(\.name) == ["Shoot", "Menu Other"], list.takeUnfinished() == nil else {
        throw Failure("A force quit blames a project that had opened")
    }
    return true
}

private let menuFailurePrefix = "Check failed: "

/// Starts flowstate itself for a check that needs its menu bar.
@MainActor func runInApp(_ arguments: [String], home: URL, output: URL, environment: [String: String] = [:]) throws {
    let app = Process()
    app.executableURL = Bundle.main.executableURL
    app.arguments = [menuCheck] + arguments
    app.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path, "FLOWSTATE_BACKGROUND": "1"]) { $1 }.merging(environment) { $1 }
    try Data().write(to: output)
    let log = try FileHandle(forWritingTo: output)
    app.standardOutput = log
    func trace() -> String { (try? String(contentsOf: output, encoding: .utf8)) ?? "" }
    let launch = ContinuousClock.now
    try app.run()
    defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
    // The first flushed step comes from checkMenu, once the app is running.
    // Leave launch to the job timeout. Only charge the menu steps to this check.
    while try log.offset() == 0 && app.isRunning {
        Watchdog.shared.moved()
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    menuLaunch = launch.duration(to: .now)
    guard try log.offset() > 0 else { throw Failure("The app quit before checking its menu") }
    while app.isRunning {
        let start = try log.offset()
        try waitFor("The app did not check its menu\n\(trace())") { try log.offset() != start || !app.isRunning }
    }
    guard app.terminationStatus == 0 else {
        let output = trace().trimmingCharacters(in: .whitespacesAndNewlines)
        if let marker = output.range(of: "\n" + menuFailurePrefix, options: .backwards) {
            throw Failure("\(output[marker.upperBound...])\n\n\(output[..<marker.lowerBound])")
        }
        throw Failure("Menu check exited with status \(app.terminationStatus)\n\(output)")
    }
}

/// What opens when flowstate starts, and what doesn't.
/// Delete in 1.0 with EarlierProject.
@MainActor private func checkEarlierProject(_ root: URL) throws {
    try checkEarlierProject(root.appending(path: "Interrupted"), interrupt: true)
    try checkEarlierProject(root, interrupt: false)
}

@MainActor private func checkEarlierProject(_ root: URL, interrupt: Bool) throws {
    let home = root.appending(path: "Earlier"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let source = home.appending(path: "Catalogue.sqlite"), other = root.appending(path: "Earlier Other.flowstate")
    let photo = try workspacePhoto(root.appending(path: "Earlier.jpg"), bytes: Data([1]))
    try Project.fixture(at: home).save([photo])
    try FileManager.default.moveItem(at: home.appending(path: "Shoot.flowstate"), to: source)
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(source.path, &db) == SQLITE_OK, sqlite3_exec(db, "PRAGMA application_id=0", nil, nil, nil) == SQLITE_OK else {
        throw Failure("Cannot make an earlier project")
    }
    sqlite3_close(db)
    db = nil
    _ = try Project.open(other, cache: home, create: true)
    if interrupt {
        // The list and backup have been written. A changed sidecar stops the old file being retired.
        let side = URL(fileURLWithPath: source.path + "-shm")
        try Data([0]).write(to: side)
        let projects = EarlierProject.$reached.withValue({ if $0 == .listed { try? Data([0, 0]).write(to: side) } }) { Projects() }
        try waitFor("The move never stopped") { !projects.opening }
        guard projects.message?.contains("file changed") == true else { throw Failure("The move ignored the changed file") }
        projects.open(other)
        try waitFor("The other project never opened") { !projects.opening }
        let restarted = Projects()
        try waitFor("The move never resumed") { !restarted.opening }
        guard projects.title == "Earlier Other", Set(restarted.list.records.map(\.name)) == ["Photos", "Earlier Other"] else {
            throw Failure("Opening another project after the move failed lost Photos from the list")
        }
        return
    }
    var list = ProjectList(home: home)
    _ = list.opened(source, identity: ProjectIdentity(at: source), bookmark: nil)
    // The new list is on disk, but the app doesn't have it yet.
    let listed = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
    let projects = EarlierProject.$reached.withValue({ if $0 == .listed { listed.signal(); go.wait() } }) { Projects() }
    do {
        defer { go.signal() }
        try waitFor("The move never listed Photos") { listed.wait(timeout: .now()) == .success }
        projects.stopOpening()
        projects.open(other)
        try waitFor("The window stays blank while the earlier project moves") { projects.slow }
        let screen = MainView(projects: projects, canvasShade: .constant(Style.canvasShade))
        let view = try SpokenView(screen.accessibilityElement(children: .contain).accessibilityLabel("Window"), size: WorkspaceLayout.minimum)
        defer { view.close() }
        guard view.texts.contains("Moving your project and making a backup…"), !view.contains("Stop") else {
            throw Failure("While moving the earlier project: \(view.texts), \(view.labels)")
        }
    }
    try waitFor("The other project never opened") { !projects.opening && projects.library != nil }
    try waitFor("The move never ended") { !FileManager.default.fileExists(atPath: source.path) }
    let names = Set(ProjectList(home: home).records.map(\.name))
    guard projects.title == "Earlier Other", names == ["Photos", "Earlier Other"], Set(projects.list.records.map(\.name)) == names else {
        throw Failure("\(projects.title) is open and the list has \(names.sorted())")
    }
}

@MainActor private func checkProjectStart(_ root: URL) throws {
    let home = root.appending(path: "Start"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    func start(_ name: String) throws -> Projects {
        let projects = Projects()
        try waitFor(name) { !projects.opening }
        return projects
    }
    var projects = try start("First launch never settled")
    guard projects.library == nil, projects.message == nil, projects.list.records.isEmpty,
          !FileManager.default.fileExists(atPath: home.path) else {
        throw Failure("First launch made a catalogue nobody asked for")
    }
    let files = ["A", "B"].map { root.appending(path: "Start \($0).flowstate") }
    for file in files {
        projects.open(file, create: true)
        try waitFor("New project") { !projects.opening }
        projects.shown()
    }
    guard !NSDocumentController.shared.recentDocumentURLs.contains(where: { $0.lastPathComponent.hasPrefix("Start ") }) else {
        throw Failure("A test run puts its projects on this Mac's list of recent ones")
    }
    projects = try start("Last project")
    guard projects.title == "Start B", projects.list.records.map(\.name) == ["Start B", "Start A"] else {
        throw Failure("Started with \(projects.title) instead of the last project")
    }
    // The app crashed before Library was on screen.
    projects = try start("After a crash")
    guard projects.library == nil, projects.message == "Start B didn’t finish opening last time." else {
        throw Failure("A project that crashes while opening opens again")
    }
    // Moved on the same drive, then gone.
    let moved = root.appending(path: "Start Moved.flowstate")
    try FileManager.default.moveItem(at: files[1], to: moved)
    projects = try start("Moved project")
    projects.shown()
    guard projects.title == "Start Moved", projects.list.records.map(\.name) == ["Start Moved", "Start A"] else {
        throw Failure("Lost a moved project")
    }
    // Quitting before Library shows is no crash.
    projects = Projects()
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    try waitFor("Quit while opening") { !projects.opening }
    try FileManager.default.removeItem(at: moved)
    projects.shown()
    projects = try start("Missing project")
    guard projects.library == nil, projects.message == "The file of Start Moved wasn’t found.", projects.list.records.count == 2 else {
        throw Failure("A missing project says \(projects.message ?? "nothing")")
    }
    projects.open(projects.list.records[1])
    try waitFor("Other project") { !projects.opening }
    guard projects.title == "Start A", projects.message == nil else { throw Failure("Cannot open another project after a missing one") }

    projects.shown()

    // On the list from before it kept pictures.
    let older = root.appending(path: "Start Older.flowstate"), photo = try workspacePhoto(root.appending(path: "older.jpg"), bytes: Data([9]))
    try Project.open(older, cache: home, create: true).save([photo])
    try workspaceJPEG().write(to: home.appending(path: "Previews").appending(path: Imaging.key(photo, "embedded").file!))
    let bytes = try Data(contentsOf: older)
    var list = ProjectList(home: home)
    let entry = list.opened(older, identity: ProjectIdentity(at: older), bookmark: nil)
    _ = list.opened(files[0], identity: ProjectIdentity(at: files[0]), bookmark: nil)
    projects = try start("A project after an older one")
    projects.showWall()
    projects.look()
    try waitFor("An older project stays without a picture") { projects.list[entry]?.picture != nil }
    guard projects.title == "Start A", projects.list[entry]?.summary?.photos == 1, try Data(contentsOf: older) == bytes,
          FileManager.default.fileExists(atPath: projects.list.picture(entry).path) else { throw Failure("Cannot fill in an older project beside \(projects.title)") }

    // The list can't be read at this start. What is saved from now on goes into a new one.
    let folder = home.appending(path: "Projects"), file = folder.appending(path: "list.json"), written = try Data(contentsOf: file)
    guard projects.list.records.count >= 2 else { throw Failure("Only \(projects.list.records.count) on the list") }
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    projects = try start("A list that can't be read")
    projects.open(older)
    try waitFor("A project without a list") { !projects.opening && projects.title == "Start Older" }
    projects.shown()
    let lists = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
    for list in lists { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: list.path) }
    guard try lists.contains(where: { try Data(contentsOf: $0) == written }) else { throw Failure("A list that can't be read is gone. There are \(lists.map(\.lastPathComponent))") }
}

/// Work that ends after its project was closed. SQLite refuses every change on the closed project's connection,
/// so only a second connection could get past it. Two places open one: `Projects.prepare` for the next project,
/// and `Project.backup` for its own copy.
/// Not in the project and so outside it: saved previews, which every project shares by content, the position in
/// UserDefaults, and the files of a copy or an export.
/// `later` is what can come late, from a search for each await and each queued block before a save. A job from
/// `run` holds the switch, but one that was abandoned goes on.
@MainActor private func checkLateSaves(_ root: URL) throws {
    let home = root.appending(path: "Late"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let files = ["One", "Two"].map { root.appending(path: "Late \($0).flowstate") }
    let photos = try (0..<2).map { i in
        let photo = try workspacePhoto(root.appending(path: "Late \(i).jpg"), bytes: Data([UInt8(i)]))
        try Data([UInt8(i)]).write(to: photo.url)
        return photo
    }
    for file in files { try Project.open(file, cache: home, create: true).save(photos) }
    let projects = Projects()
    projects.open(files[0])
    try waitFor("Cannot open the first project") { !projects.opening }
    projects.shown()
    guard let first = projects.library else { throw Failure("No project") }

    // Leaving a photo saves its crop a moment later. That is the photographer's own work, so it comes first.
    first.select(first.photos[0])
    first.send(.crop)
    first.cropEdits.crop = .square
    first.current = photos[1].id
    projects.open(files[1])
    try waitFor("Cannot open the second project") { !projects.opening }
    let left = try Project.read(files[0], cache: home)[0].edits.crop
    projects.shown()
    guard projects.library !== first, projects.title == "Late Two" else { throw Failure("\(projects.title) is open") }

    func photo() -> Photo { first.photos[0] }
    let later: [(String, () throws -> Void)] = [
        ("Subject in Masks", {
            first.current = photo().id
            first.stage(masks: MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.1,0.2],"end":[0.5,0.8]}}}]}]}"#))
            first.saveStagedMasks()
        }),
        ("Auto in Transform", { var edits = photo().edits; edits.exposure += 1; first.commit(photo(), edits) }),
        ("a crop", { var edits = photo().edits; edits.crop = .portrait; first.saveGesture(photo(), edits) }),
        ("a rating", { first.mark({ $0.rating = 4 }, on: [photo().id]) }),
        ("a preset", { first.change([photo().id]) { $0.edits.contrast = 20 } }),
        ("a smart collection", { first.saveFilter(named: "Late") }),
        ("a tracked folder", { first.includeTrackedFolder(root) }),
        // What an abandoned Add, the check of originals and a white balance from the RAW engine call.
        ("the catalogue", { var late = photo(); late.rating = 2; try first.project.save([late]) })
    ]
    var written = [String]()
    for (name, save) in later {
        let before = try Data(contentsOf: files[0])
        first.error = nil
        try? save()
        if try Data(contentsOf: files[0]) != before { written.append(name) }
    }
    guard written.isEmpty, left == .square else {
        throw Failure("Saved after the project was closed: \(written.joined(separator: ", ")). Its last crop is \(left)")
    }
}

/// A project that only had its picture drawn is known by its file from then on.
@MainActor private func checkFirstMeeting(_ root: URL) throws {
    let home = root.appending(path: "Meeting"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let files = ["One", "Two", "Three"].map { root.appending(path: "Meeting \($0).flowstate") }
    for (i, file) in files.enumerated() {
        // The last one is from an older version, and is updated when it opens.
        let version = Rendering.current - (i == 2 ? 1 : 0)
        let photo = try workspacePhoto(root.appending(path: "Meeting \(i).jpg"), bytes: Data([UInt8(i)]), version: version)
        try Project.open(file, cache: home, create: true, rendering: version).save([photo])
        try workspaceJPEG().write(to: home.appending(path: "Previews").appending(path: Imaging.key(photo, "embedded").file!))
    }
    // As after the update, from macOS's list of recent projects.
    var list = ProjectList(home: home, recents: files)
    list.begin(list.records[0].id)
    list.settle()
    let projects = Projects()
    try waitFor("Cannot open the first project") { !projects.opening }
    projects.shown()
    projects.showWall()
    projects.look()
    func other(_ name: String = "Meeting Two") -> ProjectRecord { projects.list.records.first { $0.name == name }! }
    try waitFor("The other projects have no picture") { projects.list.records.dropFirst().allSatisfy { $0.picture != nil } }
    let good = root.appending(path: "Meeting Good.flowstate")
    projects.backUp(other(), to: good)
    try waitFor("Back Up never ends") { projects.backingUp == nil }
    guard FileManager.default.fileExists(atPath: good.path) else { throw Failure("Back Up says \(projects.message ?? "nothing")") }
    try FileManager.default.removeItem(at: files[1])
    try Project.open(files[1], cache: home, create: true).save([])
    let copy = root.appending(path: "Meeting Backup.flowstate")
    projects.backUp(other(), to: copy)
    try waitFor("Back Up never ends") { projects.backingUp == nil }
    projects.open(other())
    try waitFor("Opening never ends") { !projects.opening }
    guard projects.title == "Meeting One", !FileManager.default.fileExists(atPath: copy.path) else {
        throw Failure("Another file is taken for a project that was only looked at")
    }
    projects.open(other("Meeting Three"))
    try waitFor("Opening the older project never ends") { !projects.opening }
    guard projects.title == "Meeting Three" else { throw Failure("An older project doesn’t open: \(projects.message ?? "")") }
}

/// Nothing of a project runs once another opens, and nothing else opens during a backup.
@MainActor private func checkSwitching(_ root: URL) throws {
    let home = root.appending(path: "Switch"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let files = ["One", "Two"].map { root.appending(path: "Switch \($0).flowstate") }
    for (i, file) in files.enumerated() {
        let photo = try workspacePhoto(root.appending(path: "Switch \(i).jpg"), bytes: Data([UInt8(i)]))
        try Project.open(file, cache: home, create: true).save([photo])
        try workspaceJPEG().write(to: home.appending(path: "Previews").appending(path: Imaging.key(photo, "embedded").file!))
    }
    let projects = Projects()
    func opened(_ i: Int) throws {
        try waitFor("Cannot open \(files[i].lastPathComponent)") { !projects.opening }
        guard projects.file?.lastPathComponent == files[i].lastPathComponent else { throw Failure("\(projects.title) is open instead") }
        projects.shown()
    }
    projects.open(files[0])
    try opened(0)
    guard let first = projects.library else { throw Failure("No project") }
    first.startMonitoring()
    // An Add that a returning drive continues starts like this.
    func add() -> Bool {
        first.run { try await Task.sleep(for: .seconds(60)) }
        defer { first.job?.cancel(); first.job = nil }
        return first.job != nil
    }
    projects.open(files[1])
    guard !add(), !first.canUpdateOriginals, first.monitor == nil else { throw Failure("A project starts work while another opens") }
    projects.stopOpening()
    guard first.monitor != nil, add() else { throw Failure("A project does nothing after another one was stopped") }
    projects.open(root.appending(path: "Switch None.flowstate"))
    try waitFor("Opened nothing") { !projects.opening }
    guard projects.library === first, first.error != nil, first.monitor != nil else { throw Failure("A project does nothing after another one failed") }
    first.error = nil
    first.change([first.photos[0].id]) { $0.rating = 3 }
    _ = try first.project.afterSaves()
    guard try Project.read(files[0], cache: home)[0].rating == 3 else { throw Failure("A project can’t save after another one failed") }
    projects.open(files[1])
    try opened(1)
    first.startMonitoring()
    guard !add(), first.monitor == nil else { throw Failure("A project starts work after another one opened") }

    // Back Up holds the switch, and Stop lets go of it at once.
    guard let other = projects.list.records.last, let current = projects.current else { throw Failure("Lost a project") }
    projects.showWall()
    let copy = root.appending(path: "Switch Backup.flowstate")
    projects.backUp(other, to: copy)
    projects.choose(other)
    guard !projects.opening, projects.locked == "Finish backing up Switch One before switching projects" else { throw Failure("A project can be opened during Back Up") }
    try waitFor("Back Up never ends") { projects.backingUp == nil }
    guard projects.message == "Verified backup · Switch Backup.flowstate", FileManager.default.fileExists(atPath: copy.path) else {
        throw Failure("Back Up says \(projects.message ?? "nothing")")
    }
    projects.backUp(other, to: root.appending(path: "Switch Stopped.flowstate"))
    projects.stopBackup()
    guard projects.locked == nil, projects.message == "Stopped backing up Switch One." else { throw Failure("Stop doesn’t end Back Up") }
    projects.closeWall()

    // Somebody rejects a photo for a reason.
    projects.draw()
    try waitFor("The project has no picture") { projects.list[current]?.picture != nil }
    guard let second = projects.library else { throw Failure("No project") }
    second.change([second.photos[0].id]) { $0.flag = .reject }
    projects.showWall()
    try waitFor("A rejected photo stays on the tile") { projects.list[current]?.picture == nil }
    try waitFor("The picture of a rejected photo stays on disk") { !FileManager.default.fileExists(atPath: projects.list.picture(current).path) }

    projects.closeWall()
    second.change([second.photos[0].id]) { $0.flag = .none }
    projects.draw()
    try waitFor("The project has no picture again") { projects.list[current]?.picture != nil }

    // A preset in Grid saves no thumbnail. The picture stays, and even without any thumbnail to draw a new one from.
    let thumbnail = home.appending(path: "Previews").appending(path: Imaging.key(second.photos[0], "embedded").file!)
    for lost in [false, true] {
        if lost { try FileManager.default.removeItem(at: thumbnail) }
        second.change([second.photos[0].id]) { $0.edits.exposure = lost ? 1 : 0.5 }
        projects.showWall()
        try waitFor("Projects did not open after saving") { projects.showsWall }
        var drawn = false
        Task { await projects.drawing?.value; drawn = true }
        try waitFor("The picture is never drawn") { drawn }
        guard projects.list[current]?.picture != nil, FileManager.default.fileExists(atPath: projects.list.picture(current).path) else {
            throw Failure(lost ? "Without thumbnails the picture goes" : "A preset takes the picture away")
        }
        projects.closeWall()
    }

    // Also when quitting straight after.
    second.change([second.photos[0].id]) { $0.flag = .reject }
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    let kept = ProjectList(home: home)[current]
    guard kept?.picture == nil, kept?.summary?.photos == 1 else { throw Failure("A photo rejected before quitting stays on the tile") }

    // Somebody can export into the folder of the pictures. Only the picture of a project that left the list may go.
    let exported = ["Export.jpg", UUID().uuidString + ".jpg"].map { projects.list.folder.appending(path: $0) }, own = projects.list.picture(other.id)
    for file in exported { try workspaceJPEG().write(to: file) }
    func left(_ step: String, own expected: Bool) throws {
        for file in exported where !FileManager.default.fileExists(atPath: file.path) { throw Failure("\(step) deletes \(file.lastPathComponent)") }
        guard FileManager.default.fileExists(atPath: own.path) == expected else { throw Failure("\(step) \(expected ? "deletes" : "keeps") the picture of Switch One") }
    }
    projects.showWall()
    try waitFor("Projects did not open after the rejection") { projects.showsWall }
    projects.closeWall()
    try left("Leaving Projects", own: true)
    projects.showWall()
    projects.remove(other)
    projects.undoRemove()
    projects.closeWall()
    try left("Undo", own: true)
    projects.showWall()
    projects.remove(other)
    try left("Remove from List", own: true)
    projects.closeWall()
    try left("Leaving Projects after Remove from List", own: false)
    let next = Projects()
    try waitFor("Cannot start again") { !next.opening }
    try left("The next start", own: false)
}

/// Every project on one screen, with the mouse and the keyboard.
@MainActor private func checkWall(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let home = root.appending(path: "Wall"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let names = ["Lake", "Night Sky", "Zoë’s Sunday"], files = names.map { root.appending(path: "Wall \($0).flowstate") }
    for (i, file) in files.enumerated() {
        let photo = try workspacePhoto(root.appending(path: "Wall/\(i).jpg"), bytes: Data([UInt8(i)]))
        try Project.open(file, cache: home, create: true).save([photo])
    }
    let projects = Projects()
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless, backing: .buffered, defer: false)
    let view = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade))
        .frame(width: 1320, height: 830).environment(\.controlActiveState, .key), in: window)
    defer { view.close() }
    window.orderBack(nil)
    try waitFor("An empty list doesn’t offer New Project… and Open Project…") {
        view.labels.filter { $0 == "New Project…" }.count == 1 && view.contains("Open Project…") && !view.contains("Open Other…")
    }
    for file in files {
        projects.open(file)
        try waitFor("Cannot open \(file.lastPathComponent)") { !projects.opening && !projects.showsWall && projects.file?.lastPathComponent == file.lastPathComponent }
    }
    func title(_ i: Int) -> String { "Wall " + names[i] }
    func tile(_ i: Int) -> String? { view.labels.first { $0.hasPrefix(title(i) + ", 1 photo") } }
    func click(_ name: String) throws {
        let frame = view.frame(name)
        guard !frame.isEmpty else { throw Failure("Cannot see \(name)") }
        try window.click(window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY)))
    }
    func showWall() throws {
        try click("\(projects.title), show projects")
        try waitFor("A click on the project’s name doesn’t show the others") { projects.showsWall && tile(0) != nil && tile(1) != nil && tile(2) != nil }
    }
    func key(_ code: UInt16, _ text: String) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw Failure("No key event") }
        return event
    }
    func opens(_ i: Int, _ how: String) throws {
        try waitFor("\(how) doesn’t open \(names[i])") { !projects.opening && !projects.showsWall && projects.title == title(i) }
        projects.shown()
    }
    try showWall()
    guard tile(2)?.hasSuffix("Current project") == true, tile(0)?.hasSuffix("Opened today") == true else { throw Failure("The tiles say \(view.labels)") }
    let library = projects.library
    try queued([key(53, "\u{1b}")])
    try nextTurn("Escape did not close Projects")
    guard !projects.showsWall, projects.library === library else { throw Failure("Escape left the project") }
    try showWall()
    try click(tile(2)!)
    guard !projects.showsWall, projects.library === library else { throw Failure("Choosing the open project read it again") }
    try showWall()
    try click(tile(0)!)
    try opens(0, "A click")
    // Lake is first now, then Zoë, then Night Sky.
    try showWall()
    try queued([key(124, "\u{f703}"), key(124, "\u{f703}"), key(36, "\r")])
    try opens(1, "→ and Return")
    try showWall()
    try queued([key(1, "s"), key(32, "u"), key(45, "n"), key(36, "\r")])
    try opens(2, "A typed name")

    // An export goes on behind this screen and holds the project.
    let lib = projects.library!
    lib.unfinished = UnfinishedWork(left: 2, total: PhotoCount(files: 3, pairs: 0))
    lib.job = Task { try? await Task.sleep(for: .seconds(60)) }
    defer { lib.job?.cancel() }
    try showWall()
    try click(tile(0)!)
    projects.choose(projects.list.records[1])
    guard !projects.opening, projects.library === lib, projects.locked == "Finish exporting before switching projects", view.contains("Stop") else {
        throw Failure("A project can be left during its export")
    }
    try queued([key(53, "\u{1b}")])
    try nextTurn("Escape did not close Projects")
    lib.job?.cancel()
    lib.job = nil
    lib.unfinished = nil

    // A file that is gone, off the list and back.
    try showWall()
    try FileManager.default.removeItem(at: files[0])
    projects.look()
    try waitFor("A missing file isn’t named") { view.labels.contains { $0.contains("Project file not found") } }
    guard let gone = projects.list.records.first(where: { $0.name == title(0) }) else { throw Failure("Lost a project") }
    projects.remove(gone)
    try waitFor("Undo is missing") { view.contains("Undo") && projects.list.records.count == 2 }
    try click("Undo")
    guard projects.list.records.count == 3 else { throw Failure("Undo doesn’t bring a project back") }
    return true
}

private let menuStart = ContinuousClock.now

func menuStep(_ name: String) {
    let elapsed = menuStart.duration(to: .now)
    print("\(Int(elapsed / .milliseconds(1))) ms · \(name)")
    fflush(stdout)
}

/// Runs in the app that `checkAppMenu` starts. The menu bar only stays up to date while the app's own event loop goes on.
@MainActor func checkMenu(_ projects: Projects) {
    reportCrashesHere()
    guard checkAppearanceSetting() else { exit(1) }
    menuStep("Open project")
    @MainActor func wait(_ failure: @autoclosure () -> String, _ ready: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("Timed out after 10 s: \(failure())")
    }
    let transform = CommandLine.arguments.last.flatMap(TransformRun.init(rawValue:))
    let panorama = CommandLine.arguments.last.flatMap(PanoramaRun.init)
    let double = CommandLine.arguments.last.flatMap(DoubleRun.init)
    if transform != nil || panorama != nil || double != nil || CommandLine.arguments.last == "Export" {
        // Wait for the app window to appear. Stage needs the run loop free to drain the main queue.
        let order = Flowstate.goBehind
        Flowstate.goBehind = {
            Flowstate.goBehind = order
            order()
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    do {
                        if let transform { try checkTransformTransfers(projects, transform) } else if let panorama { try checkPanorama(projects, panorama) } else if let double { try checkDouble(projects, double) } else { try checkExportVisits(projects) }
                        exit(0)
                    }
                    catch { print(menuFailurePrefix + error.localizedDescription); exit(1) }
                }
            }
        }
        return
    }
    Task {
        do {
            try await wait("No project") { projects.library != nil && !projects.busy }
            guard let lib = projects.library else { throw Failure("No project") }
            // As the keyboard makes it, since a made-up ⇧⌘O also counts as ⌘O.
            @MainActor func press(_ key: CGKeyCode, _ flags: CGEventFlags) -> Bool {
                NSApp.mainMenu?.items.compactMap(\.submenu).forEach { $0.delegate?.menuNeedsUpdate?($0) }
                guard let made = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true) else { return false }
                made.flags = flags
                return NSEvent(cgEvent: made).map { NSApp.mainMenu?.performKeyEquivalent(with: $0) == true } == true
            }
            @MainActor func item(_ title: String) -> String {
                NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.title == title }.map { "\($0.isEnabled) \($0.keyEquivalent) \($0.keyEquivalentModifierMask.rawValue)" } ?? "none"
            }
            menuStep("Projects")
            try await wait("⇧⌘O doesn’t show the projects: \(item("Projects…")), \(projects.canShowWall)") { projects.showsWall || press(31, [.maskCommand, .maskShift]) && projects.showsWall }
            menuStep("Undo Remove from List")
            projects.remove(projects.list.records[1])
            try await wait("⌘Z doesn’t bring a project back: \(item("Undo Remove from List"))") { projects.list.records.count == 2 || press(6, .maskCommand) && projects.list.records.count == 2 }
            projects.closeWall()
            // The bar with clicks that come through the app's own queue.
            guard let window = NSApp.windows.first(where: { $0.styleMask.contains(.titled) && $0.frame.width >= WorkspaceLayout.minimum.width }) else { throw Failure("No window") }
            let bar = SpokenView(reading: window)
            @MainActor func click(_ page: Page) async throws {
                menuStep(page.rawValue)
                try await wait("The bar has no \(page.rawValue): \(bar.labels)") { bar.frame(page.rawValue).width > 0 }
                let place = window.convertFromScreen(bar.frame(page.rawValue))
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: place.midX, y: place.midY), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { throw Failure("No mouse event") }
                    NSApp.postEvent(event, atStart: false)
                }
                try await wait("A click on \(page.rawValue) at \(place) of \(window.frame.size) shows \(lib.page.rawValue)") { lib.page == page }
            }
            var menus: [NSMenu] { NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] }
            @MainActor func enabled(_ name: String) -> NSMenuItem? {
                // SwiftUI fills a menu when it is about to open.
                menus.forEach { $0.delegate?.menuNeedsUpdate?($0) }
                return menus.flatMap(\.items).first { $0.title == name && $0.isEnabled }
            }
            try await click(.develop)
            menuStep("View → Close-up")
            try await wait("Missing Close-up: \(item("Close-up"))") { enabled("Close-up") != nil }
            guard let close = enabled("Close-up"), let view = close.menu,
                  close.keyEquivalent == "n", close.keyEquivalentModifierMask.isEmpty else {
                throw Failure("Wrong shortcut for Close-up: \(item("Close-up"))")
            }
            view.performActionForItem(at: view.index(of: close))
            try await wait("View → Close-up did not open the close-up") { lib.workspace.close_up }
            for page in [Page.library, .export, .develop, .library] { try await click(page) }
            // Import starts here and not in the user's Pictures.
            let card = Projects.home.appending(path: "Card")
            try FileManager.default.createDirectory(at: card.appending(path: "DCIM"), withIntermediateDirectories: true)
            for key in [false, true] {
                menuStep(key ? "⌘I" : "File → Import")
                try await wait("File → Import… is missing or grey. The menus have: "
                    + menus.flatMap(\.items).map { $0.title + ($0.isEnabled ? "" : " (grey)") }.joined(separator: ", ")) { enabled("Import…") != nil }
                guard let item = enabled("Import…"), let menu = item.menu, lib.sheet == nil else { throw Failure("Import is already open") }
                lib.offeredCard = card
                if key {
                    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, characters: "i",
                        charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34), NSApp.mainMenu?.performKeyEquivalent(with: event) == true
                    else { throw Failure("The menu does not know ⌘I") }
                } else { menu.performActionForItem(at: menu.index(of: item)) }
                try await wait("\(key ? "⌘I" : "File → Import…") does not open Import") { lib.sheet == .ingest }
                lib.sheet = nil
            }
            menuStep("Try and Undo")
            try await checkTrialMenu(lib) { failure, ready in try await wait(failure, ready) }
            menuStep("Check project opened")
            // Library was on screen, so its project no longer counts as opening.
            try await wait("The app still thinks that its project is opening") {
                var list = ProjectList(home: Projects.home)
                return list.takeUnfinished() == nil
            }
            exit(0)
        } catch {
            print(menuFailurePrefix + error.localizedDescription)
            exit(1)
        }
    }
}

/// The real workspace, with the mouse and the keyboard.
@MainActor final class Stage {
    var lib: Library
    let window: PointerWindow
    let spoken: SpokenView

    convenience init(_ projectHome: URL, photo: URL, others: [Photo] = []) throws {
        let project = try Project.fixture(at: projectHome)
        try project.save([workspacePhoto(photo, bytes: Data(contentsOf: photo), width: 24, height: 16)] + others)
        try self.init(Library(project: project))
    }

    /// `whole` has the projects too.
    init(_ lib: Library, whole: Bool = false) throws {
        self.lib = lib
        window = PointerWindow(height: 830)
        let projects = Projects(library: lib)
        spoken = whole ? try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade)), in: window)
            : try SpokenView(BelowTopBar(projects: projects) { _ in
                Workspace(lib: lib, projects: projects, canvasShade: .constant(Style.canvasShade)).modifier(CardMonitor(lib: lib))
            }, in: window)
        window.orderBack(nil)
        try waitFor("No workspace key monitor") { lib.keyboard.view?.handle != nil && lib.monitor != nil }
    }

    init(projects: Projects) throws {
        guard let library = projects.library else { throw Failure("No open project") }
        lib = library
        window = PointerWindow(height: 830)
        spoken = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade)), in: window)
        window.orderBack(nil)
        try waitFor("No workspace for this project") { lib.keyboard.view?.window === window }
    }

    /// The workspace with something around it.
    init(_ lib: Library, in window: PointerWindow, _ view: some View) throws {
        (self.lib, self.window) = (lib, window)
        spoken = try SpokenView(view, in: window)
        window.orderBack(nil)
        try waitFor("No workspace key monitor") { lib.keyboard.view?.handle != nil && lib.monitor != nil }
    }

    func close() { lib.stopMonitoring(); spoken.close() }

    /// A button can still move while the view around it fills in. Nobody clicks that fast, so this waits
    /// until the place stays the same. If it moves under the mouse, the app would lose the click for a person, too.
    /// The words can change while it waits, as on a project's tile that has just read its photos, so this follows the
    /// button and not its name. `held` runs while the button is down.
    func click(_ name: String, modifiers: NSEvent.ModifierFlags = [], held: () throws -> Void = {}) throws {
        var target = spoken.all().first { spoken.label($0) == name }
        func look() -> CGRect {
            let all = spoken.all()
            target = all.first { $0 === target } ?? all.first { spoken.label($0) == name }
            return target.map { window.convertFromScreen(spoken.frame(of: $0)) } ?? .zero
        }
        var place = look(), turns = 0
        guard place.width > 0 else { throw Failure("Nothing on screen is called \(name)") }
        try waitFor("\(name) keeps moving, now to \(place)") {
            let now = look()
            guard now.width > 0 else { throw Failure("\(name) went away before the click: \(spoken.labels)") }
            (place, turns) = (now, now == place ? turns + 1 : 0)
            return turns > 2
        }
        let point = CGPoint(x: place.midX, y: place.midY)
        var moved = CGRect.zero
        try window.click(point, modifiers: modifiers) {
            try held()
            moved = look()
        }
        guard moved.isEmpty || moved.contains(point) else { throw Failure("\(name) moved from \(place) to \(moved) under the mouse") }
    }

    func clickField(_ name: String, typing keys: [NSEvent] = []) throws {
        try aimField(name)
        try clickAimedField()
        try queued(keys)
        try waitFor("A click on \(name) does not let you type") { self.window.firstResponder is NSTextView }
    }

    func aimField(_ name: String) throws {
        // On macOS 15 the scroll view can still take the click after the field has its final frame.
        try waitFor("The mouse cannot reach \(name)") {
            let frame = window.convertFromScreen(spoken.frame(name))
            guard !frame.isEmpty else { return false }
            window.mouse = CGPoint(x: frame.midX, y: frame.midY)
            let hit = window.contentView?.hitTest(window.mouse)
            let field = hit as? NSTextField ?? (hit as? NSTextView)?.delegate as? NSTextField
            return field?.accessibilityLabel() == name && field?.isEnabled == true && field?.isEditable == true
        }
    }

    /// Before macOS 26 a text field follows the mouse in a loop of its own, which ends only with a release that is already waiting.
    func clickAimedField() throws {
        let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].compactMap {
            NSEvent.mouseEvent(with: $0, location: window.mouse, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: $0 == .leftMouseUp ? 0 : 1)
        }
        guard events.count == 2 else { throw Failure("No mouse event") }
        NSApp.postEvent(events[1], atStart: false)
        window.sendEvent(events[0])
        if NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil { window.sendEvent(events[1]) }
    }

    func keyEvent(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        else { throw Failure("No key event") }
        return event
    }

    func sendKey(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        try sendKey(keyEvent(code, text, flags))
    }

    func sendKey(_ event: NSEvent) throws {
        // Like the key monitor: a field keeps its keys, except for Escape in a dialogue.
        if try window.firstResponder is NSTextView && event.keyCode != 53 || !window.handles(event, in: lib) { window.sendEvent(event) }
    }

    func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        try sendKey(code, text, flags)
        try nextTurn("The window did not process the key")
    }

    /// Who gets the next key, and what else decides what it does.
    var state: String {
        let responder = window.firstResponder
        let field = (responder as? NSTextView)?.delegate as? NSTextField
        let keyboard = field.map { "field \($0.accessibilityLabel() ?? $0.placeholderString ?? "without a name")" } ?? responder.map { "\(type(of: $0))" } ?? "nobody"
        return "keyboard with \(keyboard), search “\(lib.filter.search)”, active \(lib.active?.name ?? "none"), selected \(lib.selected.count), "
            + "shown \(lib.visible.count), presenting \(lib.presenting), editing \(lib.editingText), can stack \(lib.canStack), status “\(lib.status)”"
    }

    /// The photo has the keyboard again once a dialogue is gone. Anything typed before that would end up in a field.
    func photoHasKeys(after step: String) throws {
        let before = state, start = ContinuousClock.now
        while window.firstResponder is NSTextView {
            guard ContinuousClock.now - start < .seconds(5) else { throw Failure("\(step) leaves the photo without the keyboard: at first \(before), after 5 s \(state)") }
            try nextTurn("The keyboard did not move")
        }
        print("Keyboard after \(step): \((ContinuousClock.now - start) / .milliseconds(1)) ms, at first \(before)")
    }

    /// What opens takes the keyboard without a click.
    func someoneHasKeys(after step: String) throws {
        try waitFor("\(step) leaves nobody with the keyboard: \(state)") { window.firstResponder !== window }
        try nextTurn("The keyboard did not move")
    }

    func write(_ text: String) throws { for letter in text { try key(0, String(letter)) } }
    var typed: String? { (window.firstResponder as? NSTextView)?.string }

    /// Lists `card` as the source.
    func open(_ card: URL, _ button: String) throws {
        // Import starts in the last card, or else in the user's Pictures.
        lib.offeredCard = card
        try click(Page.importing.rawValue)
        if spoken.texts.contains(where: { $0.hasPrefix("Choose a folder on the left") }) { throw Failure("Import asks for a folder that is already chosen") }
        try waitFor("Missing \(button) for \(card.lastPathComponent)") { self.spoken.contains(button) }
    }
}

@discardableResult
@MainActor private func typeAfterError(_ lib: Library, in window: NSWindow, keys: [(UInt16, String)] = [(35, "p"), (23, "5")]) throws -> String {
    var trace = ""
    func record(_ step: String) {
        let editor = window.firstResponder as? NSTextView
        let field = editor?.delegate as? NSTextField
        let owner = field?.accessibilityLabel() ?? window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        trace += " \(step) \(owner)"
        if let editor { trace += " “\(editor.string)” selection \(editor.selectedRange()) marked \(editor.markedRange())" }
    }
    record("before")
    lib.error = "Could not read the photo"
    let view = SpokenView(reading: window)
    try waitFor("The error did not open") { view.contains("OK") }
    record("error")
    // A busy main thread can deliver all three keys before the next view update.
    for (code, text) in [(UInt16(53), "\u{1b}")] + keys {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw Failure("No key event") }
        // AppKit doesn't deliver an unhandled Backspace to a background window.
        // If the editor went away, the app must still see it as a shortcut.
        if code == 51 && window.firstResponder is NSTextView { window.sendEvent(event) }
        else { NSApp.sendEvent(event) }
        record(code == 53 ? "Esc" : text.debugDescription)
    }
    guard lib.error == nil else { throw Failure("Escape left the error open.\(trace)") }
    return trace
}

/// Deliver the whole burst before SwiftUI gets a turn to put a field in the window.
@MainActor func queued(_ events: [NSEvent]) throws {
    for event in events.reversed() { NSApp.postEvent(event, atStart: true) }
    let burst = try events.map { key in
        guard let event = NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .default, dequeue: true),
              event.window === key.window, event.keyCode == key.keyCode else { throw Failure("Lost a queued key") }
        return event
    }
    for event in burst { NSApp.sendEvent(event) }
}

@MainActor private func checkFirstLetters(_ root: URL) throws -> Bool {
    for name in ["Search photos", "Keywords", "Collection name", "Preset name", "Snapshot name", "Go to folder", "Exposure"] {
        let lib = try localLibrary(root.appending(path: "Typing " + name), count: 1)
        let stage = try Stage(lib)
        defer { stage.close() }
        let number = name == "Exposure"
        let keys = try [number ? stage.keyEvent(19, "2") : stage.keyEvent(35, "p"), stage.keyEvent(23, "5")]
        switch name {
        case "Search photos", "Keywords":
            if name == "Keywords" { lib.sheet = .credit } else { lib.send(.grid) }
            try stage.clickField(name, typing: keys)
        case "Collection name", "Preset name":
            lib.sheet = name == "Collection name" ? .album : .savePreset
            try queued(keys)
        default:
            let control = name == "Snapshot name" ? "New Snapshot" : name
            if name == "Go to folder" {
                let card = root.appending(path: "Source")
                try FileManager.default.createDirectory(at: card.appending(path: "DCIM"), withIntermediateDirectories: true)
                lib.offeredCard = card
                lib.sheet = .ingest
            }
            try waitFor("No \(control)") { stage.spoken.frame(control).width > 0 }
            let frame = stage.window.convertFromScreen(stage.spoken.frame(control))
            let point = CGPoint(x: number ? frame.maxX - 18 : frame.midX, y: frame.midY)
            try stage.window.send(.leftMouseDown, at: point)
            try stage.window.send(.leftMouseUp, at: point)
            for key in keys { NSApp.sendEvent(key) }
        }
        try waitFor("No editor for \(name)") { stage.typed != nil }
        guard stage.typed == (number ? "25" : "p5"), lib.photos[0].rating == 0, lib.photos[0].flag == .none else {
            throw Failure("Typing into \(name) gave \(stage.typed ?? "no text"), \(stage.state)")
        }
    }
    return true
}

@MainActor private func checkMaskTyping(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let keys: [(UInt16, String)] = [(51, "\u{7f}"), (7, "x"), (35, "p"), (29, "0"), (18, "1"), (19, "2"), (20, "3"),
                                    (21, "4"), (23, "5"), (1, "s"), (48, "\t"), (53, "\u{1b}")]
    let lib = try localLibrary(root.appending(path: "Rename"), count: 1)
    let stage = try Stage(lib)
    defer { stage.close() }
    try paint(lib)
    for (code, text) in keys {
        // Try one name with the panel that contains it hidden.
        if text == "s" { try queued([stage.keyEvent(48, "\t", .option)]) }
        let before = lib.photos[0], armed = lib.masks.brush.armed, sidebar = lib.workspace.sidebar
        let ends = code == 48 || code == 53
        let expected = (code == 51 ? "" : text) + "ab"
        var burst = try [stage.keyEvent(36, "\r"), stage.keyEvent(code, text)]
        if !ends { burst += try [stage.keyEvent(0, "a"), stage.keyEvent(11, "b"), stage.keyEvent(36, "\r")] }
        try queued(burst)
        try waitFor("Key \(code) left the rename open") { lib.masks.renaming == nil }
        let saved = try lib.project.savedPhotos()[0]
        guard saved.rating == before.rating, saved.flag == before.flag, lib.workspace.sidebar == sidebar, lib.workspace.inspector,
              lib.masking, lib.masks.brush.armed == armed, lib.masks.items.count == 1, saved.edits == lib.photos[0].edits,
              ends ? saved.edits == before.edits : lib.masks.items.first?.name == expected else {
            throw Failure("Key \(code) left \(lib.masks.items.map(\.name)), flag \(saved.flag), rating \(saved.rating), \(stage.state)")
        }
    }
    return true
}

@MainActor private func checkLeavingName(_ root: URL) throws -> Bool {
    for destination in ["Next photo", "Library"] {
        let lib = try localLibrary(root.appending(path: destination))
        let stage = try Stage(lib, whole: true)
        defer { stage.close() }
        try paint(lib)
        try stage.key(36, "\r")
        try waitFor("No mask editor") { stage.typed != nil }
        try stage.write("ab")
        try typeAfterError(lib, in: stage.window, keys: [(8, "c")])
        guard stage.typed == "abc" else { throw Failure("Lost text before clicking \(destination)") }
        // Escape and the next letter land together, before the workspace is visible again.
        try waitFor("The error still covers \(destination)") { !stage.spoken.contains("OK") }
        try stage.click(destination)
        try waitFor("Did not reach \(destination)") { destination == "Library" ? !lib.develop : lib.current == lib.photos[1].id }
        let saved = try lib.project.savedPhotos()
        guard let record = saved[0].edits.masks, try MaskSet(record).items(width: saved[0].width, height: saved[0].height).first?.name == "abc",
              saved[1].edits.masks == nil else { throw Failure("\(destination) lost the name on the original photo") }
    }
    return true
}

@MainActor private func checkMarkedName(_ root: URL) throws -> Bool {
    for mark in ["に", "´"] {
        let stage = try Stage(localLibrary(root.appending(path: "Mark-" + mark), count: 1))
        defer { stage.close() }
        try paint(stage.lib)
        try stage.key(36, "\r")
        try waitFor("No mask editor") { stage.typed != nil }
        try stage.write("ab")
        guard let editor = stage.window.firstResponder as? NSTextView else { throw Failure("No field editor") }
        editor.setMarkedText(mark, selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        let range = editor.markedRange()
        guard editor.hasMarkedText() else { throw Failure("Could not mark \(mark)") }
        stage.lib.error = "Could not read the photo"
        try waitFor("No error over the name") { stage.spoken.contains("OK") }
        guard stage.typed == "ab" + mark, editor.markedRange() == range else { throw Failure("Opening the error lost \(mark)") }
        NSApp.sendEvent(try stage.keyEvent(53, "\u{1b}"))
        try waitFor("The error stayed open") { !stage.spoken.contains("OK") }
        guard stage.typed == "ab" + mark, editor.markedRange() == range else { throw Failure("Dismissing the error lost \(mark)") }
    }
    return true
}

/// Each one opens twice, always with the photo holding the keyboard before.
@MainActor private func checkOpeningKeys(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Opening", directoryHint: .isDirectory), card = base.appending(path: "Card", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: card.appending(path: "DCIM"), withIntermediateDirectories: true)
    for i in 1...2 { _ = try cardPhoto(card.appending(path: "DCIM/card-\(i).jpg"), 600 + i) }
    let first = try cardPhoto(base.appending(path: "first.jpg"), 0), real = ImportWorkspace.cards
    defer { ImportWorkspace.cards = real }
    ImportWorkspace.cards = { _ in [card] }
    func stage(_ people: [String]) throws -> Stage {
        try Stage(base.appending(path: "Project \(people.count)"), photo: first, others: people.enumerated().map { i, person in
            var photo = try workspacePhoto(base.appending(path: "\(i).jpg"), bytes: Data([UInt8(i), 6]))
            photo.photographer = person
            return photo
        })
    }
    do {
        let named = try stage(["Ann Lee", "Cy Moss"])
        defer { named.close() }
        named.lib.keyboard.reachesAll = { false }
        for turn in ["first", "second"] {
            if turn == "first" {
                try named.open(card, "Import 2 photos")
                try named.key(125, "\u{F701}")
                guard named.spoken.isSelected("From the photo") else { throw Failure("↓ in the grid assigns a photographer") }
            } else {
                // No turn for SwiftUI to give Import the keyboard before Tab.
                named.lib.offeredCard = card
                try named.sendKey(34, "i", [.command, .shift])
                guard named.lib.sheet == .ingest else { throw Failure("⇧⌘I did not open Import") }
            }
            let before = named.spoken.layouts()
            try queued([named.keyEvent(48, "\t"), named.keyEvent(125, "\u{F701}")])
            guard named.lib.importDraft?.name == "Cy Moss" else {
                throw Failure("↓ after Tab, \(turn) time: name “\(named.lib.importDraft?.name ?? "no draft")”, layouts \(before) → \(named.spoken.layouts()), \(named.state)")
            }
            try waitFor("Cy Moss is chosen but not ticked, \(turn) time: \(named.state)") { named.spoken.isSelected("Cy Moss") }
            try named.sendKey(48, "\t", .shift)
            try named.key(125, "\u{F701}")
            guard named.lib.importDraft?.name == "Cy Moss" else { throw Failure("⇧Tab leaves arrows with the names") }
            try named.click("From the photo")
            try named.key(125, "\u{F701}")
            try named.key(0, "a")
            guard named.lib.importDraft?.name == "Cy Moss", named.typed == nil else { throw Failure("Click, ↓ and a change the credit") }
            if turn == "first" {
                try named.click("Library")
            } else {
                try named.key(48, "\t", .shift)
                named.lib.keyboard.reachesAll = { true }
                try named.sendKey(48, "\t")
                try named.key(125, "\u{F701}")
                guard named.lib.importDraft?.name == "Cy Moss" else { throw Failure("Import takes Tab from Keyboard navigation") }
                try named.key(53, "\u{1b}")
                guard named.lib.sheet == nil else { throw Failure("Escape left Import open") }
            }
            try named.photoHasKeys(after: "Import")
        }
    }
    let empty = try stage([])
    defer { empty.close() }
    empty.lib.keyboard.reachesAll = { false }
    for turn in ["first", "second"] {
        try empty.open(card, "Import 2 photos")
        guard empty.typed == nil else { throw Failure("Import starts typing a photographer") }
        try queued([empty.keyEvent(48, "\t"), empty.keyEvent(35, "P", .shift)])
        try waitFor("Tab does not let you type") { empty.typed != nil }
        try empty.write("ax")
        guard empty.typed == "Pax" else { throw Failure("Import does not take a name, \(turn) time: \(empty.state)") }
        // Another panel shows the field then. It must not take the keyboard by itself.
        try empty.click("Add")
        try empty.click("Copy")
        try waitFor("Copy did not open") { empty.lib.importDraft?.importing.copy == true && empty.typed == nil }
        guard empty.window.firstResponder === empty.window else { throw Failure("Add and Copy move the keyboard: \(empty.state)") }
        try empty.click("Library")
        try empty.photoHasKeys(after: "Import")
        empty.lib.beginPreset()
        try empty.someoneHasKeys(after: "Save Preset, \(turn) time,")
        try empty.write("Mine")
        guard empty.typed?.hasSuffix("Mine") == true else { throw Failure("Save Preset does not take a name, \(turn) time: \(empty.state)") }
        empty.lib.cancelPresentation()
        try nextTurn("Save Preset did not close")
        try empty.photoHasKeys(after: "Save Preset")
    }
    for (sheet, field) in [(Sheet.album, "Collection name"), (.savePreset, "Preset name"), (.credit, "Keywords")] {
        empty.lib.sheet = sheet
        try empty.clickField(field)
        try empty.write("x")
        try typeAfterError(empty.lib, in: empty.window)
        try waitFor("Typing after Escape missed \(field)") { empty.typed == "xp5" }
        if sheet == .album {
            let name = (empty.window.firstResponder as? NSTextView)?.delegate as? NSTextField
            try typeAfterError(empty.lib, in: empty.window, keys: [(0, "a"), (36, "\r")])
            try waitFor("Return overtook the last letter in the collection name") {
                empty.lib.sheet == nil ? empty.lib.albums.contains("xp5a") : name?.stringValue == "xp5a"
            }
            if empty.lib.sheet == nil { continue }
        }
        if sheet == .credit {
            // Close the dialogue in the same turn as the error. The window
            // itself can have the keyboard. Space tells us who gets it.
            let photo = empty.lib.active
            try typeAfterError(empty.lib, in: empty.window)
            empty.lib.sheet = nil
            try waitFor("The closed field kept the keyboard") {
                empty.typed == nil && empty.lib.keyboard.view?.presenting == false
            }
            NSApp.sendEvent(try empty.keyEvent(49, " "))
            guard empty.lib.loupe, empty.lib.active?.rating == photo?.rating, empty.lib.active?.flag == photo?.flag else {
                throw Failure("The photo should receive only Space after the field closes: \(empty.state)")
            }
            continue
        }
        NSApp.sendEvent(try empty.keyEvent(53, "\u{1b}"))
        try waitFor("Escape left \(field) open") { empty.lib.sheet == nil && !empty.lib.presenting }
        try empty.photoHasKeys(after: field)
    }

    return true
}

@MainActor private func checkMaskFocus(_ root: URL) throws -> Bool {
    let base = root.appending(path: "Mask focus")
    let masks = try Stage(localLibrary(base.appending(path: "Mask"), count: 1))
    defer { masks.close() }
    try paint(masks.lib)
    let photo = masks.lib.current
    try masks.key(36, "\r")
    try waitFor("Return did not start a mask name") { masks.typed != nil }
    try masks.write("ab")
    // Send keys through the app monitor while the error covers the editor.
    for (code, text) in [(UInt16(36), "\r"), (76, "\u{3}"), (49, " ")] {
        let message = "Could not read the photo", view = masks.spoken
        masks.lib.error = message
        try waitFor("No error over the mask name") { view.contains("OK") }
        guard let editor = masks.window.firstResponder as? NSTextView,
              let label = view.all().first(where: { view.read($0, "accessibilityValue") as? String == message }),
              let rect = (view.read(label, "accessibilityFrame") as? NSValue)?.rectValue, !rect.isEmpty else {
            throw Failure("Missing error message or mask name")
        }
        let selection = editor.selectedRange()
        let frame = masks.window.convertFromScreen(rect)
        try masks.window.click(CGPoint(x: frame.minX + 5, y: frame.midY))
        for (key, letter) in [(UInt16(35), "p"), (51, "\u{7f}"), (123, "\u{f702}"), (124, "\u{f703}"), (48, "\t")] {
            NSApp.sendEvent(try masks.keyEvent(key, letter))
            guard masks.lib.error != nil, masks.window.firstResponder === editor, editor.string == "ab", editor.selectedRange() == selection else {
                throw Failure("Clicking the message or pressing key \(key) disturbed the mask name")
            }
        }
        NSApp.sendEvent(try masks.keyEvent(code, text))
        guard masks.lib.error == nil, masks.typed == "ab", masks.lib.masks.items.count == 1 else {
            throw Failure("Key \(code) did not dismiss just the error")
        }
        try waitFor("The error stayed on screen") { !view.contains("OK") }
    }
    try typeAfterError(masks.lib, in: masks.window, keys: [(51, "\u{7f}"), (35, "p")])
    guard photo != nil, masks.lib.active?.id == photo, masks.lib.masks.items.count == 1, masks.typed == "ap" else {
        throw Failure("Backspace and p left \(masks.lib.masks.items.count) masks, name \(masks.typed ?? "-"), \(masks.state)")
    }
    let frame = masks.window.frame
    try masks.window.click(CGPoint(x: frame.width / 2, y: frame.height / 2))
    guard masks.typed == nil, masks.lib.masks.items.first?.name == "ap" else {
        throw Failure("Clicking the photo lost the mask name or left it editing")
    }
    try paint(masks.lib)
    try masks.key(36, "\r")
    try waitFor("No second mask name") { masks.typed != nil }
    try masks.write("second")
    try masks.click("ap, 1 of 2")
    try waitFor("Selecting another mask lost the new name") {
        masks.lib.masks.selected?.name == "ap" && masks.lib.masks.items.last?.name == "second"
    }
    try masks.key(36, "\r")
    try waitFor("Cannot edit the mask name again") { masks.typed != nil }
    try masks.write("next")
    let name = masks.typed
    masks.lib.sheet = .savePreset
    try waitFor("Opening Save Preset lost the unfinished mask name") {
        masks.lib.masks.renaming == nil && masks.lib.masks.items.first?.name == name
    }

    // Someone who clicks into a field in the turn between keeps the keyboard.
    for clicks in [false, true] {
        let keyboard = WorkspaceKeys.Focus(), other = NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 22))
        let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        let shown = try SpokenView(LateField(keyboard: keyboard) {
            window.contentView?.addSubview(other)
            if clicks { window.makeFirstResponder(other) }
        }, in: window)
        defer { shown.close() }
        try waitFor("The field did not appear") { shown.contains("Late") }
        try waitFor("The late field never finished opening") { keyboard.opening == nil && window.firstResponder is NSTextView }
        guard window.firstResponder is NSTextView, (other.currentEditor() != nil) == clicks else {
            throw Failure("A field that appears \(clicks ? "takes the keyboard from someone" : "does not take the keyboard")")
        }
    }
    return true
}

/// A field that comes later than the window, and what happens in the same turn.
private struct LateField: View {
    let keyboard: WorkspaceKeys.Focus
    let meanwhile: () -> Void
    @ViewState private var late: WorkspaceKeys.Typing?
    @ViewState private var typing = false

    var body: some View {
        VStack {
            if let late {
                OpeningField(text: .constant(""), editing: $typing, request: late).accessibilityLabel("Late").onAppear(perform: meanwhile)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceKeys(focus: keyboard, suspendHover: {}, handle: { _ in false }))
        .task { late = WorkspaceKeys.Typing(keyboard) }
    }
}

@MainActor private func checkLensText(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let folder = root.appending(path: "Lens text"), first = root.appending(path: "lens-first.jpg")
    let raw = root.appending(path: "lens-second.dng"), bytes = Data([1])
    try workspaceJPEG().write(to: first)
    try bytes.write(to: raw)
    let stage = try Stage(folder, photo: first, others: [workspacePhoto(raw, bytes: bytes)]), lib = stage.lib
    defer { stage.close() }
    for panel in ["Basic", "Grain"] { lib.panels.open[panel] = false }
    lib.panels.open["Lens Corrections"] = true
    lib.select(lib.photos[0])
    lib.send(.develop)
    func shows(_ text: String) -> Bool { stage.spoken.texts.contains { $0.contains(text) } }
    let unsuited = "need the original RAW file", unreadable = "can’t read lens corrections"
    try waitFor("No text for the JPEG") { shows(unsuited) }
    lib.select(lib.photos[1])
    try nextTurn("The panel did not follow the photo")
    try waitFor("No text for the RAW") {
        if shows(unsuited) { throw Failure("The text of the photo before stays while the next one is read") }
        return shows(unreadable)
    }
    return true
}

@MainActor private func checkImportScreen(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default
    let shoot = root.resolvingSymlinksInPath().appending(path: "Import screen", directoryHint: .isDirectory)
    let folder = shoot.appending(path: "DCIM", directoryHint: .isDirectory)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let sample = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg") else { throw Failure("No sample photo") }
    let jpeg = try Data(contentsOf: sample)
    /// Different files with the same picture. Data after the end of a JPEG is allowed.
    func add(_ numbers: ClosedRange<Int>) throws {
        for i in numbers { try (jpeg + Data([UInt8(i)])).write(to: folder.appending(path: "\(i).jpg")) }
    }
    func files() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: manager.contentsOfDirectory(atPath: folder.path).map { ($0, try Data(contentsOf: folder.appending(path: $0))) })
    }
    try add(1...3)
    let before = try files()
    let first = root.appending(path: "import-first.jpg")
    try jpeg.write(to: first)
    let stage = try Stage(root.appending(path: "Import screen project"), photo: first)
    defer { stage.close() }
    let lib = stage.lib, project = lib.project, window = stage.window, spoken = stage.spoken
    func click(_ name: String) throws { try stage.click(name) }
    func key(_ code: UInt16, _ text: String) throws { try stage.key(code, text) }
    func open() throws {
        try stage.open(shoot, "Import 3 photos")
        try waitFor("Import does not offer to track the folder") { spoken.contains("Track this folder") }
    }
    func untouched(_ what: String) throws {
        guard lib.job == nil, lib.photos.map(\.url) == [first], lib.photos[0].rating == 0, lib.photos[0].flag == .none,
              lib.trackedFolders.isEmpty, try project.afterSaves().trackedFolders().isEmpty, try project.importDestinations().isEmpty,
              try files() == before else { throw Failure("\(what) changed the project or the folder") }
    }

    try open()
    try untouched("Opening Import")
    try click("2.jpg")
    try key(5, "g")
    guard lib.sheet == nil else { throw Failure("G stays in Import") }
    try stage.key(34, "i", [.command, .shift])
    try nextTurn("Import did not reopen")
    guard spoken.contains("Import 2 photos"), !spoken.isSelected("2.jpg") else { throw Failure("Leaving Import lost the ticks") }
    try click("2.jpg")
    try click("Track this folder")
    try stage.clickField("Photographer")
    // Each of these is a shortcut in the grid.
    for (code, text) in [(UInt16(35), "p"), (7, "x"), (23, "5")] { try key(code, text) }
    guard (window.firstResponder as? NSTextView)?.string == "px5" else { throw Failure("The photographer's name lost a key") }
    try key(53, "\u{1b}")
    guard lib.sheet == nil else { throw Failure("Escape does not close Import") }
    try stage.photoHasKeys(after: "Escape")
    try key(23, "5")
    guard lib.photos[0].rating == 5, lib.filter.search.isEmpty else { throw Failure("5 does not rate the photo after Escape: \(stage.state)") }
    try key(29, "0")
    try untouched("Escape")

    try open()
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: shoot])
    try waitFor("Import keeps the photos of a lost drive") { spoken.contains("Import 0 photos") && !spoken.contains("Import 3 photos") }
    guard spoken.texts.contains("Drive disconnected.") || spoken.contains("Drive disconnected.") else {
        throw Failure("Import does not say that the drive is gone")
    }
    try click("Import 0 photos")
    try untouched("A lost drive")
    try click("Library")
    guard lib.sheet == nil else { throw Failure("Library does not close Import") }

    try open()
    try click("Track this folder")
    NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
    try nextTurn("The workspace did not notice another app")
    try click("Import 3 photos")
    guard lib.sheet == nil, lib.job != nil else { throw Failure("Import does not start") }
    try waitFor("Add did not finish") { lib.job == nil }
    guard lib.error == nil, lib.photos.count == 4, Set(lib.photos.dropFirst().map(\.url.lastPathComponent)) == Set(before.keys),
          lib.photos.dropFirst().allSatisfy({ $0.url.deletingLastPathComponent().path == folder.path }),
          try project.afterSaves().trackedFolders().map(\.path) == [folder.path], try files() == before else {
        throw Failure(lib.error ?? "Add did not use the photos where they are")
    }
    let receipt = lib.status
    guard receipt != "Ready", let wheel = try stage.keyEvent(0, "a").cgEvent else { throw Failure("No Add message or event") }
    wheel.type = .scrollWheel
    wheel.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 1)
    guard let scroll = NSEvent(cgEvent: wheel), scroll.window === window else { throw Failure("No scroll in this window") }
    NSApp.sendEvent(scroll)
    guard lib.status == receipt else { throw Failure("Scrolling cleared the Add message") }
    NSApp.sendEvent(try stage.keyEvent(53, "\u{1b}"))
    guard lib.status != receipt else { throw Failure("A key left the Add message") }

    // The same folder again.
    lib.offeredCard = shoot
    try click(Page.importing.rawValue)
    try waitFor("Import does not say what is already in the project") { spoken.texts.contains("3 photos are already in the project") }
    guard spoken.contains("Import 0 photos"), !spoken.isSelected("1.jpg") else { throw Failure("Import offers photos that are already in the project") }
    try click("Select photos already in the project")
    guard spoken.contains("Import 3 photos"), spoken.isSelected("1.jpg") else { throw Failure("Photos in the project cannot be ticked") }
    try click("Deselect photos already in the project")
    guard !spoken.isSelected("1.jpg") else { throw Failure("Photos in the project cannot be unticked again") }
    try click("3.jpg")
    try stage.click("1.jpg", modifiers: .shift)
    guard spoken.contains("Import 3 photos") else { throw Failure("Shift-click does not tick a range") }
    try click("2.jpg")
    try stage.click("3.jpg", modifiers: .shift)
    guard spoken.contains("Import 1 photo"), spoken.isSelected("1.jpg") else { throw Failure("Shift-click does not untick a range") }
    try click("Library")

    // Closing the window in the middle of a review stops the folder watch, not the import.
    try add(4...9)
    let arrived = try files()
    lib.scanFolders()
    try waitFor("New photos did not reach review") { !lib.scanningFolders && lib.newPhotos.count == 6 }
    try click("Review new photos")
    // The list is out of date once the drive comes back. Importing it would fail for every file.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: shoot])
    try waitFor("A review stays open after its drive came back") { lib.sheet == nil }
    try waitFor("New photos did not return to review") { !lib.scanningFolders && lib.newPhotos.count == 6 }
    try click("Review new photos")
    try waitFor("The review did not list the new photos") { spoken.contains("Import 6 photos") }
    try click("Import 6 photos")
    guard lib.job != nil else { throw Failure("The review does not start") }
    window.contentView = nil
    try waitFor("The window did not close") { lib.monitor == nil }
    guard lib.job != nil else { throw Failure("The review ended before the window closed") }
    try waitFor("The review did not finish") { lib.job == nil }
    guard lib.error == nil, try project.savedPhotos().count == 10, try files() == arrived else {
        throw Failure("Closing the window lost the review: \(lib.error ?? lib.status)")
    }
    return true
}

/// Retiring the JPEGmini switch must leave a single handoff choice that Export Again and presets can use.
@MainActor private func checkAfterExport() throws -> Bool {
    let defaults = UserDefaults.standard
    let old = "openExportsInJPEGmini", keys = [old, "afterExport", "recentExportApps", "exportPresets", "previousExport", "convertedExportActions"]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
    for key in keys { defaults.removeObject(forKey: key) }
    var settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ExportOptions())) as? [String: Any] ?? [:]
    settings["jpegmini"] = true
    defaults.set(try JSONSerialization.data(withJSONObject: [["name": "Delivery", "settings": settings]]), forKey: "exportPresets")
    defaults.set(true, forKey: old)
    AfterExport.migrate()
    guard defaults.object(forKey: old) == nil, case .application(let chosen) = AfterExport.saved,
          chosen.identifier == ExportApp.jpegmini.identifier,
          let converted = defaults.data(forKey: "exportPresets"),
          try ExportPreset.load(converted).first?.settings.action == .application(chosen),
          !converted.contains(Data("\"jpegmini\"".utf8)) else { throw Failure("The post-processing choice was lost") }
    var options = ExportOptions()
    options.afterExport = .application(chosen)
    let presets = try ExportPreset.change([], name: "Delivery", settings: options)
    AfterExport.finder.remember()
    AfterExport.migrate()
    guard AfterExport.saved == .finder,
          try ExportPreset.load(JSONEncoder().encode(presets)).first?.settings.action == .application(chosen) else {
        throw Failure("A previous post-processing choice replaced the current choice or changed the preset")
    }
    return true
}

/// Export from a zoomed photo. Return must use the settings on screen even if the preview is still loading.
@MainActor private func checkQuickExport(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Quick export")
    let folder = base.appending(path: "Deliver", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = base.appending(path: "Lake.jpg")
    try workspaceJPEG().write(to: file)
    let other = base.appending(path: "Shore.jpg"), bytes = try workspaceJPEG() + Data([1])
    try bytes.write(to: other)
    let stage = try Stage(base.appending(path: "Project"), photo: file, others: [workspacePhoto(other, bytes: bytes, width: 24, height: 16)])
    let lib = stage.lib
    let previous = lib.previousExport
    defer { stage.close(); lib.previousExport = previous }
    var plan: Result<DeliveryBatch.Previous, Error>?
    Task {
        do { plan = .success(try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: folder, options: ExportOptions()).previous) }
        catch { plan = .failure(error) }
    }
    try waitFor("No previous export") { plan != nil }
    lib.previousExport = try plan?.get()
    // Opening from the bar after changing selection must replace both the preview and the files Return writes.
    try stage.click("Export")
    try stage.key(53, "\u{1b}")
    try stage.key(124, "\u{f703}")
    guard lib.active?.url == other else { throw Failure("The other photo was not selected") }
    try stage.click("Export")
    try stage.key(36, "\r")
    try waitFor("The second visit did not export") { lib.sheet == nil && lib.job == nil }
    let written = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    guard written == ["Shore.jpg"] else { throw Failure("Shore was selected but Return exported \(written)") }
    try FileManager.default.removeItem(at: folder.appending(path: "Shore.jpg"))

    // Browsing selected photos in Develop keeps the selection for both ways into Export.
    try stage.key(0, "a", .command)
    try stage.click("Export")
    try stage.click("Remove from export")
    try stage.key(6, "z", .command)
    guard stage.spoken.contains("Export 2 photos") else { throw Failure("Undo lost a photo from Export") }
    try stage.click("Develop")
    try stage.key(123, "\u{f702}")
    try stage.click("Export")
    guard stage.spoken.contains("Export 2 photos") else { throw Failure("A visit to one member lost the set") }
    try stage.key(14, "e", [.command, .shift])
    guard stage.spoken.contains("Export 2 photos"), lib.selected.count == 2, lib.current == lib.visible.first?.id else {
        throw Failure("Browsing the selection in Develop changed it: \(stage.state)")
    }
    try stage.key(53, "\u{1b}")
    try stage.click("Library")
    try stage.click("Lake.jpg")
    try stage.key(2, "d")
    try stage.key(6, "z")
    let photo = lib.current, state = lib.workspace
    guard lib.develop, state.zoom != 0 else { throw Failure("No zoomed photo") }
    try stage.key(14, "e", [.command, .shift])
    try stage.clickField("Filename prefix")
    try stage.write("edge")
    guard stage.typed == "edge" else { throw Failure("G, D or E left the prefix field") }
    try stage.key(36, "\r")
    try stage.photoHasKeys(after: "Finishing the prefix")
    guard lib.sheet == .export, lib.job == nil else { throw Failure("Typing Return started an export") }
    try stage.key(53, "\u{1b}")
    try stage.key(14, "e", [.command, .shift])
    try waitFor("Lost the name on returning to Export") { stage.spoken.texts.contains("edge-0001.jpg") }
    try stage.key(36, "\r")
    try waitFor("Return left Export open: \(stage.state)") { lib.sheet == nil && lib.job == nil }
    try stage.photoHasKeys(after: "Export")
    guard lib.develop, lib.current == photo, lib.workspace.zoom == state.zoom, lib.workspace.sidebar == state.sidebar,
          lib.workspace.inspector == state.inspector, lib.workspace.strip == state.strip,
          try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["edge-0001.jpg"] else {
        throw Failure("Export lost the photo, panels, zoom or file: \(stage.state)")
    }

    // The KB limit takes precedence. Leave without sending anything to the application.
    lib.previousExport?.options.afterExport = .application(ExportApp.jpegmini)
    try stage.key(14, "e", [.command, .shift])
    try waitFor("The JPEG quality suggestion is missing") { stage.spoken.contains("Use 100%") }
    try stage.click("Limit JPEG file size")
    guard !stage.spoken.contains("Use 100%") else { throw Failure("The quality suggestion ignores the size limit") }
    try stage.click("Limit JPEG file size")
    try stage.click("Use 100%")
    guard lib.exportDraft?.options.quality == 1, !stage.spoken.contains("Use 100%") else { throw Failure("Quality did not change") }
    try stage.key(53, "\u{1b}")
    return true
}

@MainActor private func checkRawExport(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "RawExport", directoryHint: .isDirectory)
    let folder = base.appending(path: "Copies", directoryHint: .isDirectory)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let first = base.appending(path: "first.jpg"), jpeg = try workspaceJPEG()
    try jpeg.write(to: first)
    // Export copies a RAW and never decodes it.
    let bytes = jpeg + Data([1])
    var raw = try workspacePhoto(base.appending(path: "raw.CR3"), bytes: bytes, width: 24, height: 16)
    try bytes.write(to: raw.url)
    raw.edits.exposure = 1
    var copy = raw
    copy.virtualCopy = "Second"
    copy.edits.exposure = -1
    copy.edits.crop = .square
    let stage = try Stage(base.appending(path: "Project"), photo: first, others: [raw, copy]), lib = stage.lib
    defer { stage.close(); lib.previousExport = nil }
    lib.selected = [raw.id]
    func names() throws -> [String] { try manager.contentsOfDirectory(atPath: folder.path).sorted() }
    var options = ExportOptions()
    (options.format, options.conflict) = (.raw, .replace)
    var plan: Result<DeliveryBatch.Previous, Error>?
    Task {
        do { plan = .success(try await lib.worker.prepareExport([raw], project: lib.photos, folder: folder, options: options).previous) }
        catch { plan = .failure(error) }
    }
    try waitFor("No export plan") { plan != nil }
    lib.previousExport = try plan?.get()
    func open() throws {
        try stage.click(Page.export.rawValue)
        try waitFor("Export does not offer the last folder: \(stage.spoken.texts)") { stage.spoken.texts.contains(folder.folderLabel) }
    }
    func press(_ name: String, held: () throws -> Void = {}) throws {
        try waitFor("\(name) is not ready: \(stage.spoken.texts)") {
            stage.spoken.all().contains { stage.spoken.label($0) == name && $0.value(forKey: "accessibilityEnabled") as? Bool == true }
        }
        try stage.click(name, held: held)
    }
    func review(_ title: String, held: () throws -> Void = {}) throws {
        try press(title, held: held)
        try waitFor("\(title) did not open") { lib.sheet == .export && lib.exportSummary?.title == title && stage.spoken.frame("Done").width > 0 }
        try press("Done")
        try waitFor("\(title) did not close") { lib.sheet == nil }
    }
    func send(_ name: String) throws {
        try open()
        try press(name)
        try waitFor("Export did not start: \(stage.spoken.texts) \(lib.error ?? "")") { lib.sheet == nil }
        try waitFor("Export did not finish") { lib.job == nil }
    }
    let unknown = folder.appending(path: "raw.CR3")
    try Data([2]).write(to: unknown)
    try open()
    try waitFor("Replace did not explain how to keep both RAW files") {
        stage.spoken.texts.contains { $0.contains("Choose Number to keep both") }
    }
    try stage.key(53, "\u{1b}")
    guard lib.sheet == nil, try names() == ["raw.CR3"], try Data(contentsOf: unknown) == Data([2]) else {
        throw Failure("Escape changed the unknown RAW")
    }
    try send("Export 1 photo")
    guard lib.exportSummary?.details == [.init(names: ["raw.CR3"], reason: "Unrecognised RAW left in place. Choose Number to keep both.")],
          try names() == ["raw.CR3"], try Data(contentsOf: unknown) == Data([2]) else {
        throw Failure("Replace did not protect and explain the unknown RAW: \(lib.exportSummary?.details ?? [])")
    }
    try review("Nothing exported")
    try manager.removeItem(at: unknown)

    lib.selected = [raw.id, copy.id]
    try send("Export 2 photos")
    guard try names() == ["raw-2.CR3", "raw.CR3"],
          try Data(contentsOf: folder.appending(path: "raw.CR3")) == bytes,
          try Data(contentsOf: folder.appending(path: "raw-2.CR3")) == bytes,
          try Data(contentsOf: raw.url) == bytes else { throw Failure("Original RAW changed the files") }

    let plain = base.appending(path: "Plain", directoryHint: .isDirectory)
    try manager.createDirectory(at: plain, withIntermediateDirectories: true)
    try manager.moveItem(at: folder.appending(path: "raw.CR3"), to: plain.appending(path: "raw.CR3"))
    var batch: Result<DeliveryBatch, Error>?
    Task {
        do {
            let ready = try await lib.worker.prepareExport([raw], project: lib.photos, folder: plain, options: options,
                                                            journal: Project.Journal(lib.project)) { _ in throw Failure("No Trash") }
            batch = .success(ready)
        } catch { batch = .failure(error) }
    }
    try waitFor("No plan for a plain RAW") { batch != nil }
    if let ready = try batch?.get() { lib.export(ready) }
    try press("Replace")
    try waitFor("The plain RAW did not finish") { lib.job == nil && lib.replacement == nil }
    guard lib.exportSummary?.title == "Exported", lib.exportSummary?.details == [.init(names: ["raw.CR3"], reason: "Replaced. Previous file kept as raw-2.CR3.")],
          try manager.contentsOfDirectory(atPath: plain.path).sorted() == ["raw-2.CR3", "raw.CR3"] else {
        throw Failure("A plain RAW reads \(lib.exportSummary?.title ?? "no summary") \(lib.exportSummary?.details ?? [])")
    }
    // A click that brings flowstate to the front starts a look through the originals before the button comes up.
    lib.stopMonitoring()
    try review("Exported") {
        lib.checkingOriginals = true
        try waitFor("Nothing says that flowstate checks the originals") { stage.spoken.contains("Stop checking originals") }
    }
    return true
}

// A volume listing can finish between aiming at a folder and pressing the mouse.
@MainActor private func checkFolderUnderPointer(_ root: URL, source: Bool) throws -> Bool {
    guard hasSession else { return false }
    let title = source ? "Source" : "Folders"
    let start = root.appending(path: "Late drives " + title, directoryHint: .isDirectory)
    let drives = (1...3).map { root.appending(path: "Drive \($0)", directoryHint: .isDirectory) }
    for i in 1...(source ? 6 : 2) {
        try FileManager.default.createDirectory(at: start.appending(path: "Folder \(i)"), withIntermediateDirectories: true)
    }
    let target = source ? "Folder 6" : "Folder 2"
    var chosen: URL?
    let mounts = AsyncStream<[URL]>.makeStream()
    defer { mounts.continuation.finish() }
    let browser = ImportBrowser(folder: Binding(get: { start }, set: { chosen = $0 }), title: title,
                                importKeyboard: WorkspaceKeys.Focus(), foundCard: source ? { _ in } : nil, mounted: {
        for await list in mounts.stream { return list }
        return []
    })
    let rect = CGRect(x: -20000, y: -20000, width: source ? 220 : 310, height: source ? 675 : 212)
    let window = PointerWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    let spoken = try SpokenView(browser, in: window)
    defer { spoken.close() }
    window.orderBack(nil)
    try waitFor("Missing \(title) folders") { spoken.contains(target) }
    let before = window.convertFromScreen(spoken.frame(target))
    let point = CGPoint(x: before.midX, y: before.midY)
    guard window.contentView?.bounds.contains(point) == true, !spoken.contains("Drive 1") else { throw Failure("No target before the drives") }
    window.mouse = point
    guard let move = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
    else { throw Failure("No pointer movement") }
    window.sendEvent(move)
    mounts.continuation.yield(drives)
    try waitFor("Missing drives in \(title)") { spoken.contains("Drive 1") }
    let after = window.convertFromScreen(spoken.frame(target))
    try window.click(point)
    if !after.contains(point) {
        throw Failure("\(title) moved \(target) from \(before) to \(after) under the pointer")
    }
    try waitFor("\(title) chose \(chosen?.lastPathComponent ?? "nothing") instead of \(target)") { chosen?.lastPathComponent == target }
    return true
}

@MainActor private func importCopyFixture(_ base: URL) throws -> (card: URL, first: URL) {
    let card = base.appending(path: "Card"), first = base.appending(path: "first.jpg")
    try FileManager.default.createDirectory(at: card.appending(path: "DCIM"), withIntermediateDirectories: true)
    let jpeg = try workspaceJPEG()
    try jpeg.write(to: first)
    for i in 1...3 { try (jpeg + Data([UInt8(i)])).write(to: card.appending(path: "DCIM/\(i).jpg")) }
    return (card, first)
}

@MainActor private func checkImportPairs(_ root: URL) throws -> Bool {
    let base = root.resolvingSymlinksInPath().appending(path: "Pairs")
    let card = base.appending(path: "Card"), shots = card.appending(path: "DCIM"), folder = base.appending(path: "Copies")
    for place in [shots, folder] { try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true) }
    try greyDNG(6000).write(to: shots.appending(path: "one.dng"))
    try plainPicture(768, 512, white: 0.6).write(to: shots.appending(path: "one.jpg"))
    try plainPicture(768, 512, white: 0.4).write(to: shots.appending(path: "two.jpg"))
    let first = try cardPhoto(base.appending(path: "first.jpg"), 1)
    let stage = try Stage(base.appending(path: "Project"), photo: first), lib = stage.lib
    defer { stage.close() }
    try stage.open(card, "Import 2 photos")
    try stage.click("Copy")
    lib.importDraft?.testDrives = [card, folder]
    lib.importDraft?.picked = folder
    try waitFor("No estimate") { stage.spoken.texts.contains { $0.hasPrefix("To " + folder.folderLabel + "\n2 photos") } }
    let counts = "2 photos, 3 files"
    let lines = stage.spoken.texts.filter { $0.contains(counts) }
    try stage.click("one.dng + JPG")
    guard stage.spoken.contains("Import 1 photo"), !stage.spoken.texts.contains(where: { $0.hasPrefix("Selected 1 photo, 2 files") }) else {
        throw Failure("Unticking a pair left a file behind")
    }
    try stage.click("one.dng + JPG")
    try stage.click("Import 2 photos")
    try waitFor("Copy did not finish") { lib.job == nil && !lib.checkingOriginals }
    lib.scope = .folder(folder.path)
    guard lines.count == 2, lib.status.contains(counts), lib.selectionSummary.contains(counts),
          lib.visible.count == 3, lib.tally[.all]?.photos == 3, lib.photoCount(in: folder.path).photos == 2 else {
        throw Failure("Copy summary \(lines), result \(lib.status), Library \(lib.selectionSummary)")
    }
    return true
}

@MainActor private func checkImportCopy(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Import copy", directoryHint: .isDirectory)
    let (card, first) = try importCopyFixture(base)
    let start = base.appending(path: "Start", directoryHint: .isDirectory), picked = start.appending(path: "Picked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
    var stage = try Stage(base.appending(path: "Project"), photo: first)
    let lib = stage.lib
    defer { stage.close() }
    lib.ingest([card.appending(path: "DCIM/1.jpg")], destination: start, photographer: "")
    // The next listing uses the completed audit to recognise the first copy.
    try waitFor("The first copy did not finish") { lib.job == nil && !lib.checkingOriginals }

    // Correcting the name keeps the folder and the subfolder choice.
    try stage.open(card, "Import 2 photos")
    guard !stage.spoken.isSelected("1.jpg"), stage.spoken.isSelected("2.jpg"), stage.spoken.isSelected("3.jpg") else {
        throw Failure("Import does not select just the two new JPEGs")
    }
    try stage.click("Copy")
    try stage.click("Change destination")
    try waitFor("Copy does not start in the last folder") { stage.spoken.contains("Picked") }
    try stage.clickField("Photographer")
    for (code, text) in [(UInt16(11), "B"), (31, "o"), (11, "b")] { try stage.key(code, text) }
    try stage.click("Picked")
    try waitFor("The folder was not chosen: \(stage.spoken.texts)") { stage.spoken.texts.contains { $0.hasPrefix("To Picked / Bob\n") } }
    // A new window on the same project must keep every choice, including the unticked files.
    try stage.click("2.jpg")
    try stage.click("Library")
    stage.close()
    stage = try Stage(lib, whole: true)
    try stage.click("Import")
    func kept(_ step: String) throws {
        try waitFor("\(step) lost the folder, photographer or ticks") {
            stage.spoken.contains("Import 1 photo") && !stage.spoken.isSelected("1.jpg") && !stage.spoken.isSelected("2.jpg") &&
                stage.spoken.texts.contains { $0.hasPrefix("To Picked / Bob\n") }
        }
    }
    try kept("Reopening")
    guard let title = stage.spoken.labels.first(where: { $0.hasSuffix(", show projects") }) else { throw Failure("Import has no project name") }
    try stage.click(title)
    let back = "Back to " + title.replacingOccurrences(of: ", show projects", with: "")
    try waitFor("The project’s name on Import does not show the others") { stage.spoken.contains(back) && !stage.spoken.contains("Import 1 photo") }
    try stage.click(back)
    try kept("A look at the projects")
    try stage.click("2.jpg")
    try stage.click("Create photographer subfolder")
    try stage.clickField("Photographer")
    for (code, text) in [(UInt16(49), " "), (1, "S")] { try stage.key(code, text) }
    guard (stage.window.firstResponder as? NSTextView)?.string == "Bob S" else { throw Failure("The photographer's name lost a key") }
    try stage.click("Import 2 photos")
    try waitFor("The copy did not finish") { lib.job == nil }
    // The project already has the first one.
    guard try Set(FileManager.default.contentsOfDirectory(atPath: picked.path)) == ["2.jpg", "3.jpg"] else {
        throw Failure("Correcting the photographer's name changes where the photos go")
    }
    guard lib.status.hasPrefix("1 already in "), lib.status.hasSuffix(" · 2 photos copied and checked.") else { throw Failure("Copy does not say what it left out: \(lib.status)") }
    return true
}

@MainActor private func checkImportSpace(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Import space")
    let full = base.appending(path: "Full card"), destination = base.appending(path: "Destination")
    for folder in [full.appending(path: "DCIM"), destination] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let first = base.appending(path: "first.jpg"), jpeg = try workspaceJPEG()
    try jpeg.write(to: first)
    let stage = try Stage(base.appending(path: "Project"), photo: first), lib = stage.lib
    defer { stage.close() }
    try lib.project.afterSaves().remember(CardImport.Destination(destination, subfolder: false), for: "")
    // A petabyte that takes no room.
    let huge = full.appending(path: "DCIM/huge.jpg")
    try jpeg.write(to: huge)
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: 1 << 50)
    try handle.close()
    let before = lib.photos.count
    try stage.open(full, "Import 1 photo")
    try stage.click("Copy")
    try waitFor("Import does not say that the photos don't fit") { stage.spoken.texts.contains { $0.hasPrefix("Not enough space") } }
    try stage.click("Import 1 photo")
    guard lib.job == nil, lib.sheet == .ingest, lib.photos.count == before else { throw Failure("Import starts a copy that doesn't fit") }
    return true
}

@MainActor private func checkDamagedDestinations(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Unreadable destinations")
    let (card, first) = try importCopyFixture(base)
    let damaged = base.appending(path: "Damaged")
    do { _ = try Project.fixture(at: damaged) }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(damaged.appending(path: "Shoot.flowstate").path, &db) == SQLITE_OK,
          sqlite3_exec(db, "INSERT INTO catalogue_metadata VALUES('import/','{')", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot damage the destinations") }
    let other = try Stage(damaged, photo: first)
    defer { other.close() }
    try other.open(card, "Import 3 photos")
    guard other.lib.error == nil else { throw Failure("Import shows an error about its saved destinations") }
    return true
}

/// Every status an import shows, however briefly.
@MainActor private final class StatusLog {
    private(set) var texts = Set<String>()

    // Each change reports the text before it.
    func listen(to lib: Library) {
        _ = withObservationTracking { lib.status } onChange: {
            MainActor.assumeIsolated { self.texts.insert(lib.status); self.listen(to: lib) }
        }
    }
}

@MainActor private func checkEarlyCopy(_ root: URL) throws -> Bool {
    let base = root.resolvingSymlinksInPath().appending(path: "Early Copy")
    let card = base.appending(path: "Card"), primary = base.appending(path: "Primary"), backup = base.appending(path: "Backup")
    for url in [card, primary, backup] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let raw = card.appending(path: "one.dng"), jpeg = try cardPhoto(card.appending(path: "one.jpg"), 1, xmp: true)
    try greyDNG(6000).write(to: raw)
    let next = try cardPhoto(card.appending(path: "two.jpg"), 2)
    let stage = try Stage(base.appending(path: "Project"), photo: cardPhoto(base.appending(path: "existing.jpg"), 0))
    let lib = stage.lib
    defer { stage.close() }
    func copy() {
        CardImport.$testDrives.withValue([card, primary, backup]) {
            lib.ingest([raw, jpeg, next], destination: primary, second: backup, photographer: "")
        }
    }

    // Stall the next source. Only a complete, checked family can be rated.
    let resume = DispatchSemaphore(value: 0)
    let waiting = OSAllocatedUnfairLock(initialState: false)
    let sidecar = backup.appending(path: "one.xmp")
    PhotoBudget.asking = { file in
        if file == next, FileManager.default.fileExists(atPath: sidecar.path) {
            waiting.withLock { $0 = true }
            resume.wait()
        }
    }
    defer { PhotoBudget.asking = { _ in }; resume.signal() }
    copy()
    try waitFor("Copy never reached the second shot") { waiting.withLock { $0 } || lib.job == nil }
    lib.importCards = [card]
    try waitFor("Cannot rate the first checked shot while the card is still copying") { lib.visible.count > 1 || lib.job == nil }
    let id = PathKey(primary.appending(path: "one.dng").path)
    guard lib.job != nil, lib.current == id, lib.status.hasPrefix("Copying") else { throw Failure("No selection during Copy") }
    try stage.sendKey(23, "5")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
    try waitFor("Unplugging the card did not stop Copy") { lib.job == nil }
    PhotoBudget.asking = { _ in }
    resume.signal()
    guard try lib.project.savedPhotos().first(where: { $0.id == id })?.rating == 5 else { throw Failure("Card removal lost the rating") }
    lib.cancelPresentation()
    copy()
    try waitFor("Copy retry did not finish") { lib.job == nil }
    let saved = try lib.project.savedPhotos()
    guard lib.error == nil, saved.count == 4, saved.filter({ $0.id == id }).map(\.rating) == [5] else {
        throw Failure("Retry lost or duplicated a rated photo: \(lib.error ?? lib.status)")
    }
    return true
}

/// Pause before each card read, with an unrelated photo between the
/// two formats of a shot. Compare the report to both folders and SQLite.
@MainActor private func checkCopyInterruptions(_ root: URL) throws {
    let manager = FileManager.default
    let card = root.resolvingSymlinksInPath().appending(path: "Interrupted card")
    try manager.createDirectory(at: card, withIntermediateDirectories: false)
    let first = try cardPhoto(card.appending(path: "start.jpg"), 0)
    let raw = card.appending(path: "one.dng")
    try greyDNG(6000).write(to: raw)
    let edit = try cardPhoto(card.appending(path: "one.edit.jpg"), 1)
    let jpeg = try cardPhoto(card.appending(path: "one.jpg"), 2, xmp: true)
    let last = try cardPhoto(card.appending(path: "last.jpg"), 3)
    let files = [first, raw, edit, jpeg, last]
    let order = [first, raw, edit, jpeg, card.appending(path: "one.xmp"), last]
    for step in order.indices {
        let base = root.resolvingSymlinksInPath().appending(path: "Step \(step)")
        let main = base.appending(path: "First"), spare = base.appending(path: "Second")
        for drive in [main, spare] { try manager.createDirectory(at: drive, withIntermediateDirectories: true) }
        let lib = try Library(project: Project.fixture(at: base.appending(path: "Project")))
        defer { lib.stopMonitoring() }
        func copy(_ a: URL, _ b: URL) {
            CardImport.$testDrives.withValue([card, main, spare]) {
                lib.ingest(files, destination: a, second: b, photographer: "")
            }
        }
        let blocked = OSAllocatedUnfairLock(initialState: false), resume = DispatchSemaphore(value: 0)
        let previous = step == 0 ? nil : spare.appending(path: order[step - 1].lastPathComponent)
        PhotoBudget.asking = { file in
            guard file == order[step] else { return }
            if let previous, !FileManager.default.fileExists(atPath: previous.path) { return }
            blocked.withLock { $0 = true }
            _ = resume.wait(timeout: .now() + 15)
        }
        defer { PhotoBudget.asking = { _ in }; resume.signal() }
        copy(main, spare)
        let unplug = order[step] == last
        let expected = step == 0 ? 0 : unplug ? 4 : 1
        try waitFor("Copy did not pause at \(step)") { blocked.withLock { $0 } && lib.photos.count >= expected || lib.job == nil }
        guard lib.job != nil, lib.photos.count == expected else { throw Failure("Incomplete shot opened at \(step)") }
        PhotoBudget.asking = { _ in }
        let gone = base.appending(path: "Disconnected")
        if unplug { try manager.moveItem(at: main, to: gone) }
        else { lib.job?.cancel() }
        resume.signal()
        try waitFor("Copy never stopped at \(step)") { lib.job == nil }
        if unplug { try manager.moveItem(at: gone, to: main) }
        let saved = try lib.project.savedPhotos()
        let names = Set(order.prefix(step).map(\.lastPathComponent))
        guard let report = lib.error, saved.count == expected,
              try Set(manager.contentsOfDirectory(atPath: main.path)) == names,
              try Set(manager.contentsOfDirectory(atPath: spare.path)) == (unplug ? Set(order.map(\.lastPathComponent)) : names),
              unplug ? report.contains("\(PhotoCount(saved).photos) imported") : report.contains("Cancelled.") else {
            throw Failure("Copy disagrees with the saved photos at \(step): \(lib.error ?? lib.status)")
        }
        let pending = names.subtracting(saved.map { $0.url.lastPathComponent }).subtracting(["one.xmp"])
        let half = pending.contains("one.dng") != pending.contains("one.jpg")
        let count = PhotoCount(urls: order.filter { pending.contains($0.lastPathComponent) })
        let label = half ? PhotoCount.fileLabel(pending.count) : count.label
        guard pending.allSatisfy({ report.contains("/" + $0) }),
              pending.isEmpty || report.contains("\(label) copied but not added") else {
            throw Failure("Stop hid a checked copy at \(step): \(report)")
        }
        lib.error = nil
        for (a, b) in [(main, spare), (spare, main)] {
            copy(a, b)
            try waitFor("Retry never ended at \(step)") { lib.job == nil }
            let rows = try lib.project.savedPhotos()
            guard lib.error == nil, rows.count == files.count, Set(rows.map(\.digest)).count == files.count else {
                throw Failure("Retry lost or doubled a photo at \(step): \(lib.error ?? lib.status)")
            }
            for file in order {
                for drive in [main, spare] where !manager.contentsEqual(atPath: file.path, andPath: drive.appending(path: file.lastPathComponent).path) {
                    throw Failure("Retry changed \(file.lastPathComponent) at \(step)")
                }
            }
        }
    }
}

/// Presses Stop in the moment a photo is complete. Add lists it first and reads it later.
@MainActor private func stopOnArrival(_ lib: Library, adding: Bool) {
    withObservationTracking { _ = lib.photos } onChange: {
        MainActor.assumeIsolated {
            if !adding || lib.photos.last?.needsDetails == true { lib.job?.cancel() } else { stopOnArrival(lib, adding: adding) }
        }
    }
}

/// Stop in the middle of a copy.
@MainActor private func checkStoppedCopy(_ root: URL) throws {
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Stopped copy", directoryHint: .isDirectory)
    let card = base.appending(path: "Card"), shoot = base.appending(path: "Shoot", directoryHint: .isDirectory), out = shoot.appending(path: "Ann")
    for folder in [card, shoot] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    let lib = try Library(project: Project.fixture(at: base.appending(path: "Project")))
    defer { lib.stopMonitoring() }
    // Nothing arrives, so the photographer's folder goes again.
    lib.ingest([card.appending(path: "gone.jpg")], destination: shoot, subfolder: "Ann", photographer: "Ann")
    try waitFor("Copy of a missing photo") { lib.job == nil }
    guard lib.error != nil, !manager.fileExists(atPath: out.path) else { throw Failure("A copy without photos leaves an empty folder") }
    lib.error = nil

    let jpeg = try Data(contentsOf: root.appending(path: "References/frame-1.jpg"))
    let files = try (1...60).map { i in
        let url = card.appending(path: "\(i).jpg")
        try (jpeg + Data([UInt8(i)])).write(to: url)
        return url
    }
    lib.ingest(files, destination: shoot, subfolder: "Ann", photographer: "Ann")
    try waitFor("Copy did not start") { (try? manager.contentsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".jpg") }.count) ?? 0 >= 3 }
    lib.job?.cancel()
    try waitFor("Copy did not stop") { lib.job == nil }
    let copied = try manager.contentsOfDirectory(atPath: out.path)
    let waiting = copied.count - lib.photos.count
    guard (3..<60).contains(copied.count), copied.allSatisfy({ $0.hasSuffix(".jpg") }),
          lib.photos.allSatisfy({ copied.contains($0.url.lastPathComponent) }),
          try lib.project.savedPhotos().map(\.id) == lib.photos.map(\.id) else { throw Failure("Copy stopped with \(copied.count) files") }
    guard waiting == 0 ? !lib.status.contains("copied but not added") : lib.status.contains("\(PhotoCount(files: waiting, pairs: 0).short) copied but not added") else {
        throw Failure("Stop does not mention the copies it leaves: \(lib.status)")
    }
    guard let report = lib.error, report.hasPrefix(lib.status), lib.status.hasPrefix("Cancelled. \(60 - copied.count) photos not copied yet."),
          copied.allSatisfy({ name in lib.photos.contains { $0.url.lastPathComponent == name } || report.contains("/" + name) }) else {
        throw Failure("Stop lists each photo it leaves: \(lib.error ?? lib.status)")
    }
    lib.error = nil
    let said = StatusLog()
    said.listen(to: lib)
    lib.ingest(files, destination: shoot, subfolder: "Ann", photographer: "Ann")
    try waitFor("The second copy did not finish") { lib.job == nil }
    guard (1...copied.count).allSatisfy({ said.texts.contains("Checking \($0) of \(copied.count) earlier copies") }) else {
        throw Failure("The second copy does not say how far it is with the first one: \(said.texts.sorted())")
    }
    guard lib.status == "\(copied.count) already there · \(60 - copied.count) photos copied and checked." else { throw Failure("After the second copy: \(lib.status)") }
    lib.ingest(files, destination: shoot, subfolder: "Ann", photographer: "Ann")
    try waitFor("The third copy did not finish") { lib.job == nil }
    guard lib.error == nil, lib.status == "60 already there · Checked again, nothing new to copy." else { throw Failure("Nothing to copy: \(lib.error ?? lib.status)") }
    guard lib.error == nil, lib.photos.count == 60, try manager.contentsOfDirectory(atPath: out.path).count == 60 else {
        throw Failure(lib.error ?? "The second copy does not use what the first one left")
    }

    // Stop as the last photo arrives leaves nothing out, so nothing was cancelled.
    for (folder, text) in [(nil, "1 photo added. The file stays where it is."), (shoot, "1 photo copied and checked.")] {
        let whole = try Library(project: Project.fixture(at: base.appending(path: text)))
        defer { whole.stopMonitoring() }
        stopOnArrival(whole, adding: folder == nil)
        let one = base.appending(path: folder == nil ? "added.jpg" : "copied.jpg")
        try (jpeg + Data([folder == nil ? 70 : 71])).write(to: one)
        whole.ingest([one], destination: folder, photographer: "")
        try waitFor("One photo did not arrive") { whole.job == nil }
        guard whole.photos.count == 1, !whole.photos[0].needsDetails, whole.error == nil, whole.status == text else {
            throw Failure("Stop after the last photo: \(whole.error ?? whole.status)")
        }
    }

    // Stop between the two copies of one photo. The first is complete, so the report can't call it not copied.
    let pair = ["One", "Two"].map { base.appending(path: $0, directoryHint: .isDirectory) }
    for folder in pair { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
    let held = files[2], reached = OSAllocatedUnfairLock(initialState: false), resume = DispatchSemaphore(value: 0)
    PhotoBudget.asking = { file in
        guard file == held else { return }
        // The first copy reads the card once more before it is in place, the second one twice. So the second falls behind.
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: pair[0].appending(path: "3.jpg").path) { usleep(1000) }
        guard FileManager.default.fileExists(atPath: pair[0].appending(path: "3.jpg").path) else { return }
        reached.withLock { $0 = true }
        _ = resume.wait(timeout: .now() + 15)
    }
    defer { PhotoBudget.asking = { _ in }; resume.signal() }
    let twice = try Library(project: Project.fixture(at: base.appending(path: "Twice")))
    defer { twice.stopMonitoring() }
    func copyTwice() {
        CardImport.$testDrives.withValue([card] + pair) { twice.ingest(files, destination: pair[0], second: pair[1], photographer: "") }
    }
    copyTwice()
    try waitFor("The second copy did not wait: \(twice.error ?? twice.status)") { reached.withLock { $0 } }
    twice.job?.cancel()
    PhotoBudget.asking = { _ in }
    resume.signal()
    try waitFor("Copy to two drives did not stop") { twice.job == nil }
    guard try pair.map({ try manager.contentsOfDirectory(atPath: $0.path).sorted() }) == [["1.jpg", "2.jpg", "3.jpg"], ["1.jpg", "2.jpg"]],
          twice.status.hasPrefix("Cancelled. 57 photos not copied yet. 3.jpg is only on one drive."),
          let half = twice.error, half.contains("\(held.path) · Only on one drive."), !half.contains("\(held.path) · Not copied yet.") else {
        throw Failure("Stop between two copies: \(twice.error ?? twice.status)")
    }
    twice.error = nil
    copyTwice()
    try waitFor("The rest was not copied") { twice.job == nil }
    guard twice.error == nil, twice.photos.count == 60, try pair.allSatisfy({ try manager.contentsOfDirectory(atPath: $0.path).count == 60 }) else {
        throw Failure("After Stop between two copies: \(twice.error ?? twice.status), \(twice.photos.count) photos")
    }

    // One photo can't be copied. That shows while the others are opened.
    let log = StatusLog()
    log.listen(to: lib)
    let more = try (61...65).map { i in
        let url = base.appending(path: "\(i).jpg")
        try (jpeg + Data([UInt8(i)])).write(to: url)
        return url
    }
    lib.ingest(more + [card.appending(path: "gone.jpg")], destination: shoot, subfolder: "Cy", photographer: "Cy")
    try waitFor("The copy with a failure did not finish") { lib.job == nil }
    guard log.texts.contains(where: { $0.hasSuffix("Transfers finished, 1 photo failed") }) else { throw Failure("Opening hides a failed copy: \(log.texts.sorted().suffix(4)), \(lib.status)") }
    lib.error = nil

    // Once copying has finished, the import goes on without the card.
    guard hasSession else { return }
    let first = base.appending(path: "first.jpg")
    try jpeg.write(to: first)
    let stage = try Stage(base.appending(path: "Card out"), photo: first), other = stage.lib
    defer { stage.close() }
    other.ingest(files, destination: base, subfolder: "Bob", photographer: "Bob")
    // This card is on the same drive as the folder, which Import would refuse at the start.
    try waitFor("The copy did not start") { other.status.hasPrefix("Copying") }
    other.importCards = [card]
    try waitFor("Import does not say that the transfers have finished: \(other.status)") { other.status.hasSuffix("Transfers finished") }
    let opened = other.photos.count
    try manager.moveItem(at: card, to: base.appending(path: "Card gone"))
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: card])
    // Admission appends a row before the grid indexes it. Rate the first
    // copy as soon as it appears, while the rest are still opening.
    try waitFor("No checked copy to rate") { other.visible.count > 1 || other.job == nil }
    guard other.visible.count > 1, other.photos.count < files.count + 1 else { throw Failure("Missed the first copy") }
    let copiedID = other.photos[1].id
    guard other.current == copiedID else { throw Failure("Copy left the previous shoot selected: \(stage.state)") }
    try stage.sendKey(18, "1")
    guard other.photos[1].rating == 1, other.photos[0].rating == 0 else {
        throw Failure("The first rating during opening missed the selected copy: \(stage.state)")
    }
    try waitFor("The import did not finish without the card") { other.job == nil }
    guard try other.project.savedPhotos().first(where: { $0.id == copiedID })?.rating == 1 else {
        throw Failure("Finishing Copy lost the rating on the first photo")
    }
    guard opened < files.count, other.error == nil, other.photos.count == files.count + 1 else {
        throw Failure("Taking the card out stopped the import at \(other.photos.count) photos: \(other.error ?? other.status)")
    }
}

/// A photo with its own capture time, and an XMP file if asked.
@MainActor private func cardPhoto(_ url: URL, _ n: Int, xmp: Bool = false, serial: String? = nil) throws -> URL {
    guard let source = try CGImageSourceCreateWithData(workspaceJPEG() as CFData, nil),
          let target = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { throw Failure("No photo") }
    let date = String(format: "2026:01:12 09:%02d:%02d", n / 60, n % 60)
    var camera = [CFString: Any]()
    if serial != nil { camera[kCGImagePropertyTIFFModel] = "Test Camera" }
    CGImageDestinationAddImageFromSource(target, source, 0, [
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date].merging(serial.map { [kCGImagePropertyExifBodySerialNumber: $0] } ?? [:]) { $1 },
        kCGImagePropertyTIFFDictionary: camera
    ] as CFDictionary)
    guard CGImageDestinationFinalize(target) else { throw Failure("No photo") }
    if xmp { try Data(url.lastPathComponent.utf8).write(to: url.deletingPathExtension().appendingPathExtension("xmp")) }
    return url
}

/// The same card goes in twice, for two folders.
@MainActor private func checkCardTwice(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Card twice", directoryHint: .isDirectory)
    let card = base.appending(path: "Card", directoryHint: .isDirectory), dcim = card.appending(path: "DCIM", directoryHint: .isDirectory)
    let day = base.appending(path: "Day", directoryHint: .isDirectory)
    let drop1 = day.appending(path: "DROP 1", directoryHint: .isDirectory), drop2 = day.appending(path: "DROP 2", directoryHint: .isDirectory)
    for folder in [dcim, drop1, drop2] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    let first = try cardPhoto(base.appending(path: "first.jpg"), 0)
    let stage = try Stage(base.appending(path: "Project"), photo: first), lib = stage.lib, spoken = stage.spoken
    defer { stage.close() }
    func names(_ folder: URL) throws -> Set<String> { try Set(manager.contentsOfDirectory(atPath: folder.path)) }
    func done(_ what: String) throws {
        try waitFor("\(what) did not finish") { lib.job == nil && !lib.checkingOriginals }
        guard lib.error == nil else { throw Failure("\(what): \(lib.error ?? "")") }
    }
    // One has an XMP file. Another gets a number, because its name is taken.
    var early = try (1...2).map { try cardPhoto(dcim.appending(path: "\($0).jpg"), $0, xmp: $0 == 1) }
    try Data([1]).write(to: drop1.appending(path: "2.jpg"))
    // A public RAW file can stand in for the first, to check a real RAW and XMP pair.
    if let raw = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_RAW"].map({ URL(fileURLWithPath: $0) }) {
        try manager.removeItem(at: early[0])
        early[0] = dcim.appending(path: "1." + raw.pathExtension)
        try manager.copyItem(at: raw, to: early[0])
    }
    let pair = early[0].lastPathComponent
    lib.ingest(early, destination: drop1, photographer: "")
    try done("DROP 1")
    guard try names(drop1) == [pair, "1.xmp", "2.jpg", "2-2.jpg"] else { throw Failure("DROP 1 has \(try names(drop1))") }
    // Import then starts in the folder of the day.
    lib.ingest([try cardPhoto(base.appending(path: "other.jpg"), 99)], destination: day, photographer: "")
    try done("The day")

    for i in 6...7 { _ = try cardPhoto(dcim.appending(path: "\(i).jpg"), i, xmp: i == 6) }
    for name in ["clip.mov", "voice.wav", "6.txt"] { try Data([1]).write(to: dcim.appending(path: name)) }
    let late: Set = ["6.jpg", "6.xmp", "7.jpg"], count = lib.photos.count
    try stage.open(card, "Import 2 photos")
    guard spoken.texts.contains("2 photos are already in DROP 1"), !spoken.isSelected(pair), !spoken.isSelected("2.jpg"), spoken.isSelected("6.jpg") else {
        throw Failure("Import does not say what is in DROP 1: \(spoken.texts)")
    }
    guard spoken.texts.contains("Import leaves out 1 video and 2 other files") else { throw Failure("Import does not say what it leaves out: \(spoken.texts)") }
    try stage.click("Copy")
    try stage.click("Change destination")
    try waitFor("DROP 2 is not offered") { spoken.contains("DROP 2") }
    try stage.click("DROP 2")
    try waitFor("DROP 2 was not chosen: \(spoken.texts)") { spoken.texts.contains { $0.contains("DROP 2\n2 photos") } }
    try stage.click("Import 2 photos")
    try done("DROP 2")
    guard try names(drop2) == late, lib.photos.count == count + 2 else { throw Failure("DROP 2 has \(try names(drop2)), project \(lib.photos.count)") }

    guard lib.status == "2 already in DROP 1, 1 video and 2 other files not copied · 2 photos copied and checked." else { throw Failure("DROP 2: \(lib.status)") }

    // Even without the marks, contents tell that DROP 1 has them.
    lib.ingest(early, destination: drop2, photographer: "")
    try done("DROP 2 again")
    guard try names(drop2) == late, lib.photos.count == count + 2, lib.status == "2 already in DROP 1 · Checked again, nothing new to copy." else {
        throw Failure("DROP 1 was copied again: \(try names(drop2)), \(lib.status)")
    }

    // The folder DROP 1 goes away and comes back. Its drive stays, so its photos count as lost.
    let away = base.appending(path: "Away")
    try manager.moveItem(at: drop1, to: away)
    try stage.open(card, "Import 2 photos")
    guard spoken.texts.contains("2 photos are already in DROP 2"), spoken.isSelected(pair), !spoken.isSelected("6.jpg") else {
        throw Failure("Import trusts a folder that is gone: \(spoken.texts)")
    }
    try stage.click("Library")
    try manager.moveItem(at: away, to: drop1)
    lib.monitor?.request()
    try done("The drive")

    // Someone who ticks them wants them in DROP 2.
    lib.offeredCard = card
    try stage.click(Page.importing.rawValue)
    try waitFor("Import does not name both folders") { spoken.texts.contains("4 photos are already in DROP 1 and DROP 2") }
    try stage.click("Select photos already in the project")
    try stage.click("Copy")
    try waitFor("DROP 2 has two of the four photos already: \(spoken.texts)") {
        let lines = spoken.texts
        return lines.contains { $0.hasPrefix("Selected 4 photos, ") } && lines.contains { $0.contains("DROP 2\n2 photos, ") }
    }
    try stage.click("Import 4 photos")
    try done("Select them")
    guard try names(drop2) == late.union([pair, "1.xmp", "2.jpg"]), lib.photos.count == count + 4 else {
        throw Failure("Select them left DROP 2 with \(try names(drop2)), \(lib.status)")
    }
    return true
}

@MainActor private func checkPhotographers(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Photographers", directoryHint: .isDirectory)
    let shoot = base.appending(path: "Ann’s work", directoryHint: .isDirectory)
    let long = "Maximiliana Featherstonehaugh-Cholmondeley of the Northern Lights Collective"
    func card(_ name: String, _ numbers: ClosedRange<Int>, serial: String? = nil) throws -> URL {
        let card = base.appending(path: name, directoryHint: .isDirectory), dcim = card.appending(path: "DCIM", directoryHint: .isDirectory)
        try manager.createDirectory(at: dcim, withIntermediateDirectories: true)
        for i in numbers { _ = try cardPhoto(dcim.appending(path: "\(name)-\(i).jpg"), 400 + i, serial: serial) }
        return card
    }
    try manager.createDirectory(at: shoot, withIntermediateDirectories: true)
    let first = try cardPhoto(base.appending(path: "first.jpg"), 0)
    func stage(_ people: [String]) throws -> Stage {
        let others = try people.enumerated().map { i, person in
            var photo = try workspacePhoto(base.appending(path: "\(people.count)-\(i).jpg"), bytes: Data([UInt8(people.count), UInt8(i)]))
            photo.photographer = person
            return photo
        }
        return try Stage(base.appending(path: "Project \(people.count)"), photo: first, others: others)
    }
    /// The rows from top to bottom.
    func order(_ stage: Stage, _ names: [String]) -> [String] {
        names.filter { stage.spoken.contains($0) }.sorted { stage.spoken.frame($0).midY > stage.spoken.frame($1).midY }
    }
    func down(_ stage: Stage, _ times: Int = 1) throws { for _ in 0..<times { try stage.key(125, "\u{F701}") } }

    // Nobody yet: only the field.
    let none = try stage([]), plain = try card("Plain", 1...2)
    defer { none.close() }
    try none.open(plain, "Import 2 photos")
    guard !none.spoken.contains("Someone new…"), none.spoken.contains("Photographer") else { throw Failure("A project without names shows a list") }
    try none.click("Copy")
    try none.click("Library")

    let one = try stage(["Ann Lee"])
    defer { one.close() }
    try one.open(plain, "Import 2 photos")
    guard order(one, ["Someone new…", "Ann Lee", "From the photo"]) == ["From the photo", "Ann Lee", "Someone new…"], one.spoken.isSelected("From the photo"),
          !one.spoken.isSelected("Ann Lee") else { throw Failure("One name: \(one.spoken.labels)") }
    try one.click("Library")

    // Three, the last import by Cy.
    let three = try stage(["Ann Lee", long, "Cy Moss"]), lib = three.lib, spoken = three.spoken
    defer { three.close() }
    try lib.project.afterSaves().remember(CardImport.Destination(shoot, subfolder: true), for: "Ann Lee")
    let names = ["From the photo", "Cy Moss", "Ann Lee", long, "Someone new…"]
    try three.open(plain, "Import 2 photos")
    guard order(three, names.sorted()) == names, spoken.isSelected("From the photo") else { throw Failure("Order: \(order(three, names.sorted()))") }
    try three.click("Copy")
    guard order(three, names.sorted()) == names, spoken.isSelected("From the photo") else { throw Failure("Copy has another order or a choice") }
    try three.click("Ann Lee")
    try waitFor("One click does not bring back the folder: \(spoken.texts)") { spoken.texts.contains { $0.hasPrefix("To Ann’s work / Ann Lee\n2 photos") } }
    // The keys go on from there, stop at the end and come back.
    try down(three)
    guard spoken.isSelected(long), !spoken.isSelected("Ann Lee") else { throw Failure("↓ does not choose the next one") }
    try down(three, 3)
    guard spoken.isSelected(long) else { throw Failure("↓ at the end loses the choice") }
    try three.key(126, "\u{F700}")
    try three.key(126, "\u{F700}")
    guard spoken.isSelected("Ann Lee") else { throw Failure("↑ does not come back") }
    try three.click("Import 2 photos")
    try three.photoHasKeys(after: "Import with a chosen name")
    try waitFor("The copy did not finish") { lib.job == nil }
    guard lib.error == nil, lib.photos.suffix(2).allSatisfy({ $0.photographer == "Ann Lee" }),
          try manager.contentsOfDirectory(atPath: shoot.appending(path: "Ann Lee").path).count == 2 else { throw Failure("Copy: \(lib.error ?? lib.status)") }

    // Someone new, only with keys after the first click.
    try three.open(card("Next", 11...12), "Import 2 photos")
    guard order(three, names.sorted()) == ["From the photo", "Ann Lee", "Cy Moss", long, "Someone new…"], spoken.isSelected("From the photo") else {
        throw Failure("Whoever imported last is not first")
    }
    try three.click("From the photo")
    try down(three, 4)
    // Return and the first letters can arrive before the field is in the window.
    try queued([three.keyEvent(36, "\r"), three.keyEvent(35, "P", .shift), three.keyEvent(0, "a")])
    try waitFor("Someone new does not let you type: \(three.state)") { three.window.firstResponder is NSTextView }
    try three.key(7, "x")
    guard three.typed == "Pax" else { throw Failure("Someone new kept “\(three.typed ?? "")” of “Pax”") }
    guard spoken.contains("Photographer"), !spoken.contains("Someone new…"), !spoken.isSelected("From the photo") else { throw Failure("The field did not take the row's place") }
    try three.click("Import 2 photos")
    try waitFor("Add did not finish") { lib.job == nil }
    guard lib.error == nil, lib.photos.suffix(2).allSatisfy({ $0.photographer == "Pax" }) else { throw Failure("Add: \(lib.photos.suffix(2).map(\.photographer))") }

    // Only Ann has used this camera. That moves her up, no more.
    for (name, person) in [("Body", "Ann Lee"), ("Other", "Cy Moss")] {
        let files = try manager.contentsOfDirectory(at: card(name, name == "Body" ? 21...22 : 31...32, serial: name).appending(path: "DCIM"), includingPropertiesForKeys: nil)
        lib.ingest(files, destination: nil, photographer: person)
        try waitFor("Add did not finish") { lib.job == nil }
    }
    try three.open(card("Again", 23...24, serial: "Body"), "Import 2 photos")
    try waitFor("Import does not know the camera") { spoken.texts.contains("used this camera before") }
    guard order(three, ["Cy Moss", "Ann Lee", "From the photo"]) == ["From the photo", "Ann Lee", "Cy Moss"], spoken.isSelected("From the photo") else {
        throw Failure("The camera chooses someone")
    }
    try three.click("Library")

    // Thirty scroll. The panel keeps its size, also in the smallest window.
    let crowd = (1...30).map { String(format: "Person %02d", $0) }, many = try stage(crowd)
    defer { many.close() }
    try many.open(plain, "Import 2 photos")
    try many.click("Copy")
    let height = { many.spoken.frame("Photographers").height }
    guard height() < 190 else { throw Failure("Thirty names take \(height()) points") }
    try many.click("From the photo")
    try down(many, 30)
    func reaches(_ name: String) -> Bool { many.spoken.isSelected(name) && many.spoken.frame("Photographers").insetBy(dx: -1, dy: -1).contains(many.spoken.frame(name)) }
    try waitFor("↓ does not scroll to the last name: \(many.spoken.frame("Person 29")), \(many.spoken.frame("Photographers"))") { reaches("Person 29") }
    many.window.setContentSize(WorkspaceLayout.minimum)
    try waitFor("The list does not shrink with the window") { height() < 110 }
    for _ in 1...30 { try many.key(126, "\u{F700}") }
    try down(many, 2)
    try waitFor("The narrow list does not follow the keys") { reaches("Person 01") }
    let screen = many.window.convertToScreen(many.window.contentLayoutRect)
    for name in ["Photographers", "Second copy…", "Import 2 photos"] where !screen.contains(many.spoken.frame(name)) {
        throw Failure("The smallest window cuts off \(name): \(many.spoken.frame(name)) in \(screen)")
    }
    // Add has its own list. It starts at the chosen name.
    try down(many, 18)
    try waitFor("The narrow list does not follow the keys") { reaches("Person 19") }
    try many.click("Add")
    try waitFor("Add hides the chosen name") { reaches("Person 19") }
    return true
}

/// The tick always shows the credit that the photos will get.
@MainActor private func checkCredit(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Credit", directoryHint: .isDirectory)
    let shoot = base.appending(path: "Shoot", directoryHint: .isDirectory), gone = base.appending(path: "Gone", directoryHint: .isDirectory)
    func card(_ name: String, _ n: Int) throws -> URL {
        let card = base.appending(path: name, directoryHint: .isDirectory), dcim = card.appending(path: "DCIM", directoryHint: .isDirectory)
        try manager.createDirectory(at: dcim, withIntermediateDirectories: true)
        _ = try cardPhoto(dcim.appending(path: "\(name).jpg"), n)
        return card
    }
    for folder in [shoot, gone] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    let first = try cardPhoto(base.appending(path: "first.jpg"), 0), one = try card("One", 500)
    // One name in two spellings, and one with a space at its end.
    let people = try ["Ann Lee", "ann lee", "Cy Moss "].enumerated().map { i, person in
        var photo = try workspacePhoto(base.appending(path: "\(i).jpg"), bytes: Data([9, UInt8(i)]))
        photo.photographer = person
        return photo
    }
    let stage = try Stage(base.appending(path: "Project"), photo: first, others: people), lib = stage.lib, spoken = stage.spoken
    defer { stage.close() }
    try lib.project.afterSaves().remember(CardImport.Destination(gone, subfolder: true), for: "Ann Lee")
    try lib.project.afterSaves().remember(CardImport.Destination(shoot, subfolder: true), for: "Cy Moss")
    try manager.removeItem(at: gone)
    let names = ["From the photo", "Ann Lee", "ann lee", "Cy Moss"], count = lib.photos.count
    var wrong = [String]()
    func expect(_ name: String?, _ what: String) {
        let ticked = names.filter { spoken.contains($0) && spoken.isSelected($0) }
        if ticked != [name].compactMap({ $0 }) { wrong.append("\(what): \(ticked)") }
    }
    func type(_ keys: [(UInt16, String)]) throws { for (code, text) in keys { try stage.key(code, text) } }
    func new() throws {
        try stage.click("Someone new…")
        try waitFor("Someone new does not let you type") { stage.window.firstResponder is NSTextView }
    }
    func goes(_ path: String) -> Bool { spoken.texts.contains { $0.hasPrefix(path) } }

    try stage.open(one, "Import 1 photo")
    try stage.click("Cy Moss")
    expect("Cy Moss", "Add")
    try stage.click("Copy")
    expect("Cy Moss", "From Add to Copy")
    try waitFor("Cy's folder is not back: \(spoken.texts)") { goes("To Shoot / Cy Moss\n1 photo") }

    // Ann's folder is gone. Cy's must not take its place.
    try stage.click("Ann Lee")
    expect("Ann Lee", "Two spellings")
    let lost = "Saved folder unavailable. Choose a destination."
    try waitFor("Import does not say that the folder is gone: \(spoken.texts)") { goes(lost) || spoken.contains(lost) }
    try stage.click("Import 1 photo")
    guard lib.sheet == .ingest, lib.job == nil, !goes("To Shoot") else { throw Failure("Import goes on without Ann's folder") }
    try stage.click("ann lee")
    expect("ann lee", "The other spelling")

    // Nothing typed yet means the name in the photo. A known name is that person.
    try new()
    expect("From the photo", "An empty name")
    try type([(8, "C"), (16, "y")])
    expect(nil, "Half a name")
    try type([(49, " "), (46, "M"), (31, "o"), (1, "s"), (1, "s")])
    expect("Cy Moss", "A known name, typed")
    try waitFor("The typed name does not bring back the folder: \(spoken.texts)") { goes("To Shoot / Cy Moss\n1 photo") }
    try stage.click("Add")
    expect("Cy Moss", "From Copy to Add")

    // Another card starts without a name.
    lib.importCards = [shoot]
    try stage.click("Parent folder")
    try waitFor("The next card was not listed") { lib.importCards.isEmpty && spoken.contains("Import 1 photo") }
    expect("From the photo", "Another card")

    // Escape closes Import, also while typing. Nothing stays behind.
    try new()
    try type([(8, "C"), (53, "\u{1b}")])
    guard lib.sheet == nil, lib.job == nil, lib.photos.count == count else { throw Failure("Escape while typing does not close Import") }
    try stage.photoHasKeys(after: "Escape while typing")
    try stage.open(one, "Import 1 photo")
    expect("From the photo", "Import after Escape")
    try stage.click("Library")
    guard wrong.isEmpty else { throw Failure(wrong.joined(separator: " | ")) }
    return true
}

/// DROP 3 has photos already. Then someone asks for a second copy, for DROP 4. The open panel is left out.
private enum SecondDrive: String, CaseIterable {
    case gaps = "gets only the missing copies"
    case formats = "gets both formats even when it holds the project original"
    case undated = "keeps a different JPEG of the same size without a capture date"
}

@MainActor private func checkSecondDrive(_ root: URL, _ situation: SecondDrive) throws {
    let base = root.resolvingSymlinksInPath().appending(path: situation.rawValue, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let first = try cardPhoto(base.appending(path: "first.jpg"), 0)
    let stage = try Stage(base.appending(path: "Project"), photo: first), lib = stage.lib
    defer { stage.close() }
    func finish(_ what: String) throws {
        try waitFor("\(what) did not finish") { lib.job == nil && !lib.checkingOriginals }
        guard lib.error == nil else { throw Failure("\(what): \(lib.error ?? "")") }
    }
    let manager = FileManager.default, main = base.appending(path: "Main"), spare = base.appending(path: "Spare")
    func folder(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appending(path: name, directoryHint: .isDirectory)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func names(_ folder: URL) throws -> Set<String> { try Set(manager.contentsOfDirectory(atPath: folder.path)) }
    func estimates(_ source: URL, selected: Int, new: Int, first: URL, _ a: Int, second: URL, _ b: Int, upTo: URL? = nil, submit: Bool = false) throws {
        try stage.open(source.deletingLastPathComponent(), "Import " + PhotoCount(files: new, pairs: 0).short)
        try stage.click("Copy")
        lib.importDraft?.testDrives = [source, main, spare]
        lib.importDraft?.picked = first
        lib.importDraft?.second = second
        @MainActor func line(_ folder: URL) -> String? {
            stage.spoken.texts.first { $0.hasPrefix("To \(folder.folderLabel)\n") && !$0.contains("Checking") }
        }
        try waitFor("No copy estimates: \(stage.spoken.texts)") {
            stage.spoken.texts.contains { $0.hasPrefix("Selected \(PhotoCount(files: selected, pairs: 0).short), ") } &&
                line(first) != nil && line(second) != nil
        }
        @MainActor func matches(_ folder: URL, _ count: Int) -> Bool {
            guard let text = line(folder) else { return false }
            let number = PhotoCount(files: count, pairs: 0).short + ", "
            return text.contains("\n" + (folder == upTo ? "Up to " : "") + number)
        }
        guard matches(first, a), matches(second, b) else {
            throw Failure("Expected \(a) and \(b) copies, got \(line(first) ?? "none") and \(line(second) ?? "none")")
        }
        if selected == 1 && a == 1 {
            let bytes = try names(source).reduce(0) { try $0 + Data(contentsOf: source.appending(path: $1)).count }
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            guard line(first)?.contains("1 photo, " + size) == true else { throw Failure("The estimate leaves out the sidecar") }
        }
        if submit {
            try stage.click("Import " + PhotoCount(files: selected, pairs: 0).short)
            try finish("Import from the card")
            guard lib.sheet != .ingest else { throw Failure("The import did not start") }
        } else { try stage.click("Library") }
    }
    let drop3 = try folder(main, "DROP 3"), drop4 = try folder(main, "DROP 4"), spare4 = try folder(spare, "DROP 4")
    switch situation {
    case .gaps:
        let shots = try folder(base, "Card 2/DCIM")
        let old = try (1...5).map { try cardPhoto(shots.appending(path: "s\($0).jpg"), 200 + $0, xmp: $0 == 1, serial: "7") }
        let family: Set = ["s1.jpg", "s1.xmp", "s2.jpg", "s3.jpg", "s4.jpg", "s5.jpg"]

        /// As Import does it, with what it lists and ticks.
        func copy(to first: URL, second: URL, photos: Int, _ what: String) throws -> String {
            let grid = ImportSelection()
            grid.secondCopy = true
            grid.scan([shots], folderCount: 1, in: lib)
            try waitFor("The scan did not finish") { !grid.scanning }
            guard grid.selectedCount == photos, grid.known.count == 5 else { throw Failure("\(what): \(grid.selectedCount) ticked, \(grid.known.count) known") }
            lib.importCards = [shots]
            CardImport.$testDrives.withValue([shots, main, spare]) {
                lib.ingest(grid.selectedFiles, destination: first, second: second, listed: grid.files, known: grid.known, photographer: "")
            }
            try waitFor("\(what) did not finish") { lib.job == nil && !lib.checkingOriginals }
            guard lib.error == nil else { throw Failure("\(what): \(lib.error ?? "")") }
            return lib.status
        }
        try estimates(shots, selected: 5, new: 5, first: drop4, 5, second: spare4, 5)
        lib.ingest(old, destination: drop3, photographer: "")
        try finish("DROP 3")
        let count = lib.photos.count

        // Two folders on one disk are one drive.
        lib.ingest(old, destination: drop4, second: spare4, photographer: "")
        try waitFor("The refusal did not arrive") { lib.job == nil }
        guard lib.error?.contains("Choose another drive for the second copy.") == true, try names(drop4).isEmpty, try names(spare4).isEmpty else {
            throw Failure("Two folders on one disk count as two drives: \(lib.error ?? lib.status)")
        }
        lib.error = nil

        // The first copies are inside the chosen destination and their mirrors are in an earlier shoot.
        let mirror = spare.appending(path: "DROP 3")
        try manager.copyItem(at: drop3, to: mirror)
        try estimates(shots, selected: 5, new: 0, first: drop3, 0, second: spare4, 0, submit: true)
        guard try names(spare4).isEmpty else { throw Failure("An earlier second copy is duplicated") }
        try manager.removeItem(at: mirror)

        // The second drive lacks all five. None gets another first copy.
        try estimates(shots, selected: 5, new: 0, first: drop4, 0, second: spare4, 5)
        let gap = try copy(to: drop4, second: spare4, photos: 5, "The gap")
        guard try names(drop4).isEmpty, try names(spare4) == family, lib.photos.count == count,
              gap == "All 5 photos copied and checked." else {
            throw Failure("The gap: \(try names(drop4)), \(try names(spare4)), \(gap)")
        }
        try estimates(shots, selected: 5, new: 0, first: drop4, 0, second: spare4, 0)
        let again = try copy(to: drop4, second: spare4, photos: 5, "Again")
        guard try names(drop4).isEmpty, try names(spare4) == family, again == "5 already on two drives · Checked again, nothing new to copy." else {
            throw Failure("Again: \(try names(drop4)), \(again)")
        }

        let xmp = spare4.appending(path: "s1.xmp")
        try manager.removeItem(at: xmp)
        let repaired = try copy(to: drop4, second: spare4, photos: 5, "Missing XMP")
        guard manager.contentsEqual(atPath: xmp.path, andPath: shots.appending(path: "s1.xmp").path),
              repaired.contains("XMP"), !repaired.contains("nothing new") else { throw Failure("Missing XMP: \(repaired)") }

        // Two more on the card, and one second copy was lost.
        for i in 6...7 { _ = try cardPhoto(shots.appending(path: "s\(i).jpg"), 200 + i, serial: "7") }
        try manager.removeItem(at: spare4.appending(path: "s2.jpg"))
        // Two new photos for the first drive, and the lost copy as well for the second.
        try estimates(shots, selected: 7, new: 2, first: drop4, 2, second: spare4, 3)
        let mixed = try copy(to: drop4, second: spare4, photos: 7, "Mixed")
        guard try names(drop4) == ["s6.jpg", "s7.jpg"], try names(spare4) == family.union(["s6.jpg", "s7.jpg"]), lib.photos.count == count + 2 else {
            throw Failure("Mixed: \(try names(drop4)), \(try names(spare4)), \(mixed)")
        }

    case .formats:
        // The project's only copy is on the drive that is chosen for the second one. Both drives must have it afterwards.
        let shots5 = try folder(base, "Card 3/DCIM"), one = try cardPhoto(shots5.appending(path: "t1.jpg"), 300, xmp: true)
        let spare5 = try folder(spare, "DROP 5"), main6 = try folder(main, "DROP 6"), spare6 = try folder(spare, "DROP 6")
        lib.ingest([one], destination: spare5, photographer: "")
        try finish("DROP 5")
        try estimates(shots5, selected: 1, new: 0, first: main6, 1, second: spare6, 0)
        CardImport.$testDrives.withValue([shots5, main, spare]) {
            lib.ingest([one], destination: main6, second: spare6, photographer: "")
        }
        try finish("The other way round")
        guard try names(main6) == ["t1.jpg", "t1.xmp"], try names(spare6).isEmpty else {
            throw Failure("One drive has both copies: \(try names(main6)), \(try names(spare6))")
        }

        // Without a serial number, the listing has compared the project's original. Nobody has compared the other copy yet.
        try estimates(shots5, selected: 1, new: 0, first: main6, 1, second: spare6, 0, upTo: main6)

        // One format of a shot is on each drive. Each file has to end up on both.
        let shots7 = try folder(base, "Card 4/DCIM"), jpeg = try cardPhoto(shots7.appending(path: "u1.jpg"), 400), png = shots7.appending(path: "u1.png")
        guard let source = CGImageSourceCreateWithURL(jpeg as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let target = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) else { throw Failure("No second format") }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw Failure("No second format") }
        let main7 = try folder(main, "DROP 7"), spare7 = try folder(spare, "DROP 7"), main8 = try folder(main, "DROP 8"), spare8 = try folder(spare, "DROP 8")
        for (file, place) in [(png, main7), (jpeg, spare7)] {
            lib.ingest([file], destination: place, photographer: "")
            try finish("One format")
        }
        CardImport.$testDrives.withValue([shots7, main, spare]) {
            lib.ingest([jpeg, png], destination: main8, second: spare8, photographer: "")
        }
        try finish("Both formats")
        guard try names(main7).union(names(main8)) == ["u1.jpg", "u1.png"], try names(spare7).union(names(spare8)) == ["u1.jpg", "u1.png"] else {
            throw Failure("A format is on one drive only: \(try names(main8)), \(try names(spare8)), \(lib.status)")
        }

    case .undated:
        // An undated original is recognised only by reading its contents.
        let another = try folder(spare, "DROP 9"), undated = try folder(base, "Card 5/DCIM"), file = undated.appending(path: "V.jpg")
        let jpegBytes = try workspaceJPEG()
        let prior = jpegBytes + Data([1]), fresh = jpegBytes + Data([2])
        try prior.write(to: file)
        lib.ingest([file], destination: drop3, photographer: "")
        try finish("Undated")
        let grid = ImportSelection()
        grid.scan([undated], folderCount: 1, in: lib)
        try waitFor("The undated photo was not checked") { !grid.scanning }
        guard grid.known[file]?.url == drop3.appending(path: "V.jpg"), grid.selectedCount == 0 else { throw Failure("The undated JPEG is offered again") }
        try prior.write(to: another.appending(path: "V.jpg"))
        try estimates(undated, selected: 1, new: 0, first: drop4, 0, second: another, 0)
        try fresh.write(to: file, options: .atomic)
        try estimates(undated, selected: 1, new: 1, first: drop4, 1, second: another, 1, submit: true)
        guard try Data(contentsOf: drop4.appending(path: "V.jpg")) == fresh,
              try Data(contentsOf: another.appending(path: "V-2.jpg")) == fresh,
              try Data(contentsOf: another.appending(path: "V.jpg")) == prior else { throw Failure("A same-size JPEG was skipped or replaced") }
    }
}

@MainActor private func checkKnownPhotos(_ root: URL) throws -> Bool {
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Card safety", directoryHint: .isDirectory)
    let card = base.appending(path: "DCIM", directoryHint: .isDirectory), shoot = base.appending(path: "Shoot", directoryHint: .isDirectory)
    for folder in [card, shoot] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    func shot(_ name: String, _ n: Int) throws -> URL { try cardPhoto(card.appending(path: name + ".jpg"), n, xmp: true) }
    let few = try ["a", "b", "c"].enumerated().map { try shot($1, $0) }
    let lib = try Library(project: Project.fixture(at: base.appending(path: "Project")))
    defer { lib.stopMonitoring() }
    func copy(_ files: [URL], to name: String) throws {
        lib.ingest(files, destination: shoot, subfolder: name, photographer: name)
        try waitFor("The copy did not finish") { lib.job == nil }
        lib.monitor?.resume()
        try waitFor("The originals were not checked") { !lib.checkingOriginals }
        guard lib.error == nil else { throw Failure("Copy: \(lib.error ?? "")") }
    }
    /// What Import leaves without a tick when the card comes back.
    func unticked(_ files: [URL]? = nil, secondCopy: Bool = false, then click: (ImportSelection) -> Void = { _ in }) throws -> [String] {
        let grid = ImportSelection()
        grid.secondCopy = secondCopy
        grid.scan(files ?? few, folderCount: 1, in: lib)
        try waitFor("The scan did not finish") { !grid.scanning }
        click(grid)
        return grid.files.filter { !grid.isSelected($0) }.map(\.lastPathComponent)
    }
    func expect(_ names: [String], _ what: String, secondCopy: Bool = false) throws {
        let found = try unticked(secondCopy: secondCopy)
        guard found == names else { throw Failure("\(what): Import leaves \(found) without a tick") }
    }
    try copy(few, to: "Ann")
    let out = shoot.appending(path: "Ann")
    var wrong = [String]()
    func note(_ work: () throws -> Void) { do { try work() } catch { wrong.append(error.localizedDescription) } }
    note { try expect(["a.jpg", "b.jpg", "c.jpg"], "All copied") }
    note { try expect([], "A second copy that nobody has checked", secondCopy: true) }
    // The drive stays at home. The card still has yesterday's photos, and a second copy doesn't bring them back either.
    // Only c still has an XMP file on the card, and nobody can look for that beside its original.
    let home = shoot.appending(path: "Home"), sidecars = ["a.xmp", "b.xmp"].map { (card.appending(path: $0), base.appending(path: $0)) }
    try manager.moveItem(at: out, to: home)
    for (file, aside) in sidecars { try manager.moveItem(at: file, to: aside) }
    for second in [false, true] {
        note { try CardImport.$testDrives.withValue([out]) { try expect(["a.jpg", "b.jpg"], "The drive is away", secondCopy: second) } }
    }
    note {
        let names = try CardImport.$testDrives.withValue([out]) { try unticked { $0.selectKnown(true); $0.secondCopy = true } }
        guard names.isEmpty else { throw Failure("Choosing a second copy takes away ticks made by hand: \(names)") }
    }
    note { try expect([], "The folder is gone from a connected drive") }
    try manager.moveItem(at: home, to: out)
    for (file, aside) in sidecars { try manager.moveItem(at: aside, to: file) }
    // Import trusts them again once the monitor has checked them.
    lib.monitor?.request()
    try waitFor("The originals were not checked") { !lib.checkingOriginals }

    try manager.removeItem(at: out.appending(path: "a.xmp"))
    note { try expect(["b.jpg", "c.jpg"], "An XMP file is missing") }
    try copy([few[0]], to: "Ann")
    note { try expect(["a.jpg", "b.jpg", "c.jpg"], "The XMP file is back") }

    // Another file of the same size takes the place of a copy.
    let local = out.appending(path: "b.jpg"), original = try Data(contentsOf: local)
    try Data(repeating: 7, count: original.count).write(to: local, options: .atomic)
    note { try expect(["a.jpg", "c.jpg"], "A copy was replaced") }

    // An edit leaves the size, time and camera of an uncompressed TIFF as they are. Only its contents tell.
    func scan(_ name: String, grey: CGFloat) throws -> URL {
        let url = card.appending(path: name + ".tif"), context = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(gray: grey, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        guard let image = context?.makeImage(), let target = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil) else { throw Failure("No TIFF") }
        CGImageDestinationAddImage(target, image, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:12 09:00:00"]
        ] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw Failure("No TIFF") }
        return url
    }
    let scans = [try scan("same", grey: 0.2), try scan("edited", grey: 0.4)], size = try Data(contentsOf: scans[1]).count
    try copy(scans, to: "Tim")
    guard try Data(contentsOf: scan("edited", grey: 0.8)).count == size else { throw Failure("The edited TIFF has another size") }
    note {
        let names = try unticked(scans)
        guard names.isEmpty else { throw Failure("Import takes an edited TIFF for the one it has: \(names)") }
    }
    try copy(scans, to: "Tom")
    note {
        let names = try manager.contentsOfDirectory(atPath: shoot.appending(path: "Tom").path)
        guard names == ["edited.tif"] else { throw Failure("Only the edited TIFF is new: \(names)") }
    }

    // Stop while photos and XMP files are being copied.
    let many = try (1...60).map { try shot("\($0)", $0 + 100) }
    let half = shoot.appending(path: "Half")
    lib.ingest(many, destination: shoot, subfolder: "Half", listed: many + [few[0]], others: "2 videos", photographer: "Half")
    func whole() -> Int {
        let names = Set((try? manager.contentsOfDirectory(atPath: half.path)) ?? [])
        return names.count { $0.hasSuffix(".jpg") && names.contains(($0 as NSString).deletingPathExtension + ".xmp") }
    }
    try waitFor("No XMP file was copied") { whole() > 0 }
    lib.job?.cancel()
    try waitFor("The copy did not stop") { lib.job == nil }
    let transferred = Set(try manager.contentsOfDirectory(atPath: half.path))
    let missing = 60 - transferred.count { $0.hasSuffix(".jpg") }
    note {
        guard missing > 0, let report = lib.error, report.contains("\(PhotoCount(files: missing, pairs: 0).short) not copied yet."),
              report.contains("1 left unselected, 2 videos not copied."),
              many.allSatisfy({ file in
                  let xmp = file.deletingPathExtension().appendingPathExtension("xmp")
                  return transferred.contains(xmp.lastPathComponent) || report.contains(xmp.path)
              }) else {
            throw Failure("Stop lost a photo or its XMP: \(lib.error ?? lib.status)")
        }
    }
    lib.error = nil

    // One copy is replaced while the others are still being made.
    for file in many { try manager.removeItem(at: file.deletingPathExtension().appendingPathExtension("xmp")) }
    lib.ingest(many, destination: shoot, subfolder: "Full", photographer: "Full")
    let full = shoot.appending(path: "Full")
    try waitFor("The copy did not start") { ((try? manager.contentsOfDirectory(atPath: full.path)) ?? []).contains("3.jpg") }
    try Data(repeating: 7, count: original.count).write(to: full.appending(path: "1.jpg"), options: .atomic)
    try waitFor("The copy did not finish") { lib.job == nil }
    note {
        guard lib.error?.contains("changed or disappeared") == true else { throw Failure("A replaced copy: \(lib.error ?? lib.status)") }
    }
    guard wrong.isEmpty else { throw Failure(wrong.joined(separator: " | ")) }
    return true
}

@MainActor private func checkImportDestinations(_ root: URL) throws {
    let project = root.appending(path: "Destinations")
    let shoot = root.resolvingSymlinksInPath().appending(path: "Card shoot", directoryHint: .isDirectory)
    let other = root.resolvingSymlinksInPath().appending(path: "Elsewhere", directoryHint: .isDirectory)
    for folder in [shoot, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
    let lib = try Library(project: Project.fixture(at: project))
    defer { lib.stopMonitoring() }
    for (i, credit) in ["A", "B", "A"].enumerated() {
        let file = root.appending(path: "References/frame-\(i+1).jpg")
        let choices = try Project.fixture(at: project).importDestinations()
        let saved = i == 1 ? nil : choices[credit] ?? choices[""]
        lib.ingest([file], destination: saved?.folder ?? (i == 1 ? other : shoot),
                   subfolder: i == 1 ? nil : credit, photographer: credit, saved: saved)
        try waitFor("Copy did not finish switching photographers") { lib.job == nil }
        guard lib.error == nil, lib.photos.last?.photographer == credit,
              lib.photos.last?.url.deletingLastPathComponent().path == (i == 1 ? other : shoot.appending(path: credit)).path else {
            throw Failure(lib.error ?? "Copy used another photographer’s folder")
        }
        _ = try lib.project.afterSaves()
        guard try Project.fixture(at: project).importDestinations()[""]?.folder.path == [shoot, other, shoot][i].path else {
            throw Failure("A new photographer does not start in the last folder")
        }
    }
    let saved = try Project.fixture(at: project).importDestinations()
    guard saved["B"]?.folder.path == other.path,
          saved["B"]?.subfolder == false, saved["A"]?.subfolder == true,
          try Project.fixture(at: root.appending(path: "Separate")).importDestinations().isEmpty else {
        throw Failure("Copy destinations crossed projects or lost the shoot folder")
    }
    // The saved folder went away with its drive. Never make a new one in its place.
    try FileManager.default.moveItem(at: other, to: root.appending(path: "Away"))
    lib.ingest([root.appending(path: "References/frame-4.jpg")], destination: other, photographer: "B", saved: saved["B"])
    try waitFor("Copy to a folder that is gone") { lib.job == nil }
    guard lib.error == "The saved destination is unavailable. Choose the folder again.", lib.photos.count == 3,
          !FileManager.default.fileExists(atPath: other.path) else { throw Failure("Copy to a folder that is gone: \(lib.error ?? lib.status)") }
}

@MainActor private func checkCopyRetry(_ root: URL) throws {
    let out = root.appending(path: "Retry")
    let lib = try Library(project: Project.fixture(at: out))
    defer { lib.stopMonitoring() }
    let files = ["one", "two", "Retry"].map { root.appending(path: "\($0)/same.jpg") }
    let bytes = try Data(contentsOf: root.appending(path: "References/frame-1.jpg"))
    for file in files {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
    }
    lib.ingest(Array(files.prefix(2)), destination: out, photographer: "")
    try waitFor("Copy did not finish merging duplicate destinations") { lib.job == nil }
    guard lib.job == nil, lib.error == nil, lib.photos.map(\.url) == [files[2]],
          try lib.project.savedPhotos().map(\.url) == [files[2]] else { throw Failure("Duplicate rows after Copy retry") }
    // The transfer plan predates restoration of this edited destination.
    var restored = lib.photos[0]
    restored.rating = 5
    try lib.project.save([restored])
    let stale = Library(project: lib.project, loaded: [], folders: [], filters: [])
    defer { stale.stopMonitoring() }
    stale.ingest([files[0]], destination: out, photographer: "")
    try waitFor("Copy did not finish checking the restored destination") { stale.job == nil }
    guard stale.job == nil, stale.photos.isEmpty,
          stale.error?.components(separatedBy: " · ").last == "Another photo in this project already uses this destination.",
          try lib.project.savedPhotos().map(\.rating) == [5] else {
        throw Failure("Copy replaced a restored photo")
    }

    let loaded = try Library(project: lib.project)
    defer { loaded.stopMonitoring() }
    try FileManager.default.removeItem(at: files[2])
    loaded.ingest([files[0]], destination: out, photographer: "")
    try waitFor("Restoring the missing photo") { loaded.job == nil }
    guard loaded.error == nil, try Data(contentsOf: files[2]) == bytes,
          try lib.project.savedPhotos().map(\.rating) == [5] else { throw Failure("Missing photo: \(loaded.error ?? loaded.status)") }
    try FileManager.default.removeItem(at: files[2])
    let different = bytes + Data([1])
    try different.write(to: files[0])
    loaded.ingest([files[0]], destination: out, photographer: "")
    try waitFor("A different photo with the same name") { loaded.job == nil }
    guard loaded.error == nil, !FileManager.default.fileExists(atPath: files[2].path),
          try Data(contentsOf: out.appending(path: "same-2.jpg")) == different,
          try lib.project.savedPhotos().map(\.rating).sorted() == [0, 5] else { throw Failure("Replaced the lost photo: \(loaded.error ?? loaded.status)") }
}

@MainActor private func checkCopyFamilies(_ root: URL) throws {
    let out = root.appending(path: "Families")
    let lib = try Library(project: Project.fixture(at: out))
    var files = [URL]()
    let parts = ["CR3", "jpg", "XmP"]
    for n in 1...2 {
        let folder = root.appending(path: "DCIM/\(n)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (i, ext) in parts.enumerated() {
            let file = folder.appending(path: "IMG_0001.\(ext)")
            try Data([UInt8(n), UInt8(i)]).write(to: file)
            if i < 2 { files.append(file) }
        }
    }
    for selection in [Array(files.prefix(2)), Array(files.suffix(2)), files, Array(files.suffix(2))] {
        lib.ingest(selection, destination: out, photographer: "")
        try waitFor("Copy did not finish the camera family and sidecars") { lib.job == nil }
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix("IMG_") }
        let count = selection == Array(files.prefix(2)) ? 1 : 2
        guard lib.job == nil, names.count == count * 3,
              lib.status.contains(PhotoCount(urls: selection).label + " could not be added"),
              lib.error?.contains("\n\(selection.count) files · Invalid or unsupported image. (IMG_0001.CR3, IMG_0001.jpg") == true else {
            throw Failure("Missing or repeated camera family: \(names), \(lib.error ?? lib.status)")
        }
        for n in 1...count {
            let stem = n == 1 ? "IMG_0001" : "IMG_0001-2"
            for (i, ext) in parts.enumerated() {
                guard try Data(contentsOf: out.appending(path: "\(stem).\(ext)")) == Data([UInt8(n), UInt8(i)]) else {
                    throw Failure("An XMP or JPEG was paired with the wrong RAW")
                }
            }
        }
        lib.cancelPresentation()
    }
}

@MainActor private func checkSecondCopy(_ root: URL) throws {
    let out = root.appending(path: "Primary")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
    func refuse(_ first: URL, _ backup: URL, cards: Set<URL> = []) throws {
        do {
            _ = try CardImport.checkDrives(first, backup, cards: cards)
            throw Failure("Two folders on one disk counted as separate drives")
        } catch let error as Failure where error.errorDescription == "Choose another drive for the second copy." {}
    }
    try refuse(out, root)
    let missing = root.appending(path: "Unknown")
    guard try !CardImport.checkDrives(out, missing, cards: []) else { throw Failure("Unknown drive counted as separate") }
    // The test images have distinct APFS containers on the same physical disk.
    guard let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_SECOND_DRIVE"] else { return }
    let second = URL(fileURLWithPath: path)
    try refuse(out, second)
    if let source = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_CARD"] {
        let card = URL(fileURLWithPath: source)
        try refuse(missing, second, cards: [card])
        for folder in [card, second, out] {
            do {
                _ = try CardImport.checkDrives(folder, nil, cards: [card])
                throw Failure("The primary copy shares a drive with the card")
            } catch let error as Failure where error.errorDescription == "Choose another drive for the first copy." {}
        }
    }
}

@MainActor private func checkCopyFirst(_ root: URL) throws {
    let folder = root.appending(path: "First")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let lib = try Library(project: Project.fixture(at: root.appending(path: "FirstProject")))
    let files = [root.appending(path: "damaged.CR3"), root.appending(path: "other.NEF")]
    for (i, file) in files.enumerated() { try Data([UInt8(i)]).write(to: file) }
    lib.ingest(files, destination: folder, photographer: "")
    try waitFor("Copy did not finish reporting unreadable originals") { lib.job == nil }
    for file in files {
        guard lib.job == nil, lib.error?.contains(file.lastPathComponent) == true,
              lib.error?.contains("Invalid or unsupported image.") == true,
              try Data(contentsOf: folder.appending(path: file.lastPathComponent)) == Data(contentsOf: file) else {
            throw Failure("An unreadable card original was left behind or its failure hidden")
        }
    }
}

@MainActor func checkPendingSearch(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Pending"))
    let wanted = try workspacePhoto(root.appending(path: "wanted.jpg"), bytes: Data([1]))
    let hidden = try workspacePhoto(root.appending(path: "other.jpg"), bytes: Data([2]))
    // Exercise the background index with one original and many hidden copies.
    let photos = [wanted, hidden] + (0..<1024).map { _ in hidden.copyVersion() }
    try project.save(photos)
    let lib = try Library(project: project)
    lib.filter.search = "wanted"
    lib.index()
    guard lib.visible.isEmpty, lib.photos.allSatisfy({ lib.visibleIndex($0.id) == nil }) else {
        throw Failure("An empty grid still finds photos")
    }
    guard lib.selectionSummary == "Searching…" else { throw Failure("Before the first search has an answer, the window says \(lib.selectionSummary)") }
    lib.selected = Set(lib.visible.map(\.id))
    lib.mark { $0.rating = 4 }
    guard try project.savedPhotos().dropFirst().allSatisfy({ $0.rating == 0 }) else { throw Failure("Pending search rated a hidden photo") }
    try waitFor("Search did not finish") { !lib.visible.isEmpty }
    guard lib.visible.map(\.id) == [wanted.id] else { throw Failure("Refresh lost the search") }
    lib.mark { $0.rating = 5 }
    guard try project.savedPhotos().filter({ $0.rating != 0 }).map(\.id) == [wanted.id], lib.active?.rating == 5 else { throw Failure("Search targeted the wrong photo") }

    // The first search starts as Add ends. Offering to stack must not read the empty grid.
    let folder = root.appending(path: "Pending files")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let files = try (0..<12).map { i in
        let file = folder.appending(path: "wanted-\(i).jpg")
        try (workspaceJPEG() + Data([UInt8(i)])).write(to: file)
        return file
    }
    let more = try Project.fixture(at: root.appending(path: "Pending more"))
    try more.save([wanted, hidden] + (0..<20000).map { _ in hidden.copyVersion() })
    let adding = try Library(project: more)
    adding.ingest(files, destination: nil, photographer: "")
    try waitFor("Add did not start") { adding.incoming?.added.count == 12 || adding.job == nil }
    guard adding.job != nil else { throw Failure("Add ended before the search") }
    adding.filter.search = "wanted"
    try waitFor("Add did not finish") { adding.job == nil }
    try waitFor("Search did not finish") { adding.visible.count == 13 }
    guard adding.error == nil else { throw Failure(adding.error ?? "") }
}

func checkMixedDeliveries(_ root: URL) throws {
    var photos = [Photo]()
    for folder in 0..<50 {
        let card = root.appending(path: "card-\(folder)")
        for name in ["single.jpg", "negative.DNG", "pair.jpg", "pair.DNG"] {
            photos.append(try workspacePhoto(card.appending(path: name), bytes: Data([UInt8(photos.count)]), camera: "Test Camera"))
        }
    }
    for format in [ExportFormat.jpeg, .tiff, .raw] {
        var options = ExportOptions()
        options.format = format
        let names = try options.plan(photos).flatMap(\.filenames)
        let stems = format == .raw ? ["negative", "pair"] : ["single", "negative", "pair"]
        let ext = format == .raw ? "DNG" : (format == .tiff ? "tif" : "jpg")
        var expected = [String]()
        for n in 1...50 {
            let suffix = n == 1 ? "" : "-\(n)"
            for stem in stems { expected.append("\(stem)\(suffix).\(ext)") }
        }
        guard names == expected else { throw Failure("Missing or repeated \(format.rawValue) filename") }

        if format == .raw { continue }
        let jpeg = photos[2], raw = photos[3]
        var proof = raw
        proof.virtualCopy = "Proof"
        proof.edits.profile = .mono
        for selection in [[proof, jpeg], [jpeg, proof, raw]] {
            let versions = try options.plan(selection).flatMap(\.filenames)
            guard versions == ["pair.\(ext)", "pair-2.\(ext)"] else {
                throw Failure("A virtual copy hid a selected photo or split a RAW and JPEG pair")
            }
        }
    }
}

@MainActor private func checkPhotoKeys(_ root: URL) throws {
    // The Angstrom sign and A + combining ring are equal as text. A volume
    // can store both spellings as different files in the same folder.
    let home = root.appending(path: "Twins")
    let project = try Project.fixture(at: home)
    let composed = URL(string: home.absoluteString + "/%E2%84%AB.jpg")!
    let decomposed = URL(string: home.absoluteString + "/A%CC%8A.jpg")!
    var first = try workspacePhoto(composed, bytes: Data([1]))
    var source = try workspacePhoto(home.appending(path: "active.jpg"), bytes: Data([2]))
    var hidden = try workspacePhoto(decomposed, bytes: Data([3]))
    first.albums = ["Café"]
    hidden.albums = ["Cafe\u{301}"]
    first.rating = 5
    source.rating = 5
    try project.save([first, source, hidden])
    let lib = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.scope = .album("Café")
    guard lib.visible.map(\.id) == [first.id, hidden.id] else { throw Failure("Missing collection member") }
    lib.scope = .all
    lib.filter.stars = 5
    lib.select(first)
    lib.select(source, modifiers: .command)
    lib.send(.develop)
    lib.autoSync = true
    var edits = source.edits
    edits.exposure = 1
    undo.beginUndoGrouping()
    lib.commit(source, edits)
    undo.endUndoGrouping()
    guard try project.savedPhotos().map(\.edits.exposure) == [1, 1, 0] else {
        throw Failure("Auto Sync changed a hidden photo with an equivalent filename")
    }
    undo.undo()
    guard try project.savedPhotos().map(\.edits.exposure) == [0, 0, 0] else {
        throw Failure("Undo missed the visible photo")
    }
    lib.clearFilters()
    lib.select(first)
    lib.select(hidden, modifiers: .command)
    guard lib.selection.map(\.digest) == [first.digest, hidden.digest], lib.active?.digest == hidden.digest,
          try ExportOptions().plan(lib.selection).flatMap(\.filenames) == ["Å.jpg", "Å-2.jpg"] else {
        throw Failure("Equivalent filenames lost a selection or export")
    }
    undo.beginUndoGrouping()
    lib.change([first.id]) { $0.albums.remove("Cafe\u{301}") }
    undo.endUndoGrouping()
    undo.undo()
    // Redo changes the collection before the first search can publish.
    lib.filter.search = "active"
    lib.filter.search = "Å Café"
    undo.redo()
    guard try project.savedPhotos().map({ $0.albums.contains("Café") }) == [false, false, true] else {
        throw Failure("Removed the wrong collection member")
    }
    try waitFor("Search did not finish") { !lib.visible.isEmpty }
    guard lib.visible.map(\.digest) == [hidden.digest], lib.active?.digest == hidden.digest else {
        throw Failure("Search restored a stale collection member or selected the wrong file")
    }
}

@MainActor private func checkImportConflicts(_ root: URL) throws {
    let folder = root.appending(path: "Copies")
    let project = try Project.fixture(at: folder)
    let files = (1...7).map { root.appending(path: "conflict-\($0).jpg") }
    let originals = try files.enumerated().map { i, file in
        let target = folder.appending(path: file.lastPathComponent)
        // The card matches a replacement file, not the original whose edits own this path.
        let replacement = Data([1, UInt8(i)])
        try replacement.write(to: file)
        try replacement.write(to: target)
        return try workspacePhoto(target, bytes: Data([2, UInt8(i)]))
    }
    try project.save(originals)
    let lib = try Library(project: project)
    func runImport() throws {
        lib.ingest(files, destination: folder, photographer: "")
        try waitFor("Import did not end") { lib.job == nil }
    }
    let failures = files.map { "\($0.path) · Destination \(folder.path) · Another photo in this project already uses this destination." }
    try runImport()
    guard lib.status.contains("7 failed"),
          lib.error?.components(separatedBy: "\n") == [lib.status, "7 files · Destination \(folder.path) · " +
            "Another photo in this project already uses this destination. (conflict-1.jpg, conflict-2.jpg, conflict-3.jpg and 4 more)"],
          zip(originals, files).allSatisfy({ FileManager.default.contentsEqual(atPath: $0.url.path, andPath: $1.path) }),
          try project.savedPhotos().map(\.digest) == originals.map(\.digest) else {
        throw Failure("Import hid a conflict or changed an existing copy: \(lib.error ?? lib.status)")
    }
    lib.cancelPresentation()
    disconnectAfterFirst(lib, name: files[0].lastPathComponent)
    try runImport()
    guard lib.status.contains("1 failed"), lib.status.contains("Cancelled"),
          lib.error?.components(separatedBy: "\n").prefix(3) == ["Card disconnected.", lib.status, failures[0]] else {
        throw Failure("Card removal lost the first import conflict")
    }
}

// Observation fires just before progress advances to the next file.
@MainActor private func disconnectAfterFirst(_ lib: Library, name: String) {
    _ = withObservationTracking { lib.status } onChange: {
        MainActor.assumeIsolated {
            if lib.status.hasSuffix(name) {
                lib.job?.cancel()
                lib.error = "Card disconnected."
            } else { disconnectAfterFirst(lib, name: name) }
        }
    }
}

@MainActor private func checkGrain(_ root: URL) throws -> Bool {
    guard hasSession, MTLCreateSystemDefaultDevice() != nil else { return false }
    // A flat field isolates the texture from the change of subject under a crop.
    let project = try Project.fixture(at: root.appending(path: "Grain"))
    let url = root.appending(path: "Grey.png")
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let pixels = bitmap.bitmapData else { throw Failure("No grain chart") }
    memset(pixels, 128, bitmap.bytesPerRow * bitmap.pixelsHigh)
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure("No grey PNG") }
    try data.write(to: url)
    let photo = try workspacePhoto(url, bytes: data, width: 480, height: 320)
    let copy = photo.copyVersion()
    try project.save([photo, copy])
    let lib = try Library(project: project)
    lib.select(photo)
    lib.send(.develop)
    lib.selected = [photo.id, copy.id]
    lib.autoSync = true
    let undo = UndoManager()
    lib.undo = undo
    let context = CIContext()
    let type = Inspector(lib: lib, photo: photo).grainType
    lib.preview(.grain(.coarse))
    let texture = try frame(width: 480)
    guard type.wrappedValue == .standard, lib.previewEdits(for: copy) == nil, !undo.canUndo,
          try project.savedPhotos().allSatisfy({ $0.edits == photo.edits }) else { throw Failure("Grain preview saved an edit") }
    type.wrappedValue = .coarse
    guard lib.previewEdits(for: photo) == nil, try project.savedPhotos().allSatisfy({ $0.edits.grainType == .coarse && $0.edits.finishing?.grain == 25 })
    else { throw Failure("Grain Type or Amount lost in Auto Sync") }
    undo.undo()
    guard lib.photos.allSatisfy({ $0.edits == photo.edits }) else { throw Failure("Partial grain Undo") }
    undo.redo()
    lib.autoSync = false

    // Read the prepared Metal texture from the offscreen Develop view.
    func frame(width: Int) throws -> [UInt8] {
        guard let active = lib.active else { throw Failure("No grain photo") }
        let item = lib.cropPreview(active)
        let frame = FrameView(engine: lib.viewer, photo: item, edge: 2048, preview: lib.previewEdits(for: item))
        let view = try SpokenView(frame.accessibilityElement(children: .contain).accessibilityLabel("Grain preview"), size: CGSize(width: 480, height: 320))
        defer { view.close() }
        func surface(_ view: NSView) -> PhotoSurface? {
            if let photo = view as? PhotoSurface { return photo }
            for child in view.subviews {
                if let photo = surface(child) { return photo }
            }
            return nil
        }
        var captured: MTLTexture?
        try waitFor("Missing grain preview") {
            captured = try surface(view.host)?.captureTexture()
            return captured != nil
        }
        guard let texture = captured else { throw Failure("Missing grain preview") }
        guard texture.width == width, texture.height == 320, let image = CIImage(mtlTexture: texture, options: nil) else {
            throw Failure("Wrong grain preview dimensions")
        }
        var sample = [UInt8](repeating: 0, count: 180 * 320 * 4)
        context.render(image, toBitmap: &sample, rowBytes: 180 * 4, bounds: CGRect(x: 0, y: 0, width: 180, height: 320),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return sample
    }
    let full = try frame(width: 480)
    guard full == texture else { throw Failure("Grain changed between preview and click") }
    lib.send(.crop)
    lib.preview(.grain(.nightColour))
    guard lib.previewEdits(for: photo) == nil else { throw Failure("Grain preview replaced the crop guide") }
    // Both crops deliver a 320 px long edge. The original delivers 480 px.
    lib.cropEdits.crop = .tall
    lib.send(.finishTool)
    let portrait = try frame(width: 180)
    lib.send(.crop)
    lib.cropEdits.crop = .square
    lib.send(.finishTool)
    let crop = try frame(width: 320)
    guard portrait == crop, full != crop else { throw Failure("Coarse grain did not follow the delivered long edge") }
    type.wrappedValue = .standard
    guard lib.active?.edits.finishing?.grain == 25, try frame(width: 320) != crop
    else { throw Failure("Resetting Type did not change Coarse grain at the same Amount") }
    return true
}

/// Crop and Heal open, close and undo the same way.
@MainActor private func checkTools(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Tools"))
    var photo = try workspacePhoto(root.appending(path: "tools.jpg"), bytes: Data([1]), width: 900, height: 600)
    var spots: OpaquePointer?
    defer { sg_spots_release(spots) }
    let dust = Array(#"{"version":1,"orientation":1,"original":[900,600],"spots":[{"id":"dust","mode":"heal","target":[0.5,0.5],"source":[0.2,0.5],"size":0.05}]}"#.utf8)
    guard sg_spots_read(dust, dust.count, nil, 0, &spots) == 0, let spots else { throw Failure("Missing repair") }
    photo.edits.repairs = try RepairRecord(copying: spots).fitted(width: 900, height: 600)
    try project.save([photo])
    let lib = try Library(project: project), undo = UndoManager()
    lib.undo = undo
    lib.select(photo)
    lib.send(.develop)
    func key(_ input: String) throws {
        guard let action = WorkspaceShortcut.resolve(input, develop: lib.develop, single: true, cropping: lib.cropTool, healing: lib.healing),
              lib.send(action) else { throw Failure("Unhandled tool key \(input)") }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    let tools: [(key: String, open: () -> Bool)] = [("r", { lib.cropTool }), ("q", { lib.healing })]
    for tool in tools {
        for end in ["\r", "\u{3}", "\u{1b}", tool.key, "g"] {
            lib.send(.develop)
            if lib.workspace.zoom == 0 { try key("z") }
            try key(tool.key)
            guard tool.open(), lib.toolOpen, lib.workspace.inspector else { throw Failure("\(tool.key) did not open its tool") }
            try key(end)
            guard !lib.toolOpen, lib.develop == (end != "g"), lib.workspace.zoom == 1 else { throw Failure("\(end.debugDescription) after \(tool.key)") }
        }
        lib.send(.develop)
        for other in tools where other.key != tool.key {
            try key(tool.key)
            try key(other.key)
            guard other.open(), !tool.open() else { throw Failure("\(other.key) after \(tool.key)") }
            lib.send(.finishTool)
        }
    }
    guard !undo.canUndo, lib.photos.map(\.edits) == [photo.edits] else { throw Failure("Opening tools changed the photo") }

    // Two crop drags and a moved repair are two steps, whichever way the tools were left.
    try key("r")
    for x in [-60.0, -30] {
        lib.crop.press(.resize([.right, .bottom]))
        lib.crop.pull(by: CGSize(width: x, height: x), swept: 0, shift: false, minimum: 20)
        lib.crop.release()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    try key("q")
    guard let cropped = lib.active, cropped.edits.framing != nil, cropped.edits.repairs == photo.edits.repairs else { throw Failure("Heal lost the crop") }
    lib.heal.selected = 0
    var item = lib.heal.item(cropped)
    for step in 1...3 {
        item.pin.target.x = 0.5 + Double(step) * 0.02
        try lib.heal.stage(lib, cropped, command: SG_REPAIR_UPDATE, index: 0, item: item)
    }
    // Leaving during a drag keeps it, as Crop does.
    try key("r")
    guard lib.cropTool, lib.draft == nil, let moved = lib.active, moved.edits.framing == cropped.edits.framing,
          moved.edits.repairs != photo.edits.repairs, try project.savedPhotos().map(\.edits) == [moved.edits] else { throw Failure("Crop lost the repair") }
    try key("\r")
    undo.undo()
    guard lib.active?.edits == cropped.edits else { throw Failure("Undo the repair") }
    undo.undo()
    guard !undo.canUndo, lib.active?.edits == photo.edits else { throw Failure("Undo the crop") }
    undo.redo()
    undo.redo()
    guard lib.active?.edits == moved.edits else { throw Failure("Redo crop and repair") }
}

// Send native events to an offscreen canvas. A late mouse-up must never
// replace a different edit, even after switching away and back.
@MainActor private func checkHeal(_ root: URL) throws {
    guard CGSessionCopyCurrentDictionary() != nil else { print("SKIP Heal · no macOS GUI session"); return }
    _ = NSApplication.shared
    let project = try Project.fixture(at: root.appending(path: "Heal"))
    let photo = try workspacePhoto(root.appending(path: "dust.jpg"), bytes: Data([1]), width: 768, height: 512)
    var other = photo
    other.virtualCopy = "copy"
    try project.save([photo, other])
    let lib = try Library(project: project)
    lib.select(photo)
    lib.send(.develop)
    lib.send(.heal)
    let rect = CGRect(x: 0, y: 0, width: 768, height: 512)
    guard let context = CGContext(data: nil, width: 768, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let image = context.makeImage() else { throw Failure("Heal fixture") }
    let guide = try HealGuide.Source(image, width: 768, height: 512)
    let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    let view = HealInput.SpotView(frame: rect)
    window.contentView = view
    func event(_ kind: NSEvent.EventType, _ x: Int) throws {
        guard let input = lib.active, let event = NSEvent.mouseEvent(with: kind,
            location: view.convert(CGPoint(x: x, y: 256), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        else { throw Failure("Heal event") }
        view.input = HealInput(lib: lib, photo: lib.previewPhoto(input), region: CGRect(x: 0, y: 0, width: 1, height: 1), pan: { _ in }, guide: guide, selected: nil, hidden: false, diameter: 0.025)
        switch kind {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: view.mouseUp(with: event)
        }
    }
    func start(_ x: Int) throws {
        try event(.leftMouseDown, x)
        try event(.leftMouseDragged, x + 6)
    }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    undo.beginUndoGrouping()
    try start(384)
    guard var later = lib.active?.edits else { throw Failure("Heal photo") }
    later.exposure = 0.5
    lib.commit(photo, later)
    try event(.leftMouseUp, 390)
    undo.endUndoGrouping()
    guard let painted = lib.active?.edits, painted.exposure == 0.5, painted.repairs != nil else {
        throw Failure("Painting overwrote a later adjustment")
    }
    try start(384)
    guard lib.holdingDrag else { throw Failure("Held Heal pin did not take Undo") }
    lib.cancelHeldDrag()
    try event(.leftMouseUp, 390)
    guard lib.active?.edits == painted, lib.draft == nil, undo.canUndo else { throw Failure("Undo lost a repair") }
    try start(384)
    guard lib.draft?.edits.repairs != painted.repairs else { throw Failure("Pin did not move") }
    lib.send(.escape)
    guard lib.draft == nil, lib.healing else { throw Failure("Escape did not stop the drag") }
    try event(.leftMouseDragged, 395)
    try event(.leftMouseUp, 395)
    guard lib.active?.edits == painted, lib.draft == nil else { throw Failure("Cancelled pin was saved") }
    let projects = Projects(library: lib)
    // Every other way out keeps the pin where it is, and a stroke as far as it was painted.
    let exits: [(String, () -> Void)] = [
        ("Crop", { lib.send(.crop) }), ("Heal", { lib.send(.heal) }), ("Return", { lib.send(.finishTool) }),
        ("G", { lib.send(.grid) }), ("E", { lib.send(.loupe) }), ("D", { lib.send(.develop) }),
        ("arrow keys", { lib.step(1) }), ("a click in the filmstrip", { lib.select(other) }),
        ("a filter", { lib.filter.stars = 1; lib.filter.stars = 0 }),
        ("quitting", { _ = requestQuit(projects) })
    ]
    for (name, leave) in exits {
        for x in [384, 200] {
            lib.select(photo)
            lib.send(.develop)
            if !lib.healing { lib.send(.heal) }
            undo.beginUndoGrouping()
            try start(x)
            leave()
            undo.endUndoGrouping()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            guard lib.draft == nil, lib.heal.drag == nil else { throw Failure("Heal is still dragging after \(name)") }
            let kept = try project.savedPhotos().first?.edits
            guard kept != painted, kept?.repairs?.count == (x == 384 ? 1 : 2), lib.photos[0].edits == kept else { throw Failure("Leaving Heal with \(name) lost the repair") }
            undo.undo()
            guard try project.savedPhotos().first?.edits == painted else { throw Failure("Undo after leaving Heal with \(name)") }
        }
    }
    lib.select(photo)
    lib.send(.develop)
    if !lib.healing { lib.send(.heal) }
    undo.beginUndoGrouping()
    try start(290)
    guard var turned = lib.active?.edits else { throw Failure("Heal photo") }
    turned.turns = 1
    lib.commit(photo, turned)
    try event(.leftMouseUp, 296)
    undo.endUndoGrouping()
    guard lib.active?.edits.turns == 1, lib.active?.edits.repairs == painted.repairs else { throw Failure("Heal undid rotation") }
    try start(290)
    undo.undo()
    try event(.leftMouseUp, 296)
    guard lib.active?.edits == painted, lib.draft == nil else { throw Failure("Heal reversed Undo") }
    undo.beginUndoGrouping()
    try start(384)
    try event(.leftMouseUp, 390)
    undo.endUndoGrouping()
    let moved = lib.active?.edits
    undo.undo()
    guard lib.active?.edits == painted, moved != painted else { throw Failure("Heal Undo lost a stroke") }
    undo.redo()
    guard lib.active?.edits == moved, try project.savedPhotos().first?.edits == moved else { throw Failure("Heal Redo lost a stroke") }
}

@MainActor private func checkGlow(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "Glow"))
    var photo = try workspacePhoto(root.appending(path: "lamp.jpg"), bytes: Data([1]))
    var list = sg_glow_list()
    for style in [1, 3] as [UInt32] { _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), style) }
    photo.edits.glow = GlowList(list)
    try project.save([photo])
    let lib = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(photo)
    lib.send(.develop)
    let value = Binding(get: { lib.active?.edits.glow }, set: { next in lib.change { $0.edits.glow = next } })
    let panel = try SpokenView(GlowPanel(value: value, lib: lib).frame(width: 288).environment(lib), size: CGSize(width: 288, height: 420))
    defer { panel.close() }
    func press(_ name: String) throws {
        undo.beginUndoGrouping()
        try panel.press(name)
        undo.endUndoGrouping()
    }
    func glow() throws -> sg_glow_list? { try project.savedPhotos().first?.edits.glow?.value }
    try waitFor("Glow rows") { panel.contains("Hide Bloom") && panel.contains("Delete Motion") && panel.contains("Add a glow") }
    try press("Motion")
    try waitFor("Direction for Motion") { panel.contains("Glow, Direction") }
    try press("Bloom")
    try waitFor("No Direction for Bloom") { panel.contains("Glow, Amount") && !panel.contains("Glow, Direction") }
    guard lib.active?.edits == photo.edits else { throw Failure("Choosing a glow changed the photo") }
    try press("Hide Bloom")
    guard try glow()?.entries.0.enabled == false, try glow()?.count == 2 else { throw Failure("Hiding a glow lost its settings") }
    try waitFor("Hidden glow") { panel.contains("Show Bloom") }
    try press("Delete Motion")
    guard try glow()?.count == 1 else { throw Failure("Glow was not deleted") }
    undo.undo()
    undo.undo()
    guard try project.savedPhotos().first?.edits == photo.edits else { throw Failure("Undo after hiding and deleting a glow") }
    return true
}

/// A single click acts at once, also where a second one means something else.
@MainActor private func checkGridClicks(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Grid clicks"))
    lib.send(.grid)
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless, backing: .buffered, defer: false)
    let spoken = try SpokenView(Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade)), in: window)
    window.orderBack(nil)
    defer { spoken.close() }
    let photo = lib.photos[1]
    try waitFor("No photo in the grid") { spoken.frame(photo.name).width > 0 }
    let tile = window.convertFromScreen(spoken.frame(photo.name)), place = CGPoint(x: tile.midX, y: tile.midY)
    try window.click(place, modifiers: .command) {
        guard lib.selected.count == 2 else { throw Failure("Command-click in Grid waited for release") }
    }
    guard lib.selected.count == 2 else { throw Failure("Command-click in Grid did not add the second photo") }
    window.passDoubleClickTime()
    try window.click(place) {
        guard lib.selected.count == 2 else { throw Failure("A press broke up the selection before a collection drag") }
    }
    guard lib.current == photo.id, lib.selected == [photo.id], !lib.loupe else { throw Failure("A click at \(place) does not select just that photo at once") }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: NSEvent.doubleClickInterval + 0.1))
    guard !lib.loupe else { throw Failure("One click opened Loupe") }
    for count in 1...2 { try window.click(place, count: count) }
    guard lib.current == photo.id, lib.loupe else {
        throw Failure("Double-click at \(place), tile \(window.convertFromScreen(spoken.frame(photo.name))), active \(lib.active?.name ?? "none"), Loupe \(lib.loupe)")
    }
    let first = "Frame 1 · " + lib.photos[0].name
    try waitFor("No first photo in the filmstrip") { spoken.frame(first).width > 0 }
    let frame = window.convertFromScreen(spoken.frame(first))
    try window.click(CGPoint(x: frame.midX, y: frame.midY), modifiers: .shift) {
        guard lib.selected.count == 2 else { throw Failure("Shift-click in the filmstrip waited for release") }
    }
    guard lib.selected.count == 2 else { throw Failure("Shift-click in the filmstrip did not select both photos") }
}

@MainActor private func checkGlowClicks(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Glow clicks"))
    var list = sg_glow_list()
    for style in [1, 3] as [UInt32] { _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), style) }
    (list.entries.0.range, list.entries.1.range) = (70, 80)
    let glows = GlowList(list)
    lib.change { $0.edits.glow = glows }
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 300, height: 1600), styleMask: .borderless, backing: .buffered, defer: false)
    let panel = try SpokenView(PanelHost(lib: lib).environment(lib), in: window)
    window.orderBack(nil)
    defer { panel.close() }
    try waitFor("Glow rows") { panel.contains("Delete Motion") }
    let row = window.convertFromScreen(panel.frame("Motion")), place = CGPoint(x: row.midX, y: row.midY)
    try window.click(place)
    guard lib.selectedGlow == 3, lib.photos[0].edits.glow == glows else { throw Failure("A click at \(place) does not choose Motion alone") }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: NSEvent.doubleClickInterval + 0.1))
    guard lib.photos[0].edits.glow == glows else { throw Failure("One click reset Motion") }
    for count in 1...2 { try window.click(place, count: count) }
    guard let after = lib.photos[0].edits.glow?.value, after.entries.0.range == 70, after.entries.1.range == 50, after.entries.1.amount == 0 else {
        throw Failure("A double-click at \(place) does not reset Motion alone: \(lib.photos[0].edits.glow?.glows ?? [])")
    }
}

@MainActor private func checkGlowTarget(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Glow target")), jpeg = try workspaceJPEG()
    let photos = try [[1, 3], [1]].enumerated().map { i, styles in
        var list = sg_glow_list()
        for style in styles { _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), UInt32(style)) }
        // A photo that is found missing halfway takes no more changes.
        let url = root.appending(path: "target-\(i).jpg")
        try jpeg.write(to: url)
        var photo = try workspacePhoto(url, bytes: jpeg, width: 24, height: 16)
        photo.edits.glow = GlowList(list)
        return photo
    }
    try project.save(photos)
    let lib = try Library(project: project)
    lib.select(photos[0])
    lib.send(.develop)
    var target: AdjustmentTarget?
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 300, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
    let panel = try SpokenView(PanelHost(lib: lib).environment(lib).environment(\.targetAdjustment) { name, value, range, digits in
        target = AdjustmentTarget(name: name, value: value, scale: SliderScale(range, digits: digits))
    }, in: window)
    window.orderBack(nil)
    defer { panel.close() }
    try waitFor("Glow rows") { panel.contains("Delete Motion") }
    try panel.press("Motion")
    func click(_ title: String, count: Int = 1) throws {
        try waitFor("No \(title)") { panel.frame("Glow, " + title).width > 0 }
        let frame = window.convertFromScreen(panel.frame("Glow, " + title))
        guard let row = lib.keyboard.rows.allObjects.first(where: {
            $0.window === window && abs($0.convert($0.bounds, to: nil).midY - frame.midY) < 4
        }) else { throw Failure("No row for \(title)") }
        target = nil
        try window.clickName(row, title, count: count, in: lib)
        // Together with the focus, so there is nothing to wait for.
        guard count == 2 || target?.name == "Glow/" + title else { throw Failure("The name of \(title) has the keyboard but not + and −") }
    }
    try click("Direction")
    guard target?.available(in: lib) != nil else { throw Failure("Direction is not on show") }
    lib.select(photos[1])
    guard target?.available(in: lib) == nil else { throw Failure("+ would turn a missing Motion") }
    lib.select(photos[0])
    try waitFor("Motion again") { panel.contains("Glow, Direction") }
    try click("Amount")
    lib.select(photos[1])
    target?.available(in: lib)?.step(1, coarse: false, fine: false, in: lib)
    guard let after = lib.photos[1].edits.glow?.value, after.count == 1, after.entries.0.amount == 41,
          lib.photos[0].edits == photos[0].edits else { throw Failure("+ moved a glow that is not on show") }
    try waitFor("Bloom on the next photo") { !panel.contains("Glow, Direction") }
    try click("Range")
    target?.step(1, coarse: false, fine: false, in: lib)
    let range = lib.photos[1].edits.glow?.value.entries.0.range
    guard range == 51 else { throw Failure("+ moves Range to \(range ?? 0)") }
    let moved = lib.photos[1].edits
    for title in ["Range", "Amount", "Range"] { try click(title) }
    guard lib.photos[1].edits == moved else { throw Failure("Clicks on two names in quick succession reset one") }
    try click("Range", count: 2)
    guard lib.photos[1].edits.glow?.value.entries.0.range == 50 else { throw Failure("A double-click on a name does not reset") }
}

@MainActor private func checkCrop(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Crop"))
    var first = try workspacePhoto(root.appending(path: "crop-a.jpg"), bytes: Data([1]), width: 900, height: 600)
    first.edits.crop = .classic
    var second = try workspacePhoto(root.appending(path: "crop-b.jpg"), bytes: Data([2]), width: 900, height: 600)
    second.edits.crop = .portrait
    second.edits.centerY = 0.3
    second.edits.turns = 2
    second.edits.exposure = -1
    var imported = try workspacePhoto(root.appending(path: "crop-c.jpg"), bytes: Data([3]), width: 900, height: 600)
    imported.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 5)
    var level = try workspacePhoto(root.appending(path: "crop-d.jpg"), bytes: Data([4]), width: 900, height: 600)
    level.edits.framing = CropFraming(rect: [0.1234, 0.2, 0.8, 0.7651], angle: 0, sensorOrientation: 8)
    let original = [first, second, imported, level].map(\.edits)
    try project.save([first, second, imported, level])
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    lib.send(.develop)
    func key(_ input: String) throws {
        guard let action = WorkspaceShortcut.resolve(input, develop: lib.develop, single: true, cropping: lib.cropTool),
              lib.send(action) else { throw Failure("Unhandled crop key \(input)") }
    }
    func step(_ change: () throws -> Void) rethrows {
        try change()
        // As in the app, a step ends with its event.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    /// One drag from press to release.
    func drag(_ kind: CropSession.Drag, _ x: Double, _ y: Double, swept: Double = 0) {
        step {
            lib.crop.press(kind)
            for i in 1...3 {
                lib.crop.pull(by: CGSize(width: x * Double(i) / 3, height: y * Double(i) / 3), swept: swept * Double(i) / 3, shift: false, minimum: 20)
            }
            lib.crop.release()
        }
    }

    // Opening and closing, with every way out, leaves all crops as they were.
    for photo in lib.photos {
        lib.select(photo)
        for end in ["\r", "r", "\u{1b}", "g"] {
            lib.send(.develop)
            try key("r")
            guard lib.cropTool, lib.crop.frame != nil else { throw Failure("Crop did not open") }
            try key(end)
        }
        guard !undo.canUndo, lib.photos.map(\.edits) == original else { throw Failure("Opening Crop changed \(photo.name)") }
    }
    lib.send(.develop)

    // Each drag is a step while the tool is open, and the crop one step afterwards.
    lib.select(imported)
    try key("r")
    let opened = lib.crop.frame
    drag(.move, 30, 10)
    let moved = lib.crop.frame
    drag(.turn, 0, 0, swept: 3)
    guard let turned = lib.crop.frame, let moved, let opened, moved != opened, abs(turned.degrees - 2) < 1e-9 else { throw Failure("Crop drags") }
    undo.undo()
    guard lib.crop.frame == moved, lib.cropTool else { throw Failure("Undo a crop drag") }
    undo.redo()
    guard lib.crop.frame == turned else { throw Failure("Redo a crop drag") }
    undo.undo()
    undo.undo()
    guard lib.crop.frame == opened, lib.photos.map(\.edits) == original else { throw Failure("Undo to the opened crop") }
    drag(.resize([.right, .bottom]), -40, -30)
    try key("\u{1b}")
    guard !lib.cropTool, !undo.canUndo, !undo.canRedo, lib.photos.map(\.edits) == original else { throw Failure("Cancel crop") }
    try key("r")
    drag(.move, 30, 10)
    // Escape during a drag calls off that drag only.
    lib.crop.press(.move)
    lib.crop.pull(by: CGSize(width: 9, height: 9), swept: 0, shift: false, minimum: 20)
    try key("\u{1b}")
    guard lib.cropTool, lib.crop.frame == moved else { throw Failure("Cancel one drag") }
    try step { try key("\r") }
    guard !lib.cropTool, lib.active?.edits.framing?.angle == 5, lib.active?.edits != original[2],
          try project.savedPhotos().map(\.edits) == lib.photos.map(\.edits) else { throw Failure("Save a changed import") }
    undo.undo()
    guard !undo.canUndo, lib.photos.map(\.edits) == original else { throw Failure("Undo the whole crop") }

    // Going to another photo or tool saves the crop on the photo it was made for.
    lib.select(first)
    try key("r")
    try step { try key("x") }
    guard lib.photos.map(\.edits) == original, lib.active?.flag == Flag.none else { throw Failure("Crop swap escaped staging") }
    step { lib.select(second) }
    guard lib.cropTool, lib.photos[0].edits.framing != nil, lib.photos[1...].map(\.edits) == Array(original[1...]),
          try project.savedPhotos().map(\.edits) == lib.photos.map(\.edits) else { throw Failure("Changing photo lost the crop") }
    lib.crop.press(.move)
    lib.crop.pull(by: CGSize(width: 25, height: 0), swept: 0, shift: false, minimum: 20)
    try step { try key("g") }
    guard !lib.cropTool, lib.photos[1].edits.framing != nil, lib.photos[2...].map(\.edits) == Array(original[2...]) else { throw Failure("Library lost the crop") }
    undo.undo()
    undo.undo()
    guard !undo.canUndo, lib.photos.map(\.edits) == original else { throw Failure("Undo crops kept by leaving") }
    lib.send(.develop)
    let exits: [(String, () throws -> Void)] = [
        ("arrow keys", { lib.step(1) }), ("Shift and arrow keys", { lib.step(1, extend: true) }),
        ("a click in the filmstrip", { lib.select(second) }), ("a Command-click", { lib.select(second, modifiers: .command) }),
        ("G", { try key("g") }), ("E", { try key("e") }), ("D", { try key("d") }), ("W", { try key("w") }),
        ("Export", { lib.sheet = .export }), ("Copy Settings", { lib.sheet = .copySettings })
    ]
    for (name, leave) in exits {
        for changed in [true, false] {
            lib.send(.develop)
            lib.select(first)
            try key("r")
            if changed { step { lib.crop.shape = .portrait } }
            try step(leave)
            lib.sheet = nil
            let saved = try project.savedPhotos().map(\.edits)
            guard changed ? CropShape(saved[0].cropFrame(photo: first.uprightSize)) == .portrait : saved[0] == original[0], Array(saved[1...]) == Array(original[1...]), lib.photos.map(\.edits) == saved,
                  undo.canUndo == changed, !lib.cropTool || !["G", "E", "D", "W"].contains(name) else { throw Failure("Leaving Crop with \(name)") }
            if changed { undo.undo() }
            guard !undo.canUndo, try project.savedPhotos().map(\.edits) == original else { throw Failure("Undo after leaving Crop with \(name)") }
            undo.removeAllActions()
            if lib.cropTool { try key("\u{1b}") }
        }
    }
    lib.send(.develop)
    lib.select(imported)
    try key("r")
    drag(.move, 30, 10)
    step { lib.filter.stars = 1 }
    lib.filter.stars = 0
    guard lib.photos[2].edits.framing != original[2].framing, lib.photos[0...1].map(\.edits) == Array(original[0...1]) else { throw Failure("A filter lost the crop") }
    undo.undo()
    if lib.cropTool { try key("\u{1b}") }
    lib.send(.develop)
    undo.removeAllActions()

    // A crop leaves newer edits alone.
    lib.select(first)
    try key("r")
    step { lib.crop.swap() }
    var tone = lib.photos[0].edits
    tone.exposure = 1
    step { lib.commit(lib.photos[0], tone) }
    guard lib.cropPreview(lib.photos[0]).edits.exposure == 1 else { throw Failure("Stale crop preview") }
    try step { try key("\r") }
    guard let saved = lib.active?.edits, saved.exposure == 1, saved.framing != nil, saved.crop == .original else { throw Failure("Crop overwrote a tone edit") }
    undo.undo()
    guard lib.active?.edits == tone else { throw Failure("Undo crop after a tone edit") }
    undo.undo()
    undo.removeAllActions()

    // Undo of another edit can take the crop away from under the tool.
    let plain = lib.photos[1]
    lib.select(plain)
    var recropped = plain.edits
    recropped.setCrop(CropFrame(photo: CGSize(width: plain.width, height: plain.height)).shaped(1))
    step { lib.commit(plain, recropped) }
    try key("r")
    drag(.move, 30, 10)
    undo.undo()
    undo.undo()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    guard lib.photos.map(\.edits) == original, lib.cropEdits == plain.edits else { throw Failure("Stale crop after Undo") }
    try key("\u{1b}")
    undo.removeAllActions()

    lib.select(first)
    lib.selected = [first.id, second.id]
    lib.autoSync = true
    try key("r")
    step { lib.crop.swap() }
    try step { try key("r") }
    let framing = lib.photos[0].edits.framing
    var expected = original
    for i in 0...1 { (expected[i].crop, expected[i].framing) = (.original, framing) }
    expected[1].centerY = 0.3
    guard !lib.cropTool, framing != nil, lib.photos.map(\.edits) == expected, try project.savedPhotos().map(\.edits) == expected else {
        throw Failure("Crop Auto Sync changed unrelated fields")
    }
    undo.undo()
    guard !undo.canUndo, try project.savedPhotos().map(\.edits) == original else { throw Failure("Crop Auto Sync Undo") }
    lib.autoSync = false

    // Quitting and going to another project save it too. A missing one stays out of the recent projects.
    let projects = Projects(library: lib)
    lib.select(imported)
    try key("r")
    drag(.move, 30, 10)
    guard requestQuit(projects) else { throw Failure("Cannot quit while cropping") }
    let quit = try project.savedPhotos()[2].edits.framing
    drag(.move, 20, 0)
    projects.showWall()
    try waitFor("Projects did not open after saving the crop") { projects.showsWall }
    guard try project.savedPhotos()[2].edits.framing != quit else { throw Failure("Showing the projects lost the crop") }
    projects.closeWall()
    try key("r")
    drag(.move, -50, 0)
    projects.open(root.appending(path: "Missing.flowstate"))
    try waitFor("The missing project never reported back") { !projects.opening }
    let left = try project.savedPhotos().map(\.edits)
    guard lib.error != nil, quit != original[2].framing, left[2].framing != quit, Array(left[0...1]) == Array(original[0...1]) else {
        throw Failure("Leaving the project lost the crop")
    }
    lib.error = nil
}

@MainActor private func checkExposureMatch(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Exposure"))
    var items = try (0..<6).map { i in
        var p = try workspacePhoto(root.appending(path: "shot-\(i).jpg"), bytes: Data([UInt8(i)]),
                                   camera: i < 2 ? "A" : "B")
        var metadata = p.cameraSettings
        metadata.aperture = 4
        metadata.shutter = 1.0 / 100
        metadata.iso = 100
        p.exif = metadata
        p.edits.exposure = -0.5
        return p
    }
    items[0].exif?.shutter = 1.0 / 200
    items[0].edits.crop = .portrait
    items[1].edits.exposure = 0.35 // Active photo is not first in import order.
    items[2].exif?.iso = 400
    items[2].edits.tint = 17
    items[2].rating = 4
    items[3].exif?.aperture = nil
    items[4].exif?.shutter = 1.0 / 6400
    try project.save(items)
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(items[1])
    lib.matchTotalExposures()
    guard !undo.canUndo, !lib.hasRecipients else { throw Failure("Matched a single photo") }
    let selection = Set(items.dropLast().map(\.id))
    lib.selected = selection
    lib.current = items[3].id
    lib.matchTotalExposures()
    guard !undo.canUndo, lib.status.contains("Active photo") else { throw Failure("Matched without reference EXIF") }
    lib.current = items[1].id
    var expected = items.map(\.edits)
    expected[0].exposure = 1.35
    expected[2].exposure = -1.65
    for view in [WorkspaceShortcut.grid, .loupe, .develop] {
        lib.send(view)
        lib.autoSync = lib.develop
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        lib.matchTotalExposures()
        undo.endUndoGrouping()
        guard lib.photos.map(\.edits) == expected, try project.savedPhotos().map(\.edits) == expected,
              lib.status == "Exposure · 2 changed · 1 missing EXIF · 1 outside ±5 EV",
              lib.photos[2].rating == 4, lib.selected == selection, lib.current == items[1].id else {
            throw Failure("Exposure match changed unrelated settings or missed a recipient")
        }
        undo.groupsByEvent = true
        lib.matchTotalExposures()
        guard undo.groupingLevel == 0 else { throw Failure("Repeated exposure match added an undo step") }
        undo.undo()
        guard try project.savedPhotos().map(\.edits) == items.map(\.edits), !undo.canUndo else {
            throw Failure("Exposure match Undo")
        }
        undo.redo()
        guard try project.savedPhotos().map(\.edits) == expected else { throw Failure("Exposure match Redo") }
        undo.undo()
    }
}

@MainActor private func checkDetailReset(_ root: URL) throws {
    let file = root.appending(path: "Detail.xmp")
    let xml = """
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
        c:Sharpness="40" c:LuminanceSmoothing="10" c:ColorNoiseReduction="60"/>
    </r:RDF>
    """
    try Data(xml.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("Detail preset") }
    var first = try workspacePhoto(root.appending(path: "detail-a.dng"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "detail-b.nef"), bytes: Data([2]))
    let jpeg = try workspacePhoto(root.appending(path: "detail-c.jpg"), bytes: Data([3]))
    preset.apply(to: &first)
    preset.apply(to: &second)
    second.edits.exposure = 1
    let project = try Project.fixture(at: root.appending(path: "Detail"))
    try project.save([first, second, jpeg])
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id, jpeg.id]
    lib.send(.develop)
    lib.autoSync = true
    let binding = Binding<FinishingEdits>(get: { lib.active?.edits.finishing ?? FinishingEdits() }, set: { value in
        guard let photo = lib.active else { return }
        var edits = photo.edits
        edits.finishing = value == FinishingEdits() ? nil : value
        lib.commit(photo, edits)
    })
    let controls: [(WritableKeyPath<FinishingEdits, Double>, EditGroup, EditControl)] = [
        (\.sharpen, .sharpening, .sharpen), (\.luminance, .luminanceNoise, .luminanceNoise), (\.chroma, .colorNoise, .colourNoise)
    ]
    var remaining = Set(controls.map { $0.1 })
    guard first.modifiedGroups == remaining else { throw Failure("Missing RAW detail settings") }
    for (key, group, control) in controls {
        func slider() -> DevelopSlider {
            DetailPanel(value: binding, lib: lib, photo: first).amount(control, key)
        }
        let before = lib.photos.map(\.edits)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let changed = slider().resetValue()
        undo.endUndoGrouping()
        remaining.remove(group)
        let after = lib.photos.map(\.edits)
        let expectedJPEG = group == .colorNoise ? first.initialEdits : jpeg.edits
        guard changed, lib.active?.modifiedGroups == remaining,
              lib.photos.first(where: { $0.id == second.id })?.modifiedGroups == remaining.union([.exposure]),
              lib.photos.first(where: { $0.id == jpeg.id })?.edits == expectedJPEG else {
            throw Failure("Auto Sync reset of \(group.title)")
        }
        undo.groupsByEvent = true
        guard !slider().resetValue(), undo.groupingLevel == 0 else { throw Failure("Repeated detail reset") }
        undo.undo()
        guard lib.photos.map(\.edits) == before else { throw Failure("Undo detail reset") }
        undo.redo()
        guard lib.photos.map(\.edits) == after, try project.savedPhotos().map(\.edits) == after else {
            throw Failure("Redo detail reset")
        }
    }
}

@MainActor private func checkBasicReset(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Basic"))
    var first = try workspacePhoto(root.appending(path: "first.jpg"), bytes: Data([1]))
    first.edits.exposure = 1
    first.edits.tint = 20
    first.edits.vibrance = 0.15
    var second = try workspacePhoto(root.appending(path: "second.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.shadows = 40
    second.edits.basic?.clarity = 12
    second.edits.basic?.profile = .mono
    second.edits.vibrance = 0.25
    second.edits.saturation = 0.8
    second.edits.warmth = 500
    try project.save([first, second])
    let lib = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id]
    lib.send(.develop)
    func reset(_ group: BasicGroup) {
        undo.beginUndoGrouping()
        lib.resetBasic(group)
        undo.endUndoGrouping()
    }
    reset(.tone)
    guard lib.active?.edits.exposure == 0, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == second.edits else {
        throw Failure("Tone reset affected the wrong controls or recipients")
    }
    // The active photo is neutral now. Only the second photo should change.
    lib.autoSync = true
    let prior = lib.photos.map(\.edits)
    reset(.tone)
    var expected = second.edits
    expected.basic?.shadows = 0
    let after = lib.photos.map(\.edits)
    guard lib.photos.first(where: { $0.id == second.id })?.edits == expected,
          lib.history(first.id)?.count == 1, try project.savedPhotos().map(\.edits) == after else {
        throw Failure("Auto Sync missed a secondary-only Tone adjustment")
    }
    // An explicit empty group would itself add an undo step.
    undo.groupsByEvent = true
    lib.resetBasic(.tone)
    guard undo.groupingLevel == 0 else { throw Failure("Neutral reset registered a change") }
    undo.undo()
    guard lib.photos.map(\.edits) == prior else { throw Failure("No-op reset added an undo step") }
    undo.redo()
    guard lib.photos.map(\.edits) == after else { throw Failure("Group reset redo") }
    // Both photos now have different Presence adjustments.
    undo.groupsByEvent = false
    reset(.presence)
    expected.basic?.clarity = 0
    guard lib.active?.edits.vibrance == nil, lib.active?.edits.basic == nil, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == expected else {
        throw Failure("Presence reset must preserve hidden Monochrome controls on each recipient")
    }
    undo.undo()
    guard lib.photos.map(\.edits) == after else { throw Failure("One undo must restore both photos") }
    lib.send(.grid)
    lib.send(.loupe)
    undo.beginUndoGrouping()
    lib.commit(first, Edits(), reset: true)
    undo.endUndoGrouping()
    guard !lib.autoSync, try project.savedPhotos().map(\.edits) == [Edits(), after[1]] else {
        throw Failure("Reset outside Develop changed a second photo")
    }
    let resetPhotos = lib.photos.map(\.edits)
    var writer: OpaquePointer?
    defer { sqlite3_close(writer) }
    guard sqlite3_open(root.appending(path: "Basic/Shoot.flowstate").path, &writer) == SQLITE_OK else {
        throw Failure("Cannot open test writer")
    }
    // Refuse the head, queue a second change and Undo before acknowledgement.
    guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK,
          let saved = lib.active, saved.rating != 5 else { throw Failure("Cannot stage a failed save") }
    undo.beginUndoGrouping()
    lib.mark { $0.rating = 5 }
    undo.endUndoGrouping()
    var draft = saved
    draft.edits.exposure = 2
    undo.beginUndoGrouping()
    lib.commit(saved, draft.edits)
    undo.endUndoGrouping()
    undo.undo()
    try waitFor("A refused save went unnoticed") { lib.saveFailure != nil }
    lib.cancelPresentation()
    guard lib.error?.contains(saved.name) == true, lib.active?.rating == 5,
          lib.photos.map(\.edits) == resetPhotos, try project.load().first?.rating == saved.rating,
          sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Lost a refused edit or its Undo") }
    lib.retrySave()
    guard try project.savedPhotos() == lib.photos else { throw Failure("Retry changed the visible edits") }
    undo.redo()
    guard lib.active?.edits.exposure == 2, try project.savedPhotos() == lib.photos else { throw Failure("Retry lost Redo") }
    for redo in [false, true] {
        guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock test catalogue") }
        for _ in 1...2 { if redo { undo.redo() } else { undo.undo() } }
        try waitFor("No refusal during Undo") { lib.saveFailure != nil }
        guard sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot unlock test catalogue") }
        lib.retrySave()
        guard lib.active?.rating == (redo ? 5 : saved.rating), try project.savedPhotos() == lib.photos else {
            throw Failure("Repeated Undo or Redo lost a step")
        }
    }
}

@MainActor private func checkMixers(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Mixers"))
    let first = try workspacePhoto(root.appending(path: "colour.jpg"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "mono.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.profile = .mono
    try project.save([first, second])
    let lib = try Library(project: project)
    lib.select(first)
    lib.send(.develop)
    let colour = Inspector(lib: lib, photo: first).colourEdits
    let scale = SliderScale(-100...100, digits: 0)
    let hsl = AdjustmentTarget(name: "Colour Mixer/Colour Mixer Luminance/Blue",
                               value: colour.mixer.channel("Blue").luminance, scale: scale)
    let gray = AdjustmentTarget(name: "B&W Mix/Blue", value: colour.grayBand("Blue"), scale: scale)
    func step(_ target: AdjustmentTarget, _ direction: Int) {
        target.available(in: lib)?.step(direction, coarse: false, fine: false, in: lib)
    }
    step(hsl, 1)
    lib.monochrome()
    guard hsl.available(in: lib) == nil else { throw Failure("Hidden HSL target in Monochrome") }
    gray.value.wrappedValue = 12
    lib.monochrome()
    guard lib.active?.edits.basic?.profile == .mono, lib.draft?.edits.colour?.grayMixer == ["Blue": 12] else {
        throw Failure("Switching profiles interrupted a B&W Mix drag")
    }
    lib.draft = nil
    step(gray, -1)
    lib.monochrome()
    guard gray.available(in: lib) == nil, hsl.available(in: lib) != nil,
          lib.active?.edits.colour?.mixer["Blue"]?.luminance == 5,
          lib.active?.edits.colour?.grayMixer == ["Blue": -5] else {
        throw Failure("Switching profiles lost a mixer or enabled a hidden target")
    }
    let saved = lib.photos[0].edits
    lib.select(second)
    step(gray, 1)
    guard lib.active?.edits.colour?.grayMixer == ["Blue": 5] else { throw Failure("Stale B&W Mix binding") }
    step(gray, -1)
    guard try project.savedPhotos().map(\.edits) == [saved, second.edits] else {
        throw Failure("B&W Mix reset left a neutral record or changed another photo")
    }
}

@MainActor private func checkFilmTiles(_ root: URL) throws {
    let file = root.appending(path: "Film.jpg")
    let jpeg = try plainPicture(600, 400, colour: NSColor(red: 0.25, green: 0.35, blue: 0.5, alpha: 1), middle: .orange)
    try jpeg.write(to: file)
    let project = try Project.fixture(at: root.appending(path: "Film project"))
    try project.save([workspacePhoto(file, bytes: jpeg, width: 600, height: 400)])
    let stage = try Stage(Library(project: project))
    defer { stage.close() }
    let lib = stage.lib
    // Stage has no application Edit menu. Route Command-Z to the same
    // manager that records the profile change.
    let history = UndoManager()
    lib.undo = history
    let menu = NSMenu()
    let undo = menu.addItem(withTitle: "Undo", action: #selector(UndoManager.undo), keyEquivalent: "z")
    undo.target = history
    try stage.key(2, "d")
    try waitFor("No profile tiles") { stage.spoken.frame("Soft").width > 0 }
    try stage.click("Soft")
    try waitFor("Soft did not start with its own settings") { lib.active?.edits.profile == .film(Film(.n1)) }
    try waitFor("No Strength slider on Soft") { stage.spoken.frame("Strength").width > 0 }
    let track = stage.window.convertFromScreen(stage.spoken.frame("Strength"))
    let middle = CGPoint(x: track.midX, y: track.midY)
    try stage.window.click(middle)
    try waitFor("Strength did not move") { (lib.active?.edits.profile.film?.strength ?? 100) < 100 }
    try stage.window.click(middle, count: 2)
    try waitFor("Double-click did not restore full Strength") { lib.active?.edits.profile == .film(Film(.n1)) }
    try stage.key(9, "v")
    try waitFor("V did not switch to Monochrome") { lib.active?.edits.profile.isMonochrome == true }
    try stage.key(9, "v")
    try waitFor("V did not bring Soft back") { lib.active?.edits.profile == .film(Film(.n1)) }
    try stage.click("Frost")
    try waitFor("Frost was not selected") { lib.active?.edits.profile == .film(Film(.b4)) }
    try waitFor("Frost made no Undo step") { history.canUndo && history.groupingLevel == 0 }
    guard try menu.performKeyEquivalent(with: stage.keyEvent(6, "z", .command)) else { throw Failure("Undo missed Command-Z") }
    try waitFor("One Undo did not restore Soft") { lib.active?.edits.profile == .film(Film(.n1)) }
    try stage.click("Hide the profiles")
    try waitFor("The film tiles did not fold") { stage.spoken.frame("Show the profiles").width > 0 }
    try stage.click("Show the profiles")
    try waitFor("The film tiles did not reopen") { stage.spoken.frame("Soft").width > 0 }
    try stage.click("Colour")
    try waitFor("Colour did not remove the film") { lib.active?.edits.profile == .colour }
}

/// All film tiles start from one small picture, no larger than a tile.
@MainActor private func checkTileWork(_ root: URL) throws {
    let folder = root.appending(path: "Work of the tiles")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "Large.jpg"), jpeg = try plainPicture(3000, 2000, colour: .orange)
    try jpeg.write(to: file)
    let photo = try workspacePhoto(file, bytes: jpeg, width: 3000, height: 2000), engine = Imaging(previews: folder)
    FilmCache.showing(true)
    defer { FilmCache.showing(false) }
    func processor() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
    /// Milliseconds for the photo with every film, after a first round that prepares the photo and the films.
    func work(edge: Int) throws -> Double {
        var found: Result<Double, Error>?
        Task {
            do {
                var start = 0.0
                for exposure in [0.1, 0.2] {
                    start = processor()
                    for profile in Profile.allCases {
                        var candidate = photo
                        (candidate.edits.profile, candidate.edits.exposure) = (profile, exposure)
                        // The panel leaves Film Grain out as well.
                        if var film = profile.film { film.grain = 0; candidate.edits.profile = .film(film) }
                        _ = try await engine.preview(candidate, edge: edge)
                    }
                }
                found = .success(processor() - start)
            } catch { found = .failure(error) }
        }
        try waitFor("The photo with every film is not done") { found != nil }
        return try found?.get() ?? 0
    }
    let once = try work(edge: 512) / Double(Profile.allCases.count), tiles = try work(edge: 256)
    guard 2 * tiles < once else { throw Failure("The tiles take \(Int(tiles)) ms of processor time, the photo once \(Int(once)) ms") }
    print("  \(Int(tiles)) ms of processor time for the tiles, \(Int(once)) ms for the photo once")
}

/// A tile starts from a picture that just fills it. With each slider at both ends it has to look as from 512 pixels.
/// The two closest films are 1.6 of 255 apart.
@MainActor private func checkTileColours(_ root: URL) throws {
    let folder = root.appending(path: "Colours of the tiles")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let sample = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg") else { throw Failure("No sample photo") }
    let file = folder.appending(path: "Ridge.jpg"), engine = Imaging(previews: folder)
    try FileManager.default.copyItem(at: sample, to: file)
    func colour(_ image: CGImage) throws -> [Double] {
        let width = 65, height = 43
        var pixels = [UInt8](repeating: 0, count: width * height * 4), sums = [0.0, 0.0, 0.0]
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("No canvas") }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        for i in 0..<width * height { for c in 0..<3 { sums[c] += Double(pixels[4 * i + c]) } }
        return sums.map { $0 / Double(width * height) }
    }
    var found: Result<[(name: String, far: Double)], Error>?
    Task {
        do {
            let photo = try await engine.ingest(file)
            guard let picture = try await engine.picturePreview(photo) else { throw Failure("No picture") }
            let large = try await engine.reducedPicture(picture, edge: 512)
            var edited = [(String, Edits)]()
            guard let neutral = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Edits.neutralGroups)) as? [String: Any] else { throw Failure("No edits") }
            func set(_ value: Double, _ path: ArraySlice<Substring>, in record: [String: Any]) -> [String: Any] {
                var record = record
                guard let key = path.first.map(String.init) else { return record }
                record[key] = path.count == 1 ? value : set(value, path.dropFirst(), in: record[key] as? [String: Any] ?? [:])
                return record
            }
            // Those with a star in their path change one colour or one point of a curve, and each pixel alone.
            for control in EditControl.allCases where !control.slider.path.contains("*") {
                let slider = control.slider
                for number in [slider.range.lowerBound, slider.range.upperBound] where number != slider.start {
                    let record = set(control.stored(number), slider.path.split(separator: ".")[...], in: neutral)
                    guard let edits = try? JSONDecoder().decode(Edits.self, from: JSONSerialization.data(withJSONObject: record)), edits != Edits.neutralGroups else { continue }
                    edited.append(("\(slider.group) \(slider.name) \(Int(number))", edits))
                }
            }
            var masked = photo.edits
            masked.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"dehaze":100},"components":[{"id":"top","shape":{"linear":{"start":[0.5,0.1],"end":[0.5,0.8]}}}]}]}"#)
            edited.append(("a mask with Dehaze", masked))
            var glowing = photo.edits
            var glows = sg_glow_list()
            for style in 1...4 { _ = sg_glow_edit(&glows, 0, UInt32(SG_GLOW_ADD), UInt32(style)) }
            glowing.glow = GlowList(glows)
            edited.append(("every Glow", glowing))
            var apart = [(name: String, far: Double)]()
            for (name, edits) in edited {
                var candidate = photo
                candidate.edits = edits
                candidate.edits.finishing?.grain = 0 // As in the panel
                let tile = try await colour(engine.preview(candidate, edge: 256))
                let before = try colour(engine.develop(large, edits: candidate.edits, edge: 256, nativeEdge: max(photo.width, photo.height)))
                apart.append((name, zip(tile, before).map { abs($0 - $1) }.max() ?? 0))
            }
            found = .success(apart)
        } catch { found = .failure(error) }
    }
    try waitFor("The tiles with every slider are not done") { found != nil }
    let apart = try found?.get().sorted { $0.far > $1.far } ?? []
    guard apart.count > 40, ["Basic Dehaze", "Basic Clarity", "Basic Texture", "Sharpening Amount"].allSatisfy({ name in apart.contains { $0.name.hasPrefix(name) } }) else { throw Failure("Not all sliders: \(apart.map(\.name))") }
    print("  \(apart.count) tiles, the furthest: " + apart.prefix(6).map { "\($0.name) \(($0.far * 100).rounded() / 100)" }.joined(separator: ", "))
    let wrong = apart.filter { $0.far > 1.6 }
    guard wrong.isEmpty else { throw Failure("A small picture changes the colour of a tile: " + wrong.map { "\($0.name) by \(($0.far * 10).rounded() / 10)" }.joined(separator: ", ")) }
}

// Fourteen pictures are more work than the photo itself. They wait for it and for whoever is editing.
@MainActor private func checkTilesAtRest(_ root: URL) throws {
    let folder = root.appending(path: "Tiles at rest")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let project = try Project.fixture(at: folder.appending(path: "Project"))
    // Two colours in turn, so that a tile of the photo before gives itself away.
    try project.save((0..<13).map { i in
        let file = folder.appending(path: "Tile-\(i).jpg")
        let jpeg = try plainPicture(600, 400, colour: i % 2 == 0 ? .orange : .cyan)
        try jpeg.write(to: file)
        return try workspacePhoto(file, bytes: jpeg, width: 600, height: 400)
    })
    let stage = try Stage(Library(project: project)), lib = stage.lib, host = stage.spoken.host
    defer { stage.close() }
    let undo = UndoManager()
    lib.undo = undo
    let names = Profile.allCases.map(\.title)
    let well = try Drawing(Color.well.frame(width: 2, height: 2)).pixels[0...2].map(Int.init)
    func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
    /// A spot in each tile, found again only when the panel has moved. Accessibility takes a second for it on macOS 26
    /// in CI, and the app cannot go on meanwhile. Once a turn, that left no time for the new tiles.
    var panel: NSScrollView?, found = (place: [CGRect](), spots: [CGRect]())
    func spots() throws -> [CGRect] {
        func place() -> [CGRect] { panel.map { [host.bounds, $0.convert($0.bounds, to: host), $0.contentView.bounds, $0.documentView?.frame ?? .zero] } ?? [] }
        if let panel, panel.window != nil, place() == found.place { return found.spots }
        let spots = try names.map { name in
            let tile = host.convert(stage.window.convertFromScreen(stage.spoken.frame(name)), from: nil)
            guard !tile.isEmpty else { throw Failure("No tile for \(name)") }
            return CGRect(x: tile.midX, y: host.isFlipped ? tile.minY + 15 : tile.maxY - 17, width: 2, height: 2)
        }
        panel = scrolls(host).first { $0.convert($0.bounds, to: host).contains(spots[0]) }
        found = (place(), spots)
        return spots
    }
    /// Red, green and blue in the middle of each tile, nil while it is empty.
    func tiles() throws -> [[Int]?] {
        host.layoutSubtreeIfNeeded()
        let spots = try spots(), area = spots.reduce(spots[0]) { $0.union($1) }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: area) else { throw Failure("No tile pixels") }
        host.cacheDisplay(in: area, to: bitmap)
        guard let image = bitmap.cgImage else { throw Failure("No tile picture") }
        let drawing = try Drawing(image), scale = CGFloat(drawing.width) / area.width
        return spots.map { spot in
            let x = Int((spot.midX - area.minX) * scale), y = Int((host.isFlipped ? spot.midY - area.minY : area.maxY - spot.midY) * scale)
            let pixel = (y * drawing.width + x) * 4, colour = drawing.pixels[pixel...pixel + 2].map(Int.init)
            return zip(colour, well).allSatisfy { abs($0 - $1) < 6 } ? nil : colour
        }
    }
    func wait(_ seconds: Double, _ each: () throws -> Void = {}) throws {
        let end = Date.now + seconds
        while Date.now < end { try nextTurn("The workspace stopped"); try each(); RunLoop.main.run(until: .now + 0.005) }
    }
    /// What comes when the check asks for a picture again. The panel does not say what became of its own request.
    func again(_ photo: Photo?) -> String {
        guard let photo else { return "was not asked for" }
        var answer: Result<CGImage, any Error>?
        Task { do { answer = try await .success(lib.viewer.preview(photo, edge: 256)) } catch { answer = .failure(error) } }
        try? waitFor("No picture") { answer != nil }
        return switch answer {
        case .success: "came when the check asked for it again"
        case .failure(let error): "failed when the check asked for it again: \(error.localizedDescription)"
        case nil: "did not come in 30 s when the check asked for it again, which can also be a slow Mac"
        }
    }
    // A window closed by an earlier check can still be drawing its own.
    var asks = [Photo]()
    var asked: Int { asks.count }
    FilmPanel.asking = { if $0.url.lastPathComponent.hasPrefix("Tile-") { asks.append($0) } }
    let rest = FilmPanel.rest
    defer { (FilmPanel.asking, FilmPanel.rest) = (nil, rest) }
    func settled(_ what: String) throws {
        try waitFor("\(what): \(asked) tile pictures asked for, \(try? tiles().filter { $0 == nil }.count) empty") {
            try asked >= names.count && tiles().allSatisfy { $0 != nil }
        }
        try wait(0.6)
        guard asked == names.count else { throw Failure("\(what): \(asked) tile pictures asked for, not \(names.count)") }
    }
    var wrong = [String](), empty = 0
    try stage.key(2, "d")
    try waitFor("No film tiles") { stage.spoken.frame("Soft").width > 0 }
    try settled("Opening Develop")

    // An edit, and at once a drag on the same slider. The rest after the edit ends
    // while the button is down, however long this Mac takes from one to the other.
    FilmPanel.rest = .seconds(1)
    let before = try tiles()
    let box = stage.window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
    let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
    var shown = before
    func look() throws {
        shown = try tiles()
        empty = max(empty, shown.filter { $0 == nil }.count)
    }
    try stage.window.click(CGPoint(x: from.x - 24, y: from.y))
    try waitFor("Exposure did not move") { lib.active?.edits.exposure != 0 }
    try look()
    try stage.window.send(.leftMouseDown, at: CGPoint(x: from.x - 24, y: from.y))
    guard lib.holdingDrag else { throw Failure("The press on Exposure is not known at once") }
    asks = []
    // Still at first. The photo is at rest then and only the button holds the tiles back.
    try wait(1.5, look)
    for step in 0..<30 {
        try stage.window.send(.leftMouseDragged, at: CGPoint(x: from.x - 24 - CGFloat(step % 15), y: from.y))
        try wait(0.04, look)
    }
    if asked != 0 { wrong.append("\(asked) tile pictures asked for while Exposure is held") }
    (asks, FilmPanel.rest) = ([], rest)
    try stage.window.send(.leftMouseUp, at: CGPoint(x: from.x - 30, y: from.y))
    // On macOS 26 in CI, with the controls dragged beside it, the new tiles took 0.8 to 1.7 s in 14 rounds.
    let limit = 10.0, released = Date.now
    func old() -> [Int] { names.indices.filter { shown[$0] == before[$0] } }
    var turns = 0
    while Date.now.timeIntervalSince(released) < limit, asked < names.count || !old().isEmpty { try nextTurn("No tiles"); try look(); turns += 1 }
    if old().isEmpty { print("  New film tiles \((Date.now.timeIntervalSince(released) * 10).rounded() / 10) s after an edit, in \(turns) turns") }
    try wait(0.6, look)
    if empty > 0 { wrong.append("\(empty) tiles empty after an edit") }
    // Each tile once, and all of them with the edit.
    let now = lib.active?.edits.exposure
    if asked != names.count || Set(asks.map(\.edits.profile)).count != names.count || asks.contains(where: { $0.edits.exposure != now }) {
        wrong.append("\(asked) tile pictures asked for after Exposure, not one for each tile")
    }
    if let tile = old().first {
        wrong.append("\(old().count) tiles do not follow an edit in \(Int(limit)) s, such as \(names[tile]). Its picture \(again(asks.first { $0.edits.profile.title == names[tile] }))")
    }

    // Nothing that leaves the fourteen pictures as they are.
    asks = []
    try stage.click("Soft")
    try waitFor("Soft was not chosen") { lib.active?.edits.profile == .film(Film(.n1)) }
    var film = Film(.n1)
    film.strength = 40
    lib.change { $0.edits.profile = .film(film) }
    try wait(0.6)
    if asked != 0 { wrong.append("\(asked) tile pictures asked for after a film and its Strength") }
    asks = []
    lib.change { $0.flag = .pick }
    try wait(0.6)
    if asked != 0 { wrong.append("\(asked) tile pictures asked for after a flag") }

    // An arrow key held through ten photos, each sooner than the rest after the one before.
    (asks, FilmPanel.rest) = ([], .seconds(60))
    let first = try tiles()[0]
    for step in 1...10 {
        try stage.key(124, "\u{f703}", [.numericPad, .function])
        try waitFor("No step to photo \(step + 1)") { lib.current == lib.photos[step].id }
        if step == 1 {
            try nextTurn("No new photo")
            if let now = try tiles()[0], now == first { wrong.append("the next photo starts with the tiles of the one before") }
        }
        try wait(0.05)
    }
    if asked != 0 { wrong.append("\(asked) tile pictures asked for during ten photo steps") }
    guard wrong.isEmpty else { throw Failure(wrong.joined(separator: ", ")) }
    (asks, FilmPanel.rest) = ([], rest)
    try stage.key(124, "\u{f703}", [.numericPad, .function])
    try settled("The photo after ten steps")

    // Scrolled away, nobody sees them.
    guard let panel else { throw Failure("The tiles are in no scroll view") }
    func scroll(to y: CGFloat) throws {
        panel.contentView.scroll(to: CGPoint(x: 0, y: y))
        panel.reflectScrolledClipView(panel.contentView)
        try wait(0.1)
    }
    try scroll(to: 400)
    asks = []
    try stage.key(123, "\u{f702}", [.numericPad, .function])
    try waitFor("No step back") { lib.current == lib.photos[10].id }
    try wait(1)
    guard asked == 0 else { throw Failure("\(asked) tile pictures asked for while the panels are scrolled away from them") }
    try scroll(to: 0)
    try settled("The tiles back in view")
    asks = []
    try stage.key(124, "\u{f703}", [.numericPad, .function])
    try settled("The photo after scrolling")

    // Opened while its drive is away, a photo gets its tiles once the original is back.
    let away = lib.photos[12].url, aside = away.appendingPathExtension("away")
    try FileManager.default.moveItem(at: away, to: aside)
    lib.monitor?.request()
    try waitFor("The missing original was not noticed") { lib.issue(for: lib.photos[12]) == .offline }
    asks = []
    try stage.key(124, "\u{f703}", [.numericPad, .function])
    try waitFor("No step to the offline photo") { lib.current == lib.photos[12].id && lib.originalOffline }
    try wait(1)
    guard asked == 0 else { throw Failure("\(asked) tile pictures asked for without the original") }
    try FileManager.default.moveItem(at: aside, to: away)
    lib.monitor?.request()
    try waitFor("The original is back unnoticed") { !lib.originalOffline }
    try settled("The original is back")
}

@MainActor private func checkProfiles(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Profiles"))
    let first = try workspacePhoto(root.appending(path: "a.arw"), bytes: Data([1]), camera: "ILCE-7M4")
    let second = try workspacePhoto(root.appending(path: "b.dng"), bytes: Data([2]), camera: "LEICA Q3")
    let jpeg = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]))
    try project.save([first, second, jpeg])
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    func profiles() -> [Profile] {
        [first, second, jpeg].compactMap { photo in lib.photos.first { $0.id == photo.id }?.edits.profile }
    }
    func grouped(_ action: () -> Void) {
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }
    lib.select(first)
    lib.send(.develop)
    guard lib.engineRequest != nil else { throw Failure("Missing RAW request") }
    grouped { lib.monochrome() }
    guard profiles() == [.mono, .colour, .colour] else { throw Failure("B&W shortcut") }
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.profile])
    lib.selected = Set(lib.photos.map(\.id))
    grouped { lib.syncImmediately() }
    guard profiles() == [.mono, .mono, .mono], try project.savedPhotos().allSatisfy({ $0.edits.profile == .mono })
        else { throw Failure("Sync Monochrome") }
    undo.undo()
    guard profiles() == [.mono, .colour, .colour] else { throw Failure("Undo Monochrome") }
    undo.redo()
    guard profiles() == [.mono, .mono, .mono] else { throw Failure("Redo Monochrome") }
    undo.undo()
    lib.select(second)
    grouped { lib.paste() }
    guard profiles() == [.mono, .mono, .colour], try project.savedPhotos().map(\.edits) == lib.photos.map(\.edits) else {
        throw Failure("Paste Monochrome")
    }

    // A selected slider remains the keyboard target when the photo changes.
    func tint(_ photo: Photo) -> AdjustmentTarget {
        AdjustmentTarget(name: "Basic/Tint", value: Inspector(lib: lib, photo: photo).balance(\.tint),
                         scale: SliderScale(-150...150, digits: 0))
    }
    let fromRaw = tint(second)
    lib.select(jpeg)
    grouped { fromRaw.step(1, coarse: false, fine: true, in: lib) }
    guard let finished = lib.active, finished.edits.tint == 1, finished.edits.white == nil else {
        throw Failure("Tint shortcut from RAW to JPEG")
    }
    let fromJPEG = tint(finished)
    lib.select(first)
    guard let raw = lib.active else { throw Failure("Missing RAW selection") }
    grouped { lib.setBalance(raw, white: WhiteBalance(4500, 10)) }
    grouped { fromJPEG.step(1, coarse: false, fine: true, in: lib) }
    guard lib.active?.edits.white == WhiteBalance(4500, 11), lib.active?.edits.tint == nil else {
        throw Failure("Tint shortcut from JPEG to RAW")
    }
    let temp = AdjustmentTarget(name: "Basic/Temp", value: Inspector(lib: lib, photo: jpeg).balance(\.temperature),
                                scale: SliderScale(jpeg.temperatureRange, digits: 0))
    grouped { lib.setBalance(raw, white: WhiteBalance(15000, 0)) }
    grouped { temp.step(1, coarse: false, fine: false, in: lib) }
    guard (lib.active?.edits.white?.temperature ?? 0) > 15000 else { throw Failure("Temp shortcut from JPEG to RAW") }
}

@MainActor private func checkAutoTarget(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Meter"))
    let image = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2))
        .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
    let file = root.appending(path: "meter.jpg")
    try CIContext().writeJPEGRepresentation(of: image, to: file, colorSpace: CGColorSpaceCreateDeviceRGB())
    let first = try workspacePhoto(file, bytes: Data(contentsOf: file), width: 64, height: 64)
    var copy = first
    copy.virtualCopy = "Proof"
    try project.save([first, copy])
    let lib = try Library(project: project)
    lib.select(first)
    lib.send(.develop)
    lib.autoSync = true
    func meter(_ whileWaiting: () -> Void) throws {
        lib.autoAdjust(first, whiteBalance: false)
        whileWaiting()
        try waitFor("Auto did not finish") { lib.job == nil }
        if let error = lib.error { throw Failure(error) }
    }
    try meter { lib.selected.insert(copy.id) }
    guard try project.savedPhotos().allSatisfy({ $0.edits == first.edits }) else {
        throw Failure("Auto applied to a later selection")
    }
    try meter { lib.draft = first; lib.draft?.edits.exposure = -1 }
    guard lib.draft?.edits.exposure == -1, lib.active?.edits == first.edits else {
        throw Failure("Auto discarded a later slider change")
    }
    lib.draft = nil
    try meter {}
    guard try project.savedPhotos().allSatisfy({ $0.edits.exposure > 0 }) else {
        throw Failure("Auto missed the unchanged selection")
    }
}

@MainActor private func checkSettings(_ root: URL) throws {
    let projectFile = root.appending(path: "Settings.flowstate")
    let suite = root.appending(path: "Subsets").path
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Temporary subset preferences") }
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["Legacy": ["whiteBalance", "unknownField"], "Malformed": 42], forKey: SettingsSubsets.key)
    var other = SettingsSubsets(defaults: defaults)
    var subsets = SettingsSubsets(defaults: defaults)
    subsets.save([.exposure], as: "  Light ")
    subsets.save([.crop], as: "LIGHT")
    subsets.save([.grain], as: "  ")
    subsets.save([], as: "Empty")
    subsets.rename("Legacy", to: "Light")
    subsets.rename("Absent", to: "Missing")
    guard subsets.names == ["Legacy", "Light"], subsets.groups(named: "Light") == [.exposure],
          subsets.groups(named: "Absent").isEmpty else { throw Failure("Invalid subset name or overwrite") }
    other.save([.grain], as: "Texture")
    subsets.rename("Legacy", to: "Colour")
    guard subsets.groups(named: "Texture") == [.grain] else { throw Failure("Rename lost a concurrent save") }
    other.delete("Texture")
    let stored = defaults.dictionary(forKey: SettingsSubsets.key)
    guard stored?["Light"] as? [String] == ["exposure"],
          stored?["Colour"] as? [String] == ["whiteBalance", "unknownField"],
          stored?["Malformed"] as? Int == 42, stored?.count == 3 else {
        throw Failure("Subset changes lost fields or overwrote another picker")
    }
    var source = try workspacePhoto(root.appending(path: "a.jpg"), bytes: Data([1]), camera: "A")
    source.edits.exposure = 1
    source.edits.tint = 12
    source.edits.crop = .square
    var target = try workspacePhoto(root.appending(path: "b.jpg"), bytes: Data([2]), camera: "B")
    target.edits.crop = .portrait
    target.rating = 3
    var sibling = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]), camera: "A")
    sibling.edits.warmth = 250
    try Project.open(projectFile, cache: root, create: true).save([source, target, sibling])
    let project = try Project.open(projectFile, cache: root)
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    func checkBatch(_ action: () -> Void, expected: [Edits]) throws {
        let prior = lib.photos.map(\.edits), selection = lib.selected, current = lib.current
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
        undo.groupsByEvent = true
        action()
        guard undo.groupingLevel == 0, lib.photos.map(\.edits) == expected,
              lib.selected == selection, lib.current == current else { throw Failure("Batch targeting or no-op") }
        undo.undo()
        guard lib.photos.map(\.edits) == prior, try project.savedPhotos().map(\.edits) == prior else {
            throw Failure("Batch Undo")
        }
        undo.redo()
        guard lib.photos.map(\.edits) == expected, try project.savedPhotos().map(\.edits) == expected,
              lib.photos.map(\.rating) == [0, 3, 0] else { throw Failure("Batch Redo") }
    }

    lib.select(source)
    lib.send(.develop)
    lib.beginSettings(.copySettings)
    subsets = SettingsSubsets(defaults: defaults)
    lib.confirmSettings(subsets.groups(named: "Light"))
    subsets.delete("Light")
    let reopened = SettingsSubsets(defaults: defaults)
    guard reopened.names == ["Colour"], reopened.groups(named: "Colour") == [.whiteBalance] else {
        throw Failure("Subset recall or deletion")
    }
    lib.selected = [target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    guard lib.sheet == nil else { throw Failure("Unselected source offered for Sync") }
    lib.selected = [source.id, target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    lib.subsetAction = .name(original: "Colour")
    lib.cancelPresentation()
    guard lib.sheet == .syncSettings, lib.subsetAction == nil else { throw Failure("Cancel subset rename") }
    lib.cancelPresentation()
    lib.confirmSettings(reopened.groups(named: "Colour"))
    guard lib.previousPhoto == nil, lib.copied?.groups == [.exposure], !undo.canUndo else { throw Failure("Cancel Sync") }
    lib.beginSettings(.syncSettings)
    lib.selected.remove(sibling.id)
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.sheet == nil, !undo.canUndo else { throw Failure("Sync redirected to new targets") }
    lib.cancelPresentation()
    lib.selected.insert(sibling.id)
    var b = target.edits, c = sibling.edits
    b.tint = 12
    c.tint = 12
    c.warmth = 0
    try checkBatch({
        lib.beginSettings(.syncSettings)
        lib.confirmSettings(reopened.groups(named: "Colour"))
    }, expected: [source.edits, b, c])
    undo.undo()
    // Immediate Sync uses this photo's changes even after a narrower Sync.
    lib.current = sibling.id
    lib.beginSettings(.syncSettings)
    lib.cancelPresentation()
    var fromSibling = source.edits, second = target.edits
    fromSibling.warmth = 250
    fromSibling.tint = nil
    second.warmth = 250
    try checkBatch(lib.syncImmediately, expected: [fromSibling, second, sibling.edits])
    guard lib.sheet == nil, lib.copied?.groups == [.exposure] else { throw Failure("Immediate Sync clipboard") }
    undo.undo()
    lib.select(source)
    lib.selected = [source.id, target.id, sibling.id]
    var synced = [source.edits, b, c]
    synced[1].exposure = 1
    synced[2].exposure = 1
    try checkBatch(lib.syncImmediately, expected: synced)
    undo.undo()
    try checkBatch({
        lib.beginSettings(.syncSettings)
        lib.confirmSettings([.whiteBalance])
    }, expected: [source.edits, b, c])
    lib.select(target)
    lib.selected.insert(sibling.id)
    b.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = true
    c.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = false
    lib.send(.grid)
    let gridEdits = lib.photos.map(\.edits)
    lib.syncImmediately()
    guard lib.photos.map(\.edits) == gridEdits else { throw Failure("Immediate Sync outside Develop") }
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    lib.select(sibling)
    lib.select(source)
    lib.send(.develop)
    lib.select(source)
    guard lib.previousPhoto?.id == target.id else { throw Failure("Previous counted Grid or repeated views") }
    try checkBatch(lib.applyPrevious, expected: [b, b, c])
    lib.selected.insert(target.id)
    lib.beginSettings(.copySettings)
    lib.current = target.id
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.copied?.groups == [.exposure] else { throw Failure("Copy changed source") }
    lib.cancelPresentation()
    lib.select(source)
    lib.beginSettings(.copySettings)
    undo.undo()
    lib.confirmSettings([.crop])
    guard lib.error == nil, lib.copied?.groups == [.crop], lib.copied?.source.edits == lib.active?.edits else { throw Failure("Copy took other edits than the photo shows") }
}

@MainActor private func checkRelink(_ project: Project, root: URL) throws {
    let missing = root.appending(path: "missing.dng")
    let moved = root.appending(path: "renamed.dng").resolvingSymlinksInPath()
    let final = root.appending(path: "final.dng").resolvingSymlinksInPath()
    let data = Data("synthetic original".utf8)
    try data.write(to: moved)
    let master = try workspacePhoto(missing, bytes: data)
    let capture = master.capture
    var copy = master
    copy.virtualCopy = "proof"
    var duplicate = try workspacePhoto(root.appending(path: "second/missing.dng"), bytes: data)
    duplicate.rating = 2
    let other = try workspacePhoto(root.appending(path: "other.dng"), bytes: Data("other".utf8))
    try project.save([master, copy, duplicate, other])
    let watched = duplicate.url.deletingLastPathComponent()
    try project.saveTrackedFolders([watched])
    let library = try Library(project: project)
    let undo = UndoManager()
    library.undo = undo
    let initialSelection = library.selected
    library.newPhotos = [moved]
    library.reviewNewPhotos()
    let grid = ImportSelection()
    grid.review(library.reviewAdditions, folderCount: 1)
    guard library.sheet == .ingest, grid.selectedFiles == [moved] else { throw Failure("Review new photos") }
    library.cancelPresentation()
    library.locateFolder(watched)
    guard library.sheet == .findOriginals, library.locatingFolder == watched, !library.reviewingMoves else {
        throw Failure("Locate Folder opened the wrong review")
    }
    library.cancelPresentation()
    guard library.locatingFolder == nil, try project.afterSaves().trackedFolders() == [watched] else {
        throw Failure("Cancelling Locate Folder changed the watch")
    }
    library.possibleMoves = [master]
    library.reviewMoves()
    guard library.sheet == .findOriginals, library.reviewingMoves, library.reviewAdditions.isEmpty else {
        throw Failure("Review possible moves")
    }
    library.cancelPresentation()
    guard !library.reviewingMoves, library.selected == initialSelection, !undo.canUndo else {
        throw Failure("Cancelled folder review changed the workspace")
    }
    library.showOriginalIssues([missing: .offline, other.url: .changed])
    library.scope = .unavailable
    guard library.unavailableCount.files == 3, library.visible.map(\.id) == [master.id, copy.id, other.id],
          library.issue(for: copy) == .offline, library.issue(for: duplicate) == nil, !undo.canUndo else {
        throw Failure("Unavailable filter lost family identity")
    }
    let before = [copy, other].map(library.revision)
    library.showOriginalIssues([missing: .offline])
    guard library.revision(for: copy) == before[0], library.revision(for: other) != before[1] else {
        throw Failure("Only a returning original should redraw its previews")
    }
    library.scope = .album("Set")
    library.select(copy, modifiers: .command)
    undo.groupsByEvent = false
    func edit(_ ids: Set<Photo.ID>, _ action: @escaping (inout Photo) -> Void) {
        undo.beginUndoGrouping()
        library.change(ids, action)
        undo.endUndoGrouping()
    }
    edit([other.id]) { $0.rating = 5 }
    edit([master.id, copy.id, duplicate.id]) { $0.albums.insert("Batch") }
    edit([master.id]) { TimeCorrection.shift(seconds: 60).apply(to: &$0) }
    edit([copy.id]) { $0.edits.exposure = 1 }
    library.scope = .unavailable
    let family = try project.relinkForCheck(copy, to: moved)
    library.applyRelinks([missing: family])
    guard library.unavailableCount.files == 0, library.scope == .all, undo.canUndo, library.selected == Set(family.map(\.id)),
          library.selection.count == 2, library.selection.allSatisfy({ $0.url == moved }),
          let active = library.active, active.virtualCopy == "proof", active.edits.exposure == 1,
          library.history(active.id) == [Edits()], library.history(copy.id) == nil else {
        throw Failure("Stale workspace after relink")
    }

    // A different row with identical bytes now occupies the master's first path.
    try data.write(to: missing)
    library.applyRelinks([duplicate.url: try project.relinkForCheck(duplicate, to: missing)])
    library.ordering = .rating
    undo.undo()
    guard undo.canRedo, library.active?.edits.exposure == 0 else { throw Failure("Undo after first move") }
    try FileManager.default.moveItem(at: moved, to: final)
    let wrong = root.appending(path: "wrong.dng")
    try Data("mismatched bytes".utf8).write(to: wrong)
    guard (try? project.relinkForCheck(active, to: wrong)) == nil, undo.canUndo, undo.canRedo else {
        throw Failure("Failed move changed the catalogue or history")
    }
    library.applyRelinks([moved: try project.relinkForCheck(active, to: final)])

    // Check both memory and SQLite after each operation. A stale snapshot can
    // otherwise appear to work until the next launch or recreate a missing row.
    func check(_ step: Int) throws {
        let batch = step >= 2
        for rows in [library.photos, try project.savedPhotos()] {
            guard library.error == nil, rows.map(\.url) == [final, final, missing, other.url],
                  rows.map(\.virtualCopy) == [nil, "proof", nil, nil],
                  rows.map(\.rating) == [0, 0, 2, step >= 1 ? 5 : 0],
                  rows.map({ $0.albums.contains("Batch") }) == [batch, batch, batch, false],
                  rows.map(\.displayCapture) == [step >= 3 ? "2026:04:20 05:13:09" : capture, capture, capture, capture],
                  rows.map(\.edits.exposure) == [0, step >= 4 ? 1 : 0, 0, 0],
                  library.current == rows[1].id, library.selected == [rows[0].id, rows[1].id]
            else { throw Failure("Relinked undo state at step \(step)") }
        }
    }
    try check(3)
    guard undo.canRedo else { throw Failure("Second move discarded pending redo") }
    undo.redo()
    try check(4)
    for step in (0..<4).reversed() { undo.undo(); try check(step) }
    guard !undo.canUndo else { throw Failure("Relink registered a path undo") }
    for step in 1...4 { undo.redo(); try check(step) }
    undo.undo()
    guard undo.canUndo, undo.canRedo else { throw Failure("Expected both histories before project switch") }

    // The batch transaction is exercised in FolderRecoveryChecks. Apply two
    // committed families together here with a virtual copy active and Redo pending.
    library.select(other, modifiers: .command)
    guard let proof = library.photos.first(where: { $0.virtualCopy == "proof" }) else {
        throw Failure("Missing proof before batch update")
    }
    library.current = proof.id
    let archive = root.appending(path: "archive.dng").resolvingSymlinksInPath()
    let extra = root.appending(path: "extra.dng").resolvingSymlinksInPath()
    try FileManager.default.moveItem(at: final, to: archive)
    try Data("other".utf8).write(to: extra)
    let history = library.history(proof.id)
    library.applyRelinks([final: try project.relinkForCheck(proof, to: archive),
                          other.url: try project.relinkForCheck(other, to: extra)])
    guard let activeCopy = library.active, activeCopy.url == archive, activeCopy.virtualCopy == "proof",
          library.selected == [PathKey(archive.path), activeCopy.id, PathKey(extra.path)],
          history != nil, library.history(activeCopy.id) == history, library.history(proof.id) == nil else {
        throw Failure("Batch recovery lost selection or Develop history")
    }
    undo.redo()
    guard library.active?.edits.exposure == 1,
          try project.savedPhotos().map(\.url) == [archive, archive, missing, extra] else {
        throw Failure("Batch Redo restored stale paths")
    }
    undo.undo()

    let home = root.appending(path: "isolated")
    let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) }
        else { unsetenv("FLOWSTATE_HOME") }
    }
    let projects = Projects(library: library)
    library.scope = .folder(archive.deletingLastPathComponent().path)
    library.includeSubfolders = false
    if hasSession { library.heldPanel = "Basic" }
    projects.open(try Project.fixture(at: home).file)
    guard projects.opening && projects.busy else { throw Failure("The project opened synchronously") }
    try waitFor("Project did not finish opening") { !projects.opening }
    guard projects.library !== library else { throw Failure("Project did not open") }
    guard library.heldPanel == nil else { throw Failure("Held eye escaped the project") }
    guard let next = projects.library, next.photos.isEmpty, !undo.canUndo, !undo.canRedo else {
        throw Failure("Relink history escaped the project")
    }
    guard next.scope == .all, next.includeSubfolders, next.folderRows.isEmpty, next.selected.isEmpty else {
        throw Failure("Folder browser state escaped the project")
    }
}

@MainActor private final class DragState {
    var curves = CurveEdits(), wheel = ColourControl(), exposure = 0.0, finished = 0, returned = 0
}

/// Real mouse events on the curve, its handles and a colour wheel.
@MainActor private func checkPhotoDrags(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "PhotoDrags"))
    let photo = try workspacePhoto(root.appending(path: "drag.jpg"), bytes: Data([1]))
    try project.save([photo])
    let lib = try Library(project: project)
    let state = DragState()
    let width = 284.0
    let curve = CurvePanel(value: Binding(get: { state.curves }, set: { state.curves = $0 }), lib: lib, photo: photo)
    let grade = GradeWheel(label: "Midtones", size: 120, showRail: false, control: Binding(get: { state.wheel }, set: { state.wheel = $0 }))

    typealias Mouse = (NSEvent.EventType, Double, Double, Int) throws -> Void
    func stage(_ view: some View, _ spot: @escaping (CGSize) -> CGPoint, _ body: (Mouse) throws -> Void) throws {
        state.finished = 0; state.returned = 0
        let panel = view.frame(width: width).environment(lib)
            .environment(\.finishEdit) { state.finished += 1 }.environment(\.focusPhoto) { state.returned += 1 }
        let size = NSHostingView(rootView: panel).fittingSize
        // As in the app. On macOS 26 the curve gets no mouse events outside a scroll view.
        let host = NSHostingView(rootView: ScrollView { panel }.scrollIndicators(.never))
        let window = PointerWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: .borderless,
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func mouse(_ type: NSEvent.EventType, _ dx: Double, _ dy: Double, _ count: Int) throws {
            let start = spot(size)
            try window.send(type, at: host.convert(CGPoint(x: start.x + dx, y: start.y + dy), to: nil), count: count)
            host.layoutSubtreeIfNeeded()
        }
        try body(mouse)
    }

    func check(_ name: String, _ view: some View, _ spot: @escaping (CGSize) -> CGPoint, _ value: () -> [Double]) throws { try stage(view, spot) { mouse in
        let untouched = value()
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseDragged, 14, -14, 1)
        guard lib.keyboard.drag != nil else { throw Failure("\(name) drag does not hold the keyboard") }
        guard value() != untouched else { throw Failure("\(name) drag changes nothing") }
        try mouse(.leftMouseUp, 14, -14, 1)
        guard lib.keyboard.drag == nil, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag keeps the keyboard") }
        // What a change of photo does while the button is still down.
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseDragged, 8, -8, 1)
        lib.keyboard.drag = nil
        let left = value()
        try mouse(.leftMouseDragged, 20, -20, 1)
        try mouse(.leftMouseUp, 20, -20, 1)
        guard value() == left, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag went on after the photo changed") }
        // Esc while the button is down.
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseDragged, 8, -8, 1)
        lib.cancelSlider(holdingKeys: true)
        let cancelled = value()
        try mouse(.leftMouseDragged, 20, -20, 1)
        guard lib.keyboard.drag != nil else { throw Failure("\(name) gives the keys back before the button comes up") }
        try mouse(.leftMouseUp, 20, -20, 1)
        guard value() == cancelled, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag went on after Esc") }
        // And the next press works again.
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseUp, 0, 0, 1)
        guard state.finished == 2, lib.keyboard.drag == nil else {
            throw Failure("\(name) after an interrupted drag: \(state.finished) edits, drag \(lib.keyboard.drag == nil ? "over" : "stuck"), value \(value())")
        }
    } }

    // A click soon after a drag keeps the value. Only two clicks in place reset it.
    func clicks(_ name: String, _ view: some View, _ spot: @escaping (CGSize) -> CGPoint, _ edited: () -> Bool) throws { try stage(view, spot) { mouse in
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseDragged, 14, 0, 1)
        try mouse(.leftMouseUp, 14, 0, 1)
        guard edited() else { throw Failure("\(name) did not move") }
        for count in [2, 1] {
            try mouse(.leftMouseDown, 14, 0, count)
            try mouse(.leftMouseUp, 14, 0, count)
            guard edited() else { throw Failure("\(name) was reset by a click after a drag, or by two far apart") }
        }
        try mouse(.leftMouseDown, 14, 0, 2)
        try mouse(.leftMouseUp, 14, 0, 2)
        guard !edited() else { throw Failure("\(name) did not reset on a double-click") }
    } }

    // Below the plot come the handles, a gap and four sliders.
    let below: Double = 4 * Double(SliderScale.row.label_height) + 5
    // Whole statements, since older compilers give up on the arithmetic inside a closure in a call.
    func plot(_ size: CGSize) -> CGPoint {
        let height = Double(size.height)
        let y = height - below - 17 - width / 2
        return CGPoint(x: width / 2 + 10, y: y)
    }
    func handles(_ size: CGSize) -> CGPoint {
        let height = Double(size.height)
        let y = height - below - 7
        return CGPoint(x: width / 2, y: y)
    }
    func wheel(_ size: CGSize) -> CGPoint {
        let y = Double(size.height) - 68
        return CGPoint(x: width / 2 + 5, y: y)
    }
    try check("Curve", curve, plot) { [state.curves.highlights, state.curves.lights, state.curves.darks, state.curves.shadows] }
    try check("Curve handle", curve, handles) { [state.curves.shadowSplit, state.curves.midtoneSplit, state.curves.highlightSplit] }
    try check("Colour wheel", grade, wheel) { [state.wheel.hue, state.wheel.saturation] }
    try clicks("Colour wheel", grade, wheel) { state.wheel != ColourControl() }
    // A click beside a point picks it and leaves it where it is.
    lib.panels.curve = .composite
    try stage(curve, plot) { mouse in
        try mouse(.leftMouseDown, 0, 0, 1)
        try mouse(.leftMouseUp, 0, 0, 1)
        let placed = state.curves
        try mouse(.leftMouseDown, 4, 3, 1)
        try mouse(.leftMouseUp, 4, 3, 1)
        guard placed != CurveEdits(), state.curves == placed else { throw Failure("A click moves a point on the curve") }
    }
    lib.panels.curve = .region
    let slider = DevelopRail("Exposure", value: Binding(get: { state.exposure }, set: { state.exposure = $0 }), range: -5...5, digits: 2)
    try clicks("Slider", slider, { CGPoint(x: $0.width / 2, y: $0.height / 2) }) { state.exposure != 0 }
    return true
}

/// On macOS 15 SwiftUI can put the field into the window later than the next update.
@MainActor private func checkLateEntry() throws {
    guard hasSession else { return }
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 200, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.orderBack(nil)
    defer { window.close() }
    let keyboard = WorkspaceKeys.Focus()
    func field() -> EntryField {
        let field = EntryField(string: "+0.35")
        field.frame = CGRect(x: 10, y: 10, width: 80, height: 22)
        (field.keyboard, keyboard.entry) = (keyboard, field)
        return field
    }
    let late = field()
    try nextTurn("The number did not spend a turn outside the window")
    window.contentView?.addSubview(late)
    try waitFor("The field does not take the keyboard") { late.currentEditor()?.selectedRange.length == 5 }
    late.removeFromSuperview()
    guard keyboard.entry == nil else { throw Failure("A number that left the window holds the keys") }

    let closed = field()
    window.contentView?.addSubview(closed)
    closed.release()
    try nextTurn("The queued keyboard request did not run")
    guard closed.currentEditor() == nil else { throw Failure("A closed number opens again") }
}

@MainActor private func checkTypedNumber(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let jpeg = try workspaceJPEG(), url = root.appending(path: "typed.jpg")
    try jpeg.write(to: url)
    let project = try Project.fixture(at: root.appending(path: "TypedNumber"))
    try project.save([workspacePhoto(url, bytes: jpeg, width: 24, height: 16)])
    let lib = try Library(project: project)
    lib.send(.develop)
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless, backing: .buffered, defer: false)
    let spoken = try SpokenView(Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade)), in: window)
    window.orderBack(nil)
    defer { spoken.close() }
    func press(_ code: UInt16, _ text: String) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        else { throw Failure("No key event") }
        if try window.firstResponder is NSTextView || !window.handles(event, in: lib) { window.sendEvent(event) }
    }
    try waitFor("No Exposure slider") { spoken.frame("Exposure").width > 0 && lib.keyboard.view?.handle != nil }

    try waitFor("The photo never took the keyboard") { window.firstResponder is NSView }
    let slider = window.convertFromScreen(spoken.frame("Exposure"))
    let number = CGPoint(x: slider.maxX - 18, y: slider.midY)
    window.mouse = number
    func open() throws {
        spoken.host.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: number, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure("No mouse event") }
            window.sendEvent(event)
        }
        try waitFor("A click on the number does not let you type") { window.firstResponder is NSTextView }
    }
    for (digit, code, value) in [("5", UInt16(23), 2.5), ("3", 20, 2.3), ("5", 23, 2.5), ("3", 20, 2.3), ("5", 23, 2.5)] {
        try open()
        try press(19, "2")
        try press(47, ".")
        try press(code, digit)
        try press(36, "\r")
        try waitFor("The number keeps the keyboard after Return") { !(window.firstResponder is NSTextView) && lib.keyboard.entry == nil }
        guard lib.photos[0].edits.exposure == value, lib.photos[0].rating == 0 else {
            throw Failure("Typing \(value) gives Exposure \(lib.photos[0].edits.exposure) and \(lib.photos[0].rating) stars")
        }
    }
    try press(23, "5")
    guard lib.photos[0].rating == 5 else { throw Failure("Digits no longer rate the photo after a typed number") }
    for zoomed in [true, false] {
        try open()
        window.makeFirstResponder(nil)
        // The next key belongs to the photo, even while neither the slider nor the photo reports the focus yet.
        guard lib.keyboard.owner(slider: false, browsing: false) == .photo else { throw Failure("A closed number leaves the keys to nobody") }
        try press(49, " ")
        guard (lib.workspace.zoom != 0) == zoomed else { throw Failure("Space does not zoom after a number closes") }
    }
    try open()
    for (code, text) in [(UInt16(18), "1"), (47, "."), (26, "7")] { try press(code, text) }
    guard requestQuit(Projects(library: lib)) else { throw Failure("Cannot quit while typing") }
    let kept = try project.savedPhotos()[0].edits.exposure
    guard kept == 1.7 else { throw Failure("Quitting before Return keeps Exposure \(kept) instead of 1.7") }
    return true
}

/// Use the real workspace key monitor and key loop. This window never takes focus from another app.
@MainActor private func checkSliderKeys(_ root: URL) throws -> String {
    guard hasSession else { return "SKIP slider keys · no macOS GUI session" }
    _ = NSApplication.shared
    let project = try Project.fixture(at: root.appending(path: "SliderKeys"))
    // A missing picture cannot accept slider changes.
    let jpeg = try workspaceJPEG()
    var photos = try (0...2).map { i in
        let url = root.appending(path: "slider-\(i).jpg")
        try jpeg.write(to: url)
        return try workspacePhoto(url, bytes: jpeg, camera: i == 1 ? "XP5 XにP5" : "", width: 24, height: 16)
    }
    photos[0].edits.contrast = 1.17
    try project.save(photos)
    let lib = try Library(project: project)
    lib.send(.develop)
    let host = NSHostingView(rootView: Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade)))
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless,
                               backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    try waitFor("No workspace key monitor or photo focus") {
        lib.keyboard.view?.handle != nil && window.firstResponder is NSView
    }
    let spoken = SpokenView(reading: window)
    try waitFor("Missing Contrast slider") { spoken.contains("Contrast") }
    for slider in spoken.all() where spoken.label(slider) == "Contrast" {
        let value = spoken.read(slider, "accessibilityValue")
        guard (value as? NSNumber)?.doubleValue == 34 else { throw Failure("Contrast reports \(String(describing: value)) instead of +34") }
    }
    window.recalculateKeyViewLoop()
    func update() throws {
        try nextTurn("The workspace did not process the previous event")
        host.layoutSubtreeIfNeeded()
    }
    func send(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw Failure("No key event") }
        if try window.firstResponder is NSTextView && event.keyCode != 53 || !window.handles(event, in: lib) { window.sendEvent(event) }
    }
    func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        try send(code, text, flags)
        try update()
    }
    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        try window.send(type, at: host.convert(point, to: nil))
        try update()
    }
    /// A text field tracks the mouse until the release, which must already be waiting in this app's queue.
    func clickText(_ point: CGPoint) throws {
        guard host.hitTest(host.convert(point, to: host.superview)) is NSText || host.hitTest(host.convert(point, to: host.superview)) is NSTextField else {
            try mouse(.leftMouseDown, point)
            return try mouse(.leftMouseUp, point)
        }
        guard let release = NSEvent.mouseEvent(with: .leftMouseUp, location: host.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0) else { throw Failure("No mouse event") }
        NSApp.postEvent(release, atStart: false)
        try mouse(.leftMouseDown, point)
        NSApp.discardEvents(matching: .leftMouseUp, before: nil)
        try mouse(.leftMouseUp, point)
    }
    // A field appears in the next update, later on a busy Mac.
    func editor(_ missing: String) throws -> NSTextView {
        try waitFor(missing) { window.firstResponder is NSTextView }
        guard let editor = window.firstResponder as? NSTextView else { throw Failure(missing) }
        return editor
    }
    let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
    var failures = [String]()
    // On the photo Tab and Shift-Tab hide panels, and the same key brings them back.
    let tab: [(key: String, flags: NSEvent.ModifierFlags)] = [("\u{19}", .shift), ("\t", [])]
    func panels() -> [Bool] { [lib.workspace.sidebar, lib.workspace.inspector, lib.workspace.strip] }
    let shown = [true, true, true]
    func hides(_ step: String, _ flags: NSEvent.ModifierFlags = []) throws {
        for (key, shift) in tab {
            try press(48, key, flags.union(shift))
            let hidden = panels()
            try press(48, key, flags.union(shift))
            guard hidden == [false, false, shift.isEmpty], panels() == shown else {
                throw Failure("\(shift.isEmpty ? "Tab" : "Shift-Tab") \(step) shows \(hidden), then \(panels())")
            }
        }
    }
    func toPhoto() throws {
        for view in [WorkspaceShortcut.grid, .develop] {
            lib.send(view)
            try update()
        }
    }
    lib.keyboard.reachesAll = { false }
    try toPhoto()
    try hides("on the photo")
    try hides("with Option on the photo", .option)
    for (key, shift) in tab {
        try toPhoto()
        lib.keyboard.reachesAll = { true }
        try hides("with Option and Keyboard navigation", .option)
        try press(48, key, shift)
        lib.keyboard.reachesAll = { false }
        // A control has the keyboard now, so the panels stay.
        guard panels() == shown else { throw Failure("\(shift.isEmpty ? "Tab" : "Shift-Tab") hides panels with Keyboard navigation") }
    }

    // From a slider Tab visits every other one in order, then the photo, where it hides the panels again.
    try toPhoto()
    func sliderRows() -> [SliderRow.Place] {
        lib.keyboard.rows.allObjects.filter { $0.enabled && $0.window != nil && $0.enclosingScrollView != nil }
            .sorted { $0.convert($0.bounds, to: host).minY < $1.convert($1.bounds, to: host).minY }
    }
    // Sliders come back some updates after their panel, later on macOS 15.
    try waitFor("Fewer than eleven sliders to focus") { sliderRows().count > 10 }
    let sliders = sliderRows()
    func place(_ slider: Int) throws -> CGRect {
        try waitFor("Some sliders did not come back with the panel") { sliderRows().count == sliders.count }
        let row = sliderRows()[slider]
        row.scrollToVisible(row.bounds)
        try update()
        return row.convert(row.bounds, to: host)
    }
    func click(_ slider: Int) throws {
        _ = try place(slider)
        try window.clickName(sliderRows()[slider], "slider \(slider)", in: lib)
    }
    /// Tab, then the focus it asked for. Returns the focused slider, or nothing on the photo.
    func tabbed(_ key: String, _ shift: NSEvent.ModifierFlags = []) throws -> Int? {
        try press(48, key, shift)
        try waitFor("\(shift.isEmpty ? "Tab" : "Shift-Tab") moved no focus") { lib.keyboard.asked == nil }
        return lib.keyboard.panelRows()?.focused
    }
    let exposure = 2, untouched = lib.active?.edits
    try click(0)
    for (key, shift) in tab.reversed() {
        let order = shift.isEmpty ? Array(sliders.indices) : sliders.indices.reversed()
        var visited = [Int](), focused: Int? = order[0]
        while let slider = focused, visited.count <= sliders.count {
            visited.append(slider)
            // Up shows which slider really has the keyboard.
            if slider == exposure {
                try press(126, "\u{f700}", arrow)
                guard lib.active?.edits.exposure == 0.1 else { throw Failure("Up does not move Exposure, the third slider from the top") }
                try press(125, "\u{f701}", arrow)
            }
            focused = try tabbed(key, shift)
        }
        guard visited == order, panels() == shown else { throw Failure("\(shift.isEmpty ? "Tab" : "Shift-Tab") visits sliders \(visited) of \(sliders.count), panels \(panels())") }
        try hides("after the last slider")
        try click(sliders.count - 1)
    }
    // Fast keys do not wait for the focus. Two Tabs and Up reach Exposure and nothing else.
    try click(0)
    let before = lib.active?.edits
    try send(48, "\t")
    try send(48, "\t")
    try send(126, "\u{f700}", arrow)
    var expected = before
    expected?.exposure = 0.1
    guard lib.active?.edits == expected else { throw Failure("Tab, Tab and Up in quick succession do not move Exposure alone") }
    try waitFor("Two fast Tabs do not end on Exposure") { lib.keyboard.asked == nil && lib.keyboard.panelRows()?.focused == exposure }
    try press(125, "\u{f701}", arrow)
    guard lib.active?.edits == untouched else { throw Failure("Tab changes other settings") }
    try click(exposure)
    // Option-Tab hides the focused slider too, so the photo takes the keyboard.
    try hides("with Option on a slider", .option)
    try hides("after Option-Tab on a slider")
    let frame = try place(exposure)
    let row = SliderScale.row
    let thumb = CGPoint(x: frame.midX + (row.label_width - row.field_width) / 2, y: frame.midY)
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseUp, thumb)
    try press(126, "\u{f700}", arrow)
    if lib.active?.edits.exposure != 0.1 || lib.draft != nil { failures.append("Thumb click lost keyboard adjustment") }
    try press(49, " ")
    guard lib.workspace.zoom != 0 else { throw Failure("Space did not zoom with a focused slider") }
    let edited = lib.photos.map(\.edits)
    try press(35, "P", .shift)
    try press(124, "\u{f703}", arrow)
    guard lib.photos[0].flag == .pick, lib.current == photos[2].id, lib.photos.map(\.edits) == edited else {
        throw Failure("Arrow edited another photo after Shift-P")
    }

    // Start with canvas focus. A key must neither navigate nor nudge the slider during a drag.
    lib.select(photos[0])
    lib.selected = [photos[0].id, photos[1].id]
    // With Crop closed, turning follows the same selection as Paste.
    for sync in [false, true] {
        lib.autoSync = sync
        try update()
        guard lib.develop, !lib.cropTool, lib.autoSync == sync else { throw Failure("Rotation setup") }
        try press(30, "]", .command)
        let turns = lib.photos.map(\.edits.turns)
        guard turns == [1, sync ? 1 : 0, 0] else { throw Failure("Command-] with Auto Sync \(sync) rotated \(turns)") }
        try press(33, "[", .command)
        guard lib.photos.map(\.edits) == edited else { throw Failure("Command-[ with Auto Sync \(sync)") }
    }
    let moved = CGPoint(x: thumb.x + 20, y: thumb.y)
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseDragged, moved)
    guard let draft = lib.draft, draft.id == photos[0].id, draft.edits.exposure != edited[0].exposure else {
        throw Failure("Exposure drag did not start")
    }
    try press(124, "\u{f703}", arrow)
    try press(23, "5")
    if lib.current != photos[0].id || lib.draft?.edits != draft.edits || lib.photos.contains(where: { $0.rating != 0 }) {
        failures.append("Photo keys interrupted the drag")
    }
    // Another source can still change the photo. Keep both selected for Auto Sync.
    lib.current = photos[1].id
    lib.selected = [photos[0].id, photos[1].id]
    try update()
    let end = CGPoint(x: moved.x + 12, y: moved.y)
    try mouse(.leftMouseDragged, end)
    let resumed = lib.draft != nil
    try mouse(.leftMouseUp, end)
    if resumed || lib.draft != nil || lib.photos.map(\.edits) != edited { failures.append("Drag crossed photos with Auto Sync") }

    // A fresh drag still commits to the pair and releases the arrows.
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseDragged, moved)
    try mouse(.leftMouseUp, CGPoint(x: host.bounds.maxX + 8, y: moved.y))
    let synced = lib.photos.map(\.edits)
    try press(124, "\u{f703}", arrow)
    if synced[0].exposure == edited[0].exposure || synced[1].exposure == edited[1].exposure ||
        synced[2] != edited[2] || lib.current != photos[2].id || lib.photos.map(\.edits) != synced {
        failures.append("Auto Sync or Right after release")
    }

    let interruptions: [(String, () throws -> Void)] = [
        ("Escape", {
            try press(53, "\u{1b}")
            try press(23, "5")
        }),
        ("Undo", {
            try press(6, "z", .command)
            try press(6, "z", .command)
            try press(23, "5")
        }),
        ("sheet", { lib.sheet = .statistics }),
        ("deactivation", {
            window.key = false
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        }),
        ("slider removal", { lib.send(.grid) })
    ]
    for (name, interrupt) in interruptions {
        lib.select(photos[0])
        try update()
        let before = lib.photos.map(\.edits)
        let rating = lib.photos[0].rating
        try mouse(.leftMouseDown, thumb)
        try mouse(.leftMouseDragged, moved)
        guard let preview = lib.draft, preview.edits != before[0] else { throw Failure("No draft before \(name)") }
        try interrupt()
        try waitFor("Drag did not cancel after \(name)") { lib.draft == nil }
        try mouse(.leftMouseDragged, end)
        try mouse(.leftMouseUp, end)
        window.key = true
        if lib.presenting { lib.cancelPresentation() }
        if !lib.develop { lib.send(.develop) }
        try update()
        try press(124, "\u{f703}", arrow)
        if lib.draft != nil || lib.photos.map(\.edits) != before || lib.current != photos[1].id || lib.photos[0].rating != rating {
            failures.append("Unfinished drag or lost navigation after \(name)")
        }
    }

    // ⌘Q goes on to the menu, and what is held is saved first, since the app may stay open.
    func quits() throws -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)
        else { throw Failure("No key event") }
        return try !window.handles(event, in: lib)
    }
    lib.select(photos[0])
    try update()
    let unheld = lib.photos.map(\.edits)
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseDragged, moved)
    guard let held = lib.draft?.edits, held != unheld[0] else { throw Failure("No draft before quitting") }
    guard try quits(), lib.draft == nil, lib.photos[0].edits == held else { throw Failure("⌘Q does not save the held slider and go on to the menu") }
    guard requestQuit(Projects(library: lib)) else { throw Failure("Cannot quit with a slider held") }
    try mouse(.leftMouseUp, end)
    guard lib.photos[0].edits == held, try project.savedPhotos()[0].edits == held else { throw Failure("Quitting lost the held slider") }
    lib.commit(lib.photos[0], unheld[0])

    lib.autoSync = false
    try update()

    // Enter the endpoints and start values through the workspace's numeric
    // field. These are the same records that the command-line checks expect.
    lib.select(photos[0])
    try update()
    let initial = lib.photos[0].edits
    for (index, values, stored, read) in [
        (0, ["2000", "10000", "6500"], [-4500.0, 3500, 0], \Edits.warmth),
        (2, ["-5", "5", "0"], [-5.0, 5, 0], \Edits.exposure),
        (3, ["-100", "100", "0"], [0.5, 1.5, 1], \Edits.contrast),
    ] {
        let bounds = try place(index)
        for (value, expected) in zip(values, stored) {
            try clickText(CGPoint(x: bounds.maxX - 18, y: bounds.midY))
            let entry = try editor("Cannot type a slider value")
            entry.insertText(value, replacementRange: entry.selectedRange())
            try press(36, "\r")
            guard lib.photos[0].edits[keyPath: read] == expected else {
                throw Failure("Typing \(value) into slider \(index) did not store \(expected)")
            }
        }
    }
    lib.commit(lib.photos[0], initial)
    try update()

    // An entry that resigns to the window should leave the photo ready for Space.
    let number = CGPoint(x: frame.maxX - 18, y: frame.midY)
    try clickText(number)
    _ = try editor("No numeric entry")
    guard try quits() else { throw Failure("⌘Q waits for the end of a typed number") }
    window.makeFirstResponder(nil)
    try waitFor("The number did not release the keyboard") { lib.keyboard.entry == nil && window.firstResponder is NSView }
    lib.select(photos[2])
    try update()
    let zoom = lib.workspace.zoom
    try press(49, " ")
    if lib.workspace.zoom == zoom { failures.append("Lost Space after numeric entry") }

    // A typed number belongs to the photos it was typed for, whatever is chosen before Return.
    for sync in [false, true] {
        lib.select(photos[0])
        if sync { lib.selected = [photos[0].id, photos[1].id] }
        lib.autoSync = sync
        try update()
        let before = lib.photos.map(\.edits.exposure), typed = sync ? 2.5 : 1.5
        try clickText(number)
        let editor = try editor("No numeric entry")
        editor.insertText(String(typed), replacementRange: editor.selectedRange())
        // An import that adds photos meanwhile leaves the typing alone.
        lib.refresh()
        guard window.firstResponder === editor else { throw Failure("A refresh ends the numeric entry") }
        lib.select(photos[2])
        try update()
        try press(36, "\r")
        let after = lib.photos.map(\.edits.exposure)
        if after != [typed, sync ? typed : before[1], before[2]] || lib.current != photos[2].id || lib.selected != [photos[2].id] {
            failures.append("Typed number with Auto Sync \(sync ? "on" : "off") went from \(before) to \(after)")
        }
    }

    let layout = WorkspaceLayout(size: host.bounds.size, leftVisible: true, rightVisible: true)
    // Search lives in the Library, below the navigator and its heading.
    lib.send(.grid)
    try update()
    let search = CGPoint(x: layout.left / 2, y: Style.headerHeight + layout.navigator + Style.groupGap + 12)
    try clickText(search)
    _ = try editor("Search did not start")
    try press(7, "x")
    // The first query clears the grid while its index is built off the main actor.
    try waitFor("Search did not exclude the active photo") {
        lib.filter.search == "x" && lib.current == photos[1].id && lib.visible.count == 1
    }
    let match = lib.active
    let composing = try editor("Search lost the editor")
    composing.setSelectedRange(NSRange(location: composing.string.utf16.count, length: 0))
    composing.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: composing.selectedRange())
    guard composing.hasMarkedText() else { throw Failure("Expected marked text in Search") }
    let trace = try typeAfterError(lib, in: window)
    try waitFor("Escape did not dismiss the error.\(trace)") { lib.keyboard.view?.presenting == false }
    try update()
    guard let saved = try project.savedPhotos().first(where: { $0.id == match?.id }),
          saved.flag == match?.flag, saved.rating == match?.rating else {
        throw Failure("Typing p5 immediately after Escape wrote a flag or rating.\(trace)")
    }
    // AppKit may commit or discard the marked character. Both queries match the same photo.
    let query = lib.filter.search
    guard query == "xp5" || query == "xにp5" else {
        throw Failure("Search after an error received \(query).\(trace)")
    }
    guard lib.current == match?.id, lib.active?.flag == match?.flag, lib.active?.rating == match?.rating else {
        throw Failure("Search changed the photo, flag or rating.\(trace)")
    }
    try press(7, "x")
    try press(35, "p")
    try waitFor("Search did not clear the last match.\(trace)") { lib.filter.search == query + "xp" && lib.current == nil }
    if lib.develop || !(window.firstResponder is NSTextView) {
        failures.append("Search lost focus on the last match")
    }
    try press(48, "\t")
    if panels() != shown { failures.append("Tab in Search hides panels") }
    if !failures.isEmpty { throw Failure(failures.joined(separator: ", ")) }
    return "PASS live search, typed numbers, slider focus, Space, culling and interrupted Auto Sync drags"
}

/// The stars at the left of the caption and the quiet mark for an edited photo at the right. MarkChecks measures the marks on the photo.
@MainActor private func checkFilmstrip(_ root: URL, ratio: (Color, Color) -> Double) throws {
    var photo = try workspacePhoto(root.appending(path: "rated.jpg"), bytes: Data())
    photo.rating = 5
    photo.edits.exposure = 1
    let viewer = Imaging(previews: root)
    for (current, selected, surface) in [(true, true, Color.mount), (false, true, .selected), (false, false, .well)] {
        for export in [nil, ExportMark.waiting, .unfinished] {
            let cell = FilmstripCell(engine: viewer, photo: photo, issue: nil, number: 88, current: current, selected: selected,
                                     side: 100, originalRevision: 0, export: export)
            let renderer = ImageRenderer(content: cell.background(Color.well))
            renderer.scale = 3
            guard let image = renderer.cgImage else { throw Failure("No filmstrip image") }
            let pixels = NSBitmapImageRep(cgImage: image)
            for (name, columns, least) in [("Stars", 0..<(image.width / 2), 4.5), ("Edited mark", (image.width * 4 / 5)..<image.width, 3.0)] {
                var best = 0.0
                for y in (image.height - Int(18 * renderer.scale))..<image.height {
                    for x in columns { if let ink = pixels.colorAt(x: x, y: y) { best = max(best, ratio(Color(nsColor: ink), surface)) } }
                }
                guard best >= least else { throw Failure(String(format: "\(name) in the filmstrip at %.2f to 1", best)) }
            }
        }
    }
}

/// Compare with the shared plate under the Mac's actual Reduce Transparency setting.
@MainActor private func checkProfilePlates(_ root: URL) throws {
    func opacity(_ content: some View, inset: Int = 0) throws -> CGFloat {
        guard let image = ImageRenderer(content: content).cgImage,
              image.width > inset, image.height > inset,
              let corner = NSBitmapImageRep(cgImage: image).colorAt(x: inset, y: inset) else { throw Failure("No profile plate") }
        return corner.alphaComponent
    }
    let project = try Project.fixture(at: root.appending(path: "ProfilePlate"))
    let photo = try workspacePhoto(root.appending(path: "offline.dng"), bytes: Data())
    try project.save([photo])
    let lib = try Library(project: project)
    lib.send(.develop)
    let load = Task { await lib.prepareEngine() }
    defer { load.cancel() }
    try waitFor("Missing original did not show as offline") { lib.engineState?.state == .offline }
    let plate = try opacity(Color.clear.frame(width: 8, height: 8).photoPlate())
    guard try opacity(EngineNote(lib: lib), inset: 9) == plate, try opacity(FrameView.profileBadge) == plate else {
        throw Failure("Profile notice or badge ignores the photo plate")
    }
}

@MainActor private func checkPresetReach(_ root: URL) throws -> Bool {
    let file = root.appending(path: "Reach.xmp")
    try Data(#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+1.00"/></rdf:RDF></x:xmpmeta>"#.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("No preset") }
    let project = try Project.fixture(at: root.appending(path: "Reach"))
    let photos = try (0...2).map { try workspacePhoto(root.appending(path: "reach-\($0).jpg"), bytes: Data([UInt8($0)])) }
    try project.save(photos)
    let personal = PersonalPresets(root: root.appending(path: "Presets"))
    let other = try Project.fixture(at: root.appending(path: "Author"))
    var source = photos[0]
    source.edits.exposure = 1
    try other.save([source])
    let editor = try Library(project: other)
    editor.personal = personal
    editor.select(source)
    editor.beginPreset()
    _ = editor.savePreset(name: "Light", folder: "Studio", groups: [.exposure], replacing: nil)
    guard let saved = personal.presets.first else { throw Failure("The second catalogue cannot see the saved preset") }
    let original = try Data(contentsOf: saved.id)
    editor.change { $0.edits.exposure = 2 }
    let history = UndoManager()
    editor.undo = history
    editor.beginPreset()
    _ = editor.savePreset(name: "Light", folder: "Studio", groups: [.exposure], replacing: saved)
    let replacement = try Data(contentsOf: saved.id)
    history.undo()
    guard replacement != original, try Data(contentsOf: saved.id) == original else { throw Failure("Undo lost the previous preset") }
    history.redo()
    guard try Data(contentsOf: saved.id) == replacement else { throw Failure("Redo lost the replacement preset") }
    history.undo()
    try checkPresetTrial(root, preset: preset, saved: saved)
    for preset in [preset, saved] {
        for sync in [false, true] {
            let lib = try Library(project: project.afterSaves())
            lib.personal = personal
            let undo = UndoManager()
            undo.groupsByEvent = false
            lib.undo = undo
            lib.send(.develop)
            lib.select(photos[0])
            lib.selected = Set(photos[0...1].map(\.id))
            lib.autoSync = sync
            lib.send(.before)
            for choice in [Library.Choice.preset(preset), .profile(.mono), .grain(.coarse)] {
                lib.preview(choice)
                guard lib.before, lib.previewEdits(for: photos[0]) == nil else { throw Failure("Preview replaced Before") }
            }
            lib.send(.before)
            lib.preview(.preset(preset))
            guard lib.previewEdits(for: photos[0])?.exposure == 1, lib.previewEdits(for: photos[1]) == nil,
                  lib.previewPhoto(photos[0]).edits.exposure == 0, lib.active?.edits.exposure == 0, !undo.canUndo else {
                throw Failure("Preset preview escaped the active picture")
            }
            lib.step(1)
            guard lib.current == photos[1].id, lib.previewEdits(for: photos[1]) == nil else {
                throw Failure("Stepping carried a preset preview to another photo")
            }
            lib.step(-1)
            guard lib.previewEdits(for: photos[0]) == nil else { throw Failure("Stepping back revived a preview") }
            lib.hover(.preset(preset))
            let dwell = lib.dwell
            lib.step(1)
            var finished = false
            Task { await dwell?.value; finished = true }
            try waitFor("Preset hover did not finish after selection changed") { finished }
            guard lib.previewEdits(for: photos[1]) == nil else { throw Failure("A delayed preview followed the selection") }
            lib.step(-1)
            lib.selected = Set(photos[0...1].map(\.id))
            func apply(_ targets: Set<Photo.ID>?, _ expected: [Double], _ name: String) throws {
                undo.beginUndoGrouping()
                lib.apply(preset, to: targets)
                undo.endUndoGrouping()
                guard lib.photos.map(\.edits.exposure) == expected else { throw Failure("\(name) with Auto Sync \(sync ? "on" : "off") changed \(lib.photos.map(\.edits.exposure))") }
                guard lib.inUse(preset) else { throw Failure("The row of a preset in use is dark") }
                undo.undo()
                guard lib.photos.allSatisfy({ $0.edits.exposure == 0 }), !lib.inUse(preset) else { throw Failure("The row stays lit after Undo") }
                undo.redo()
                guard lib.inUse(preset) else { throw Failure("The row stays dark after Redo") }
                undo.undo()
                guard let photo = lib.active else { throw Failure("No photo") }
                var edits = photo.edits
                edits.exposure = 0.3
                undo.beginUndoGrouping()
                lib.commit(photo, edits)
                undo.endUndoGrouping()
                guard !lib.inUse(preset) else { throw Failure("A slider lights the row of an undone preset") }
                undo.undo()
                guard try project.savedPhotos().map(\.edits) == photos.map(\.edits) else {
                    throw Failure("Undo left changes on disk after \(name)")
                }
            }
            try apply([photos[0].id], [1, 0, 0], "Apply to This Photo")
            try apply(lib.selected, [1, 1, 0], "Apply to 2 Photos")
            try apply(nil, sync ? [1, 1, 0] : [1, 0, 0], "A click")
        }
    }
    return true
}

private func checkImportSafety() throws -> Bool {
    let failures = (1...5).map { "/a/\($0).jpg · The file “\($0).jpg” couldn’t be opened." } + ["/a/6.jpg · Damaged.", "No drive."]
    let lines = ImportReceipt.reasons(failures)
    guard lines == ["5 files · The file couldn’t be opened. (1.jpg, 2.jpg, 3.jpg and 2 more)", "/a/6.jpg · Damaged.", "No drive."] else {
        throw Failure("Import lists its failures as \(lines)")
    }
    // A stick, a card, a card that says nothing about itself, and an external drive or a folder on this Mac.
    guard CardImport.leaves(removable: true, camera: false), CardImport.leaves(removable: true, camera: true),
          CardImport.leaves(removable: false, camera: true), !CardImport.leaves(removable: false, camera: false),
          CardImport.removable(containing: FileManager.default.temporaryDirectory) == nil else { throw Failure("Which media leave the Mac") }
    var mode = ImportMode()
    mode.open(removable: true)
    guard mode.copy, !mode.staysOnCard else { throw Failure("A card does not start on Copy") }
    mode.choose(copy: false)
    guard mode.staysOnCard else { throw Failure("Add on a card does not say that the photos stay there") }
    mode.open(removable: true)
    guard mode.copy else { throw Failure("Add on one card carries over to the next") }
    mode.choose(copy: false)
    mode.open(removable: true, review: true)
    guard mode.copy else { throw Failure("Reviewing a tracked folder on a card does not start on Copy") }
    mode.open(removable: false, review: true)
    guard !mode.copy, !mode.staysOnCard else { throw Failure("Reviewing a tracked folder on this Mac does not start on Add") }
    let shoot = URL(filePath: "/Shoots/Harbour", directoryHint: .isDirectory)
    for (receipt, text) in [
        (ImportReceipt(added: PhotoCount(files: 12, pairs: 0), folder: nil, cancelled: false), "12 photos added. The files stay where they are."),
        (ImportReceipt(added: PhotoCount(files: 1, pairs: 0), folder: nil, cancelled: false), "1 photo added. The file stays where it is."),
        (ImportReceipt(added: PhotoCount(files: 12, pairs: 0), folder: shoot, cancelled: false), "12 photos copied to Harbour."),
        (ImportReceipt(added: PhotoCount(files: 5, pairs: 0), skipped: PhotoCount(files: 1, pairs: 0), failed: PhotoCount(files: 2, pairs: 0), folder: shoot, cancelled: true),
         "Cancelled. 5 photos copied to Harbour. 1 photo already in the project. 2 photos failed."),
        (ImportReceipt(folder: nil, cancelled: true), "Cancelled. No photos added.")
    ] where receipt.text != text { throw Failure("Import says \(receipt.text)") }
    let card = URL(filePath: "/Volumes/EOS", directoryHint: .isDirectory)
    let files = ["/Volumes/EOS/DCIM/1.jpg", "/Volumes/EOS/DCIM/2.jpg", "/Volumes/EOS 2/3.jpg", "/Pictures/4.jpg"].map { URL(filePath: $0) }
    let added = ImportReceipt.disconnected(card, files)
    guard added.contains("2 photos added so far. The files are still on the card") else { throw Failure("After a card and a disk it says \(added)") }
    guard !ImportReceipt.disconnected(card, [files[3]]).contains("so far"),
          !ImportReceipt.disconnected(card, nil).contains("so far") else { throw Failure("What a disconnected card says") }
    return true
}

@MainActor private func checkDialogueTargets(_ root: URL) throws -> Bool {
    let shoot = root.appending(path: "Dialogue"), nested = shoot.appending(path: "Nested")
    var top = try workspacePhoto(shoot.appending(path: "top.jpg"), bytes: Data([1])), below = try workspacePhoto(nested.appending(path: "below.jpg"), bytes: Data([2]))
    (top.photographer, below.photographer) = ("Sam", "Alex")
    let project = try Project.fixture(at: root.appending(path: "Dialogues"))
    try project.save([top, below])
    let lib = try Library(project: project)
    guard let place = lib.folderRows.first(where: { $0.path.hasSuffix("/Dialogue") })?.path ?? lib.folderRows.first?.path else { throw Failure("No folder") }
    lib.scope = .folder(place)
    lib.select(below)
    lib.sheet = .credit
    let dialogue = hasSession ? try SpokenView(Dialog(lib: lib, sheet: .credit), size: CGSize(width: 700, height: 500)) : nil
    defer { dialogue?.close() }
    lib.showSubfolders(false)
    guard lib.includeSubfolders, lib.current == below.id else { throw Failure("Show Photos in Subfolders works behind a dialogue") }
    // Something else changes what is on show, such as an import that finishes.
    lib.includeSubfolders = false
    guard lib.current == top.id else { throw Failure("The selection did not move") }
    guard lib.sheetSelection.map(\.id) == [below.id], lib.sheetSource?.id == below.id else { throw Failure("The dialogue took over another photo") }
    if let dialogue, !dialogue.texts.contains("1 photo") { throw Failure("The dialogue does not count its photos: \(dialogue.texts)") }
    if let dialogue { try dialogue.press("Save") } else { lib.sheet = nil }
    guard lib.sheet == nil, lib.photos.map(\.photographer) == ["Sam", "Alex"] else { throw Failure("The credit went to \(lib.photos.map(\.photographer))") }
    // Renaming touches the collection, not the selection.
    if hasSession {
        lib.scope = .album("Set")
        lib.sheet = .rename
        let rename = try SpokenView(Dialog(lib: lib, sheet: .rename), size: CGSize(width: 700, height: 500))
        defer { rename.close() }
        guard rename.contains("Save"), !rename.texts.contains(where: { $0.hasSuffix(" photos") }) else { throw Failure("Rename counts photos: \(rename.texts)") }
        lib.sheet = nil
        lib.scope = .folder(place)
    }
    lib.showSubfolders(true)
    guard lib.includeSubfolders, lib.sheetSelection.isEmpty else { throw Failure("Show Photos in Subfolders after the dialogue") }
    return true
}

@MainActor private func checkFilterRange(_ root: URL) throws -> Bool {
    let project = try Project.fixture(at: root.appending(path: "ISO filter"))
    let photos = try [100, 200, 400, 800].enumerated().map { index, iso in
        try workspacePhoto(root.appending(path: "\(iso).jpg"), bytes: Data([UInt8(index)]), iso: Double(iso))
    }
    try project.save(photos)
    let lib = try Library(project: project)
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 390, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
    let choices = MetadataChoices(lib: lib, field: .iso, space: window.frame.size)
    let panel = try SpokenView(choices.frame(width: window.frame.width, height: window.frame.height), in: window)
    defer { panel.close() }
    window.orderBack(nil)
    func click(_ value: String, modifiers: NSEvent.ModifierFlags = []) throws {
        guard let label = panel.labels.first(where: { $0.contains(value) }) else { throw Failure("No ISO \(value) in \(panel.labels)") }
        let frame = window.convertFromScreen(panel.frame(label))
        let point = CGPoint(x: frame.midX, y: frame.midY)
        try window.click(point, modifiers: modifiers)
    }
    try click("100")
    guard lib.visible.map(\.id) == [photos[0].id] else { throw Failure("A click did not filter to ISO 100") }
    try click("400", modifiers: .shift)
    guard lib.visible.map(\.id) == photos.prefix(3).map(\.id) else { throw Failure("Shift-click did not show ISO 100 through 400") }
    return true
}

@MainActor private func checkNothingFound(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "Nothing"))
    let photo = try workspacePhoto(root.appending(path: "nothing.jpg"), bytes: Data([1]))
    try project.save([photo] + (0..<11).map { _ in photo.copyVersion() })
    let stage = try Stage(Library(project: project)), lib = stage.lib
    defer { stage.close() }
    func says(_ sentence: String) throws {
        try waitFor("Not \(sentence), but \(stage.spoken.texts)") { stage.spoken.texts.contains(sentence) }
    }
    lib.filter.search = "harbour"
    try says("0 of 12 photos match “harbour”")
    lib.filter.credit = "Alex"
    try says("0 of 12 photos match the filters")
    try says("harbour · Alex")
    try stage.click("Show all photos")
    guard lib.visible.count == 12 else { throw Failure("Show all photos kept a filter") }
    try stage.click("Rejected")
    try says("0 of 12 photos are rejected")
    try stage.click("Show all photos")
    lib.selected = [photo.id]
    lib.mark { $0.flag = .pick }
    try stage.click("Picked")
    lib.filter.search = "harbour"
    try says("0 of 1 picked photo matches “harbour”")
    // One click leads out of a folder and its search.
    lib.scope = .folder(photo.url.deletingLastPathComponent().path)
    guard lib.selectedFolder != nil, lib.visible.isEmpty else { throw Failure("No folder with a search") }
    try nextTurn("The folder did not show")
    try stage.click("Show all photos")
    guard lib.scope == .all, lib.visible.count == 12 else { throw Failure("Show all photos kept the search in a folder") }
    return true
}

@MainActor private func checkCreditFilter(_ root: URL) throws -> Bool {
    let project = try Project.fixture(at: root.appending(path: "Credits"))
    var named = try workspacePhoto(root.appending(path: "credit-a.jpg"), bytes: Data([1]))
    var other = try workspacePhoto(root.appending(path: "credit-b.jpg"), bytes: Data([2]))
    try project.save([named, other])
    guard try !Library(project: project).creditsDiffer else { throw Failure("A filter without any photographer") }
    named.photographer = "Alex"
    try project.save([named, other])
    guard try Library(project: project).creditsDiffer else { throw Failure("No filter for one photographer and photos without a name") }
    other.photographer = "Alex"
    try project.save([named, other])
    guard try !Library(project: project).creditsDiffer else { throw Failure("A filter with nothing to tell apart") }
    return true
}

@MainActor func workspaceJPEG() throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
    return jpeg
}

@MainActor private func checkRemovalAfterUndo(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Undo during removal")
    let project = try Project.fixture(at: folder)
    let photo = try workspacePhoto(folder.appending(path: "Frame.jpg"), bytes: Data([1]))
    let copy = photo.copyVersion()
    try project.save([photo, copy])
    let library = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    library.undo = undo
    library.select(copy)
    undo.beginUndoGrouping()
    library.askToRemove()
    library.confirmRemoval()
    undo.endUndoGrouping()
    library.select(photo)
    library.askToRemove()
    guard library.sheetSelection.map(\.id) == [photo.id], undo.canUndo else { throw Failure("Expected only the original") }
    undo.undo()
    let restored = library.photos.contains { $0.id == copy.id }
    undo.beginUndoGrouping()
    library.confirmRemoval()
    undo.endUndoGrouping()
    _ = try library.project.afterSaves()
    let saved = try Project.fixture(at: folder).load()
    guard !restored || Set(saved.map(\.id)) == [photo.id, copy.id] else {
        throw Failure("The old confirmation separated a restored copy from its original or removed both")
    }
    return true
}

@MainActor private func checkCurrentMatch(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Undo during lookup")
    let project = try Project.fixture(at: folder)
    let bytes = try workspaceJPEG()
    let photo = try workspacePhoto(root.appending(path: "Match.jpg"), bytes: bytes)
    try bytes.write(to: photo.url)
    try project.save([photo])
    let library = try Library(project: project)
    let options = ExportOptions()
    let plan = try options.plan([photo])[0]
    library.run {
        let result = try await library.worker.deliver(plan, folder: folder, options: options, journal: Project.Journal(project))
        guard result.written.count == 1 else { throw Failure("Export failed. \(result.failed)") }
    }
    try waitFor("Export") { library.job == nil }
    let undo = UndoManager()
    undo.groupsByEvent = false
    library.undo = undo
    undo.beginUndoGrouping()
    library.change([photo.id]) { $0.edits.exposure = -2 }
    undo.endUndoGrouping()
    library.findOriginal(folder.appending(path: "Match.jpg"))
    try waitFor("Lookup") { library.job == nil }
    guard let hit = library.originalSearch?.matches.first, hit.exact, hit.comparison.edits.exposure == -2,
          undo.canUndo else { throw Failure("Expected a changed exact match") }
    undo.undo()
    if let current = library.originalSearch?.matches.first, current.comparison.edits != library.active?.edits {
        throw Failure("Now still shows the edit that was undone")
    }
    return true
}

@MainActor private func checkRestoredReplacement(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Retry after Undo")
    let db = try Project.fixture(at: folder)
    let jpeg = try workspaceJPEG()
    let camera = try workspacePhoto(folder.appending(path: "Print-0001.JPG"), bytes: jpeg)
    try jpeg.write(to: camera.url)
    let destination = folder.appending(path: "Print-0001.jpg")
    guard FileManager.default.fileExists(atPath: destination.path) else { return false }
    var source = try workspacePhoto(root.appending(path: "source-for-retry.jpg"), bytes: jpeg + [1])
    source.edits.exposure = 1
    try db.save([camera, source])
    let lib = try Library(project: db)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(camera)
    undo.beginUndoGrouping()
    lib.askToRemove()
    lib.confirmRemoval()
    undo.endUndoGrouping()
    var options = ExportOptions()
    options.conflict = .replace
    options.prefix = "Print"
    var result: Result<DeliveryBatch, Error>?
    Task {
        do {
            result = .success(try await lib.worker.prepareExport([source], project: lib.photos, folder: folder, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            })
        } catch { result = .failure(error) }
    }
    try waitFor("No replacement plan") { result != nil }
    guard let batch = try result?.get(), batch.replacements == [destination.lastPathComponent] else { throw Failure("Missing replacement") }
    lib.export(batch)
    lib.confirmReplacement()
    try waitFor("First export did not end") { lib.job == nil }
    guard lib.sheet == .export, lib.exportSummary?.retry != nil else { throw Failure("Missing retry for offline source") }
    // Undo belongs to Library. Keep the failed batch available while restoring the original.
    lib.showMissingExports()
    try (jpeg + [1]).write(to: source.url)
    undo.undo()
    guard try db.savedPhotos().contains(where: { $0.id == camera.id }) else { throw Failure("Undo did not restore the original") }
    lib.showExportReport()
    guard lib.sheet == .export, lib.exportSummary?.retry != nil else { throw Failure("Undo lost the failed batch") }
    lib.retryExport()
    // The question waits for an answer from the drive.
    try waitFor("Retry did not ask") { lib.replacement != nil && lib.job == nil }
    lib.confirmReplacement()
    try waitFor("Retry did not end") { lib.job == nil }
    guard try Data(contentsOf: camera.url) == jpeg else {
        throw Failure("Retry replaced a restored .JPG original through the .jpg export name")
    }
    guard lib.exportSummary?.groups.first?.reason == "Original photo protected." else { throw Failure("Unexpected retry result") }
    return true
}

@MainActor private func checkExportDestination(_ root: URL, replace: Bool) throws -> Bool {
    let manager = FileManager.default
    let folder = root.appending(path: replace ? "Retained" : "Redirected")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    let jpeg = try workspaceJPEG()
    let photo = try workspacePhoto(root.appending(path: folder.lastPathComponent + ".jpg"), bytes: jpeg, width: 24, height: 16)
    try jpeg.write(to: photo.url)
    let project = try Project.fixture(at: root.appending(path: UUID().uuidString))
    try project.save([photo])
    let lib = try Library(project: project)
    var options = ExportOptions()
    if replace {
        options.conflict = .replace
        try Data([42]).write(to: folder.appending(path: photo.name))
    }
    var result: Result<DeliveryBatch, Error>?
    Task {
        do {
            result = .success(try await lib.worker.prepareExport([photo], project: [photo], folder: folder, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            })
        } catch { result = .failure(error) }
    }
    try waitFor("No export plan") { result != nil }
    guard let batch = try result?.get() else { throw Failure("No export plan") }
    if !replace {
        try manager.moveItem(at: folder, to: root.appending(path: "Moved"))
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    lib.export(batch)
    if replace {
        lib.confirmReplacement()
        try waitFor("Replacement did not end") { lib.job == nil }
        let retained = folder.appending(path: "Retained-2.jpg")
        guard try Data(contentsOf: retained) == Data([42]),
              lib.exportSummary?.details.contains(where: { $0.reason.contains(retained.lastPathComponent) }) == true else {
            throw Failure("Missing retained filename")
        }
    } else {
        for attempt in 1...2 {
            try waitFor("Export did not end") { lib.job == nil }
            guard try manager.contentsOfDirectory(atPath: folder.path).isEmpty,
                  lib.exportSummary?.groups.first?.reason == "The destination changed during export." else {
                throw Failure("Redirected export on attempt \(attempt)")
            }
            if attempt == 1 { lib.retryExport() }
        }
    }
    return true
}

@MainActor private func checkReopenedRAW(_ root: URL) throws {
    let file = root.appending(path: "Offline.flowstate")
    let old = try Project.open(file, cache: root, create: true, rendering: 3)
    let first = try workspacePhoto(root.appending(path: "other.jpg"), bytes: Data([42]), version: 3)
    var raw = try workspacePhoto(root.appending(path: "absent.dng"), bytes: Data([43]), version: 3)
    raw.edits.basic = BasicEdits()
    raw.edits.basic?.shadows = 40
    raw.snapshots = [.init(name: "Original edit", edits: raw.edits)]
    try old.save([first, raw])
    let picture = PreviewKey.picture(edits: try PreviewKey.json(raw.edits), defaults: try PreviewKey.json(PreviewKey.defaults))
    guard let name = PreviewKey(digest: raw.digest, version: 3, decoder: "raw", picture: picture).file else {
        throw Failure("Missing saved RAW key")
    }
    try workspaceJPEG().write(to: old.previews.appending(path: name))
    func reopen() throws -> Library { try Library(project: Project.open(file, cache: root)) }
    let upgraded = try reopen()
    upgraded.showUpdated()
    guard upgraded.current == raw.id, upgraded.visible.count == 1 else { throw Failure("Wrong upgrade selection") }
    let undo = UndoManager()
    upgraded.undo = undo
    undo.groupsByEvent = false
    undo.beginUndoGrouping()
    upgraded.askToRemove()
    upgraded.confirmRemoval()
    undo.endUndoGrouping()
    guard try upgraded.project.savedPhotos().map(\.id) == [first.id] else { throw Failure("Removal failed after upgrade") }
    undo.undo()
    guard upgraded.current == raw.id, upgraded.visible.map(\.id) == [raw.id],
          let saved = try upgraded.project.savedPhotos().last, saved.id == raw.id, saved.edits == raw.edits,
          saved.rendering?.earlier?.version == 3, saved.snapshots?.first?.id == raw.snapshots?.first?.id else {
        throw Failure("Undo lost the upgraded photo, its snapshot or its place in After update")
    }
    print("PASS Undo restores the removed 0.3.0 photo and its earlier edit after upgrade")

    upgraded.scope = .all
    upgraded.send(.develop)
    upgraded.savePosition()
    let lib = try reopen()
    lib.showOriginalIssues([raw.url: .offline])
    guard lib.develop, lib.selected == [raw.id], let active = lib.active, active.id == raw.id else {
        throw Failure("Reopening missed the offline RAW")
    }
    var result: Result<Imaging.Preview, Error>?
    Task {
        do { result = .success(try await lib.viewer.load(active, edge: 2048)) }
        catch { result = .failure(error) }
    }
    try waitFor("Offline preview did not load") { result != nil }
    guard let preview = try result?.get(), preview.outdated, preview.image.width == 24, preview.image.height == 16 else {
        throw Failure("Lost the earlier RAW preview after reopening")
    }
    print("PASS Develop reopens the offline RAW with its saved 0.3.0 preview")
}

private enum GridRead: String { case late, interrupted, both }

@MainActor private func checkGridRetry(_ root: URL, _ failure: GridRead) throws -> Bool {
    guard hasSession else { return false }
    let late = failure != .interrupted
    let folder = root.appending(path: "Grid read " + failure.rawValue)
    let lib = try localLibrary(folder), photo = lib.photos[1], url = photo.url
    lib.change([photo.id]) { $0.edits.exposure = 1 }
    let bytes = try Data(contentsOf: url), stamp = try FileStamp(url)
    if late { try bytes.prefix(8).write(to: url) }
    let previous = PhotoBudget.transferred, first = OSAllocatedUnfairLock(initialState: true)
    defer { PhotoBudget.transferred = previous }
    PhotoBudget.transferred = { count in
        if late && count == 8 { try? bytes.write(to: url, options: .atomic) }
        guard failure != .late, count == bytes.count, first.withLock({ let was = $0; $0 = false; return was }) else { return }
        // Lose this read without changing the file or its stamp.
        let done = DispatchSemaphore(value: 0)
        Task { await PhotoBudget.unmounted(folder); done.signal() }
        _ = done.wait(timeout: .now() + 5)
    }
    let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: 200, height: 150), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    func tile(_ revision: Int) -> FrameView { FrameView(engine: lib.viewer, photo: lib.photos[1], edge: 640, originalRevision: revision) }
    let host = NSHostingView(rootView: tile(1))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try waitFor("The first JPEG read did not fail") { !lib.viewer.canEdit(photo, issue: nil) }
    let spoken = SpokenView(reading: window)
    try waitFor("Grid did not show the failure") { spoken.contains("Preview unavailable") || spoken.texts.contains("Preview unavailable") }
    let current = try FileStamp(url)
    guard try Data(contentsOf: url) == bytes, late || current == stamp else { throw Failure("Wrong file after interruption") }
    host.rootView = tile(2)
    host.layoutSubtreeIfNeeded()
    if failure == .both {
        try waitFor("The complete JPEG was not read") { !first.withLock { $0 } }
        let start = ContinuousClock.now
        try waitFor("The interrupted read did not settle") { start.duration(to: .now) > .milliseconds(200) }
        guard try FileStamp(url) == current, !lib.viewer.canEdit(photo, issue: nil) else { throw Failure("Expected the full JPEG read to fail") }
        host.rootView = tile(3)
        host.layoutSubtreeIfNeeded()
    }
    try waitFor("Grid kept a failed read after the next check") {
        lib.viewer.cachedThumbnail(lib.photos[1]) != nil && lib.viewer.canEdit(photo, issue: nil)
    }
    let stage = try Stage(lib)
    defer { stage.close() }
    try stage.key(9, "v")
    try stage.click("Copy…")
    try stage.click("Modified")
    try stage.click("Copy")
    try stage.key(5, "g")
    lib.select(lib.photos[1])
    try stage.key(9, "V", [.command, .shift])
    guard try lib.project.savedPhotos()[1].edits.profile.isMonochrome else { throw Failure("Paste skipped the recovered JPEG") }
    return true
}

@MainActor private func checkRestoredTile(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let folder = root.appending(path: "Returned JPEG")
    let project = try Project.fixture(at: folder)
    let url = folder.appending(path: "Frame.jpg"), bytes = try workspaceJPEG()
    var photo = try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
    photo.edits.exposure = 1
    try project.save([photo])
    try bytes.prefix(8).write(to: url)
    let lib = try Library(project: project)
    let stage = try Stage(lib)
    defer { stage.close() }
    try waitFor("Grid missed the incomplete original") {
        lib.issue(for: photo) != nil && !lib.viewer.canEdit(photo, issue: nil)
    }
    try bytes.write(to: url, options: .atomic)
    lib.monitor?.request()
    try waitFor("Grid did not recover from one failed JPEG read") {
        lib.issue(for: photo) == nil && lib.viewer.cachedThumbnail(photo) != nil && lib.viewer.canEdit(photo, issue: nil)
    }
    return true
}

/// Pictures that a RAW has only in memory or shares with a copy. The files here can't be developed.
@MainActor private func checkSavedPictures(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Saved pictures"), bytes = Data("no picture".utf8), file = folder.appending(path: "raw.dng")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var raw = try workspacePhoto(file, bytes: bytes, width: 24, height: 16)
    raw.edits = raw.initialEdits
    func run(_ what: String, _ work: @escaping @MainActor () async throws -> Void) throws {
        var result: Result<Void, Error>?
        Task { do { result = .success(try await work()) } catch { result = .failure(error) } }
        try waitFor(what) { result != nil }
        try result?.get()
    }

    // The picture from 0.5.2, while the drive is away.
    let project = try Project.fixture(at: folder.appending(path: "Project"))
    try project.save([raw])
    let lib = try Library(project: project)
    guard let name = lib.viewer.engineProxy(raw) else { throw Failure("Missing preview name") }
    let old = URL(fileURLWithPath: name.path.replacingOccurrences(of: ".raw2.", with: ".raw."))
    guard old != name else { throw Failure("0.5.2 used the same name") }
    try workspaceJPEG().write(to: old)
    lib.showOriginalIssues([file: .offline])
    try run("Loupe did not read its picture") { await lib.viewer.prepareLoupe(raw, native: false) }
    guard lib.viewer.loupePreview(raw, native: false)?.image.width == 24 else { throw Failure("Loupe has no picture while the drive is away") }
    try bytes.write(to: file)
    lib.showOriginalIssues([:])
    guard lib.viewer.loupePreview(raw, native: false) == nil else { throw Failure("Loupe keeps the picture from 0.5.2 after the drive is back") }

    // The tile of a copy finds the picture of the photo in memory.
    let engine = Imaging(previews: folder.appending(path: "Shared"), alone: { true })
    try FileManager.default.createDirectory(at: folder.appending(path: "Shared"), withIntermediateDirectories: true)
    var edited = raw, later = raw
    edited.edits.exposure = 1
    later.edits.exposure = 2
    guard let unedited = engine.engineProxy(raw), let shared = engine.engineProxy(edited), let next = engine.engineProxy(later) else { throw Failure("Missing preview name") }
    for url in [unedited, shared, next] { try workspaceJPEG().write(to: url) }
    engine.show(shared, for: edited, new: true)
    try run("The photo has no tile") { _ = try await engine.thumbnail(edited) }
    let copy = edited.copyVersion()
    guard engine.cachedPreview(copy, edge: 640) != nil else { throw Failure("The copy finds no picture in memory") }
    let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: 200, height: 150), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: FrameView(engine: engine, photo: copy, edge: 640))
    defer { window.close() }
    window.contentView?.layoutSubtreeIfNeeded()
    let settled = ContinuousClock.now
    try waitFor("The tile did not appear") { settled.duration(to: .now) > .milliseconds(500) }
    engine.show(next, for: later, new: true)
    guard FileManager.default.fileExists(atPath: shared.path) else { throw Failure("An edit of the photo deletes the preview its copy shows") }

    // The tile of a JPEG without a saved picture, while its drive is away and after it is back.
    let source = folder.appending(path: "away.jpg"), jpeg = try workspaceJPEG()
    var lost = try workspacePhoto(source, bytes: jpeg, width: 24, height: 16)
    lost.edits.exposure = 1
    func tile(_ revision: Int) -> FrameView { FrameView(engine: engine, photo: lost, edge: 640, originalRevision: revision) }
    let host = NSHostingView(rootView: tile(0))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let gone = ContinuousClock.now
    try waitFor("The tile did not settle") { gone.duration(to: .now) > .milliseconds(500) }
    guard engine.cachedPreview(lost, edge: 640) == nil else { throw Failure("The tile drew a photo that is away") }
    for revision in 1...2 {
        host.rootView = tile(revision)
        host.layoutSubtreeIfNeeded()
        try run("Checking an absent drive") { try await Task.sleep(for: .milliseconds(100)) }
    }
    try jpeg.write(to: source)
    // Another version can have drawn the same edits while this tile still shows the failure.
    let returned = lost.copyVersion(), spoken = SpokenView(reading: window)
    try run("The copy did not draw the reconnected JPEG") { _ = try await engine.thumbnail(returned) }
    guard engine.cachedThumbnail(lost) != nil, !engine.canEdit(lost, issue: nil) else { throw Failure("Expected a shared tile after a failed read") }
    host.rootView = tile(3)
    host.layoutSubtreeIfNeeded()
    try waitFor("Grid kept the failure after another copy supplied the picture") {
        engine.canEdit(lost, issue: nil) && !spoken.contains("Preview unavailable") && !spoken.texts.contains("Preview unavailable")
    }

    // The grid saves that tile, one for each edit it stops at, and a copy keeps its own.
    let previews = folder.appending(path: "Shared")
    func tiles() throws -> Set<String> {
        try Set(FileManager.default.contentsOfDirectory(atPath: previews.path).filter {
            $0.hasPrefix(lost.digest) && $0.contains(".grid_edits_") && $0.hasSuffix(".jpg")
        })
    }
    try waitFor("The grid saves no picture of an edited JPEG") { (try? tiles().count) == 1 }
    let first = try tiles(), twin = lost.copyVersion()
    host.rootView = FrameView(engine: engine, photo: twin, edge: 640)
    try run("The copy has no tile") { try await Task.sleep(for: .milliseconds(200)); await engine.tilesSaved() }
    // A busy Mac can take longer than a slider that stopped. Only a quick round counts.
    for round in 1...5 {
        try run("The grid is still saving") { await engine.tilesSaved() }
        let before = try tiles(), start = ContinuousClock.now
        for step in 1...5 {
            lost.edits.exposure = 1 + Double(round) / 5 + Double(step) / 50
            host.rootView = tile(1)
            try run("The slider stopped") { try await Task.sleep(for: .milliseconds(60)) }
        }
        let same = try tiles() == before
        guard start.duration(to: .now) < .milliseconds(550) else {
            if round == 5 { print("SKIP Grid writes during a slider drag: all five rounds took at least 550 ms") }
            continue
        }
        guard same else { throw Failure("The grid saves a picture while a slider moves") }
        break
    }
    try waitFor("The grid draws no finished picture after a slider stops") { engine.cachedThumbnail(lost)?.settled == true }
    try run("The grid is still saving") { await engine.tilesSaved() }
    guard try tiles().isSuperset(of: first) else { throw Failure("An edit deletes the picture that a copy in Grid shows") }
    guard try tiles().count == 2 else { throw Failure("The grid saves \(try tiles().count - 1) pictures for one slider") }

    let reads = OSAllocatedUnfairLock(initialState: 0)
    // An intact file can still be undecodable. Checking other originals must not keep reading it.
    do {
        let url = folder.appending(path: "Broken.jpg"), bad = Data(repeating: 7, count: 731)
        try bad.write(to: url)
        let broken = try workspacePhoto(url, bytes: bad, width: 24, height: 16)
        let previous = PhotoBudget.transferred
        PhotoBudget.transferred = { count in if count == bad.count { reads.withLock { $0 += 1 } } }
        defer { PhotoBudget.transferred = previous }
        for revision in 0...10 {
            host.rootView = FrameView(engine: engine, photo: broken, edge: 640, originalRevision: revision)
            host.layoutSubtreeIfNeeded()
            try run("Grid checking the same broken file") { try await Task.sleep(for: .milliseconds(50)) }
        }
    }

    try FileManager.default.removeItem(at: source)
    let asks = OSAllocatedUnfairLock(initialState: 0), previous = PhotoBudget.asking
    let resume = DispatchSemaphore(value: 0)
    defer { PhotoBudget.asking = previous; resume.signal() }
    PhotoBudget.asking = { url in
        guard url == source else { return }
        asks.withLock { $0 += 1 }
        _ = resume.wait(timeout: .now() + 5)
    }
    let restarted = Imaging(previews: previews, alone: { true })
    let reopened = NSHostingView(rootView: FrameView(engine: restarted, photo: lost, edge: 640))
    window.contentView = reopened
    reopened.layoutSubtreeIfNeeded()
    try waitFor("The grid lost the edited JPEG after a restart without its drive") {
        restarted.cachedThumbnail(lost)?.settled == true || asks.withLock { $0 > 0 }
    }
    guard asks.withLock({ $0 == 0 }) else { throw Failure("Grid waited for the original instead of drawing its saved preview") }
    let count = reads.withLock { $0 }
    guard (1...3).contains(count) else { throw Failure("Grid read the same broken JPEG \(count) times") }
    return true
}

@MainActor private func checkStalledReopen(_ root: URL) throws -> Bool {
    // Hold the project read at SQLite, without a real stalled volume.
    let folder = root.appending(path: "Delayed")
    let db = try Project.fixture(at: folder)
    let photos = try (1...2).map { try workspacePhoto(folder.appending(path: "\($0).jpg"), bytes: Data([UInt8($0)])) }
    try db.save(photos)
    let last = try Library(project: db)
    last.select(photos[1])
    last.send(.develop)
    last.savePosition()
    let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", folder.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) }
        else { unsetenv("FLOWSTATE_HOME") }
    }
    let current = try Library(project: Project.fixture(at: root.appending(path: "Current")))
    let projects = Projects(library: current)
    var writer: OpaquePointer?
    defer { sqlite3_close(writer) }
    guard sqlite3_open(folder.appending(path: "Shoot.flowstate").path, &writer) == SQLITE_OK,
          sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot hold project open") }
    projects.open(db.file)
    try nextTurn("The window did not respond while the catalogue was locked")
    guard projects.opening else { throw Failure("Blocked project read held the window") }
    projects.stopOpening()
    guard !projects.busy, projects.library === current, sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else {
        throw Failure("Stopping a blocked open replaced the current project")
    }
    projects.open(db.file)
    try waitFor("Reopen did not finish after the drive returned") { !projects.opening }
    guard let lib = projects.library, lib.develop, lib.current == photos[1].id,
          lib.cull(.rate(5, advance: false)), try lib.project.savedPhotos().map(\.rating) == [0, 5] else {
        throw Failure("Retry lost Develop or rated the wrong photo")
    }
    return true
}

@MainActor private func checkStalledExport(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Blocked")
    let project = try Project.fixture(at: folder)
    let jpeg = try workspaceJPEG()
    let photos = try ["first", "next"].map { name in
        let file = root.appending(path: name + ".jpg")
        try jpeg.write(to: file)
        return try workspacePhoto(file, bytes: jpeg, width: 24, height: 16)
    }
    // No audit result yet. A file probe would incorrectly skip these originals.
    let raws = try (0..<200).map { index in
        try workspacePhoto(folder.appending(path: "\(index).dng"), bytes: Data([UInt8(index)]), version: 3)
    }
    try project.save(photos + raws)
    let lib = try Library(project: project)
    lib.cancelPresentation()
    let first = folder.appending(path: photos[0].name)
    try Data([1]).write(to: first)
    let release = DispatchSemaphore(value: 0), asleep = DispatchSemaphore(value: 0)
    defer { release.signal(); asleep.signal() }
    let delay = OSAllocatedUnfairLock<Duration?>(initialState: nil)
    let expired = OSAllocatedUnfairLock(initialState: false)
    Task {
        var options = ExportOptions()
        options.conflict = .replace
        do {
            let batch = try await lib.worker.prepareExport(photos, project: photos, folder: folder, options: options) { previous in
                let start = ContinuousClock.now
                DispatchQueue.main.async { delay.withLock { $0 = start.duration(to: .now) } }
                // The job also reads from this drive. Stop ends that read, but not the replacement.
                let read = Task {
                    try? await PhotoBudget.reading(previous) {
                        Task { await PhotoBudget.simulateSilence(.seconds(4)) }
                        _ = asleep.wait(timeout: .now() + 30)
                    }
                }
                for _ in 0..<30 {
                    if Task.isCancelled { read.cancel() }
                    if release.wait(timeout: .now() + 1) == .success {
                        return try FileManager.default.removeItem(at: previous)
                    }
                }
                expired.withLock { $0 = true }
                throw Failure("Window did not release the replacement")
            }
            lib.export(batch)
            lib.confirmReplacement()
        } catch { lib.error = error.localizedDescription }
    }
    try waitFor("Replacement did not start") { delay.withLock { $0 != nil } || lib.error != nil }
    guard let delay = delay.withLock({ $0 }) else { throw Failure(lib.error ?? "Replacement failed") }
    // Scripts/check-response.sh enforces the latency limits on an idle machine.
    print("Response Replace \(delay / .milliseconds(1)) ms")
    let undo = UndoManager()
    lib.undo = undo
    undo.groupsByEvent = false
    undo.beginUndoGrouping()
    lib.change([photos[0].id]) { $0.edits.exposure = 2 }
    undo.endUndoGrouping()
    undo.undo()
    guard lib.photos[0].edits == photos[0].edits else { throw Failure("Undo blocked by replacement") }
    undo.beginUndoGrouping()
    lib.change([photos[0].id]) { $0.edits.exposure = 1 }
    undo.endUndoGrouping()
    _ = try lib.project.afterSaves()
    guard try Project.fixture(at: folder).load().first(where: { $0.id == photos[0].id })?.edits.exposure == 1 else {
        throw Failure("Edit blocked by replacement")
    }
    lib.select(lib.photos[0])
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.exposure])
    lib.select(raws[0])
    lib.selected = Set(raws.map(\.id))
    let paste = ContinuousClock.now
    var response: Duration?
    DispatchQueue.main.async { response = paste.duration(to: .now) }
    undo.beginUndoGrouping()
    lib.paste()
    undo.endUndoGrouping()
    try waitFor("Paste blocked the window") { response != nil }
    if let response { print("Response Paste \(response / .milliseconds(1)) ms") }
    let saved = try project.savedPhotos().filter(\.isRaw)
    guard saved.count == 200, saved.allSatisfy({ $0.rendering?.earlier?.version == 3 && $0.edits.exposure == 1 }) else {
        throw Failure("Paste missed upgraded RAWs while the drive was blocked")
    }
    guard let job = lib.job else { throw Failure("Missing export job") }
    try waitFor("Export does not name the drive") { lib.waitingForDrive == "Waiting for this Mac" }
    let start = ContinuousClock.now
    lib.stopJob()
    print("Response Stop \(start.duration(to: .now) / .milliseconds(1)) ms")
    guard job.isCancelled else { throw Failure("Stop did not cancel the stalled job") }
    try waitFor("Stop waited for a drive that says nothing") { lib.job == nil }
    guard lib.status == "The drive isn’t responding. The state of first.jpg is unknown. Check before trying again. 0 photos exported.",
          lib.exporting == [photos[0].id: .unfinished, photos[1].id: .unfinished] else {
        throw Failure("After Stop on a silent drive: \(lib.status), \(lib.exporting)")
    }
    let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", root.appending(path: "BlockedSwitch").path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) }
        else { unsetenv("FLOWSTATE_HOME") }
    }
    let otherProject = try Project.fixture(at: root.appending(path: "BlockedSwitch"))
    let projects = Projects(library: lib)
    try waitFor("Cannot switch projects while the drive is blocked") { !projects.busy }
    projects.open(otherProject.file)
    try waitFor("Cannot close the old project") { !projects.opening }
    guard let next = projects.library, next !== lib else { throw Failure("The next project did not open") }
    guard lib.exportSummary == nil else { throw Failure("Unverified export reported") }
    // With one slot even a tiny local export has to wait if Trash still owns it.
    PhotoBudget.memoryPressure(true)
    defer { PhotoBudget.memoryPressure(false) }
    let local = root.appending(path: "Local")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    var delivered: Result<[DeliveryReport], Error>?
    Task {
        do {
            let viewer = next.worker
            let plan = try await viewer.prepareExport([photos[1]], project: photos, folder: local, options: ExportOptions())
            delivered = .success(try await viewer.export(plan))
        } catch { delivered = .failure(error) }
    }
    try waitFor("Trash blocked the next export") { delivered != nil }
    guard try delivered?.get().first?.written == [local.appending(path: photos[1].name)] else {
        throw Failure("Missing local export")
    }
    var search: Result<OriginalSearch, Error>?
    Task {
        await job.value
        do {
            // Switching sealed the old writer. Inspect the result as a new reader.
            let reopened = try Project.fixture(at: folder)
            search = .success(try await Project.Journal(reopened).findOriginal(first, in: photos, engine: lib.viewer))
        }
        catch { search = .failure(error) }
    }
    release.signal()
    try waitFor("Replacement did not finish") { search != nil }
    guard !expired.withLock({ $0 }) else { throw Failure("Window did not release the replacement within 30 s") }
    guard lib.exportSummary == nil, try search?.get().matches.contains(where: { $0.exact }) == false,
          !FileManager.default.fileExists(atPath: folder.appending(path: photos[1].name).path),
          try project.savedPhotos().first(where: { $0.id == photos[0].id })?.edits.exposure == 1 else {
        throw Failure("Cancelled export wrote another file or lost a newer edit")
    }
    return true
}

/// FLOWSTATE_TEST_PHOTOS names a folder with at least 12 photos to export instead of the one in the app.
@MainActor private func checkQuitting(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, total = 12
    let folder = root.appending(path: "Quitting")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    var sources = [URL]()
    if let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_PHOTOS"] {
        sources = try manager.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jpg" }.sorted { $0.path < $1.path }
    } else if let photo = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg") {
        sources = Array(repeating: photo, count: total)
    }
    guard sources.count >= total else { throw Failure("Not enough photos to export") }
    let originals = try sources.prefix(total).enumerated().map { index, source in
        let url = folder.appending(path: "photo-\(index + 1).jpg")
        try manager.copyItem(at: source, to: url)
        return url
    }
    let project = try Project.fixture(at: folder.appending(path: "Catalogue"))
    let lib = try Library(project: project)
    try project.save(result("Reading the photos") { [worker = lib.worker] in
        var photos = [Photo]()
        for url in originals { photos.append(try await worker.ingest(url)) }
        return photos
    })
    let library = try Library(project: project), projects = Projects(library: library)
    library.selected = Set(library.photos.map(\.id))

    /// Quits once and returns the question and whether macOS would end the app.
    func quit(_ library: Library, _ projects: Projects, answer: Bool, limit: Duration = .seconds(30)) throws -> (asked: [String], ends: Bool) {
        let quitting = Quitting()
        var asked = [String](), ended = false
        quitting.projects = projects
        quitting.limit = limit
        quitting.ask = { alert in
            asked = [alert.messageText, alert.informativeText] + alert.buttons.map(\.title)
            return answer
        }
        quitting.end = { ended = $0 }
        switch quitting.applicationShouldTerminate(NSApplication.shared) {
        case .terminateNow: return (asked, true)
        case .terminateCancel: return (asked, false)
        default:
            try waitFor("Quit never ended") { ended }
            return (asked, true)
        }
    }
    func destination(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    func files(_ folder: URL) throws -> [String] { try manager.contentsOfDirectory(atPath: folder.path) }
    func export(to folder: URL) throws {
        var options = ExportOptions()
        options.format = .tiff
        library.export(try result("Export plan") { [options] in
            try await library.worker.prepareExport(library.selection, project: library.photos, folder: folder, options: options)
        })
    }
    func whole(_ folder: URL) throws -> Int {
        let names = try files(folder)
        for name in names {
            guard !name.hasPrefix("."), let source = CGImageSourceCreateWithURL(folder.appending(path: name) as CFURL, nil),
                  CGImageSourceCreateImageAtIndex(source, 0, nil)?.dataProvider?.data != nil else { throw Failure("Quit left \(name)") }
        }
        return names.count
    }

    for (work, text) in [(UnfinishedWork(kind: .importing, left: 3, total: PhotoCount(files: 3, pairs: 1)), "2 photos, 3 files still to import."),
                         (UnfinishedWork(kind: .importing, left: 1, total: PhotoCount(files: 3, pairs: 1)), "1 of 3 files hasn’t been imported yet."),
                         (UnfinishedWork(left: 1, total: PhotoCount(files: 1, pairs: 0)), "1 photo hasn’t been exported yet."),
                         (UnfinishedWork(left: 1, total: PhotoCount(files: 12, pairs: 0)), "1 of 12 photos hasn’t been exported yet."),
                         (UnfinishedWork(left: 7, total: PhotoCount(files: 12, pairs: 0)), "7 of 12 photos haven’t been exported yet."),
                         (UnfinishedWork(kind: .importing, left: 12, total: PhotoCount(files: 12, pairs: 0)), "12 photos haven’t been imported yet.")] {
        guard work.question.informativeText == text else { throw Failure("Question before quitting: \(work.question.informativeText)") }
    }
    guard try quit(library, projects, answer: false) == ([], true) else { throw Failure("Quitting asks without an export") }

    // One file a crash left behind, one that another flowstate is still writing, one that could be anybody's.
    let kept = try destination("Kept")
    let names = [".flowstate-\(UUID().uuidString).partial", ".flowstate-\(UUID().uuidString).partial", ".\(UUID().uuidString)"]
    for name in names { try Data([1]).write(to: kept.appending(path: name)) }
    let writing = open(kept.appending(path: names[1]).path, O_RDONLY)
    guard flock(writing, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Cannot lock the test file") }
    try export(to: kept)
    try waitFor("No photo was exported") { library.unfinished?.left ?? total < total }
    let left = library.unfinished?.left ?? 0
    guard try quit(library, projects, answer: false) == (["Quit while exporting?", UnfinishedWork(left: left, total: PhotoCount(files: total, pairs: 0)).question.informativeText,
                                                          "Keep Exporting", "Quit"], false) else { throw Failure("Keep Exporting") }
    try waitFor("The export did not go on") { library.job == nil }
    close(writing)
    let hidden = try files(kept).filter { $0.hasPrefix(".") }
    guard Set(hidden) == Set(names[1...]) else { throw Failure("Hidden files after an export: \(hidden)") }
    for name in hidden { try manager.removeItem(at: kept.appending(path: name)) }
    guard try whole(kept) == total, library.exportSummary == nil else { throw Failure("Keep Exporting lost photos") }
    guard try quit(library, projects, answer: false) == ([], true) else { throw Failure("Quitting asks after an export") }

    // Quit as a file is being written, each time with one more finished. Export Again takes the same way out.
    // Each file that is being written can still be finished, near the end all of them.
    let atOnce = try result("Export plan") {
        try await library.worker.prepareExport(library.selection, project: library.photos, folder: folder, options: ExportOptions()).workers(memory: library.worker.memory)
    }
    var cutShort = 0
    for attempt in 0..<4 {
        let place = try destination("Quit \(attempt)")
        if attempt == 3 {
            library.previousExport = try result("Export plan") {
                try await library.worker.prepareExport(library.selection, project: library.photos, folder: place, options: ExportOptions())
            }.previous
            library.exportAgain()
        } else { try export(to: place) }
        try waitFor("Never writing a file after \(attempt) finished") {
            let hidden = try files(place).map { $0.hasPrefix(".") }
            return hidden.contains(true) && hidden.count { !$0 } >= attempt
        }
        let left = library.unfinished?.left ?? 0
        let answer = try quit(library, projects, answer: true)
        let count = try whole(place)
        guard answer.asked.count == 4, answer.ends, library.job == nil, count >= attempt, count <= total - left + atOnce else {
            throw Failure("Quit ends with \(count) files, asked \(answer.asked), \(atOnce) at once")
        }
        if count < total { cutShort += 1 }
        library.cancelPresentation()
    }
    guard cutShort > 0 else { throw Failure("Quit never came before the end of an export") }

    // Copying in from a card stops the same way.
    let copies = try destination("Copies")
    let importer = try Library(project: Project.fixture(at: folder.appending(path: "Import"))), importing = Projects(library: importer)
    importer.ingest(originals, destination: copies, photographer: "")
    try waitFor("Nothing was copied") { try !files(copies).isEmpty }
    guard try quit(importer, importing, answer: true).asked.first == "Quit while importing?", importer.job == nil,
          try whole(copies) < total else { throw Failure("Quit while copying") }

    let arrivals = try destination("Arrivals"), reviewed = try destination("Reviewed")
    // Copy skips identical photos. Data after the end of a JPEG tells these apart.
    for (i, original) in originals.enumerated() {
        try (Data(contentsOf: original) + Data([UInt8(i)])).write(to: arrivals.appending(path: original.lastPathComponent))
    }
    // Adding photos where they are takes as long on a big folder. The folder is tracked, so the rest comes back.
    let shots = try manager.contentsOfDirectory(at: arrivals, includingPropertiesForKeys: nil), projectHome = folder.appending(path: "Adding")
    let adder = try Library(project: Project.fixture(at: projectHome)), adding = Projects(library: adder)
    defer { adder.stopMonitoring() }
    adder.ingest(shots, destination: nil, photographer: "", tracking: arrivals)
    try waitFor("Nothing was added") { adder.status.hasPrefix("Adding") && !adder.status.hasPrefix("Adding 1 ") }
    guard try quit(adder, adding, answer: false).asked.contains(where: { $0.hasSuffix("haven’t been imported yet.") }), adder.job != nil else { throw Failure("Quit during Add does not ask") }
    guard try quit(adder, adding, answer: true).ends, adder.job == nil, try Project.fixture(at: projectHome).trackedFolders().map(\.path) == [arrivals.path] else {
        throw Failure("Quit during Add forgets the folder to track")
    }
    let added = try Project.fixture(at: projectHome).load().count
    adder.monitor?.resume()
    try waitFor("The rest does not wait for review: \(adder.newPhotos.count) of \(total - added)") { !adder.scanningFolders && adder.newPhotos.count == total - added }

    // A review is one batch. It keeps asking until that batch is in the project, and quitting keeps the checked copies.
    let reviewer = try Library(project: Project.fixture(at: folder.appending(path: "Review"))), reviewing = Projects(library: reviewer)
    defer { reviewer.stopMonitoring() }
    reviewer.trackFolder(arrivals)
    try waitFor("The folder is not tracked") { reviewer.job == nil }
    reviewer.monitor?.resume()
    try waitFor("New photos did not reach review") { !reviewer.scanningFolders && reviewer.newPhotos.count == total }
    reviewer.ingest(reviewer.newPhotos, destination: reviewed, photographer: "", reviewing: true)
    try waitFor("The review did not open its copies") {
        reviewer.status.hasPrefix("Opening") && !["Opening 1 ", "Opening 2 "].contains(where: reviewer.status.hasPrefix)
    }
    let question = UnfinishedWork(kind: .importing, left: total, total: PhotoCount(files: total, pairs: 0)).question.informativeText
    guard try quit(reviewer, reviewing, answer: false).asked.dropFirst().first == question, reviewer.job != nil else {
        throw Failure("Quitting counts a review that is not saved yet")
    }
    guard try quit(reviewer, reviewing, answer: true).asked.count == 4, reviewer.job == nil else { throw Failure("Quit during a review") }
    let saved = try Project.fixture(at: folder.appending(path: "Review")).load()
    guard try whole(reviewed) == total, saved.count >= 2, saved.count < total,
          saved.allSatisfy({ $0.url.deletingLastPathComponent().lastPathComponent == "Reviewed" }) else {
        throw Failure("Quitting during a review saved \(saved.count) of its checked copies")
    }

    // A drive that stopped responding ignores the cancellation.
    var release: CheckedContinuation<Void, Never>?
    importer.run { await withCheckedContinuation { release = $0 } }
    try waitFor("No stalled job") { release != nil }
    importer.unfinished = UnfinishedWork(left: 1, total: PhotoCount(files: 1, pairs: 0))
    guard try quit(importer, importing, answer: true, limit: .milliseconds(200)).ends, importer.job != nil else { throw Failure("A stalled drive holds up Quit") }
    release?.resume()
    try waitFor("The stalled job did not end") { importer.job == nil }
    return true
}

@MainActor private func checkExportMarks(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Exports"), originals = root.appending(path: "Originals")
    for place in [folder, originals] { try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false) }
    let jpeg = try workspaceJPEG()
    let photos = try ["one", "two"].map { try workspacePhoto(originals.appending(path: $0 + ".jpg"), bytes: jpeg, width: 24, height: 16) }
    try jpeg.write(to: photos[0].url)   // The other original is missing.
    let project = try Project.fixture(at: root.appending(path: "Marks"))
    try project.save(photos)
    let lib = try Library(project: project)
    func finish() throws {
        try waitFor("Export did not end") { lib.job == nil }
        lib.error = nil
    }
    func start(_ library: Library, _ options: ExportOptions, in destination: URL) throws {
        var result: Result<DeliveryBatch, Error>?
        Task {
            do { result = .success(try await library.worker.prepareExport(library.selection, project: library.photos, folder: destination, options: options)) }
            catch { result = .failure(error) }
        }
        try waitFor("Export preparation did not end") { result != nil }
        guard let result else { throw Failure("Export preparation did not end") }
        library.export(try result.get())
    }
    lib.selected = Set(photos.map(\.id))
    try start(lib, ExportOptions(), in: folder)
    try finish()
    guard lib.exporting == [photos[1].id: .unfinished] else { throw Failure("After a failure \(lib.exporting)") }
    lib.cancelPresentation()

    // Cancel as the queue is published, before either file can finish.
    // Otherwise a fast export could pass with only the missing original marked.
    let cancelled = root.appending(path: "Cancelled")
    try FileManager.default.createDirectory(at: cancelled, withIntermediateDirectories: false)
    _ = withObservationTracking { lib.exporting } onChange: {
        MainActor.assumeIsolated { lib.job?.cancel() }
    }
    try start(lib, ExportOptions(), in: cancelled)
    try finish()
    guard lib.exporting == [photos[0].id: .unfinished, photos[1].id: .unfinished],
          try FileManager.default.contentsOfDirectory(atPath: cancelled.path).isEmpty else {
        throw Failure("After Cancel \(lib.exporting)")
    }

    lib.cancelPresentation()
    lib.select(photos[0])
    lib.previousExport = nil
    let window = NSApp?.currentEvent?.window ?? NSApp?.keyWindow
    let state = "job \(lib.job != nil), presenting \(lib.presenting), error \(lib.error as Any), summary \(lib.exportSummary != nil), draft \(lib.draft != nil), selected \(lib.selected.count), event \(String(describing: NSApp?.currentEvent?.type.rawValue)), window \(String(describing: window?.title)) first \(String(describing: window?.firstResponder)), stored \(lib.previousExport != nil)"
    lib.exportAgain()
    guard lib.sheet == .export, lib.job == nil else { throw Failure("Export Again guessed a destination. Before: \(state). After: sheet \(String(describing: lib.sheet)), job \(lib.job != nil)") }
    lib.cancelPresentation()

    // Start without a conflict. Repeat with the other photo, then with the same one.
    try jpeg.write(to: photos[1].url)
    var repeatOptions = ExportOptions()
    repeatOptions.conflict = .replace
    repeatOptions.longEdge = 12
    repeatOptions.format = .tiff
    try start(lib, repeatOptions, in: folder)
    try finish()
    guard lib.exportedFolder?.path == folder.path, !lib.presenting else { throw Failure("TIFF export did not finish") }
    lib.select(photos[1])
    lib.exportAgain()
    lib.select(photos[0])
    try finish()
    let second = folder.appending(path: "two.tif")
    guard let image = NSBitmapImageRep(data: try Data(contentsOf: second)), image.pixelsWide == 12, image.bitsPerSample == 16,
          !lib.presenting else { throw Failure("Export Again lost the selection, folder, size or format") }
    let first = folder.appending(path: "one.tif")
    try Data([42]).write(to: first)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    undo.beginUndoGrouping()
    lib.createCopy()
    undo.endUndoGrouping()
    lib.exportAgain()
    try finish()
    guard lib.replacement?.replacements == ["one.tif"], try Data(contentsOf: first) == Data([42]) else {
        throw Failure("Export Again replaced a file without confirmation")
    }
    undo.undo()
    guard lib.error == "Finish exporting first", try project.savedPhotos().count == 3 else {
        throw Failure("Undo removed the photo awaiting confirmation")
    }
    lib.cancelPresentation()
    lib.cancelPresentation()
    undo.undo()
    guard try project.savedPhotos().count == 2, lib.active?.id == photos[0].id else { throw Failure("Lost Undo after cancellation") }
    lib.undo = nil

    // A replacement may have become an original since Export Again prepared
    // the batch. Recheck the live project on confirmation and on retry.
    let store = try Project.fixture(at: root.appending(path: "Repeat"))
    try store.save([photos[0]])
    let repeating = try Library(project: store)
    undo.removeAllActions()
    repeating.undo = undo
    repeating.select(photos[0])
    undo.beginUndoGrouping()
    repeating.createCopy()
    undo.endUndoGrouping()
    guard let copy = repeating.active, copy.virtualCopy != nil else { throw Failure("Missing copy") }
    repeating.select(photos[0])
    func blockedUndo() throws {
        undo.undo()
        guard repeating.error == "Finish exporting first", try store.savedPhotos().contains(where: { $0.id == copy.id }) else {
            throw Failure("Undo removed a copy during export")
        }
        repeating.cancelPresentation()
    }
    repeating.exportAgain()
    try blockedUndo()
    try waitFor("Export Again did not prepare") { repeating.job == nil }
    let protected = try workspacePhoto(first, bytes: Data([42]))
    try store.save([protected])
    for attempt in 0...1 {
        if attempt == 1 {
            repeating.retryExport()
            try waitFor("Retry did not ask") { repeating.replacement != nil && repeating.job == nil }
        }
        guard repeating.replacement?.replacements == ["one.tif"] else { throw Failure("Missing replacement confirmation") }
        try blockedUndo()
        repeating.confirmReplacement()
        try blockedUndo()
        try waitFor("Replacement did not end") { repeating.job == nil }
        guard repeating.exportSummary?.groups.first?.reason == "Original photo protected.",
              try Data(contentsOf: first) == Data([42]) else { throw Failure("Replaced a restored original") }
    }
    repeating.cancelPresentation()
    undo.undo()
    guard try !store.savedPhotos().contains(where: { $0.id == copy.id }) else { throw Failure("Export lost Undo") }
    let reopened = try Library(project: store)
    reopened.select(photos[0])
    reopened.exportAgain()
    try waitFor("Export Again did not end") { reopened.job == nil }
    guard reopened.exportSummary?.details == [.init(names: ["one.tif"], reason: "Original photo protected.")],
          try Data(contentsOf: first) == Data([42]) else { throw Failure("Export Again targeted a catalogue original") }

    repeatOptions.conflict = .skip
    try start(lib, repeatOptions, in: folder)
    try finish()
    lib.cancelPresentation()
    lib.exportAgain()
    try finish()
    guard lib.exportSummary?.details.count == 1, try Data(contentsOf: first) == Data([42]) else {
        throw Failure("Export Again ignored Skip")
    }
    lib.cancelPresentation()
    repeatOptions.conflict = .number
    try start(lib, repeatOptions, in: folder)
    try finish()
    lib.exportAgain()
    try finish()
    guard !lib.presenting, FileManager.default.fileExists(atPath: folder.appending(path: "one-3.tif").path),
          try Data(contentsOf: first) == Data([42]) else { throw Failure("Export Again lost the numbered TIFF") }
    try FileManager.default.moveItem(at: folder, to: root.appending(path: "Moved exports"))
    lib.exportAgain()
    try finish()
    guard lib.sheet == .export, !FileManager.default.fileExists(atPath: folder.path) else {
        throw Failure("Export Again wrote to a missing folder")
    }
    lib.cancelPresentation()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

    // One photo, two files. The RAW copy succeeds and the JPEG cannot be rendered.
    let raw = try workspacePhoto(originals.appending(path: "three.dng"), bytes: Data([1, 2, 3]))
    try Data([1, 2, 3]).write(to: raw.url)
    let both = try Library(project: { let store = try Project.fixture(at: root.appending(path: "Both")); try store.save([raw]); return store }())
    both.selected = [raw.id]
    var options = ExportOptions()
    options.format = .both
    try start(both, options, in: folder)
    try waitFor("Paired export did not end") { both.job == nil }
    guard FileManager.default.fileExists(atPath: folder.appending(path: "three.dng").path), both.exporting == [raw.id: .unfinished] else {
        throw Failure("A RAW copy hides the JPEG that failed: \(both.exporting) \(both.status)")
    }

    // Waiting and rejected are both dim. They must not look the same.
    func draw(_ flag: Flag, _ mark: ExportMark?) throws -> [UInt8] {
        var photo = photos[0]
        photo.flag = flag
        let renderer = ImageRenderer(content: FilmstripCell(engine: lib.viewer, photo: photo, issue: nil, number: 1, current: false, selected: false,
                                                            side: 100, originalRevision: 0, export: mark).background(Color.well))
        guard let image = renderer.cgImage else { throw Failure("No filmstrip image") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        return (20..<60).flatMap { y in (30..<70).map { x in UInt8((bitmap.colorAt(x: x, y: y)?.brightnessComponent ?? 0) * 255) } }
    }
    guard try draw(.none, .waiting) != draw(.reject, nil), try draw(.none, .waiting) != draw(.none, nil) else { throw Failure("Waiting looks like rejected") }
    return true
}

/// The right panel as VoiceOver meets it.
@MainActor private func checkPanelMemory(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "Memory"))
    var photo = try workspacePhoto(root.appending(path: "memory.jpg"), bytes: Data([1]))
    photo.edits.exposure = 1
    try project.save([photo])
    let lib = try Library(project: project)
    lib.send(.develop)
    let panel = try SpokenView(PanelHost(lib: lib).environment(lib), size: CGSize(width: 300, height: 1600))
    defer { panel.close() }
    func sees(_ label: String) -> Bool { panel.contains(label) }
    try panel.press("Colour Mixer")
    try waitFor("Colour Mixer did not open") { sees("Hue") && sees("Colour Mixer Hue, Aqua") }
    try panel.press("Luminance")
    try waitFor("Luminance was not chosen") { panel.isSelected("Luminance") }
    try panel.press("Colour Grading")
    try waitFor("Colour Grading did not open") { sees("Global") }
    try panel.press("Global")
    try waitFor("Global was not chosen") { panel.isSelected("Global") }
    try panel.press("Basic")
    try waitFor("Basic did not close") { !sees("Exposure") }
    func remembered(_ when: String) throws {
        try waitFor("Panels forgotten after \(when)") {
            !sees("Exposure") && panel.isSelected("Luminance") && panel.isSelected("Global") &&
                sees("Three-way") && !panel.isSelected("Three-way")
        }
    }
    lib.send(.crop)
    try waitFor("Crop did not open") { !sees("Colour Mixer") }
    lib.send(.crop)
    try waitFor("Crop did not close") { sees("Colour Mixer") }
    try remembered("Crop")
    for (title, control) in [("Colour Mixer", "Colour Mixer Luminance, Aqua"), ("Colour Grading", "Three-way")] {
        try panel.press(title)
        try waitFor("\(title) did not close") { !sees(control) }
        try panel.press(title)
        try waitFor("\(title) did not reopen") { sees(control) }
    }
    try remembered("folding")

    try panel.press("Preview without Basic")
    guard lib.heldPanel == "Basic", sees("Preview without Basic") else { throw Failure("The eye does nothing for VoiceOver") }
    // Whatever arrives next, the press lasts until the next one.
    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
        NSApp.sendEvent(event)
    }
    guard lib.heldPanel == "Basic" else { throw Failure("The eye closes by itself") }
    try panel.press("Preview without Basic")
    guard lib.heldPanel == nil else { throw Failure("A second press does not end the preview") }
    return true
}

private struct PanelHost: View {
    let lib: Library
    var body: some View { if let photo = lib.active { Inspector(lib: lib, photo: photo) } }
}

@MainActor private func checkTargets() throws -> Bool {
    guard hasSession else { return false }
    let row = try SpokenView(SidebarRow(title: "Row", open: false, action: {}).padding(.horizontal, Style.edge), size: CGSize(width: 186, height: 40))
    defer { row.close() }
    guard row.frame("Open Row").width >= 24 else { throw Failure("Chevron target \(row.frame("Open Row"))") }
    let key = try SpokenView(Button("Key") {}.buttonStyle(ToolButtonStyle(width: 19, height: 18, reach: 3)), size: CGSize(width: 60, height: 60))
    defer { key.close() }
    guard key.frame("Key").width >= 24, key.frame("Key").height >= 24 else { throw Failure("Clipping target \(key.frame("Key"))") }
    return true
}

/// Holds a view in a window that is never shown, so VoiceOver's own calls can be made on it.
/// Counts how often its content is laid out.
private final class CountedHost<Content: View>: NSHostingView<Content> {
    var layouts = 0
    /// The checks stay in the background, where macOS asks this before a click counts. SwiftUI says no for a destructive
    /// button such as Replace, and macOS 26 then drops the click. In the app in front, nobody asks.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func layout() {
        layouts += 1
        super.layout()
    }
}

@MainActor final class SpokenView {
    private let window: NSWindow
    let host: NSView
    let layouts: () -> Int

    func views<T: NSView>(_ type: T.Type, in view: NSView? = nil) -> [T] {
        let view = view ?? host
        if let match = view as? T { return [match] }
        return view.subviews.flatMap { views(type, in: $0) }
    }

    convenience init(_ view: some View, size: CGSize) throws {
        try self.init(view, in: NSWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: .borderless, backing: .buffered, defer: false))
    }

    init(_ view: some View, in window: NSWindow) throws {
        _ = NSApplication.shared
        let counted = CountedHost(rootView: view.modifier(ChosenAppearance()))
        (host, layouts) = (counted, { counted.layouts })
        self.window = window
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // SwiftUI builds its accessibility tree only once somebody asks for it.
        NSApplication.shared.perform(Selector(("accessibilitySetValue:forAttribute:")), with: true, with: "AXEnhancedUserInterface")
        try waitFor("Empty accessibility tree") { !labels.isEmpty }
    }

    /// What a window of the running app says.
    init(reading window: NSWindow) {
        (host, layouts) = (window.contentView ?? NSView(), { 0 })
        self.window = window
        NSApplication.shared.perform(Selector(("accessibilitySetValue:forAttribute:")), with: true, with: "AXEnhancedUserInterface")
    }

    func close() { window.close() }

    // SwiftUI's elements answer these calls without declaring the protocol.
    func all() -> [NSObject] {
        host.layoutSubtreeIfNeeded()
        var found = [NSObject]()
        func collect(_ element: NSObject) {
            found.append(element)
            (read(element, "accessibilityChildren") as? [NSObject])?.forEach(collect)
        }
        collect(host)
        return found
    }

    func read(_ element: NSObject, _ name: String) -> Any? {
        element.responds(to: Selector((name))) ? element.value(forKey: name) : nil
    }

    func label(_ element: NSObject) -> String { read(element, "accessibilityLabel") as? String ?? "" }

    var labels: [String] { all().map(label).filter { !$0.isEmpty } }
    /// Plain text is a value, not a label.
    var texts: [String] { all().compactMap { read($0, "accessibilityValue") as? String } }
    func contains(_ name: String) -> Bool { all().contains { label($0) == name } }
    func frame(of element: NSObject) -> CGRect { (read(element, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero }
    func frame(_ name: String) -> CGRect { all().first { label($0) == name }.map(frame(of:)) ?? .zero }
    func isSelected(_ name: String) -> Bool {
        all().contains { label($0) == name && $0.responds(to: Selector(("isAccessibilitySelected"))) && $0.value(forKey: "accessibilitySelected") as? Bool == true }
    }
    func press(_ name: String) throws {
        let action = Selector(("accessibilityPerformPress"))
        guard let target = all().first(where: { label($0) == name && $0.responds(to: action) }), target.perform(action) != nil else {
            throw Failure("VoiceOver cannot press \(name)")
        }
    }
}

@MainActor private func checkCredits(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Credit"))
    var first = try workspacePhoto(root.appending(path: "a.jpg"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "b.jpg"), bytes: Data([2]))
    // Read two spellings from old records, including a duplicate on one photo.
    var a = try workspacePhoto(first.url, bytes: Data([1]), keywords: ["Café", "Cafe\u{301}"])
    var b = try workspacePhoto(second.url, bytes: Data([2]), keywords: ["Cafe\u{301}", "Cafe"])
    var clear = CreditEdit([a, b])
    clear.keywords = ""
    clear.apply(to: &a)
    clear.apply(to: &b)
    guard clear.shared == ["Café"], a.keywords.isEmpty, b.keywords == ["Cafe"] else {
        throw Failure("Clearing a shared keyword kept an equivalent spelling or removed a different word")
    }
    var keywords = CreditEdit([first])
    keywords.add("Proof")
    first.photographer = "Alex"
    var loaded = first
    keywords.apply(to: &loaded)
    guard loaded.photographer == "Alex", loaded.keywords == ["Proof"] else { throw Failure("Keywords erased the imported artist") }
    second.photographer = "Sam"
    first.editKeywords("Lake,Ice", replacing: [])
    second.editKeywords("Lake,Boat", replacing: [])
    try project.save([first, second])
    let lib = try Library(project: project)
    let undo = UndoManager()
    lib.undo = undo
    lib.selected = [first.id, second.id]
    lib.sheet = .credit
    var edit = CreditEdit(lib.sheetSelection)
    edit.add("Lakeside")
    guard Photo.keywords(edit.keywords) == ["Lake", "Lakeside"] else { throw Failure("Suggestion replaced Lake") }
    edit.type("Lake, Mo, Lakeside", selection: NSRange(location: 8, length: 0), suggestions: ["Lake", "Mountains"])
    edit.add("Mountains")
    guard Photo.keywords(edit.keywords) == ["Lake", "Mountains", "Lakeside"] else { throw Failure("Wrong keyword completed") }
    edit.type("Lake, Mountains, Lakeside, Ca", selection: NSRange(location: 29, length: 0), suggestions: [])
    edit.moveCaret(NSRange(location: 4, length: 0))
    edit.add("Canoe")
    let added = lib.selection.map { photo in
        var copy = photo
        edit.apply(to: &copy)
        return copy.keywords
    }
    let common = ["Lake", "Mountains", "Lakeside", "Ca", "Canoe"]
    guard added == [["Ice"] + common, ["Boat"] + common] else { throw Failure("Suggestion replaced a finished keyword") }
    edit.keywords = "Coast"
    edit.copyright = "North Press"
    lib.select(second)
    lib.change(lib.sheetTargets, edit.apply)
    lib.sheet = nil
    let saved = try project.savedPhotos()
    guard saved.map(\.photographer) == ["Alex", "Sam"], saved.allSatisfy({ $0.matches("Press Coast") }),
          saved.map(\.keywords) == [["Ice", "Coast"], ["Boat", "Coast"]] else { throw Failure("Lost individual attribution") }
    undo.undo()
    guard try project.savedPhotos().map(\.keywords) == [first.keywords, second.keywords],
          lib.photos.allSatisfy({ $0.copyright == nil }) else { throw Failure("Undo lost photo details") }
}
