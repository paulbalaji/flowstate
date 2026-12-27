import Grain
import SwiftUI

extension OriginalMatch {
    var date: String? {
        record.map { Date(timeIntervalSince1970: Double($0.finished)).formatted(date: .abbreviated, time: .standard) }
    }

    var changed: Bool { record.map { $0.edits != photo.edits } ?? false }
}

extension Library {
    func chooseExport() {
        let panel = NSOpenPanel()
        panel.title = "Find Original"
        panel.message = "Choose an exported picture to find its original in this catalogue."
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url { findOriginal(url) }
    }

    @discardableResult
    func findOriginal(_ url: URL) -> Bool {
        guard job == nil, !presenting, !cropTool, draft == nil, url.isFileURL, WorkspaceKeys.finishEntry() else { return false }
        run { [self] in
            status = "Finding original…"
            let found = try await Catalogue.Journal(catalogue).findOriginal(url, in: photos, engine: worker)
            guard let first = found.first else {
                status = "No match"
                error = "No matching export or photo found in this catalogue for “\(url.lastPathComponent)”."
                return
            }
            if found.count == 1 && first.exact {
                openMatch(first)
                if !first.changed { return }
            } else {
                status = first.exact ? "Several exports match" : "Possible matches by picture only"
            }
            originalMatches = found
        }
        return true
    }

    func openMatch(_ match: OriginalMatch) {
        originalMatches = []
        if !visible.contains(where: { $0.id == match.photo.id }) { recall(SavedFilter(name: "")) }
        select(match.photo)
        send(.develop)
        status = match.exact ? "Exported \(match.date ?? "")" : "Possible match by picture only"
    }

    func recover(_ match: OriginalMatch, asCopy: Bool) {
        guard let record = match.record, let date = match.date else { return }
        openMatch(match)
        guard let photo = active, photo.id == match.photo.id, photo.digest == record.photo.digest else { return }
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
    let results: [OriginalMatch]

    var body: some View {
        let exact = results.first?.exact == true
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(exact ? (results.count == 1 ? "Export found" : "Matching exports") : "Possible matches")
                .font(.system(size: Style.title, weight: .medium))
            if !exact {
                Text("Matched by picture only. The original and edit are unconfirmed.")
                    .foregroundStyle(Color.quietInk)
            }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Style.margin) {
                    ForEach(results.indices, id: \.self) { i in
                        candidate(results[i])
                    }
                }.padding(.bottom, 8)
            }.fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done", action: lib.cancelPresentation).keyboardShortcut(.cancelAction)
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink)
        .buttonStyle(StudioButtonStyle()).padding(Style.margin)
        .frame(maxWidth: results.count == 1 ? 480 : 926)
        .background(Color.panel).border(Color.rule).padding(24)
    }

    private func candidate(_ hit: OriginalMatch) -> some View {
        let photo = hit.photo
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let record = hit.record, hit.changed {
                    preview(photo, title: "Export", edits: record.edits)
                }
                if hit.record == nil {
                    preview(photo, title: "Original", edits: Edits())
                } else {
                    preview(photo, title: "Current", edits: photo.edits)
                }
            }
            Text(photo.name + (photo.virtualCopy == nil ? "" : " · Virtual copy"))
                .font(.fileName(Style.body)).help(photo.url.path)
            if let record = hit.record, let date = hit.date {
                Text("Exported \(date)")
                Text("\(record.photo.filename) · \(ByteCountFormatter.string(fromByteCount: Int64(record.photo.bytes), countStyle: .file))")
                    .foregroundStyle(Color.quietInk)
            } else {
                Text(photo.displayCapture).foregroundStyle(Color.quietInk)
                Text("No matching export record")
            }
            HStack {
                if results.count > 1 || !hit.exact {
                    Button("Open") { lib.openMatch(hit) }.buttonStyle(StudioButtonStyle(primary: true))
                }
                if hit.changed {
                    Button("Save Snapshot") { lib.recover(hit, asCopy: false) }
                    Button("Create Virtual Copy") { lib.recover(hit, asCopy: true) }
                }
            }
        }.lineLimit(1).frame(width: hit.changed ? 428 : 240, alignment: .leading)
    }

    private func preview(_ photo: Photo, title: String, edits: Edits) -> some View {
        var item = photo
        item.edits = edits
        return VStack(alignment: .leading) {
            FrameView(engine: lib.viewer, photo: item, edge: 512, originalRevision: lib.revision(for: photo))
                .frame(maxWidth: .infinity).frame(height: 155).background(Color.stage)
            Text(title).foregroundStyle(Color.quietInk)
            Text("\(edits.profile.title) · \(edits.exposure, specifier: "%+.2f") EV")
                .foregroundStyle(Color.quietInk).font(.figures(Style.body))
        }
    }
}
