import Grain
import SwiftUI

extension OriginalMatch {
    var date: String? {
        record.map {
            Date(timeIntervalSince1970: Double($0.finished))
                .formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "en_GB")))
        }
    }

    // Compare a suggestion with the version that matched. For an exact
    // export the file itself shows that edit, so show today's edit beside it.
    var comparison: Photo {
        var item = photo
        if !exact { item.edits = record?.edits ?? Edits() }
        return item
    }
}

extension Library {
    func chooseExport() {
        let panel = NSOpenPanel()
        panel.title = "Find Exported Edit"
        panel.message = "Choose an exported photo to find the edit you used."
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url { findOriginal(url) }
    }

    @discardableResult
    func findOriginal(_ url: URL) -> Bool {
        guard job == nil, !presenting, !toolOpen, draft == nil, url.isFileURL, WorkspaceKeys.finishEntry() else { return false }
        run { [self] in
            status = "Finding exported edit…"
            let result = try await Catalogue.Journal(catalogue).findOriginal(url, in: photos, engine: worker)
            guard let search = currentSearch(result) else { throw Failure("The catalogue changed. Check the photos and try again.") }
            if let first = search.matches.first, search.matches.count == 1, first.exact {
                openMatch(first)
                if !first.changed { return }
            } else {
                status = search.matches.isEmpty ? "No match" : "Compare photos"
            }
            originalSearch = search
        }
        return true
    }

    func openMatch(_ match: OriginalMatch) {
        originalSearch = nil
        if !visible.contains(where: { $0.id == match.photo.id }) { recall(SavedFilter(name: "")) }
        revealStackMember(match.photo.id)
        select(match.photo)
        send(.develop)
        status = match.exact ? "Exported from this photo on \(match.date ?? "")" : "Possible match"
        matchStatus = status
    }

    func recover(_ match: OriginalMatch, asCopy: Bool) {
        guard let record = match.record, let date = match.date else { return }
        openMatch(match)
        guard let photo = active, photo.id == match.photo.id, photo.digest == match.photo.digest else { return }
        if asCopy {
            createCopy(edits: record.edits)
        } else {
            change([photo.id]) { item in
                var snapshots = item.snapshots ?? []
                snapshots.append(.init(name: "Export · \(date)", edits: record.edits))
                item.snapshots = snapshots
            }
            if error == nil { status = "Saved in Snapshots · \(date)" }
        }
    }
}

struct FindOriginal: View {
    let lib: Library
    let search: OriginalSearch
    @ViewState private var selected: Int
    @FocusState private var navigating: Bool

    init(lib: Library, search: OriginalSearch) {
        self.lib = lib
        self.search = search
        let index = search.matches.firstIndex { $0.exact && $0.record?.photo.filename == search.filename }
        _selected = ViewState(initialValue: index ?? 0)
    }

    private var results: [OriginalMatch] { search.matches }
    private var current: OriginalMatch? { results.isEmpty ? nil : results[selected] }
    private var opened: Bool { results.count == 1 && current?.exact == true }

    private var title: String {
        guard let hit = current else { return "No match in this catalogue" }
        if opened, let date = hit.date { return "Exported from this photo on \(date)" }
        if hit.exact { return opened ? "Matching export" : "\(results.count) matching exports" }
        return results.count == 1 ? "Possible match" : "\(results.count) possible matches"
    }

    var body: some View {
        GeometryReader { area in
            let width = min(1000, area.size.width - 24)
            let columns = min(results.count, max(1, Int(width / 124)))
            let twoRows = results.count > columns && area.size.height >= 640
            let strip: CGFloat = results.count < 2 ? 0 : (twoRows ? 200 : 96)
            let height = max(1, min(width * 0.34, area.size.height - 182 - strip))
            VStack(alignment: .leading, spacing: 16) {
                Text(title).font(.system(size: Style.title, weight: .medium))
                HStack(spacing: Style.margin) {
                    VStack(alignment: .leading, spacing: Style.groupGap) {
                        if let image = search.image {
                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                                .frame(maxWidth: .infinity).frame(height: height).background(Color.well)
                        }
                        caption(current?.exact == true ? "Then" : "Your file", search.filename)
                    }.frame(minWidth: 0, maxWidth: .infinity)
                    if let hit = current {
                        VStack(alignment: .leading, spacing: Style.groupGap) {
                            frame(hit, height: height, edge: 1024).id(selected)
                            caption(hit.exact ? "Now" : "Original",
                                    hit.photo.name + (hit.photo.virtualCopy == nil ? "" : " · Virtual copy"))
                                .help(hit.photo.url.path)
                        }.frame(minWidth: 0, maxWidth: .infinity)
                    } else {
                        Text("Try an uncropped version or open the catalogue you exported it from.")
                            .foregroundStyle(Color.quietInk).padding(Style.margin).frame(maxWidth: .infinity)
                    }
                }
                if results.count > 1 { candidates(columns).frame(height: strip) }
                actions
            }
            .font(.system(size: Style.body)).foregroundStyle(Color.ink)
            .buttonStyle(StudioButtonStyle()).padding(Style.margin).frame(width: width)
            .dialogueSurface()
            .position(x: area.size.width / 2, y: area.size.height / 2)
        }
    }

