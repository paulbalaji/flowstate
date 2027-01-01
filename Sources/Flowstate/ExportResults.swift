import SwiftUI
import Grain

/// Keep the checked export set on screen, even when the selection in Library has changed.
struct ExportProgress: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    @ViewState private var current: Photo.ID?

    var body: some View {
        let batch = lib.exportSummary?.batch ?? lib.exportBatch
        HStack(spacing: appearance.frame.divider) {
            if let batch {
                let pictures = lib.exportSummary.map(lib.reportedPictures) ?? batch.pictures
                ExportPicture(lib: lib, photos: pictures, selection: PhotoCount.listing(pictures), current: $current, options: batch.options,
                              names: batch.preview.names, remove: nil, undo: nil,
                              outcomes: lib.exportSummary?.outcomes ?? lib.exportOutcomes, finished: lib.exportSummary != nil)
                    .modifier(PanelSurface(appearance: appearance, dark: .well, kind: .stage))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let summary = lib.exportSummary {
                ExportResults(lib: lib, summary: summary).modifier(PanelSurface(appearance: appearance))
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(lib.progressMessage).font(.figures(Style.heading))
                    ProgressView(value: lib.exportProgress)
                    Text("You can keep editing in Develop.").foregroundStyle(appearance.caption)
                    Hairline()
                    if let batch {
                        Text(batch.options.format.rawValue)
                        Text(batch.folder.folderLabel).help(batch.folder.path).font(.fileName(Style.body)).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer()
                    HStack {
                        if let batch { Button("Show in Finder") { Finder.show(batch.folder) } }
                        Spacer()
                        Button("Stop") { lib.stopJob() }
                    }
                }.padding(Style.margin).frame(width: 336, alignment: .leading).modifier(PanelSurface(appearance: appearance))
            }
        }.padding(appearance.frame.edge)
        .background(appearance == .dark ? Color.well : .clear).foregroundStyle(Color.ink).font(.system(size: Style.body)).buttonStyle(StudioButtonStyle())
    }
}

struct ExportResults: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let summary: Library.ExportSummary

    var body: some View {
        let canRetry = lib.canRetry(summary)
        let canShow = canRetry || !lib.remainingSkippedRaw(in: summary).isEmpty
        VStack(alignment: .leading, spacing: Style.groupGap) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    heading
                    Spacer(minLength: 0)
                    total
                }
                VStack(alignment: .leading, spacing: 2) { heading; total }
            }
            VStack(alignment: .leading, spacing: Style.groupGap) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Style.margin) { numbers }.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { numbers }
                }
                // 18 fill the panel, however the numbers share them out.
                if summary.countsPhotos, summary.batch.pictures.count <= 18 {
                    HStack(spacing: Style.groupGap) {
                        ForEach(summary.tally, id: \.label) { tally in
                            HStack(spacing: 3) {
                                ForEach(0..<tally.number, id: \.self) { _ in PhotoCell(kind: tally.cell).frame(width: 13, height: 6) }
                            }
                        }
                    }
                }
                ForEach(summary.remarks, id: \.self) { Text($0).font(.figures(Style.body)) }
            }
            .accessibilityRepresentation { Text(summary.counts) }
            Text(summary.folder.folderLabel).font(.fileName(Style.body)).lineLimit(1).truncationMode(.head)
                .foregroundStyle(appearance.caption).help(summary.folder.path)
            if !summary.groups.isEmpty || !summary.details.isEmpty {
                Hairline()
                if summary.groups.contains(where: { $0.items.contains { $0.source.name != $0.filename } }) {
                    HStack {
                        Text("Original")
                        Spacer()
                        Text("Export")
                    }
                    .font(.system(size: Style.small)).foregroundStyle(appearance.caption)
                }
                StudioForm {
                    VStack(alignment: .leading, spacing: Style.groupGap) {
                        ForEach(summary.groups, id: \.reason) { group in
                            if group.reason != summary.groups[0].reason { Hairline() }
                            let several = "\(PhotoCount.fileLabel(group.items.count))  ·  \(group.reason)"
                            entry(group.items.count, group.items.count == 1 ? group.reason : several) {
                                ForEach(group.items.indices, id: \.self) { i in
                                    let item = group.items[i]
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(item.source.name).help(item.source.url.path)
                                        Spacer(minLength: 0)
                                        if item.filename != item.source.name {
                                            Text(item.filename).fontWeight(.regular).foregroundStyle(appearance.caption).help(item.filename)
                                        }
                                    }
                                }
                            }
                        }
                        ForEach(summary.details.indices, id: \.self) { i in
                            if i > 0 || !summary.groups.isEmpty { Hairline() }
                            let note = summary.details[i]
                            entry(note.names.count, note.reason) { ForEach(note.names.indices, id: \.self) { Text(note.names[$0]) } }
                        }
                    }
                    .textSelection(.enabled)
                }
                Hairline()
            }
            Spacer(minLength: 0)
            if summary.retry != nil && !canRetry {
                Text("No photos left to retry in this project.")
            }
            if canShow {
                HStack {
                    Button("Show in Finder") { Finder.show(summary.folder) }
                    Button("Show in Library", action: lib.showMissingExports)
                }
            }
            HStack {
                if !canShow { Button("Show in Finder") { Finder.show(summary.folder) } }
                Spacer()
                if canRetry {
                    Button("Try Again", action: lib.retryExport).disabled(lib.job != nil)
                }
                Button("Done") { lib.sheet = nil }.keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioButtonStyle(primary: true, primaryFill: appearance.primaryFill))
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink)
        .buttonStyle(StudioButtonStyle()).padding(Style.margin).frame(width: 336).frame(maxHeight: .infinity, alignment: .top)
    }

    private var heading: some View { Text(summary.title).font(.system(size: Style.title, weight: .medium)).fixedSize() }

    /// The numbers below can count files, or share the photos between them.
    @ViewBuilder private var total: some View {
        if summary.tally.count > 1 || !summary.countsPhotos {
            Text(summary.total.label).font(.figures(Style.body)).foregroundStyle(appearance.caption).fixedSize()
        }
    }

    private var numbers: some View { ForEach(summary.tally, id: \.label) { Figures($0.label, size: 22) } }

    /// The names lead, as they say what needs another try. A long list would push its reason out of sight, so there it comes first.
    private func entry<Names: View>(_ count: Int, _ reason: String, @ViewBuilder names: () -> Names) -> some View {
        let long = count > 6
        return VStack(alignment: .leading, spacing: 4) {
            if long { Text(reason).fontWeight(.medium).foregroundStyle(Color.active) }
            names().font(.fileName(Style.body, weight: long ? .regular : .medium)).foregroundStyle(long ? Color.ink : .active)
                .fixedSize(horizontal: false, vertical: true)
            if !long { Text(reason) }
        }
    }
}
