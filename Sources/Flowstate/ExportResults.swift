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
            Text(summary.title).font(.system(size: Style.title, weight: .medium))
            Text(summary.counts).font(.figures(Style.body))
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
                    VStack(alignment: .leading, spacing: Style.margin) {
                        ForEach(summary.groups, id: \.reason) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.items.count == 1 ? group.reason : "\(PhotoCount.fileLabel(group.items.count))  ·  \(group.reason)")
                                    .fontWeight(.medium).foregroundStyle(Color.active)
                                ForEach(group.items.indices, id: \.self) { i in
                                    let item = group.items[i]
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(item.source.name).help(item.source.url.path)
                                        Spacer(minLength: 0)
                                        if item.filename != item.source.name {
                                            Text(item.filename).foregroundStyle(appearance.caption).help(item.filename)
                                        }
                                    }
                                    .font(.fileName(Style.body)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        ForEach(summary.details.indices, id: \.self) { Text(summary.details[$0]) }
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
}