    private func caption(_ label: String, _ name: String) -> some View {
        HStack {
            Text(label).foregroundStyle(Color.quietInk).fixedSize()
            Text(name).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
        }
    }

    private func frame(_ hit: OriginalMatch, height: CGFloat, edge: Int) -> some View {
        FrameView(engine: lib.viewer, photo: hit.comparison, edge: edge, originalRevision: lib.revision(for: hit.photo))
            .frame(maxWidth: .infinity).frame(height: height).background(Color.well)
    }

    private var labels: [String] {
        let times = results.map { String($0.photo.displayCapture.suffix(8)) }
        if !times.contains(""), Set(times).count == results.count { return times }
        let edits = results.map { $0.record?.edits ?? $0.photo.edits }
        if Set(edits.map(\.exposure)).count > 1 {
            return edits.map { String(format: "%+.2f EV", $0.exposure) }
        }
        if Set(edits.map(\.profile.title)).count > 1 { return edits.map(\.profile.title) }
        let names = results.map { $0.photo.name }
        if Set(names).count > 1 { return names }
        let files = results.map { $0.record?.photo.filename ?? $0.photo.name }
        if Set(files).count > 1 { return files }
        let dates = results.compactMap(\.date)
        if dates.count == results.count, Set(dates).count > 1 { return dates }
        return results.indices.map { "Photo \($0 + 1)" }
    }

    private func candidates(_ columns: Int) -> some View {
        let labels = labels
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: 8) {
                    ForEach(results.indices, id: \.self) { i in
                        Button {
                            selected = i
                            navigating = true
                        } label: {
                            VStack(spacing: 4) {
                                frame(results[i], height: 74, edge: 640)
                                    .border(i == selected ? Color.active : .clear, width: 2)
                                Text(labels[i]).font(.figures(Style.small)).lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(i == selected ? Color.active : Color.quietInk)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(i == selected ? .isSelected : [])
                        .help(results[i].photo.url.path).id(i)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .focusable().focusEffectDisabled().focused($navigating)
            .onAppear { navigating = true; proxy.scrollTo(selected) }
            .onKeyPress { key in
                switch key.key {
                case .leftArrow: selected = max(0, selected - 1)
                case .rightArrow: selected = min(results.count - 1, selected + 1)
                case .upArrow: selected = max(0, selected - columns)
                case .downArrow: selected = min(results.count - 1, selected + columns)
                default: return .ignored
                }
                proxy.scrollTo(selected)
                return .handled
            }
        }
    }

    private var actions: some View {
        HStack {
            if let hit = current {
                if opened {
                    Text("Save the exported edit without changing your current edit.").foregroundStyle(Color.quietInk)
                } else if let date = hit.date, let record = hit.record {
                    caption("Export", record.photo.filename)
                    Text("· \(date)").foregroundStyle(Color.quietInk).fixedSize()
                }
                Spacer()
                Button(opened ? "Done" : "Cancel", action: lib.cancelPresentation).keyboardShortcut(.cancelAction)
                if hit.changed {
                    Button("Create Virtual Copy") { lib.recover(hit, asCopy: true) }
                    Button("Save Snapshot") { lib.recover(hit, asCopy: false) }
                        .buttonStyle(StudioButtonStyle(primary: opened))
                        .keyboardShortcut(opened ? .defaultAction : nil)
                }
                if !opened {
                    Button("Open") { lib.openMatch(hit) }.buttonStyle(StudioButtonStyle(primary: true))
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                Spacer()
                Button("Done", action: lib.cancelPresentation).keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioButtonStyle(primary: true))
            }
        }
    }
}
