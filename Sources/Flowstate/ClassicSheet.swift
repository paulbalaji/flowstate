import Grain
import SwiftUI

struct ClassicSheet: View {
    let lib: Library
    let project: String

    private func count(_ n: Int, _ noun: String, plural: String? = nil) -> String {
        guard n > 0 else { return "" }
        return n.formatted() + " " + (n == 1 ? noun : plural ?? noun + "s")
    }

    private func list(_ items: [String]) -> String {
        items.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder private func row(_ title: String, _ detail: String, warning: Bool = false) -> some View {
        if !detail.isEmpty {
            Color.rule.frame(height: 1)
            HStack(alignment: .firstTextBaseline, spacing: Style.edge) {
                Text(title).font(.system(size: Style.heading, weight: .semibold))
                    .foregroundStyle(warning ? Color.warning : Color.ink)
                    .frame(width: 136, alignment: .leading)
                Text(detail).lineSpacing(3)
            }
            .padding(.vertical, 4)
        }
    }

    private func summary(_ plan: ClassicImport) -> some View {
        let r = plan.report
        let photos = count(r.added, "photo")
        let included = list([r.added > 0 ? "Original folders" : "", count(r.ratings, "rating"),
                             count(r.flags, "flag"), count(r.memberships, "collection membership")])
        let left = list([
            count(r.copies, "virtual copy", plural: "virtual copies"), count(r.snapshots, "snapshot"),
            count(r.history, "history step"), count(r.stacks, "stack"), count(r.sets, "collection set"),
            count(r.rules, "smart collection"), count(r.ambiguous, "ambiguous collection membership"),
            count(r.labels, "colour label"), count(r.keywords, "keyword assignment"),
            count(r.titles, "title"), count(r.captions, "caption"), count(r.credits, "credit"),
            count(r.unread, "unreadable metadata record"), count(r.unsupported, "unsupported file or path", plural: "unsupported files or paths")
        ])
        let edits = r.edits == 0 ? "" : "Edits on \(count(r.edits, "photo"))"
        let offline = plan.offline.keys.sorted().map { "\($0) · \(count(plan.offline[$0] ?? 0, "photo"))" }
        let skipped = count(r.skipped, "previously added photo")
        let unchanged = skipped.isEmpty ? "" : " \(skipped) left unchanged."
        return VStack(alignment: .leading, spacing: 10) {
            Text(r.added == 0 ? "No new photos for \(project)" :
                 lib.classicDone ? "Added \(photos) to \(project)" : "\(count(r.added, "new photo")) for \(project)")
                .font(.system(size: Style.heading, weight: .semibold))
            Text("Originals stay in place." + unchanged)
                .foregroundStyle(Color.quietInk)
            row("Included", included)
            row("Left in Lightroom", [edits, left].filter { !$0.isEmpty }.joined(separator: "\n"), warning: true)
            row("Offline", offline.joined(separator: "\n"), warning: true)
            if r.offline > 0 {
                Text("You can rate offline photos. Reconnect the originals to view or export them.")
                    .foregroundStyle(Color.quietInk)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Style.margin) {
            HStack {
                Text(lib.classicDone ? "Import complete" : "Import Lightroom Catalogue")
                    .font(.system(size: Style.title, weight: .semibold)).layoutPriority(1)
                Spacer()
                Text(lib.classicPlan?.name ?? "").lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.quietInk)
            }
            Color.rule.frame(height: 1)
            if let plan = lib.classicPlan {
                StudioForm { summary(plan) }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading a private copy of the catalogue…")
                }
            }
            Color.rule.frame(height: 1)
            HStack {
                if lib.classicProgress > 0, lib.job != nil, let plan = lib.classicPlan {
                    ProgressView(value: Double(lib.classicProgress), total: Double(plan.photos.count))
                    Text("\(lib.classicProgress) of \(plan.photos.count)").monospacedDigit()
                } else {
                    Text("Your Lightroom catalogue stays unchanged.").foregroundStyle(Color.quietInk)
                }
                Spacer()
                if lib.classicDone {
                    if lib.undo != nil {
                        Button("Undo Import") { lib.closeClassic(undoImport: true) }
                    }
                    Button("Show in Library") { lib.closeClassic() }
                        .keyboardShortcut(.defaultAction).buttonStyle(StudioButtonStyle(primary: true))
                } else if lib.classicPlan?.photos.isEmpty == true {
                    Button("Done") { lib.closeClassic() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { lib.closeClassic() }.keyboardShortcut(.cancelAction)
                    if let plan = lib.classicPlan, lib.job == nil {
                        Button("Import \(count(plan.photos.count, "photo"))") { lib.importClassic() }
                            .keyboardShortcut(.defaultAction).buttonStyle(StudioButtonStyle(primary: true))
                    }
                }
            }.buttonStyle(StudioButtonStyle())
        }
        .font(.system(size: Style.body))
        .padding(Style.margin).frame(width: 644).dialogueSurface()
        .padding(Style.margin)
    }
}
