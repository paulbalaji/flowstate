import SwiftUI
import FlowstateCommand
import Grain
import GrainZig

extension PhotoCount {
    static func skippedRaw(_ count: Int) -> String {
        "RAW edits skipped for " + PhotoCount(files: count, pairs: 0).short
    }

    /// Buttons can omit the detail when the full count is alongside.
    var short: String { photos.formatted() + (photos == 1 ? " photo" : " photos") }
    var label: String { pairs == 0 ? short : short + ", " + Self.fileLabel(files) }
}

@_cdecl("sg_macos_run")
@MainActor public func runMacHost() {
    if FlowstateCommand.requested {
        Task { exit(await FlowstateCommand.run()) }
        dispatchMain()
    }
    let variables = ProcessInfo.processInfo.environment
    // A command written for the old name must not open the user's project.
    for name in ["HOME", "BACKGROUND"] where variables["FLOWSTATE_\(name)"] == nil && variables["SILVERGRAIN_\(name)"] != nil { // old name
        print("Use FLOWSTATE_\(name) instead of SILVERGRAIN_\(name).") // old name
        exit(1)
    }
    // On a Mac that someone is using, macOS must not open a window about a test run that crashed.
    if variables["FLOWSTATE_BACKGROUND"] != nil { reportCrashesHere() }
    if let home = variables["FLOWSTATE_HOME"], !keepSettings(in: URL(fileURLWithPath: home)) {
        print("Cannot keep the settings of a test run apart")
        exit(1)
    }
    Flowstate.main()
}

let checkPrefix = "com.paulbalaji.flowstate.checks."
func checkIdentifier(_ pid: pid_t) -> String { checkPrefix + String(pid) }

/// Three to nine seconds after a test run ends, macOS writes the settings back that its exit handler has removed. So each run
/// removes those of the ones that have ended.
@discardableResult func removeEndedSettings() -> URL? {
    // cfprefsd writes to the account's home even when a test sets CFFIXED_USER_HOME.
    guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
    let preferences = URL(fileURLWithPath: String(cString: home)).appending(path: "Library/Preferences")
    for file in (try? FileManager.default.contentsOfDirectory(atPath: preferences.path)) ?? [] where file.hasPrefix(checkPrefix) {
        guard let pid = pid_t(file.dropFirst(checkPrefix.count).dropLast(6)), pid > 0,
              file == checkIdentifier(pid) + ".plist", kill(pid, 0) < 0, errno == ESRCH else { continue }
        unlink(preferences.appending(path: file).path)
    }
    return preferences
}

// macOS can treat a path used as a bundle identifier as managed preferences.
// Give every test process its own ordinary domain, before anything reads a setting.
@MainActor func keepSettings(in folder: URL) -> Bool {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let bundle = CFBundleGetMainBundle(), name = checkIdentifier(getpid())
    (CFBundleGetInfoDictionary(bundle) as NSDictionary as? NSMutableDictionary)?["CFBundleIdentifier"] = name
    guard let preferences = removeEndedSettings() else { return false }
    let file = preferences.appending(path: name + ".plist").path
    atexit_b {
        UserDefaults.standard.synchronize()
        unlink(file)
    }
    let defaults = UserDefaults.standard
    defaults.removePersistentDomain(forName: name) // macOS reuses process identifiers.
    // macOS keeps which windows were open for all copies of the app together. After a run without one, the next opened none.
    CFPreferencesSetAppValue("ApplePersistence" as CFString, false as CFBoolean, name as CFString)
    // Too late if anything has read a setting. Prove it by reading, because a write could land in the user's file.
    CFPreferencesSetAppValue("testRun" as CFString, name as CFString, name as CFString)
    return defaults.string(forKey: "testRun") == name && defaults.synchronize()
}

/// The open project, or every project to choose from.
struct MainView: View {
    let projects: Projects
    @Binding var canvasShade: Int

    private var hasMetal: Bool { MTLCreateSystemDefaultDevice() != nil }
    /// Most projects open before anyone could read this.
    private var opening: Bool { projects.opening && (projects.slow || !projects.opensFromWall) }

    var body: some View {
        BelowTopBar(projects: projects, empty: !hasMetal || opening) { onBar in
            if !hasMetal {
                ContentUnavailableView("flowstate needs Metal to show photos.", systemImage: "exclamationmark.triangle")
            } else if opening {
                if projects.slow { OpeningProject(projects: projects) } else { Color.well }
            } else if let library = projects.library {
                Group {
                    if projects.showsWall { Wall(projects: projects, onBar: onBar) }
                    else {
                        Workspace(lib: library, projects: projects, canvasShade: $canvasShade)
                            .onAppear { DispatchQueue.main.async { projects.shown() } }
                    }
                }
                // The Wall doesn't end what the project is doing.
                .modifier(CardMonitor(lib: library, hidden: projects.showsWall))
                .onAppear { library.loadPresets() }
                .onDisappear { if !projects.opening { library.savePosition() } }
                .id(ObjectIdentifier(library))
            } else { Wall(projects: projects, onBar: onBar) }
        }.modifier(FirstDrop(projects: projects))
    }
}

struct Flowstate: App {
    static let help = URL(string: "https://github.com/paulbalaji/flowstate#readme")!
    @NSApplicationDelegateAdaptor private var quitting: Quitting
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @ViewState private var projects = Projects()
    @AppStorage(ChosenAppearance.setting) private var appearance = WorkspaceAppearance.dark
    @AppStorage("canvasShade") private var canvasShade = Style.canvasShade
    /// The checks of the menu bar need the running app.
    static var started: ((Projects) -> Void)?
    /// Puts the window of a test run behind the others. That would open one that macOS is still minimising, so the check of
    /// that has its own.
    static var goBehind = { NSApp.windows.forEach { $0.orderBack(nil) } }
    private var workspace: Library? { projects.opening || projects.showsWall ? nil : projects.library }
    // All photo commands use this target. Pages have their own Undo and no photo target.
    private var library: Library? { workspace?.onTransferPage == true ? nil : workspace }

    init() {
        // Not from the window: with some homes it never appears in the background.
        // A first open has nothing to convert. Without a mark it stays one until somebody chooses or has a project.
        if !projects.firstOpen { AfterExport.migrate() }
        Self.started?(projects)
    }

    private var collection: String? {
        if case .album(let name) = library?.scope { return name }
        return nil
    }

    private var initialSize: CGSize {
        guard let screen = NSScreen.main else { return WorkspaceLayout.defaultSize }
        return WorkspaceLayout.initialSize(available: screen.visibleFrame.size)
    }

