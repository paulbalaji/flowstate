import AppKit
import Grain
import GrainZig
import ImageIO
import SwiftUI

/// Every project on this Mac, each as one picture of its photos.
struct Wall: View {
    @Environment(\.workspaceAppearance) private var appearance
    let projects: Projects
    /// Tab put the keyboard in the top bar.
    let onBar: Bool
    @AppStorage(ChosenAppearance.setting) private var choice = WorkspaceAppearance.dark
    @ViewState private var chosen: ProjectRecord.ID?
    @ViewState private var typed = (text: "", at: Date.distantPast)
    @ViewState private var keyboard = WorkspaceKeys.Focus()
    /// Tab put the keyboard on a button.
    @FocusState private var onButton: Bool
    /// Tab was pressed. Before that nothing has a ring.
    @ViewState private var tabbing = false

    private var records: [ProjectRecord] { projects.list.records }
    /// What the outline is on. The first one until an arrow key moves it.
    private var outlined: Int? {
        records.firstIndex { $0.id == chosen } ?? records.firstIndex { $0.id == projects.current } ?? (records.isEmpty ? nil : 0)
    }

    var body: some View {
        GeometryReader { area in
            let layout = sg_wall_layout(records.count, area.size.width, area.size.height - Self.footer)
            VStack(spacing: appearance.frame.gap) {
                if records.isEmpty { FirstProject(projects: projects, tabbing: tabbing) } else { grid(layout).modifier(PanelSurface(appearance: appearance)) }
                if !records.isEmpty || hasNews {
                    if appearance == .dark { Hairline() }
                    tools.focused($onButton).padding(.horizontal, 2 * Self.edge).frame(height: Self.footer - 2)
                        .modifier(PanelSurface(appearance: appearance))
                }
            }
            .background(appearance == .dark ? Color.panel : .clear)
            .background(WorkspaceKeys(focus: keyboard, suspendHover: {}) { press($0, layout) })
        }
        .padding(appearance.frame.edge)
        .font(.system(size: Style.body)).captionInk()
        .disabled(projects.opening)
        .onAppear { projects.look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in projects.look() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in projects.look() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in projects.look() }
        .task(id: typed.at) {
            guard !typed.text.isEmpty, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            typed.text = ""
        }
    }

    private static let footer: CGFloat = 38
    /// Around the tiles, and in them around the picture and words.
    fileprivate static let edge: CGFloat = 8

    private func grid(_ layout: sg_wall) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(layout.tile), spacing: layout.spacing), count: Int(layout.columns)),
                          alignment: .leading, spacing: layout.spacing) {
                    ForEach(records) { record in
                        let outline = outlined.map { records[$0].id == record.id } == true
                        ProjectTile(projects: projects, record: record, layout: layout, outlined: outline).id(record.id)
                    }
                }.padding(.vertical, Self.edge).padding(.horizontal, layout.margin).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: chosen) { if let chosen { proxy.scrollTo(chosen) } }
        }
    }

    /// Without a project the row below is only there for what it has to say. The first page has its own buttons.
    private var hasNews: Bool { projects.message != nil || projects.removed != nil || projects.backingUp != nil }

    private var tools: some View {
        HStack(spacing: 8) {
            if !records.isEmpty {
                Group {
                    Button("New Project…") { projects.choose(create: true) }.help("New project (⌥⌘N)")
                    Button("Open Other…") { projects.choose(create: false) }.help("Open a project that isn’t here (⌘O)")
                }.disabled(projects.locked != nil)
            }
            Group {
                if let reason = projects.locked { Text(reason) }
                else if let message = projects.message { Text(message) }
                else if let removed = projects.removed {
                    Text("Removed \(removed.name) from the list. Its file is still in \(removed.file.deletingLastPathComponent().lastPathComponent).")
                } else if !typed.text.isEmpty { Text("Typed “\(typed.text)”") }
            }.lineLimit(2).padding(.leading, 4)
            if projects.removed != nil, projects.message == nil, projects.locked == nil {
                Button("Undo") { projects.undoRemove() }.help("Put the project back on the list (⌘Z)")
            }
            Spacer(minLength: 0)
            if let library = projects.library, library.job != nil {
                Text(library.progressMessage).lineLimit(1)
                Button("Stop") { library.stopJob() }
            } else if projects.backingUp != nil { Button("Stop") { projects.stopBackup() } }
        }.buttonStyle(StudioButtonStyle())
    }

    private func press(_ event: NSEvent, _ layout: sg_wall) -> Bool {
        guard !projects.opening, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if records.isEmpty, event.keyCode != 53 {
            // From the start, and wherever Tab has put the keyboard: Return goes on, and arrows move as in any row of radio buttons.
            let all = WorkspaceAppearance.allCases, steps: [UInt16: Int32] = [123: -1, 126: -1, 124: 1, 125: 1]
            tabbing = tabbing || event.keyCode == 48
            if [36, 76].contains(event.keyCode), !onBar {
                if !event.isARepeat { DispatchQueue.main.async { projects.choose(create: true) } }
                return true
            }
            guard projects.firstOpen, let step = steps[event.keyCode], let now = all.firstIndex(of: choice) else { return false }
            choice = all[sg_wall_move(now, all.count, UInt32(all.count), step, 0)]
            return true
        }
        func move(_ x: Int32, _ y: Int32) -> Bool {
            let next = sg_wall_move(outlined ?? -1, records.count, layout.columns, x, y)
            if next >= 0 { chosen = records[next].id }
            return true
        }
        switch event.keyCode {
        case 123: return move(-1, 0)
        case 124: return move(1, 0)
        case 125: return move(0, 1)
        case 126: return move(0, -1)
        case 53:
            guard projects.library != nil else { return false }
            projects.closeWall()
            return true
        case 36, 76:
            guard !onButton, !onBar, let outlined else { return false }
            projects.choose(records[outlined])
            return true
        default:
            let old = typed.at.timeIntervalSinceNow > -1.5 ? typed.text : ""
            guard let new = event.characters, let first = new.unicodeScalars.first,
                  CharacterSet.alphanumerics.union(.punctuationCharacters).contains(first) || (first == " " && !old.isEmpty) else { return false }
            typed = (old + new, Date())
            func folded(_ text: String) -> [UInt8] {
                Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).utf8)
            }
            let names = Array(records.map { folded($0.name) }.joined(separator: [0])), wanted = folded(typed.text)
            let found = sg_wall_find(names, names.count, wanted, wanted.count)
            if found >= 0 { chosen = records[found].id }
            return true
        }
    }
}

