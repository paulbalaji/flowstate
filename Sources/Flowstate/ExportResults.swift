import Grain
import SwiftUI

struct ExportResults: View {
    let lib: Library
    let summary: Library.ExportSummary

    private var title: String {
        if summary.cancelled { return "Export cancelled" }
        return summary.groups.isEmpty ? "Export complete" : "Export incomplete"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(title).font(.system(size: Style.title, weight: .medium))
            Text(summary.counts).font(.figures(Style.body))
            Text(summary.folder.path).font(.fileName(Style.body)).lineLimit(1).truncationMode(.head)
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
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.open(summary.folder) }
                if summary.retry != nil {
                    Button("Show in Library", action: lib.showMissingExports)
                }
                Spacer()
                if summary.retry != nil {
                    Button("Try Again", action: lib.retryExport).disabled(lib.job != nil)
                }
                Button("Done", action: lib.cancelPresentation).keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioButtonStyle(primary: true))
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink)
        .buttonStyle(StudioButtonStyle()).padding(Style.margin).frame(width: 540)
        .background(Color.panel).border(Color.rule)
        .frame(maxHeight: 490).padding(.vertical, Style.margin)
    }
}