    var body: some Scene {
        let size = initialSize
        // Not from the window, as macOS can start the app without one.
        let _ = quitting.reopen = { openWindow(id: "main") }
        Window("flowstate", id: "main") {
            MainView(projects: projects, canvasShade: $canvasShade)
            .modifier(ChosenAppearance())
            .onOpenURL { projects.open($0) }
            .onDisappear { projects.stopOpening() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                projects.library?.savePosition()
            }
            .frame(minWidth: WorkspaceLayout.minimum.width, minHeight: WorkspaceLayout.minimum.height)
            .preferredColorScheme(.dark).tint(.quietInk).focusEffectDisabled()
            .onAppear {
                quitting.projects = projects
                // Test runs stay behind whatever is being used on this Mac.
                if ProcessInfo.processInfo.environment["FLOWSTATE_BACKGROUND"] != nil {
                    NSApp.setActivationPolicy(.accessory)
                    DispatchQueue.main.async { Self.goBehind() }
                    return
                }
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: size.width, height: size.height)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About flowstate") { openWindow(id: "about") }
            }
            if projects.showsWall {
                CommandGroup(replacing: .undoRedo) {
                    Button("Undo Remove from List") { projects.undoRemove() }.keyboardShortcut("z").disabled(projects.removed == nil)
                }
            } else if let workspace, workspace.onTransferPage, !workspace.editingText {
                CommandGroup(replacing: .undoRedo) {
                    Button(workspace.canUndoRemoval ? "Undo Remove from Export" : "Undo") { workspace.undoRemoval() }
                        .keyboardShortcut("z").disabled(!workspace.canUndoRemoval)
                    Button("Redo") {}.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(true)
                }
            } else if workspace?.error != nil || library?.sheet == .classicImport || library?.presetTrial != nil
                        || (library?.project.saves.paused == true && library?.editingText == false) {
                CommandGroup(replacing: .undoRedo) {
                    Button("Undo") {}.keyboardShortcut("z").disabled(true)
                    Button("Redo") {}.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(true)
                }
            } else if let library, let wait = library.projectWait, !library.editingText,
               library.waitsForProject(redo: false) || library.waitsForProject(redo: true) {
                CommandGroup(replacing: .undoRedo) {
                    ForEach([false, true], id: \.self) { redo in
                        let blocked = library.waitsForProject(redo: redo)
                        let available = redo ? library.undo?.canRedo : library.undo?.canUndo
                        Button((redo ? "Redo" : "Undo") + (blocked ? " · " + wait : "")) {
                            if redo { library.undo?.redo() } else { library.undo?.undo() }
                        }
                        .keyboardShortcut("z", modifiers: redo ? [.command, .shift] : .command)
                        .disabled(blocked || available != true)
                    }
                }
            }
            if let workspace, workspace.error != nil {
                CommandGroup(replacing: .pasteboard) {
                    Button("Copy Message", action: workspace.copyError).keyboardShortcut("c")
                }
            }
            CommandGroup(replacing: .newItem) {
                ProjectActions(projects: projects, library: library)
                Divider()
                Button("Import…") { library?.show(.importing) }.keyboardShortcut("i")
                    .disabled(projects.busy || library == nil)
                Button("Import Lightroom Catalogue…") { projects.chooseClassic() }
                    .disabled(projects.busy || library == nil)
                Button("Export…") { library?.exportSelection() }.keyboardShortcut("e")
                    .disabled(projects.busy || library?.current == nil)
                let count = library?.selectionCount.photos ?? 0
                Button(count > 1 ? "Export \(count.formatted()) Photos Again" : "Export Again") { library?.exportAgain() }
                    .keyboardShortcut("e", modifiers: [.option, .shift, .command])
                    .disabled(projects.busy || library?.current == nil)
            }
            CommandGroup(replacing: .help) {
                Button("flowstate Help") { openURL(Self.help) }.keyboardShortcut("?")
            }
            CommandMenu("Library") {
                Button("New Collection from Selection…") { library?.sheet = .album }
                    .keyboardShortcut(library?.develop == false ? KeyboardShortcut("n") : nil)
                    .disabled(projects.busy || library?.current == nil || library?.presenting == true)
                Button("New Smart Collection from Filters…") { library?.sheet = .smart }
                    .disabled(projects.busy || library?.presenting != false || library?.filter == SavedFilter(name: ""))
                Divider()
                Button("Rename Collection…") { library?.sheet = .rename }.disabled(library?.presenting != false || collection == nil)
                Button("Remove Collection") {
                    if let collection { library?.replaceCollection(collection, with: nil) }
                    else if let saved = library?.smartCollection { library?.deleteFilter(saved); library?.clearFilters() }
                }.disabled(library?.presenting != false || collection == nil && library?.smartCollection == nil)
                Divider()
                Toggle("Show Photos in Subfolders", isOn: Binding(get: { library?.includeSubfolders ?? true },
                                                                  set: { library?.showSubfolders($0) }))
                    .disabled(library?.presenting != false)
                Button("Look for New Photos") { library?.scanFolders() }
                    .disabled(library?.trackedFolders.isEmpty != false || library?.canUpdateOriginals != true || library?.scanningFolders == true)
                Menu("Tracked Folders") {
                    ForEach(library?.trackedFolders ?? [], id: \.self) { folder in
                        Menu(folder.lastPathComponent) {
                            Button("Locate Folder…") { library?.locateFolder(folder) }.disabled(library?.scanningFolders == true)
                            Button("Stop Tracking") { library?.stopTracking(folder) }
                        }.disabled(library?.canUpdateOriginals != true)
                    }
                }.disabled(library?.trackedFolders.isEmpty != false)
                Divider()
                Button("Shooting Statistics…") { library?.sheet = .statistics }
                    .disabled(library?.photos.isEmpty != false || library?.presenting == true)
            }
            CommandMenu("Photo") {
                Button("Stack Bursts") { library?.stackBursts() }
                    .disabled(projects.busy || library?.canStack != true)
                Divider()
                Button("Group into Stack") { library?.send(.stack) }.keyboardShortcut("g")
                    .disabled(projects.busy || library?.canStack != true || (library?.selected.count ?? 0) < 2)
                Button("Unstack") { library?.send(.unstack) }.keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(projects.busy || library?.canStack != true || library?.activeStack?.partial != false)
                Button(library?.activeStack?.expanded == true ? "Collapse Stack" : "Expand Stack") { library?.send(.toggleStack) }
                    .keyboardShortcut("s", modifiers: [])
                    .disabled(projects.busy || library?.canStack != true || library?.activeStack?.partial != false)
                Button("Move to Top of Stack") { library?.send(.promote) }.keyboardShortcut("s", modifiers: .shift)
                    .disabled(projects.busy || library?.canStack != true || library?.activeStack?.partial != false ||
                              library?.activeStack?.number == 1)
                Divider()
                Button("Merge to Panorama…") { library?.beginPanorama() }
                    .disabled(projects.busy || library?.canPanorama != true)
                Button("Merge to Double Exposure…") { library?.beginDouble() }
                    .disabled(projects.busy || library?.canDouble != true)
                if let library, let photo = library.active, let title = library.editTitle(photo) {
                    Button(title) { library.editDouble(photo) }.disabled(projects.busy || !library.canStack)
                }
            }
            CommandGroup(after: .toolbar) {
                Button("Close-up") { library?.send(.closeUp) }
                    .keyboardShortcut("n", modifiers: [])
                    .disabled(projects.busy || library?.canInspect != true || library?.presenting == true || library?.editingText == true)
                Divider()
                AppearancePicker(choice: $appearance)
            }
            CommandMenu("Settings") {
                AppearancePicker(choice: $appearance)
                Divider()
                Button("Save Preset…") { library?.beginPreset() }
                    .keyboardShortcut(library?.develop == true ? KeyboardShortcut("n", modifiers: [.shift, .command]) : nil)
                    .disabled(projects.busy || library?.current == nil)
                Button("Add Presets…") { library?.choosePresets() }.disabled(library?.scanning != false || library?.presetTrial != nil)
                Button("Read Presets Again") { library?.loadPresets() }.disabled(library?.scanning != false || library?.presetTrial != nil)
                Divider()
                Button("Copy Settings…") { library?.beginSettings(.copySettings) }
                    .disabled(projects.busy || library?.current == nil)
                Button("Paste Settings") { library?.paste() }
                    .disabled(projects.busy || library?.canPaste != true)
                Button("Paste Settings from Previous") { library?.applyPrevious() }
                    .disabled(projects.busy || library?.develop != true ||
                              library?.previousPhoto == nil || library?.originalOffline == true)
                Divider()
                Button("Sync Settings…") { library?.beginSettings(.syncSettings) }
                    .disabled(projects.busy || library?.canSync != true)
                Button("Match Total Exposures") { library?.matchTotalExposures() }
                    .keyboardShortcut("m", modifiers: [.option, .shift, .command])
                    .disabled(projects.busy || library?.hasRecipients != true || library?.originalOffline == true)
            }
        }

        Settings {
            AppearanceSettings(choice: $appearance)
        }

