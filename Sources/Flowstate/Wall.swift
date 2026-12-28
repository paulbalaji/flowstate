import AppKit
import Grain
import GrainZig
import ImageIO
import SwiftUI

/// Every project on this Mac, each as one picture of its photos.
struct Wall: View {
    let projects: Projects
    @ViewState private var chosen: ProjectRecord.ID?
    @ViewState private var typed = (text: "", at: Date.distantPast)
    @ViewState private var keyboard = WorkspaceKeys.Focus()
    /// Tab put the keyboard on a button.
    @FocusState private var onButton: Bool

    private var records: [ProjectRecord] { projects.list.records }
    /// What the outline is on. The first one until an arrow key moves it.
    private var outlined: Int? {
        records.firstIndex { $0.id == chosen } ?? records.firstIndex { $0.id == projects.current } ?? (records.isEmpty ? nil : 0)
    }

    var body: some View {
        GeometryReader { area in
            let header = WorkspaceLayout(size: area.size, leftVisible: false, rightVisible: false).header
            let layout = sg_wall_layout(records.count, area.size.width, area.size.height - header - Self.footer)
            VStack(spacing: 0) {
                bar.focused($onButton).padding(.horizontal, Style.edge).frame(height: header).background(Color.well)
                Hairline()
                if records.isEmpty {
                    EmptyMessage(title: "No projects yet",
                                 detail: "A project keeps the edits, ratings and collections of a shoot. Your photos stay where they are.") {
                        Button("New Project…") { projects.choose(create: true) }.buttonStyle(StudioButtonStyle(primary: true))
                        Button("Open Other…") { projects.choose(create: false) }
                    }
                } else { grid(layout) }
                Hairline()
                tools.focused($onButton).padding(.horizontal, Style.edge).frame(height: Self.footer - 2)
            }
            .background(Color.panel)
            .background(WorkspaceKeys(focus: keyboard, presenting: false, suspendHover: {}) { press($0, layout) })
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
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

    private var bar: some View {
        HStack(spacing: 0) {
            Wordmark().padding(.trailing, 16)
            Text("Projects").font(.system(size: Style.heading)).foregroundStyle(Color.ink).accessibilityAddTraits(.isHeader)
            Spacer()
            if projects.library != nil {
                Button { projects.closeWall() } label: {
                    HStack(spacing: 8) {
                        Text("Back to \(Text(projects.title).foregroundStyle(Color.ink))").lineLimit(1).truncationMode(.middle)
                        Text("esc").foregroundStyle(Color.quietInk)
                    }.padding(.horizontal, 6)
                }.buttonStyle(ToolButtonStyle(word: true, width: nil)).accessibilityLabel("Back to \(projects.title)")
            }
        }
    }

    private func grid(_ layout: sg_wall) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(layout.tile), spacing: layout.spacing), count: Int(layout.columns)),
                          alignment: .leading, spacing: 0) {
                    ForEach(records) { record in
                        let outline = outlined.map { records[$0].id == record.id } == true
                        ProjectTile(projects: projects, record: record, layout: layout, outlined: outline).id(record.id)
                    }
                }.padding(.vertical, 5).padding(.horizontal, Style.edge).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: chosen) { if let chosen { proxy.scrollTo(chosen) } }
        }
    }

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
                Text(library.status).lineLimit(1)
                Button("Stop") { library.stopJob() }
            } else if projects.backingUp != nil { Button("Stop") { projects.stopBackup() } }
        }.buttonStyle(StudioButtonStyle())
    }

    private func press(_ event: NSEvent, _ layout: sg_wall) -> Bool {
        guard !projects.opening, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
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
            guard !onButton, let outlined else { return false }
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
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

private struct ProjectTile: View {
    let projects: Projects
    let record: ProjectRecord
    let layout: sg_wall
    let outlined: Bool
    @ViewState private var picture: CGImage?
    @ViewState private var hovering = false

    private var current: Bool { record.id == projects.current }
    private var words: ProjectWords { ProjectWords(record, projects.places[record.id], mounted: projects.mounted, current: current) }

    var body: some View {
        let words = words, usable = current || projects.locked == nil
        Button { projects.choose(record) } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    Color(white: 30 / 255)
                    if let picture { Image(decorative: picture, scale: 2).resizable() }
                    else if record.summary?.photos == 0 { Text("No photos yet") }
                    // Without a picture of a project that was read, there's nothing to show, as with only rejects.
                    else if record.summary == nil { Text("Preview unavailable") }
                }.frame(width: layout.picture_width, height: layout.picture_height)
                Text(record.name).font(.system(size: Style.heading, weight: .semibold)).foregroundStyle(usable ? Color.ink : .quietInk)
                    .truncationMode(.middle).frame(height: 18).padding(.top, 6)
                line(words.warns ? Color.warning : .quietInk, words.second, words.short, words.opened)
                line(.quietInk, words.third, nil, words.drive ?? "")
            }
            .lineLimit(1).font(.figures(Style.body)).foregroundStyle(Color.quietInk)
            .padding(EdgeInsets(top: 5, leading: 5, bottom: 10, trailing: 5))
            .background(hovering && usable ? Color.control : .clear)
            .overlay { if outlined { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.active, lineWidth: 1.5).padding(1) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(TileStyle()).focusable(false).disabled(!usable).onHover { hovering = $0 }
        .help(record.file.path)
        .contextMenu {
            Button("Show in Finder") { Finder.reveal(record.file) }
            Button("Back Up…") { projects.backUp(record) }
            Divider()
            Button("Remove from List") { projects.remove(record) }.disabled(current || projects.opening)
        }
        .accessibilityLabel(([record.name] + words.spoken).filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(current ? .isSelected : [])
        .task(id: record.picture) {
            guard record.picture != nil else { picture = nil; return }
            let file = projects.list.picture(record.id)
            picture = await Task.detached(priority: .userInitiated) { ProjectWords.read(file) }.value
        }
    }

    private func line(_ colour: Color, _ left: String, _ short: String?, _ right: String) -> some View {
        HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text(left)
                Text(short ?? left).truncationMode(.middle)
            }.foregroundStyle(colour)
            Spacer(minLength: 0)
            Text(right).fixedSize()
        }.frame(height: 17)
    }
}

