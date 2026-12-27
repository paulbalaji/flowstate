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
        let added = count(r.added, lib.classicDone ? "photo" : "new photo")
        let updated = r.updated > 0 ? "edits on \(count(r.updated, "existing photo"))" : ""
        let summary = list([added, updated])
        let heading = plan.count == 0 ? "No new photos or edits for \(project)" :
            lib.classicDone ? "Added \(summary) to \(project)" : "\(summary.prefix(1).uppercased())\(summary.dropFirst()) for \(project)"
        let labels = plan.photos.count { $0.colourLabel != nil }
        let included = list([r.added > r.added_copies ? "Original folders" : "",
                             count(r.added_copies, "virtual copy", plural: "virtual copies"), count(r.ratings, "rating"),
                             count(r.flags, "flag"), count(labels, "colour label for export", plural: "colour labels for export"), count(r.memberships, "collection membership")])
        let left = list([
            count(r.copies, "virtual copy", plural: "virtual copies"), count(r.snapshots, "snapshot"),
            count(r.orphan_edits, "set of edits without a photo", plural: "sets of edits without a photo"),
            count(r.broken_links, "photo without a matching original", plural: "photos without a matching original"),
            count(r.history, "history step"), count(r.stacks, "stack"), count(r.sets, "collection set"),
            count(r.rules, "smart collection"), count(r.ambiguous, "ambiguous collection membership"),
            count(r.labels - labels, "colour label"), count(r.keywords, "keyword assignment"),
            count(r.titles, "title"), count(r.captions, "caption"), count(r.credits, "credit"),
            count(r.unread, "unreadable metadata record"), count(r.unsupported, "unsupported file or path", plural: "unsupported files or paths")
        ])
        let complete = r.edits - plan.partial - plan.left
        let applied = list([
            complete > 0 ? "\(count(complete, "photo")) with flowstate’s profiles" : "",
            plan.partial > 0 ? "\(count(plan.partial, "photo")) with some settings left out" : ""
        ])
        let edits = [applied.isEmpty ? "" : applied + ".",
                     plan.left > 0 ? "The edits on \(count(plan.left, "photo")) stay in Lightroom." : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let offline = plan.offline.keys.sorted().map { "\($0) · \(count(plan.offline[$0] ?? 0, "photo"))" }
        let skipped = count(r.skipped, "previously added photo")
        let unchanged = skipped.isEmpty ? "" : " \(skipped) left unchanged."
        return VStack(alignment: .leading, spacing: 10) {
            Text(heading)
                .font(.system(size: Style.heading, weight: .semibold))
            Text("Originals stay in place." + unchanged)
                .foregroundStyle(Color.quietInk)
            row("Included", included)
            row("Edits", edits, warning: plan.partial + plan.left > 0)
            row("Left in Lightroom", left, warning: true)
            if r.mismatched > 0 {
                Text("\(count(r.mismatched, "file")) \(r.mismatched == 1 ? "doesn’t" : "don’t") match the catalogue.")
                    .foregroundStyle(Color.warning)
            }
            if r.duplicates > 0 {
                Text("\(count(r.duplicates, "duplicate reference")) skipped.").foregroundStyle(Color.quietInk)
            }
            row("Offline", offline.joined(separator: "\n"), warning: true)
            if r.offline > 0 {
                Text(r.offline == 1 ? "You can rate the offline photo. Reconnect the original to view or export it." :
                         "You can rate offline photos. Reconnect the originals to view or export them.")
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
                if plan.report.edits > 0 {
                    Text("Photos may look different in flowstate.")
                        .fontWeight(.medium)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Reading a private copy of the catalogue…")
                }
            }
            Color.rule.frame(height: 1)
            HStack {
                if lib.classicProgress > 0, lib.job != nil, let plan = lib.classicPlan {
                    ProgressView(value: Double(lib.classicProgress), total: Double(plan.count))
                    Text("\(lib.classicProgress) of \(plan.count)").monospacedDigit()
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
                } else if lib.classicPlan?.count == 0 {
                    Button("Done") { lib.closeClassic() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { lib.closeClassic() }.keyboardShortcut(.cancelAction)
                    if let plan = lib.classicPlan, lib.job == nil {
                        Button(plan.photos.isEmpty ? "Import Edits" : "Import \(count(plan.count, "photo"))") { lib.importClassic() }
                            .keyboardShortcut(.defaultAction).buttonStyle(StudioButtonStyle(primary: true))
                    }
                }
            }.buttonStyle(StudioButtonStyle())
        }
        .font(.system(size: Style.body))
        .padding(Style.margin).frame(width: 760).dialogueSurface()
        .padding(Style.margin)
    }
}