        Window("About flowstate", id: "about") {
            About().modifier(ChosenAppearance()).preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

// Capture only the workspace. Preset discovery, volume monitoring and project
// restoration belong to the live window and never run for documentation.
@MainActor package func previewWorkspace(project: Project, develop: Bool) throws -> some View {
    let library = try Library(project: project)
    library.thumbnail = 182
    if develop { library.send(.develop) }
    else if let root = library.folderRows.first, root.hasChildren {
        library.toggleFolder(root.path)
        library.scope = .folder(root.path)
    }
    let projects = Projects(library: library)
    return BelowTopBar(projects: projects) { _ in Workspace(lib: library, projects: projects, canvasShade: .constant(Style.canvasShade)) }
        .tint(.quietInk).focusEffectDisabled()
}

@MainActor private func cameraCounts(_ counts: [String: Int]) -> some View {
    ForEach(counts.keys.sorted(), id: \.self) { camera in
        Text("\(camera) · \(counts[camera, default: 0])").captionInk()
    }
}

// Read the draft inside the views that display it. Reading it while laying
// out the workspace would rebuild the filmstrip and menus on every step.
struct DraftContent<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

struct Workspace: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var lib: Library
    let projects: Projects
    @Binding var canvasShade: Int
    @Environment(\.undoManager) private var undo
    @AccessibilityFocusState private var readingError: Bool
    @ViewState private var tabbing = false
    @ViewState private var collapseOnRelease: Photo.ID?
    @ViewState private var undoCancels = false
    @ViewState private var stageSize = CGSize.zero
    @Environment(\.workspaceAppearance) private var choice
    private var appearance: WorkspaceAppearance { state.full ? .dark : choice }
    private var showRegion: Bool {
        !state.full && lib.develop && state.zoom > 0 && !lib.cropTool && !lib.compare
    }
    private var state: sg_workspace { lib.workspace }
    @ViewState private var visibleRegion = CGRect.zero
    @ViewState private var centre: CGPoint?
    private struct FocusRequest: Equatable {
        let frame: Photo.RenderID
        let revision: Int
    }
    @ViewState private var cameraArea: (Photo.RenderID, CGPoint)?
    @Environment(\.displayScale) private var scale

    private func inspectedPhoto(_ photo: Photo) -> Photo {
        var item = lib.cropPreview(photo)
        if let trial = lib.previewEdits(for: photo) { item.edits = trial }
        return item
    }

    private func closeUp(_ photo: Photo, height: CGFloat) -> CloseUpSpot? {
        let side = (height * scale).rounded()
        if let point = lib.closeUpPoint { return CloseUpSpot(point: point, side: side) }
        guard let frame = photo.focusFrame else { return CloseUpSpot(side: side) }
        guard let cameraArea, cameraArea.0 == frame else { return nil }
        return CloseUpSpot(point: cameraArea.1, side: side)
    }

    private var zoomCentre: Binding<CGPoint> {
        Binding(get: { centre ?? CGPoint(x: 0.5, y: 0.5) }, set: { centre = $0 })
    }
    @ViewState private var secondary = SecondaryPreview()
    @ViewState private var selectedAdjustment: AdjustmentTarget?

    private var adjustment: AdjustmentTarget? { selectedAdjustment?.available(in: lib) }

    private var single: Bool { lib.develop || lib.loupe }
    private enum NativeView: Equatable { case grid, compare, photo(String) }

    private var nativeView: NativeView {
        if lib.comparison != nil { return .compare }
        if single || state.full, let photo = lib.active { return .photo(photo.digest) }
        return .grid
    }
    private static let shades = ["White", "Light Grey", "Medium Grey", "Dark Grey", "Darker Grey", "Black"]
    private var shade: Int32 { sg_canvas_shade(Int32(clamping: canvasShade)) }
    private var backdrop: Color { Color(white: sg_canvas_white(state, shade)) }

    @ViewBuilder private var backgroundMenu: some View {
        if !state.full && state.lights == 0 {
            Text("Background Colour")
            ForEach(Self.shades.indices, id: \.self) { index in
                Toggle(Self.shades[index], isOn: Binding(
                    get: { Int(shade) == index },
                    set: { _ in canvasShade = index }
                ))
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = WorkspaceLayout(size: geometry.size, leftVisible: state.sidebar && !state.full,
                                         rightVisible: state.inspector && !state.full && lib.active != nil)
            Group {
                if lib.page == .importing, let draft = lib.importDraft {
                    ImportWorkspace(lib: lib, projects: projects, draft: draft).id(ObjectIdentifier(draft))
                } else if lib.page == .export {
                    if lib.exportSummary != nil || lib.exportProgress != nil {
                        ExportProgress(lib: lib)
                    } else if let draft = lib.exportDraft {
                        ExportWorkspace(lib: lib, draft: draft)
                    }
                } else if let trial = lib.presetTrial {
                    trySelection(trial, size: geometry.size)
                } else if let session = lib.comparison {
                    CompareView(lib: lib, session: session)
                } else { workspace(layout) }
            }
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(choice == .dark ? Color.well : .clear)
        .overlay(alignment: .bottom) {
            if (state.full || lib.comparison != nil), !lib.presenting, let summary = lib.exportSummary {
                Button(summary.title, action: lib.showExportReport).disabled(lib.exportProgress != nil).buttonStyle(StudioButtonStyle()).padding(Style.edge)
            }
        }
        .overlay(alignment: .bottom) {
            if state.full || lib.comparison != nil || lib.onTransferPage || lib.presetTrial != nil, let notice = lib.saveNotice {
                Text(notice).font(.system(size: Style.small)).padding(6)
                    .modifier(PanelSurface(kind: .floating)).padding(choice.panelGap).allowsHitTesting(false)
            }
        }
        .environment(\.focusPhoto, focusPhoto)
        .background(WorkspaceKeys(focus: lib.keyboard, library: lib, suspendHover: lib.suspendHover, handle: handle))
        .dropDestination(for: URL.self) { urls, _ in
            guard !projects.busy, let url = urls.first, urls.allSatisfy(\.isFileURL) else { return false }
            // A single exported photo still finds the edit it came from.
            if urls.count == 1, !url.hasDirectoryPath, !lib.photos.isEmpty { return lib.findOriginal(url) }
            lib.droppedFiles = urls
            lib.show(.importing)
            return true
        }
        .studioOverlay(presented: lib.originalSearch != nil, cancel: lib.cancelPresentation) {
            if let search = lib.originalSearch { FindOriginal(lib: lib, search: search) }
        }
        .onAppear { lib.undo = undo }
        .onChange(of: lib.holdingDrag || (lib.masking && lib.masks.sliding), initial: true) { _, held in
            PhotoBudget.drag(lib.viewer, held: held)
        }
        .onDisappear { PhotoBudget.drag(lib.viewer, held: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidBeginEditingNotification)) { _ in lib.editingText = true }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { _ in lib.editingText = false }
        .onChange(of: lib.presenting) {
            guard lib.presenting else { return }
            if lib.saveFailure == nil { lib.cancelSlider() }
            lib.endPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in lib.endPreview() }
        .task(id: nativeView) {
            switch nativeView {
            case .grid: await lib.viewer.returnToGrid()
            case .photo(let digest): await lib.viewer.engine.retainOnly(digest)
            case .compare: break
            }
        }
        .task(id: lib.engineRequest) { await lib.prepareEngine() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let window = note.object as? NSWindow, window === lib.keyboard.view?.window else { return }
            if lib.sheet == .export { lib.sheet = nil }
            // Save before the controls and their field editor leave the window.
            guard !projects.opening else { return }
            let kept = lib.keepEverything()
            Task { [openWindow] in
                if kept { try? await lib.project.saves.drain() }
                if projects.library === lib, !kept || lib.saveFailure != nil { openWindow(id: "main") }
            }
        }
        .onDisappear { secondary.panel?.close() }
        .onChange(of: undo) { lib.undo = undo }
        .studioOverlay(presented: lib.upgrade != nil, cancel: lib.cancelPresentation) {
            if let change = lib.upgrade {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Project updated").font(.system(size: Style.title, weight: .medium))
                    StudioForm {
                        VStack(alignment: .leading, spacing: 10) {
                            if !change.changedRAW.isEmpty || !change.uncertainRAW.isEmpty {
                                if change.previous < 3 {
                                    Text("Estimates based on camera and file type").foregroundStyle(appearance.caption)
                                }
                                let changed = change.changedRAW.values.reduce(0, +)
                                Text("\(changed) RAW photo\(changed == 1 ? "" : "s")")
                                cameraCounts(change.changedRAW)
                                if !change.rawReview.isEmpty {
                                    let uncertain = change.rawReview.count
                                    Text("\(uncertain) RAW photo\(uncertain == 1 ? "" : "s") may no longer open.")
                                    cameraCounts(change.uncertainRAW)
                                }
                            }
                            if change.count > 0 {
                                Text("Until you close this project, **After update** lists photos that may look slightly different.")
                            }
                            if change.previous < 5 {
                                Text("Photos with Distortion or Transform may crop in slightly to fill the frame. Check their edges.")
                            }
                            Text(change.backupLabel).lineLimit(1).help(change.backup.path).textSelection(.enabled)
                            Text("Older versions can’t open this project now. To go back, open a copy of the backup with your previous version of flowstate.")
                        }
                    }
                    HStack {
                        Button("Show backup in Finder") { Finder.reveal(change.backup) }
                        Spacer()
                        Button("Done", action: lib.cancelPresentation)
                            .keyboardShortcut(change.count == 0 ? .defaultAction : .cancelAction)
                        if change.count > 0 {
                            Button("Show photos", action: lib.showUpdated).keyboardShortcut(.defaultAction)
                                .buttonStyle(StudioButtonStyle(primary: true))
                        }
                    }.buttonStyle(StudioButtonStyle())
                }
                .dialogue(.message)
            }
        }
        .studioOverlay(presented: lib.dialogue != nil, cancel: lib.cancelPresentation) {
            if let sheet = lib.dialogue {
                Group {
                    switch sheet {
                    case .savePreset, .renamePreset:
                        SettingsPicker(lib: lib, syncing: false,
                                       groups: lib.startingGroups,
                                       presetName: lib.editingPreset?.name ?? "", folder: lib.editingPreset?.group ?? "My Presets")
                    case .copySettings, .syncSettings:
                        SettingsPicker(lib: lib, syncing: sheet == .syncSettings, groups: lib.startingGroups)
                    case .perspective:
                        if let photo = lib.sheetSource { PerspectiveGuides(lib: lib, drawn: photo) }
                    case .panorama: PanoramaSheet(lib: lib, shots: Panorama.shots(lib.sheetSelection))
                    case .double: if let double = lib.double { DoubleSheet(lib: lib, session: double) }
                    case .classicImport: ClassicSheet(lib: lib, project: projects.title)
                    case .findOriginals: FindOriginals(lib: lib)
                    case .statistics: StatisticsSheet(photos: lib.statisticsPhotos, scope: lib.scope.title, dismiss: lib.cancelPresentation)
                    default: Dialog(lib: lib, sheet: sheet)
                    }
                }.id(sheet)
            }
        }
        .studioOverlay(presented: lib.replacement != nil, cancel: lib.cancelPresentation) {
            if let batch = lib.replacement {
                let names = batch.replacements
                VStack(alignment: .leading, spacing: Style.margin) {
                    Text(!names.isEmpty ? "Replace existing files?" : batch.shortage == nil ? "Export using camera JPEGs?" : "Export anyway?")
                        .font(.system(size: Style.title, weight: .medium))
                    StudioForm {
                        VStack(alignment: .leading, spacing: 6) {
                            if let shortage = batch.shortage { Text(shortage).foregroundStyle(Color.warning) }
                            let skipped = batch.skippedRaw
                            if !skipped.isEmpty {
                                Text(PhotoCount.skippedRaw(skipped.count)).foregroundStyle(Color.warning)
                                Text("Both files have edits. Export each separately to keep both.")
                            }
                            if !names.isEmpty {
                                HStack(spacing: 4) {
                                    Text("\(names.count.formatted()) in").fixedSize()
                                    Text(batch.folder.path).lineLimit(1).truncationMode(.middle).help(batch.folder.path)
                                }
                                ForEach(names.prefix(5), id: \.self) { name in
                                    Text(name).lineLimit(1).truncationMode(.middle)
                                }
                                if names.count > 5 { Text("… and \(names.count - 5) more") }
                            }
                            if batch.replacedEdits > 0 {
                                Text("\(PhotoCount.fileLabel(batch.replacedEdits)) with edits for Lightroom inside. The edits are replaced too.")
                                    .foregroundStyle(Color.active)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Cancel") { lib.replacement = nil }.keyboardShortcut(.cancelAction)
                        if names.isEmpty {
                            Button(batch.shortage == nil ? "Export JPEGs" : "Export Anyway") { lib.confirmReplacement() }
                        } else {
                            Button("Replace", role: .destructive) { lib.confirmReplacement() }
                        }
                    }.buttonStyle(StudioButtonStyle())
                }.dialogue(.message)
            }
        }
        .studioOverlay(presented: lib.error != nil, keepsEditor: true, cancel: lib.cancelPresentation) {
            if let error = lib.error {
                VStack(alignment: .leading, spacing: 14) {
                    StudioForm {
                        // Selecting text here would end the edit underneath. Copy takes the whole message.
                        Text(error).accessibilityFocused($readingError).onAppear { readingError = true }
                    }
                    HStack {
                        Spacer()
                        if lib.saveFailure == nil, lib.canRetryGesture {
                            Button("Discard Change", action: lib.discardGesture).buttonStyle(StudioButtonStyle())
                                .focusRing(lib.errorButton == .discard)
                        }
                        Button(lib.saveFailure != nil || lib.canRetryGesture ? "Try Again" : "OK", action: lib.confirmError)
                            .keyboardShortcut(.defaultAction).buttonStyle(StudioButtonStyle(primary: true))
                            .focusRing(lib.errorButton == .confirm)
                    }
                }
                .dialogue(.message)
            }
        }
        .environment(lib)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            lib.masks.stopPicking()
            guard lib.keyboard.drag != nil else { return }
            lib.cancelSlider()
            if lib.keyboard.view?.sliderFocused == true, !lib.presenting { lib.keyboard.focusPhoto() }
        }
        .onChange(of: lib.active?.edits.profile.film?.key) { _, key in
            switch selectedAdjustment?.name {
            case "Basic/Push" where key == nil || key == .b3: selectedAdjustment = nil
            case "Basic/Strength", "Basic/Film Grain": if key == nil { selectedAdjustment = nil }
            default: break
            }
        }
        .onChange(of: lib.keyboard.photoAsked) { lib.keyboard.focusPhoto() }
        // An error leaves the keyboard where it was. Only closing a panel
        // returns it to the photo, even when the error closes at the same time.
        .onChange(of: lib.question || lib.sheet != nil) { _, presented in
            if presented { lib.keyboard.canvasFocus?.wrappedValue = false; return }
            lib.keyboard.focusPhoto()
            // The dialogue still disables the photo here. macOS 15 then ignores it and gives Search the keyboard for good.
            DispatchQueue.main.async {
                guard !lib.presenting, let window = lib.keyboard.view?.window, window.firstResponder is NSTextView else { return }
                window.makeFirstResponder(nil)
                lib.keyboard.focusPhoto()
            }
        }
        .onChange(of: lib.current) {
            if keyOwner == .slider { focusPhoto() }
        }
    }

    private var keyOwner: WorkspaceKeys.Focus.Owner {
        lib.keyboard.owner(slider: lib.keyboard.view?.sliderFocused == true, browsing: lib.keyboard.canvasFocus?.wrappedValue == true)
    }

    private func focusPhoto() {
        guard !lib.presenting, keyOwner != .external else { return }
        tabbing = false
        lib.keyboard.focusPhoto()
    }

    private func workspace(_ layout: WorkspaceLayout) -> some View {
        let frame = appearance.frame
        return VStack(spacing: frame.gap) {
            HStack(spacing: layout.gap) {
                if layout.left > 0 {
                    leftPanel(layout).modifier(PanelSurface(appearance: appearance))
                        .padding(.leading, frame.edge).focusSection().zIndex(1)
                }
                VStack(spacing: 0) {
                    ZStack {
                        // Under a tool, for a click beside its marks.
                        Color.clear.contentShape(Rectangle()).onTapGesture { focusPhoto() }
                        if lib.photos.isEmpty {
                            VStack(spacing: 12) {
                                Text("No photos yet").font(.system(size: Style.title, weight: .medium)).foregroundStyle(Color.ink)
                                Button("Import photos…") { lib.show(.importing) }
                                    .buttonStyle(StudioButtonStyle(primary: true)).disabled(lib.job != nil)
                            }
                        } else { stage(layout.navigator) }
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if appearance != .dark {
                                RoundedRectangle(cornerRadius: frame.radius, style: .continuous)
                                    .fill(backdrop)
                                    .anchorPreference(key: PanelSource.self, value: .bounds) { PanelSource(stage: $0) }
                                    .padding(.horizontal, frame.side)
                                    .padding(.bottom, state.toolbar ? frame.gap : 0)
                            }
                        }
                        .overlay {
                            if appearance == .shell {
                                FrameLip(shape: RoundedRectangle(cornerRadius: frame.radius, style: .continuous))
                                    .padding(.horizontal, frame.side)
                                    .padding(.bottom, state.toolbar ? frame.gap : 0)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { stageSize = $0 }
                        .contentShape(Rectangle()).modifier(CanvasFocus(keyboard: lib.keyboard, tabbing: tabbing))
                        // A tool on the photo does this itself. As long as a tap is possible, macOS 27 drops every key.
                        .simultaneousGesture(TapGesture().onEnded { focusPhoto() }, including: lib.toolOpen || lib.masking ? .subviews : .all)
                        .onChange(of: lib.develop) { focusPhoto() }
                        .onChange(of: lib.scope) { lib.keyboard.canvasFocus?.wrappedValue = true }
                    if !state.full && state.toolbar {
                        toolbar(layout)
                            .padding(.horizontal, frame.side).focusSection()
                    }
                }.frame(width: layout.canvas).background(appearance == .dark ? backdrop : .clear)
                    .clipped()
                if state.inspector, !state.full, let photo = lib.active {
                    DraftContent {
                        Inspector(lib: lib, photo: photo)
                            .disabled(lib.project.saves.paused)
                            .environment(\.activeAdjustment, adjustment?.name)
                    }
                        .environment(\.targetAdjustment, { name, value, range, digits in
                            selectedAdjustment = AdjustmentTarget(name: name, value: value, scale: SliderScale(range, digits: digits))
                        })
                        .frame(width: layout.right - frame.edge)
                        .modifier(PanelSurface(appearance: appearance))
                        .padding(.trailing, frame.edge).focusSection()
                }
            }
            if !state.full {
                VStack(spacing: 0) {
                    status.padding(.horizontal, Style.edge).frame(height: layout.statusHeight)
                    if state.strip, lib.current != nil { filmstrip(layout) }
                }
                .modifier(PanelSurface(appearance: appearance, dark: .well))
                .padding(.horizontal, frame.edge)
            }
        }
        .padding(.vertical, frame.edge)
        .background(appearance == .dark ? Color.well : .clear)
        .clipped()
    }

    func leftPanel(_ layout: WorkspaceLayout) -> some View {
        VStack(spacing: 0) {
            if let photo = lib.active {
                Group {
                    if lib.inspecting {
                        DraftContent {
                            let picture = inspectedPhoto(photo)
                            CloseUp(lib: lib, photo: picture, spot: closeUp(picture, height: layout.navigator), height: layout.navigator)
                        }
                    } else {
                        SidebarGroup("Navigator") {
                            DraftContent {
                                FrameView(engine: lib.viewer, photo: lib.cropPreview(photo), edge: 512,
                                          originalRevision: lib.revision(for: photo), before: lib.before, stepping: lib.stepping && !lib.develop, scrubbing: lib.drafting,
                                          preview: lib.previewEdits(for: photo), navigator: showRegion ? $visibleRegion : nil)
                            }
                                .frame(maxWidth: .infinity).frame(height: layout.navigator)
                                .onTapGesture { lib.send(.space) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Navigator preview, \(photo.name)")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { lib.send(.space) }
                        } actions: { _ in
                            if lib.canInspect {
                                Button { lib.send(.closeUp) } label: { Image(systemName: "viewfinder") }
                                    .buttonStyle(HeadingButtonStyle(shown: true)).help("Close-up (N)").accessibilityLabel("Close-up")
                                    .padding(.trailing, 6)
                            }
                        }
                    }
                }.padding(.bottom, Style.groupGap)
            }
            Sidebar(lib: lib).padding(.top, lib.active == nil ? Style.edge : 0)
            if lib.develop {
                Hairline()
                HStack(spacing: 5) {
                    Button { lib.beginSettings(.copySettings) } label: { Text("Copy…").frame(maxWidth: .infinity) }
                        .help("Choose settings to copy (⇧⌘C)")
                    Button { lib.paste() } label: { Text("Paste").frame(maxWidth: .infinity) }
                        .disabled(!lib.canPaste).help("Paste copied settings (⇧⌘V)")
                }.buttonStyle(PanelActionStyle()).padding(.horizontal, Style.edge).frame(height: 41)
            }
        }.frame(width: layout.left - appearance.frame.edge)
    }

    func toolbar(_ layout: WorkspaceLayout) -> some View {
        let compact = !lib.develop && layout.compactToolbar
        let spacing: CGFloat = compact ? 0 : layout.compactToolbar ? 2 : 4
        let icon: CGFloat = compact ? 24 : 28
        let inset: CGFloat = compact ? 1 : 6
        let edge: CGFloat = compact ? 0 : appearance.frame.edge
        return HStack(spacing: spacing) {
            HStack(spacing: spacing) {
                Button { lib.send(.grid) } label: { Glyph(.grid) }
                    .buttonStyle(ToolButtonStyle(active: !single, width: icon)).help("Grid (G)").accessibilityLabel("Grid")
                Button {
                    if lib.compare { lib.send(.compare) }
                    else if !lib.develop { lib.send(.loupe) }
                    else if lib.before { lib.send(.before) }
                    else if state.zoom != 0 { lib.zoom(0) }
                } label: { Glyph(.photo) }
                    .buttonStyle(ToolButtonStyle(active: single && !lib.compare, width: icon)).help("Loupe").accessibilityLabel("Loupe").disabled(lib.current == nil)
                if !lib.develop {
                    if !lib.personal.presets.isEmpty || !lib.presets.isEmpty {
                        Button("Try") { lib.tryPreset() }
                            .buttonStyle(ToolButtonStyle(word: true, width: compact ? 26 : 35))
                            .help("Try a preset on the selection").disabled(!lib.canTryPreset)
                    }
                    Button("Compare") { lib.send(.comparePhotos) }
                        .buttonStyle(ToolButtonStyle(word: true, width: compact ? 58 : 62))
                        .help(lib.incoming?.copied == false && !lib.canComparePhotos
                              ? "Available when these photos have been added." : "Compare photos (C)")
                        .disabled(!lib.canComparePhotos)
                }
                if single {
                    Button { lib.send(.compare) } label: { Glyph(stacked ? .compareStacked : .compare) }
                        .buttonStyle(ToolButtonStyle(active: lib.compare, width: icon)).help("Before and after (Y)").accessibilityLabel("Before and after")
                    // Compare shows both already.
                    if !lib.compare {
                        Button { lib.send(.before) } label: { Text("Before").fixedSize().padding(.horizontal, compact ? 3 : 7) }
                            .buttonStyle(ToolButtonStyle(active: lib.before, word: true, width: nil)).help("Show the photo without your edits" + (lib.develop ? " (\\)" : ""))
                    }
                } else {
                    Text("Sort").foregroundStyle(appearance.caption).fixedSize()
                        .padding(.leading, 6).padding(.trailing, compact ? 3 : 0)
                    StudioPicker("Sort", selection: $lib.ordering, options: Ordering.allCases) { $0.rawValue }
                        .frame(width: compact ? 108 : 122)
                    if !layout.compactToolbar {
                        Button { lib.sheet = .statistics } label: { Image(systemName: "chart.bar.xaxis").font(.system(size: 13)) }
                            .disabled(lib.visible.isEmpty).help("Shooting statistics for the photos in view").accessibilityLabel("Shooting Statistics")
                    }
                }
            }
            .padding(.leading, inset).padding(.trailing, edge)
            .frame(height: layout.toolbarHeight)
            .modifier(PanelSurface(appearance: appearance))
            Spacer(minLength: single && !compact ? nil : 0)
            HStack(spacing: spacing) {
                if single {
                    if lib.sampling && !layout.compactToolbar { Text("Click a neutral area").foregroundStyle(appearance.caption) }
                    // Keep the current zoom visible with both panels closed.
                    HStack(spacing: 0) {
                        ForEach(0...2, id: \.self) { scale in
                            Button(["Fit", "100%", "200%"][scale]) { lib.zoom(scale) }
                                .buttonStyle(ToolButtonStyle(active: Int(state.zoom) == scale, width: scale == 0 ? icon : icon + 14))
                        }
                    }.help("Zoom (Z)").padding(.trailing, compact ? 0 : 4)
                } else {
                    DevelopRail("Thumbnail size", value: $lib.thumbnail, range: WorkspaceLayout.Grid.thumbnailRange,
                                neutral: WorkspaceLayout.Grid.defaultThumbnail, setting: true, unit: "points")
                        .frame(minWidth: compact ? 24 : 30, maxWidth: layout.thumbnailRail)
                        .padding(.leading, compact ? 3 : 0).help("Thumbnail size")
                }
                Button { lib.send(.sidebar) } label: { Glyph(.leftPanel) }.help("Left panel (F7)").accessibilityLabel("Left panel").accessibilityValue(state.sidebar ? "Shown" : "Hidden")
                Button { lib.send(.inspector) } label: { Glyph(.rightPanel) }.help("Right panel (F8)").accessibilityLabel("Right panel").accessibilityValue(state.inspector ? "Shown" : "Hidden")
            }
            .padding(.leading, edge).padding(.trailing, inset)
            .frame(height: layout.toolbarHeight)
            .modifier(PanelSurface(appearance: appearance))
        }
        .buttonStyle(ToolButtonStyle(width: icon)).font(.system(size: Style.body)).controlSize(.small)
        .background {
            if appearance == .dark { Color.panel }
        }
    }

    private var scopeTitle: String { lib.scope.title }

    /// The way Compare splits this photo, so its symbol shows what a click brings.
    private var stacked: Bool {
        guard let photo = lib.active else { return false }
        return WorkspaceLayout.Comparison(size: stageSize, width: photo.width, height: photo.height, turns: photo.edits.turns).stacked
    }

    // A batch changes the filename or count for every photo. Observe that
    // here, without rebuilding the workspace and selection on every change.
    private struct JobStatus: View {
        let lib: Library

        /// One sentence, also while RAWs from Copy are still being read.
        private var message: String {
            let text = lib.progressMessage
            guard lib.job == nil, lib.checkingRAW > 0 else { return text }
            let reading = "Reading RAW photos, \(lib.checkingRAW.formatted()) left"
            return text == "Ready" ? reading : (text.hasSuffix(".") ? String(text.dropLast()) : text) + " · " + reading
        }

        var body: some View {
            if lib.job != nil {
                if lib.exportProgress != nil {
                    Button(lib.stopping ? lib.progressMessage : lib.status) { lib.show(.export) }.fixedSize()
                }
                ProgressView().controlSize(.small)
                Button("Stop") { lib.stopJob() }.buttonStyle(StudioButtonStyle(height: 20))
            } else if lib.checkingOriginals, lib.checkingRAW == 0 {
                Button { lib.monitor?.cancel() } label: {
                    Label("Checking originals…", systemImage: "stop.circle")
                }.help("Stop checking originals").accessibilityLabel("Stop checking originals")
            }
            if !lib.unreadableCopies.isEmpty {
                Button("\(lib.unreadableCopies.count.formatted()) copied but couldn’t be read", action: lib.showUnreadableCopies)
                    .buttonStyle(StudioButtonStyle(height: 20)).fixedSize()
            }
            if let offer = lib.burstOffer, lib.canStack {
                Button(offer.label) { lib.acceptBursts() }.buttonStyle(StudioButtonStyle(height: 20)).fixedSize()
            }
            if let notice = lib.saveNotice {
                Text(notice).fixedSize()
            } else if lib.exportProgress == nil, lib.waitingForDrive == nil {
                let message = message
                if message != "Ready" {
                    Figures(message, heavy: lib.progressMessage == lib.status ? lib.heavyNumbers : []).lineLimit(1).help(message).layoutPriority(1)
                }
            }
            if let warning = lib.active?.edits.masks?.maskWarning, warning != lib.status {
                Text(warning).help(warning)
            }
            if let folder = lib.exportedFolder {
                Button("Show in Finder") { Finder.show(folder) }
            }
        }
    }

    var status: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                Button { lib.step(-1) } label: { Image(systemName: "chevron.left") }.help("Previous photo (←)").accessibilityLabel("Previous photo")
                    .disabled(lib.neighbor(-1) == nil)
                Button { lib.step(1) } label: { Image(systemName: "chevron.right") }.help("Next photo (→)").accessibilityLabel("Next photo")
                    .disabled(lib.neighbor(1) == nil)
            }.font(.system(size: Style.small, weight: .medium)).buttonStyle(ToolButtonStyle(width: 22)).padding(.leading, -8)
            Text(scopeTitle).lineLimit(1).truncationMode(.middle).padding(.trailing, 9)
                .help(lib.selectedFolder ?? scopeTitle)
            Text(lib.selectionSummary)
                .font(.figures(Style.body)).allowsTightening(true).layoutPriority(1).padding(.trailing, 9)
            if let photo = lib.active {
                Text(photo.name).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.ink)
                    .help(photo.name)
                if photo.virtualCopy != nil {
                    Text(photo.copyName ?? "Virtual copy").font(.system(size: Style.small)).lineLimit(1).layoutPriority(1)
                        .help("Independent edits of the same original file")
                }
                if let issue = lib.issue(for: photo) {
                    Button { lib.sheet = .findOriginals } label: {
                        Label(issue.badgeTitle, systemImage: issue.badgeSymbol)
                            .foregroundStyle(Color.warning).frame(height: 24).contentShape(Rectangle())
                    }
                    .fixedSize().layoutPriority(1)
                    .disabled(projects.busy || lib.selected.isEmpty)
                    .accessibilityLabel("\(issue.badgeTitle) original. Find Originals for selection")
                    .help(issue.badgeHelp + "\nFind Originals for selected photos…")
                }
            }
            Spacer(minLength: 2)
            JobStatus(lib: lib)
            if lib.develop, let adjustment {
                Text("±  " + adjustment.name.replacingOccurrences(of: "/", with: " › "))
                    .lineLimit(1).truncationMode(.middle)
            }
            if lib.filter != SavedFilter(name: "") {
                let title = FilterPanel(lib: lib).activeTitle
                Button { lib.clearFilters() } label: {
                    Label(title, systemImage: "xmark.circle").lineLimit(1)
                }
                .frame(minWidth: 76, maxWidth: 250, alignment: .trailing).layoutPriority(1)
                .foregroundStyle(Color.ink).help(title + "\nClear the filters and show every photo here")
            }
            if lib.develop, lib.autoSync {
                Button("Auto Sync") { lib.autoSync = false }
                    .fixedSize().foregroundStyle(Color.ink).help("Turn off Auto Sync")
            }
            // Beside the fixed controls, where nothing else on this line can move it. Coming back to flowstate starts
            // a look through the originals, so its button can come and go during the very click on the report.
            if let summary = lib.exportSummary {
                Button(summary.title, action: lib.showExportReport).disabled(lib.exportProgress != nil)
                    .buttonStyle(StudioButtonStyle(height: 20)).fixedSize()
            }
            HStack(spacing: 2) {
                Button { lib.send(.full) } label: { Glyph(.fullView, size: 14) }
                    .help("Photo only (F)").accessibilityLabel("Photo only").disabled(lib.current == nil)
                Button { secondary.toggle(lib) } label: { Glyph(.secondWindow, size: 14) }
                    .buttonStyle(ToolButtonStyle(active: secondary.panel != nil))
                    .help("Second window").accessibilityLabel("Second window").disabled(lib.current == nil && secondary.panel == nil)
                Button { lib.send(.strip) } label: {
                    Image(systemName: state.strip ? "chevron.down" : "chevron.up").font(.system(size: 9, weight: .bold))
                }.help("Filmstrip (F6)").accessibilityLabel("Filmstrip").accessibilityValue(state.strip ? "Shown" : "Hidden")
            }.buttonStyle(ToolButtonStyle()).padding(.trailing, -7)
        }
        .buttonStyle(BareButtonStyle()).lineLimit(1).font(.system(size: 12))
        .foregroundStyle(appearance.caption).background(appearance == .dark ? Color.well : .clear)
    }

    func stripCell(_ photo: Photo, number: Int, side: CGFloat) -> some View {
        FilmstripCell(engine: lib.viewer, photo: photo, issue: lib.issue(for: photo), number: number,
                      current: lib.current == photo.id, selected: lib.selected.contains(photo.id),
                      side: side, originalRevision: lib.revision(for: photo), export: lib.exporting[photo.id])
    }

    /// Outside the cell, which VoiceOver reads as one thing.
    @ViewBuilder func stripCount(_ photo: Photo, side: CGFloat) -> some View {
        if photo.stack != nil, lib.exporting[photo.id] == nil {
            let marks = FilmstripCell.marks(photo, side: side), inset = FilmstripCell.inset(side)
            stackBadge(photo, marks.places.smallCount ? .small : .compact)
                .padding(.bottom, marks.places.lift).frame(height: marks.frame.height, alignment: .bottom)
                .padding(.leading, inset).padding(.top, inset)
        }
    }

    /// The tile reads out and offers the same itself.
    @ViewBuilder func gridCount(_ photo: Photo, grid: WorkspaceLayout.Grid) -> some View {
        if photo.stack != nil {
            let marks = gridMarks(photo, grid: grid)
            stackBadge(photo, marks.places.smallCount ? .small : .full)
                .padding(.bottom, marks.places.lift).frame(height: marks.frame.height, alignment: .bottom)
                .padding(.leading, 6).padding(.top, 5).accessibilityHidden(true)
        }
    }

    private func gridMarks(_ photo: Photo, grid: WorkspaceLayout.Grid, surface: Color = .well) -> PhotoMarks {
        PhotoMarks.grid(photo, frame: CGSize(width: max(1, grid.cell - 12), height: max(1, grid.height - 5)), surface: surface)
    }

    func filmstrip(_ layout: WorkspaceLayout) -> some View {
        let items = lib.visible
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: layout.stripGap) {
                    ForEach(items.indices, id: \.self) { index in
                        let photo = items[index]
                        let side = layout.stripCell.width
                        interactiveTile(photo) { stripCell(photo, number: index + 1, side: side) } count: { stripCount(photo, side: side) }
                    }
                }.padding(.horizontal, Style.edge - FilmstripCell.inset(layout.stripCell.width))
            }
            .frame(height: layout.stripCell.height)
            .padding(.top, layout.stripGap)
            .padding(.bottom, layout.stripInset - appearance.frame.edge)
            .onChange(of: lib.current, initial: true) { _, id in
                if let index = lib.visibleIndex(id) { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }

    @ViewBuilder func stage(_ navigatorHeight: CGFloat) -> some View {
        if let photo = lib.active {
            if single || state.full {
                GeometryReader { area in
                    let focusPhoto = lib.inspecting ? inspectedPhoto(photo) : photo
                    let readFocus = lib.develop && (centre == nil || lib.inspecting) && lib.issue(for: focusPhoto) == nil
                    let focus = readFocus ? focusPhoto.focusFrame.map {
                        FocusRequest(frame: $0, revision: lib.revision(for: focusPhoto))
                    } : nil
                    let layout = WorkspaceLayout.Comparison(size: area.size, width: photo.width,
                                                             height: photo.height, turns: photo.edits.turns)
                    let split = layout.stacked ? AnyLayout(VStackLayout(spacing: layout.gap))
                                               : AnyLayout(HStackLayout(spacing: layout.gap))
                    split {
                        if lib.compare {
                            FrameView(engine: lib.viewer, photo: photo, edge: 2048, originalRevision: lib.revision(for: photo), before: true,
                                      plate: "Before", zoom: Int(state.zoom), centre: zoomCentre, toggleZoom: { lib.send(.zoom) })
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        FrameView(engine: lib.viewer, photo: lib.cropPreview(photo, showFullFrame: true), edge: 2048,
                                              originalRevision: lib.revision(for: photo), before: lib.before && !lib.compare,
                                              clipping: lib.clipping, stepping: lib.stepping && !lib.develop, openingIn: lib, plate: lib.compare ? "After" : nil, scrubbing: lib.drafting,
                                              preview: lib.previewEdits(for: photo),
                                              crop: lib.cropTool ? lib.crop : nil,
                                              masks: lib.masking ? lib.masks : nil,
                                              heal: lib.healing ? lib : nil,
                                              sampling: lib.sampling ? { point in lib.autoAdjust(photo, whiteBalance: true, point: point) } : nil,
                                              closeUp: lib.inspecting ? closeUp(focusPhoto, height: navigatorHeight) : nil,
                                              visibleRegion: showRegion ? $visibleRegion : nil,
                                              zoom: lib.cropTool ? 0 : Int(state.zoom), centre: zoomCentre,
                                              toggleZoom: { lib.send(.zoom) })
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(width: area.size.width, height: area.size.height)
                    .task(id: focus) {
                        guard let focus else {
                            cameraArea = nil
                            return
                        }
                        // Keep the same spot visible during a clean check.
                        let area = await focusPhoto.focusArea()
                        guard !Task.isCancelled else { return }
                        cameraArea = (focus.frame, area ?? CGPoint(x: 0.5, y: 0.5))
                    }
                    .onChange(of: state.zoom) { previous, zoom in
                        guard zoom > 0 else { return }
                        if previous == 0, state.close_up, state.sidebar, lib.canInspect {
                            centre = closeUp(inspectedPhoto(photo), height: navigatorHeight)?.point
                            return
                        }
                        guard centre == nil else { return }
                        if zoom == 1, lib.develop, !lib.cropTool, let (frame, area) = cameraArea, frame == photo.focusFrame {
                            centre = area
                        } else {
                            centre = zoomCentre.wrappedValue
                        }
                    }
                    .overlay(alignment: .bottom) { EngineNote(lib: lib) }
                    .overlay(alignment: .topTrailing) {
                        if !lib.develop { stackBadge(photo).padding(5) }
                    }
                    .overlay(alignment: .topLeading) {
                        if state.info != 0 && !lib.compare {
                            VStack(alignment: .leading) {
                                Text(photo.name).font(.fileName(Style.heading, weight: .medium))
                                Text(state.info == 1 ? photo.displayCapture : photo.displayCamera + "  " + photo.lens).font(.fileName(Style.heading))
                                let last = state.info == 1 ? "\(photo.width) × \(photo.height)" : lib.shootingSettings(photo)
                                if !last.isEmpty { Text(last) }
                            }
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.active).photoPlate(6).padding(4).allowsHitTesting(false)
                        }
                    }
                }
                // Native scale stays fixed. Both axes clear the visible stage by the same amount.
                .padding(.horizontal, state.full ? 0 : appearance.frame.photoInset.width)
                .padding(.vertical, state.full ? 0 : state.zoom > 0 && !lib.cropTool
                         ? appearance.frame.zoomInset + (state.toolbar ? appearance.frame.gap / 2 : 0)
                         : appearance.frame.photoInset.height)
                .offset(y: state.toolbar ? -appearance.frame.gap / 2 : 0)
                .contentShape(Rectangle())
                .contextMenu { backgroundMenu }
            } else {
                grid(lib.visible)
                    .padding(appearance == .shell ? 9 : 0)
                    .padding(.horizontal, appearance.frame.edge)
                    .padding(.top, appearance.frame.edge - appearance.frame.side)
                    .padding(.bottom, state.toolbar ? appearance.frame.gap : 0)
            }
        } else if lib.searchPending {
            EmptyMessage(title: "Searching…") {}
        } else if let folder = lib.selectedFolder {
            let filtered = lib.filter != SavedFilter(name: ""), nothing = FilterPanel(lib: lib).nothing
            EmptyMessage(title: filtered ? nothing.title : "No photos in " + FolderRow.label(folder), detail: filtered ? nothing.detail : "", counted: filtered) {
                if !lib.includeSubfolders && lib.hasNestedPhotos {
                    Button("Show photos in subfolders") { lib.includeSubfolders = true }
                }
                if filtered {
                    Button("Clear filters") { lib.clearFilters() }
                }
                Button("Show all photos") { lib.clearFilters(); lib.scope = .all }
            }
        } else {
            let checked = lib.scope == .unavailable && lib.unavailableCount.files == 0, nothing = FilterPanel(lib: lib).nothing
            EmptyMessage(title: !checked ? nothing.title : lib.checkingOriginals ? "Checking originals…" : "Every original is available",
                         detail: checked ? "" : nothing.detail, counted: !checked) {
                Button("Show all photos") { lib.clearFilters(); lib.scope = .all }
            }
        }
    }

    private func grid<Items: RandomAccessCollection>(_ items: Items, session: PresetTrial? = nil) -> some View
        where Items.Element == Photo, Items.Index == Int {
        GeometryReader { viewport in
            let grid = session.map { choice.reviewGrid(viewport.size, photos: $0.items.count, style: state.grid_style, importing: false) }
                ?? WorkspaceLayout.Grid(width: viewport.size.width, preferred: lib.thumbnail, height: viewport.size.height, style: state.grid_style)
            let position = session == nil ? lib.gridPosition : session?.gridPosition, height = viewport.size.height
            let rows = (items.count + grid.columns - 1) / grid.columns
            ScrollViewReader { proxy in
                ScrollView {
                    // Looking up a distant row must not ask every preceding photo for its identity.
                    LazyVStack(alignment: .leading, spacing: grid.gap) {
                        ForEach(0..<rows, id: \.self) { row in
                            let start = row * grid.columns
                            HStack(spacing: grid.gap) {
                                // Reuse the cells when filtering. Each thumbnail keys its work by photo.
                                ForEach(start..<min(start + grid.columns, items.count), id: \.self) { index in
                                    let item = items[index]
                                    if let session, let index = session.index[item.id] {
                                        trialTile(session, index: index, grid: grid, height: height)
                                            .frame(width: grid.cell)
                                    } else {
                                        interactiveTile(item) { tile(item, grid: grid) } count: { gridCount(item, grid: grid) }
                                            .frame(width: grid.cell)
                                    }
                                }
                            }
                        }
                    }.padding(grid.inset)
                    .id("grid")
                    .onGeometryChange(for: Double.self) { area in
                        let travel = max(1, area.size.height - height)
                        return min(1, max(0, -area.frame(in: .scrollView).minY / travel))
                    } action: {
                        if let session { session.gridPosition = $0 } else { lib.gridPosition = $0 }
                    }
                }
                .onChange(of: lib.current, initial: true) { old, id in
                    session?.current = id
                    if old == id, let position {
                        proxy.scrollTo("grid", anchor: UnitPoint(x: 0, y: position))
                    } else if let id, let index = session == nil ? lib.visibleIndex(id) : session?.index[id] {
                        proxy.scrollTo(index / grid.columns)
                    }
                }
                .onChange(of: grid.columns) {
                    if let position { proxy.scrollTo("grid", anchor: UnitPoint(x: 0, y: position)) }
                }
            }
        }
    }

    private func trySelection(_ session: PresetTrial, size: CGSize) -> some View {
        let layout = WorkspaceLayout(size: size, leftVisible: true, rightVisible: false)
        return HStack(spacing: choice.frame.divider) {
            ScrollViewReader { scroll in
                ScrollView { PresetPanel(lib: lib, scroll: scroll, session: session) }
            }
            .padding(.horizontal, Style.edge).frame(width: layout.left).modifier(PanelSurface(appearance: choice))
            VStack(spacing: 0) {
                PresetTrialBar(lib: lib, session: session)
                grid(session.items, session: session).background(backdrop)
            }.modifier(PanelSurface(appearance: choice, dark: .clear, kind: .stage))
        }.padding(choice.frame.edge)
    }

    func trialTile(_ session: PresetTrial, index: Int, grid: WorkspaceLayout.Grid, height: CGFloat) -> some View {
        var photo = session.items[index]
        let id = photo.id
        let change = session.plan.isEmpty ? nil : session.plan[index]
        let excluded = session.excluded.contains(id), reason = excluded ? "Left out" : session.reason(index)
        let missing = change?.missing ?? []
        if reason == nil, let change { photo.edits = change.edits }
        let label = reason ?? (missing.isEmpty ? "" : "Without " + missing.joined(separator: ", "))
        let shown = reason == nil && missing == session.missingEverywhere ? "" : label
        let hidden = lib.hidden(behind: photo.id), only = hidden.isEmpty ? "" : "Top of a closed stack, \(PhotoCount(hidden).label) hidden"
        return tile(photo, grid: grid, trial: session) {
            HStack(spacing: 5) {
                if !shown.isEmpty { Text(shown).lineLimit(1) }
                if reason == nil || excluded { Image(systemName: excluded ? "circle" : "checkmark.circle.fill") }
            }
            .font(.system(size: Style.body)).foregroundStyle(Color.active).photoPlate(4)
        }
            .contentShape(Rectangle())
            .onGeometryChange(for: Int.self) { area in
                let frame = area.frame(in: .scrollView)
                if frame.minY >= 0 && frame.maxY <= height { return 0 }
                return frame.minY < height && frame.maxY > 0 ? 1 : 2
            } action: { session.visibility[id] = $0 }
            .onHover { inside in
                if inside { session.hovered = id }
                else if session.hovered == id { session.hovered = nil }
            }
            .onDisappear {
                session.visibility[id] = nil
                if session.hovered == id { session.hovered = nil }
            }
            .onTapGesture { session.toggle(id) }
            .help([photo.name, excluded ? "Click to include" : session.failures[id] ?? (label.isEmpty ? "Click to leave out" : label), only].filter { !$0.isEmpty }.joined(separator: " · "))
            .accessibilityValue([label.isEmpty ? "Included" : label, only].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private enum StackCount { case full, compact, small }

    @ViewBuilder private func stackBadge(_ photo: Photo, _ style: StackCount = .full) -> some View {
        if photo.stack != nil, let info = lib.stack(photo.id) {
            let label = info.expanded ? "\(info.number.formatted())/\(info.shots.formatted())" : "\(info.shots.formatted())"
            let action = info.partial ? "Some shots are filtered out" : info.expanded ? "Collapse stack" : "Expand stack"
            let badge = HStack(spacing: 3) {
                if style == .full { Image(systemName: "square.stack") }
                Text(label).monospacedDigit()
            }
            .font(.system(size: style == .full ? 12 : style == .compact ? 10 : 9, weight: .semibold))
            .foregroundStyle(Color.active).fixedSize().frame(height: style == .full ? 16 : style == .compact ? 12 : PhotoMarks.smallCount)
            .padding(style == .full ? 4 : style == .compact ? 2 : 0)
            .photoPlate(0)
            // In Try stacks stay as they are. A click and the tooltip belong to the photo.
            if lib.presetTrial != nil {
                badge
            } else {
                Button { lib.toggleStack(photo.id) } label: { badge }
                    .buttonStyle(.plain).disabled(info.partial || !lib.canStack)
                    .help("\(action) · \(info.size)")
                    .accessibilityLabel("\(action), shot \(info.number.formatted()) of \(info.shots.formatted())")
            }
        }
    }

    func tile(_ item: Photo, grid: WorkspaceLayout.Grid, trial: PresetTrial? = nil) -> some View {
        tile(item, grid: grid, trial: trial) { EmptyView() }
    }

    /// `corner` is at the bottom right of the photo.
    private func tile(_ item: Photo, grid: WorkspaceLayout.Grid, trial: PresetTrial?, @ViewBuilder corner: () -> some View) -> some View {
        // In Try every photo counts the same, and the preset would mark nearly all of them as developed.
        let current = trial == nil && lib.current == item.id, selected = lib.selected.contains(item.id)
        let text = current || selected ? Color.active : .restInk
        let surface: Color = trial == nil ? appearance.mount(selected: selected) : selected ? .selected : backdrop
        let marks = gridMarks(item, grid: grid, surface: surface)
        let details = item.frameDescription(issue: lib.issue(for: item), export: lib.exporting[item.id], trying: trial != nil)
        return VStack(spacing: 0) {
            FrameView(engine: lib.viewer, photo: item, edge: 640, originalRevision: lib.revision(for: item),
                      camera: trial == nil && item.needsDetails && item.isRaw ? lib.importDraft?.selection.camera(for: item) : nil,
                      trial: trial, tried: lib.appliedTrial,
                      photoOpacity: trial == nil && item.flag == .reject && !current ? PhotoMarks.rejected : 1, marks: marks, issue: lib.issue(for: item))
                .labelStyle(.iconOnly)
                .frame(width: marks.frame.width, height: marks.frame.height)
                .overlay(alignment: .bottom) {
                    HStack(alignment: .bottom, spacing: 4) {
                        // In Try the count only shows, and makes room for the words beside it.
                        if trial != nil { stackBadge(item, marks.places.smallCount ? .small : .full) }
                        if item.virtualCopy != nil {
                            Text(item.copyName ?? "Virtual copy").font(.system(size: Style.small, weight: .medium)).lineLimit(1)
                                .foregroundStyle(Color.active).photoPlate(3)
                                .help("Virtual copy of \(item.name)")
                        }
                        Spacer(minLength: 0)
                        corner()
                    }.padding(.bottom, marks.places.lift)
                }
            if state.grid_style != 0 {
                HStack(spacing: 5) {
                    if trial == nil && current && lib.selected.count > 1 { Image(systemName: "eye").frame(width: 20) }
                    Text(item.name).font(.fileName(Style.small)).truncationMode(.middle).lineLimit(1).help(trial == nil ? details : item.name)
                        .foregroundStyle(current || selected ? Color.ink : .quietInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // In narrow frames the name needs the room.
                    if trial == nil, grid.cell >= 190, item.developed { Glyph(.adjust, size: 11).foregroundStyle(current ? Color.ink : .quietInk) }
                    Stars(count: item.rating, size: grid.cell >= 190 ? 10 : 8)
                }.font(.system(size: Style.small)).foregroundStyle(text).frame(height: 23)
                if state.grid_style == 2 {
                    let settings = lib.shootingSettings(item)
                    Text(settings.isEmpty ? item.displayCamera : settings)
                        .lineLimit(1).font(.figures(Style.small)).foregroundStyle(current || selected ? text : .quietInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 19, alignment: .top)
                }
            }
        }
        .padding(.horizontal, 6).padding(.top, 5)
        .background {
            if trial == nil {
                Color.clear.modifier(PhotoMount(current: current, selected: selected, range: selected && lib.selectedRange))
            } else if selected { surface }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(details)
        .accessibilityValue(current ? "On screen" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction {
            if let trial { trial.toggle(item.id) } else { lib.select(item) }
        }
        .accessibilityActions {
            if trial == nil, let info = lib.stack(item.id), !info.partial {
                Button(info.expanded ? "Collapse stack of \(info.shots.formatted())" : "Expand stack of \(info.shots.formatted())") { lib.toggleStack(item.id) }
            }
        }
    }

    /// `count` lies on the tile and not in it, or a double-click on it would open the photo as well. While it can't open
    /// the stack it belongs to the photo, as a click on it does.
    func interactiveTile(_ item: Photo, @ViewBuilder content: () -> some View, @ViewBuilder count: () -> some View) -> some View {
        let opens = lib.canStack && lib.stack(item.id)?.partial == false
        return content().overlay(alignment: .topLeading) { if !opens { count() } }.contentShape(Rectangle())
        // Let the collection drag take the whole selection. A plain click on one of those
        // photos narrows it only at release. Take the modifiers from the press either way.
        // Observe the press without recognising a gesture ahead of the system drag.
        .onLongPressGesture(minimumDuration: .infinity, perform: {}) { down in
            guard let event = NSApp.currentEvent else { return }
            if down, event.type == .leftMouseDown {
                let modifiers = event.modifierFlags
                let waits = modifiers.isDisjoint(with: [.command, .shift]) && lib.selected.count > 1 && lib.selected.contains(item.id)
                collapseOnRelease = waits ? item.id : nil
                if !waits { lib.select(item, modifiers: modifiers) }
            } else if !down, event.type == .leftMouseUp {
                if collapseOnRelease == item.id { lib.select(item) }
                if !lib.develop, lib.current == item.id, event.clickCount == 2 { lib.send(.loupe) }
            }
        }
        .overlay(alignment: .topLeading) { if opens { count() } }
        .draggable(CollectionItem(id: item.id, url: item.url))
        .contextMenu {
            Button("Create Virtual Copy") { lib.select(item); lib.createCopy() }.disabled(!lib.canVersion)
            Button(item.virtualCopy == nil ? "Remove Photo from Project…" : "Remove Virtual Copy…") {
                lib.select(item, extending: lib.selected.contains(item.id))
                lib.askToRemove()
            }.disabled(!lib.canVersion)
            Divider()
            Button("Merge to Panorama…", action: lib.beginPanorama)
                .disabled(projects.busy || !lib.canPanorama || !lib.selected.contains(item.id))
            Button("Merge to Double Exposure…", action: lib.beginDouble)
                .disabled(projects.busy || !lib.canDouble || !lib.selected.contains(item.id))
            if let title = lib.editTitle(item) {
                Button(title) { lib.select(item); lib.editDouble(item) }.disabled(projects.busy || !lib.canStack)
            }
            Button("Adjust Capture Time…") { if !lib.selected.contains(item.id) { lib.select(item) }; lib.sheet = .time }
            Button("Reveal in Finder") { Finder.reveal(item.url) }
            Button("Locate Original…") { lib.locateOriginal(item) }.disabled(projects.busy)
            if case .album(let name) = lib.scope {
                Button("Remove from Collection") { lib.change([item.id]) { $0.albums.remove(name) } }
            }
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        // Finish the gesture before handing Quit to the menu. Other keys can find a lost slider release.
        let quits = event.modifierFlags.contains(.command) && event.characters(byApplyingModifiers: .command) == "q"
        if quits || (lib.keyboard.drag != nil && !lib.keyboard.buttonDown()) { lib.releaseDrag() }
        if quits { return false }
        if let trial = lib.presetTrial, lib.error == nil, [36, 76].contains(event.keyCode) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            if modifiers == .command {
                if !event.isARepeat { lib.applyTrial() }
                return true
            }
            if modifiers.isEmpty, let preset = trial.temporary {
                if !event.isARepeat { lib.pinPreset(preset) }
                return true
            }
        }
        if lib.sheet == .double, !lib.asking, lib.double?.key(event) == true { return true }
        if lib.presenting, event.keyCode == 53 {
            if !event.isARepeat { lib.cancelPresentation() }
            return true
        }
        if lib.sheet == .ingest, !lib.asking, lib.importDraft?.handle(event, in: lib) == true { return true }
        if lib.page == .export, lib.job == nil, lib.exportSummary == nil, !lib.asking, [36, 76].contains(event.keyCode),
           event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            if !event.isARepeat { lib.exportAsked = true }
            return true
        }
        if lib.masking, !lib.editingText, !lib.presenting, lib.masks.pickKey(event) { return true }
        // During a drag Undo and Redo cancel that drag alone. The keys come here before the menu.
        // The same press can repeat after the drag is gone.
        if event.modifierFlags.contains(.command), event.modifierFlags.isDisjoint(with: [.option, .control]),
           event.characters(byApplyingModifiers: .command) == "z" {
            if lib.onTransferPage {
                if !event.modifierFlags.contains(.shift), !event.isARepeat { lib.undoRemoval() }
                return true
            }
            if lib.holdingDrag {
                lib.cancelHeldDrag()
                focusPhoto()
                undoCancels = true
            } else if !event.isARepeat { undoCancels = false }
            if undoCancels { return true }
            if lib.project.saves.paused {
                if !event.isARepeat { lib.skippedUndo(redo: event.modifierFlags.contains(.shift)) }
                return true
            }
            // The menu gets its Undo back a moment after Try closes. A key in between would be lost.
            if lib.appliedTrial != nil, !lib.presenting, !event.modifierFlags.contains(.shift),
               let undo = lib.undo, undo.canUndo, lib.projectWait == nil {
                undo.undo()
                return true
            }
        }
        let owner = keyOwner
        if owner == .drag {
            if event.keyCode == 53 {
                lib.cancelSlider(holdingKeys: true)
                focusPhoto()
            }
            return true
        }
        if lib.keyboard.view?.presetFocused == true, [125, 126, 36, 53].contains(event.keyCode),
           event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) { return false }
        // On the photo Tab hides panels, as in Lightroom Classic. From a control, or with Keyboard navigation on, it moves focus.
        if event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           lib.page != .importing || owner == .slider || lib.keyboard.reachesAll(),
           owner != .photo || lib.keyboard.reachesAll(), let window = event.window {
            tabbing = true
            // With Keyboard navigation off, Quality is the only slider between the photo and the fields.
            if lib.page == .export, !lib.asking, owner != .slider, !lib.keyboard.reachesAll(), !event.modifierFlags.contains(.shift),
               let quality = lib.keyboard.rows.allObjects.first(where: { $0.window === window && $0.enabled && !$0.isHiddenOrHasHiddenAncestor }) {
                window.selectKeyView(following: quality)
                quality.focus()
                return true
            }
            // Develop cycles back to the photo. In Export the naming fields follow Quality.
            if owner == .slider, !lib.presenting, !lib.keyboard.reachesAll(), let (rows, focused) = lib.keyboard.panelRows() {
                let next = focused + (event.modifierFlags.contains(.shift) ? -1 : 1)
                if rows.indices.contains(next) {
                    rows[next].scrollToVisible(rows[next].bounds.insetBy(dx: 0, dy: -Style.headerHeight))
                    lib.keyboard.ask(rows[next])
                    rows[next].focus()
                } else {
                    lib.keyboard.focusPhoto()
                }
                return true
            }
            // Before macOS 26 SwiftUI gives its focus views to other controls on every update, which sends AppKit's key loop
            // round in circles. Its own Tab works there. On macOS 27 its own Tab stays on the photo.
            guard #available(macOS 26, *) else { return false }
            if event.modifierFlags.contains(.shift) { window.selectPreviousKeyView(nil) }
            else { window.selectNextKeyView(nil) }
            return true
        }
        // The focus may arrive after the next key. An arrow still belongs to the slider that Tab chose.
        if let row = lib.keyboard.pendingRow, owner == .slider, (123...126).contains(event.keyCode),
           event.modifierFlags.isDisjoint(with: [.command, .control]) {
            row.step(event.keyCode == 124 || event.keyCode == 126 ? 1 : -1, event.modifierFlags.contains(.shift), event.modifierFlags.contains(.option))
            return true
        }
        if owner == .slider, (123...126).contains(event.keyCode) { return false }
        if lib.onTransferPage, !lib.asking, let input = WorkspaceShortcut.input(event),
           let key = WorkspaceShortcut.resolve(input, modifiers: event.modifierFlags) {
            switch key {
            case .grid, .develop, .loupe:
                lib.sheet = nil
                if lib.current != nil { lib.send(key) }
                lib.keyboard.photoAsked += 1
            case .navigate(let step, false) where lib.page == .export && lib.job == nil && lib.exportSummary == nil:
                let photos = lib.selection
                if let index = photos.firstIndex(where: { $0.id == lib.current }), photos.indices.contains(index + step) {
                    lib.current = photos[index + step].id
                }
            case .export: lib.exportSelection()
            case .ingest: lib.show(.importing)
            default: return false
            }
            return true
        }
        guard !lib.presenting, let input = WorkspaceShortcut.input(event) else { return false }
        if let session = lib.comparison, session.handle(input, modifiers: event.modifierFlags,
                                                        repeating: event.isARepeat, in: lib) { return true }
        guard let key = WorkspaceShortcut.resolve(input, modifiers: event.modifierFlags, develop: lib.develop,
                                                  single: single || lib.comparison != nil, cropping: lib.cropTool, masking: lib.masking,
                                                  brushing: lib.masking && lib.masks.brush.armed, healing: lib.healing)
        else { return false }
        if key == .space && lib.comparison == nil && owner != .photo && owner != .slider { return false }
        tabbing = false
        if event.isARepeat && !key.allowsRepeat { return true }
        if key == .ingest {
            lib.show(.importing)
            return true
        }
        // A hidden panel can take the focused control with it.
        if case .panels = key { focusPhoto() }
        guard let photo = lib.active else { return false }
        if lib.send(key) || lib.cull(key) { return true }
        switch key {
        case .export: lib.exportSelection()
        case .adjust(let direction, let coarse, let fine):
            guard let adjustment else { return false }
            adjustment.step(direction, coarse: coarse, fine: fine, in: lib)
        case .mono: lib.monochrome()
        case .copy: lib.beginSettings(.copySettings)
        case .syncSettings: lib.beginSettings(.syncSettings)
        case .syncImmediate: lib.syncImmediately()
        case .matchTotalExposures: if !projects.busy { lib.matchTotalExposures() }
        case .pastePrevious: lib.applyPrevious()
        case .autoSync: if lib.selected.count > 1 { lib.autoSync = true }
        case .paste: lib.paste()
        case .reset: lib.commit(photo, Edits(), reset: true)
        case .auto(let balance): if lib.job == nil { lib.autoAdjust(photo, whiteBalance: balance) }
        case .reveal: Finder.reveal(photo.url)
        case .selectAll: lib.selectAll()
        case .rotate(let turn): lib.rotateCrop(turn)
        case .navigate(let delta, let extend): lib.step(delta, extend: extend)
        case .rate, .flag, .star, .addTarget, .comparePhotos, .stack, .unstack, .toggleStack, .promote: return false
        // Consumed above by Zig or the import handler. Enumerate them so
        // adding a command always requires an explicit routing decision.
        case .heal, .hideSpots, .deleteSpot, .swapCropAspect, .finishTool, .mask, .gradient, .maskOverlay, .invertMask, .deleteMask, .stepMask, .renameMask, .brushSize, .grid, .loupe, .develop, .gridStyle, .info, .full, .lights, .clipping, .crop, .balance,
             .compare, .zoom, .closeUp, .before, .space, .panels, .escape, .strip, .sidebar, .inspector,
             .toolbar, .resize, .magnify, .ingest: return false
        }
        return true
    }

}

// Use SwiftUI's property wrapper on Command Line Tools installs without the State macro plugin.
typealias ViewState<Value> = State<Value>
