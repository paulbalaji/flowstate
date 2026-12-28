import SwiftUI
import Grain

/// Keep the checked export set on screen, even when the selection in Library has changed.
struct ExportProgress: View {
    let lib: Library
    @ViewState private var current: Photo.ID?

    var body: some View {
        let batch = lib.exportBatch
        VStack(spacing: 1) {
            HStack(spacing: 1) {
                if let batch {
                    ExportPicture(lib: lib, photos: batch.pictures, current: $current, options: batch.options,
                                  names: batch.names, remove: nil, undo: nil)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let summary = lib.exportSummary {
                    ExportResults(lib: lib, summary: summary)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(lib.status).font(.figures(Style.heading))
                        ProgressView(value: lib.exportProgress)
                        Text("You can keep editing in Develop.").foregroundStyle(Color.quietInk)
                        Hairline()
                        if let batch {
                            Text(batch.options.format.rawValue)
                            Text(batch.folder.folderLabel).help(batch.folder.path).font(.fileName(Style.body)).lineLimit(2).truncationMode(.middle)
                        }
                        Spacer()
                    }.padding(Style.margin).frame(width: 300, alignment: .leading).background(Color.panel)
                }
            }
            if lib.job != nil {
                HStack {
                    Text(lib.status).font(.figures(Style.body))
                    Spacer()
                    if let batch { Button("Show in Finder") { Finder.show(batch.folder) } }
                    Button("Stop") { lib.stopJob() }
                }.padding(Style.edge).background(Color.panel)
            }
        }.background(Color.well).foregroundStyle(Color.ink).font(.system(size: Style.body)).buttonStyle(StudioButtonStyle())
    }
}

struct ExportResults: View {
    let lib: Library
    let summary: Library.ExportSummary

    var body: some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(summary.title).font(.system(size: Style.title, weight: .medium))
            Text(summary.counts).font(.figures(Style.body))
            Text(summary.folder.folderLabel).font(.fileName(Style.body)).lineLimit(1).truncationMode(.head)
                .foregroundStyle(Color.quietInk).help(summary.folder.path)
            if !summary.groups.isEmpty || !summary.details.isEmpty {
                Hairline()
                if !summary.groups.isEmpty {
                    HStack {
                        Text("Original")
                        Spacer()
                        Text("Export")
                    }
                    .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
                StudioForm {
                    VStack(alignment: .leading, spacing: Style.margin) {
                        ForEach(summary.groups, id: \.reason) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.items.count == 1 ? group.reason : "\(group.items.count) files  ·  \(group.reason)")
                                    .fontWeight(.medium).foregroundStyle(Color.active)
                                ForEach(group.items.indices, id: \.self) { i in
                                    let item = group.items[i]
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(item.source.name).help(item.source.url.path)
                                        Spacer()
                                        Text(item.filename).foregroundStyle(Color.quietInk)
                                    }
                                    .font(.fileName(Style.body))
                                }
                            }
                        }
                        if !summary.details.isEmpty { Text(summary.details.joined(separator: "\n")) }
                    }
                    .textSelection(.enabled)
                }
                Hairline()
            }
            Spacer(minLength: 0)
            HStack {
                Button("Show in Finder") { Finder.show(summary.folder) }
                if summary.retry != nil {
                    Button("Show in Library", action: lib.showMissingExports)
                }
            }
            HStack {
                Spacer()
                if summary.retry != nil {
                    Button("Try Again", action: lib.retryExport).disabled(lib.job != nil)
                }
                Button("Done") { lib.exportSummary = nil; lib.exportBatch = nil; lib.sheet = nil }.keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioButtonStyle(primary: true))
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink)
        .buttonStyle(StudioButtonStyle()).padding(Style.margin).frame(width: 336).frame(maxHeight: .infinity, alignment: .top).background(Color.panel)
    }
}