/// Photos stay as they are while another project can't be opened. Only the name goes quiet.
private struct TileStyle: ButtonStyle {
    let hovering: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(!enabled ? .clear : configuration.isPressed ? Color.controlPressed : hovering ? .control : .clear, in: ProjectTile.plate)
    }
}

private struct ProjectTile: View {
    let projects: Projects
    let record: ProjectRecord
    let layout: sg_wall
    let outlined: Bool
    fileprivate static let plate = RoundedRectangle(cornerRadius: Style.plateRadius)
    @ViewState private var picture: (key: String, image: CGImage)?
    @ViewState private var hovering = false
    @ViewState private var pointer = OtherPhotos.Pointer()

    private var current: Bool { record.id == projects.current }
    private var words: ProjectWords { ProjectWords(record, projects.places[record.id], mounted: projects.mounted, current: current) }

    private var warning: String? {
        guard let picture, ProjectPicture.outdated(picture.key) else { return nil }
        return "Preview out of date"
    }

    private func preview(_ usable: Bool) -> some View {
        ZStack {
            Color(white: 30 / 255)
            if let picture {
                Image(decorative: picture.image, scale: 2).resizable()
                if hovering, usable, case .ready = projects.places[record.id] {
                    OtherPhotos(projects: projects, project: record.id, picture: picture, pointer: pointer, visit: pointer.visit)
                        .id(pointer.visit)
                        .transition(.opacity.animation(OtherPhotos.back))
                }
            } else if record.summary?.photos == 0 { Text("No photos yet") }
            // Without a picture of a project that was read, there's nothing to show, as with only rejects.
            else if record.summary == nil, record.picture == nil { Text("Preview unavailable") }
        }.frame(width: layout.picture_width, height: layout.picture_height)
            .overlay(alignment: .bottomLeading) {
                if let warning {
                    Label(warning, systemImage: "clock.arrow.circlepath")
                        .photoPlate(5).foregroundStyle(.white)
                }
            }
    }