/// What a tile says under its picture.
struct ProjectWords: Equatable {
    var second = "", third = "", opened = ""
    /// Without the picks, for a narrow tile.
    var short: String?
    var drive: String?
    var warns = false
    private var current = false

    init(_ record: ProjectRecord, _ place: ProjectPlace?, mounted: Set<String>, current: Bool, now: Date = .now) {
        self.current = current
        drive = record.drive
        opened = current ? "Current" : record.opened.map { Self.opened($0, now) } ?? ""
        var counts = ""
        if let summary = record.summary, summary.photos > 0 {
            short = summary.photos == 1 ? "1 photo" : "\(summary.photos.formatted()) photos"
            counts = short! + (summary.picks > 0 ? ", \(summary.picks.formatted()) picked" : "")
            let away = summary.drives.filter { !mounted.contains($0) }
            third = Self.taken(summary.first, summary.last)
            if !away.isEmpty, away.count == summary.drives.count {
                third = "Originals on \(away.formatted(.list(type: .and))), not connected"
            }
        }
        second = counts
        guard !current else { return }
        switch place {
        case .disconnected: second = "Connect \(record.drive ?? "the drive") to open"
        case .missing: second = "Project file not found"
        case .stalled: second = "\(record.drive ?? "The drive") isn’t responding"
        case .ready, nil: return
        }
        (third, short, warns) = (counts, nil, true)
        if place != .missing { drive = nil }
    }

    var spoken: [String] { [second, third, drive.map { "on \($0)" } ?? "", current ? "Current project" : opened] }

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
                Text("Opening \(projects.loading ?? "project")…").foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Stop", action: projects.stopOpening).buttonStyle(StudioButtonStyle())
            }.frame(maxWidth: 560)
        }
        .font(.system(size: Style.body)).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.panel)
        .task {
            guard let file = projects.loadingPicture else { return }
            picture = await Task.detached(priority: .userInitiated) { ProjectWords.read(file) }.value
        }
    }
}