    var body: some View {
        let words = words, usable = current || projects.locked == nil
        let spoken = [record.name] + words.spoken + [warning].compactMap { $0 }
        Button { projects.choose(record) } label: {
            VStack(alignment: .leading, spacing: 0) {
                preview(usable)
                HStack(spacing: 6) {
                    Text(record.name).font(.system(size: Style.heading, weight: .semibold))
                        .captionInk(current ? .active : usable ? .ink : nil)
                    Spacer(minLength: 0)
                    Text(words.opened).captionInk(current ? .ink : nil).fixedSize()
                }.frame(height: 18).padding(.top, 6)
                ViewThatFits(in: .horizontal) {
                    line(words.first, words.last, warns: words.warns)
                    // The name of a drive to connect matters more than how many photos there are.
                    line(words.short ?? words.first, words.warns ? "" : words.last, warns: words.warns)
                }.frame(height: 17)
            }
            .lineLimit(1).font(.figures(Style.body)).captionInk()
            .padding(Wall.edge)
            .overlay { if outlined { Self.plate.strokeBorder(Color.active, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(TileStyle(hovering: hovering)).focusable(false).disabled(!usable)
        .onContinuousHover {
            pointer.moved = .now
            let here = if case .active = $0 { true } else { false }
            if hovering != here { (hovering, pointer.visit) = (here, pointer.visit + 1) }
        }
        .help(([record.file.path] + [words.away].compactMap { $0 }).joined(separator: "\n"))
        .contextMenu {
            Button("Show in Finder") { Finder.reveal(record.file) }
            Button("Back Up…") { projects.backUp(record) }
            Divider()
            Button("Remove from List") { projects.remove(record) }.disabled(current || projects.opening)
        }
        .accessibilityLabel(spoken.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(current ? .isSelected : [])
        .task(id: record.picture) {
            guard let key = record.picture else { picture = nil; return }
            let file = projects.list.picture(record.id)
            picture = await Task.detached(priority: .userInitiated) { ProjectWords.read(file) }.value.map { (key, $0) }
        }
    }

    private func line(_ left: String, _ right: String, warns: Bool) -> some View {
        HStack(spacing: 6) {
            if warns { Image(systemName: "exclamationmark.triangle") }
            Text(left).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(right).captionInk().fixedSize()
        }.captionInk(warns ? .warning : nil)
    }
}

/// While the pointer rests on a project, more of its photos take turns in the picture. The largest one stays, and the
/// saved picture under this never changes.
struct OtherPhotos: View {
    /// Not observed, so that moving the pointer draws nothing.
    final class Pointer {
        var moved = ContinuousClock.now
        /// Changes when it comes and when it leaves.
        var visit = 0
    }

    let projects: Projects
    let project: ProjectRecord.ID
    let picture: (key: String, image: CGImage)
    let pointer: Pointer
    /// SwiftUI keeps this until it has faded, also if the pointer is back by then. That one is another visit.
    let visit: Int
    @Environment(\.controlActiveState) private var window
    @ViewState private var shown = [(turn: Int, image: CGImage)]()
    @ViewState private var menu = false
    /// Changes when the wall scrolls.
    @ViewState private var scrolled = 0

    fileprivate static let back = Animation.linear(duration: 0.2)
    /// Reduce Motion and Low Power Mode.
    @MainActor static var quiet = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled }
    /// The checks don't wait as long as people do, and count what still runs.
    @MainActor static var pace = 1.0
    @MainActor static var elapsed = { (since: ContinuousClock.Instant) in since.duration(to: .now) }
    @MainActor static var rest: Duration { .seconds(0.45 * pace) }
    @MainActor private(set) static var running = 0
    @MainActor private(set) static var turns = 0

    private struct Moment: Equatable {
        let picture: String, active: Bool, scrolled: Int
    }

    var body: some View {
        ZStack { ForEach(shown, id: \.turn) { Image(decorative: $0.image, scale: 2).resizable().transition(.opacity) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                GeometryReader { place in
                    Color.clear.onChange(of: place.frame(in: .global).origin) {
                        pointer.moved = .now
                        // At once. A fade would cost the scrolling frames.
                        if !shown.isEmpty { (shown, scrolled) = ([], scrolled + 1) }
                    }
                }
            }
            .allowsHitTesting(false)
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in menu = true }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in menu = false }
            .task(id: Moment(picture: picture.key, active: window == .key && !menu, scrolled: scrolled)) {
                Self.running += 1
                await takeTurns()
                Self.running -= 1
            }
    }

    private var goesOn: Bool { !Task.isCancelled && pointer.visit == visit && !Self.quiet() }

    private func takeTurns() async {
        if !shown.isEmpty { withAnimation(Self.back) { shown = [] } }
        guard window == .key, !menu, !Self.quiet() else { return }
        pointer.moved = .now
        let rest = Self.rest
        while true {
            let remaining = rest - Self.elapsed(pointer.moved)
            if remaining <= .zero { break }
            guard (try? await Task.sleep(for: remaining)) != nil else { return }
        }
        // A photo that was just rejected is still in the file until then.
        await projects.drawing?.value
        let file = projects.list.extras(project), key = picture.key
        guard goesOn, projects.list[project]?.picture == key,
              let extras = await Task.detached(priority: .userInitiated, operation: { ProjectExtras(file, of: key) }).value else { return }
        var image = picture.image
        for (index, turn) in extras.turns().enumerated() {
            let before = image
            guard goesOn, let next = await Task.detached(priority: .userInitiated, operation: { extras.draw(turn, on: before) }).value, goesOn else { break }
            image = next
            Self.turns += 1
            withAnimation(.easeInOut(duration: 0.7 * Self.pace)) { shown.append((index, next)) }
            try? await Task.sleep(for: .seconds(1.8 * Self.pace))
            guard !Task.isCancelled else { return }
            // Covered by the last one since its fade ended.
            shown = shown.suffix(1)
        }
        if Self.quiet(), !shown.isEmpty { withAnimation(Self.back) { shown = [] } }
    }
}

/// What a tile says under its picture.
struct ProjectWords: Equatable {
    /// The two ends of the second line: how many photos and when they were taken, or why it can't be opened and how many.
    var first = "", last = "", opened = ""
    /// Without the picks, for a narrow tile.
    var short: String?
    var drive: String?
    /// Where the photos are, if none of them can be reached.
    var away: String?
    var warns = false
    private var current = false

    init(_ record: ProjectRecord, _ place: ProjectPlace?, mounted: Set<String>, current: Bool, now: Date = .now) {
        self.current = current
        drive = record.drive
        opened = current ? "Current" : record.opened.map { Self.opened($0, now) } ?? ""
        var counts = ""
        if let summary = record.summary, summary.photos > 0 {
            short = PhotoCount(files: summary.photos, pairs: 0).short
            counts = short! + (summary.picks > 0 ? ", \(summary.picks.formatted()) picked" : "")
            let drives = summary.drives.filter { !mounted.contains($0) }
            last = Self.taken(summary.first, summary.last)
            if !drives.isEmpty, drives.count == summary.drives.count {
                last = "Originals not connected"
                away = "Originals on \(drives.formatted(.list(type: .and))), not connected"
            }
        }
        first = counts
        guard !current else { return }
        switch place {
        case .disconnected: first = "Connect \(record.drive ?? "the drive") to open"
        case .newer: first = "Update flowstate to open"
        case .missing: first = "Project file not found"
        case .stalled: first = "\(record.drive ?? "The drive") isn’t responding"
        case .ready, nil: return
        }
        (last, short, warns) = (short ?? "", nil, true)
        if place != .missing { drive = nil }
    }

    var spoken: [String] { [first, warns ? last : away ?? last, drive.map { "on \($0)" } ?? "", current ? "Current project" : opened] }

    static func opened(_ date: Date, _ now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Opened today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Opened yesterday" }
        let recent = now.timeIntervalSince(date) < 300 * 86400
        return "Opened " + (recent ? date.formatted(.dateTime.day().month(.abbreviated)) : date.formatted(.dateTime.month(.abbreviated).year()))
    }

    private static let days: DateIntervalFormatter = {
        let format = DateIntervalFormatter()
        format.timeZone = .gmt
        format.dateTemplate = "dMMMyyyy"
        return format
    }()

    static func taken(_ first: String?, _ last: String?) -> String {
        func date(_ day: String?) -> Date? {
            guard let parts = day?.split(separator: ":").compactMap({ Int($0) }), parts.count == 3 else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        }
        guard let first = date(first), let last = date(last) else { return "" }
        // More than a year apart, the days say nothing.
        if last.timeIntervalSince(first) > 366 * 86400 {
            let years = [first, last].map { $0.formatted(Date.FormatStyle(timeZone: .gmt).year()) }
            return years.joined(separator: "–")
        }
        return days.string(from: first, to: last).replacing(/\s*–\s*/, with: "–")
    }

    static func read(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// Only appears when opening takes long enough to notice.
struct OpeningProject: View {
    let projects: Projects
    @ViewState private var picture: CGImage?

    var body: some View {
        VStack(spacing: 12) {
            if let picture { Image(decorative: picture, scale: 2).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: 560) }
            HStack {
                ProgressView().controlSize(.small)
                if projects.moving {
                    Text("Moving your project and making a backup…").foregroundStyle(Color.ink)
                } else {
                    Text("Opening \(projects.loading ?? "project")…").foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop", action: projects.stopOpening).buttonStyle(StudioButtonStyle())
                }
            }.frame(maxWidth: 560)
        }
        .font(.system(size: Style.body)).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).modifier(PanelSurface(kind: .floating))
        .task {
            guard let file = projects.loadingPicture else { return }
            picture = await Task.detached(priority: .userInitiated) { ProjectWords.read(file) }.value
        }
    }
}
