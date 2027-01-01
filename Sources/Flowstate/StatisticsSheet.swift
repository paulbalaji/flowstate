import SwiftUI
import Grain

struct StatisticsSheet: View {
    let photos: [Photo]
    let scope: String
    let dismiss: () -> Void
    /// Replaced in checks that hold the answer back.
    var count: @Sendable ([Photo], MetadataField) async -> ShootingStats = { ShootingStats($0, by: $1) }
    @ViewState private var field = MetadataField.focalLength
    @ViewState private var report: ShootingStats?
    /// What has taken long enough to say so.
    @ViewState private var slow: Request?

    var body: some View {
        let request = Request(field: field, total: photos.count)
        // Its height depends on the numbers, so a small project opens with them and doesn't grow afterwards.
        ZStack { if report != nil || slow == request { statistics(slow: slow == request) } }
        .task(id: request) {
            let result = await Task.detached(priority: .userInitiated) { [photos, count] in await count(photos, request.field) }.value
            if !Task.isCancelled { report = result }
        }
        .task(id: request) {
            slow = nil
            try? await Task.sleep(for: .seconds(0.3))
            if !Task.isCancelled, report?.field != request.field { slow = request }
        }
    }

    private func statistics(slow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Shooting Statistics").font(.system(size: Style.title, weight: .medium)).fixedSize()
                Spacer(minLength: Style.margin)
                // Only the name gives way, however long it is.
                HStack(spacing: 6) {
                    Text(scope).lineLimit(1).truncationMode(.middle).help(scope)
                    if let report { Text("·  " + report.size.label).fixedSize() }
                }.font(.figures(Style.body)).captionInk()
            }
            if photos.isEmpty {
                EmptyMessage(title: "No photos in this view") {}
            } else if let report {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    metric(percent(report.overall.keeperRate) + " keepers")
                    metric(report.overall.picks.formatted() + " picked")
                    metric(report.rejected.formatted() + " rejected")
                    metric(report.unflagged.formatted() + " unflagged")
                }
                .help(report.divided ? "A photo is picked if its RAW or its JPEG is." : "")
                HStack {
                    Text("Group by")
                    StudioPicker("Group by", selection: $field,
                                 options: MetadataField.allCases.filter { $0 != .flag && $0 != .capture },
                                 title: { $0.rawValue }).frame(maxWidth: 145)
                    Spacer()
                    columns("Photos", "Picked", "Keepers", key: true).captionInk()
                        .help("Keepers are picked photos out of all photos in the group, unflagged ones included.")
                }
                // Rows of the previous choice would be wrong below the new one. They only keep their place.
                let current = report.field == field
                StudioForm { table(report).opacity(current ? 1 : 0).accessibilityHidden(!current) }
                    .overlay { if !current, slow { ProgressView().controlSize(.small) } }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Counting photos…")
                }.captionInk()
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            }
        }
        .dialogue(.table)
    }

    private struct Request: Equatable {
        let field: MetadataField
        let total: Int
    }

    private func percent(_ rate: Double?) -> String {
        rate?.formatted(.percent.precision(.fractionLength(0))) ?? "N/A"
    }

    private func metric(_ phrase: String) -> some View {
        Figures(phrase, size: 26).fixedSize().frame(maxWidth: .infinity, alignment: .leading)
    }

    private func columns(_ total: String, _ picked: String, _ rate: String, key: Bool = false) -> some View {
        HStack {
            HStack(spacing: 4) {
                if key { PhotoCell(kind: .outline).frame(width: 12, height: 7) }
                Text(total)
            }.frame(width: 62, alignment: .trailing)
            HStack(spacing: 4) {
                if key { PhotoCell(kind: .filled).frame(width: 12, height: 7) }
                Text(picked)
            }.frame(width: 57, alignment: .trailing)
            Text(rate).frame(width: 78, alignment: .trailing)
        }.font(.figures(Style.body))
    }

    private func table(_ report: ShootingStats) -> some View {
        // Photos without the detail come last, below the ones that say something.
        let keys = report.counts.keys.sorted { ($0 == .missing ? 1 : 0, $0) < ($1 == .missing ? 1 : 0, $1) }
        let peak = report.counts.values.map(\.total).max() ?? 1
        return LazyVStack(spacing: 0) {
            ForEach(keys, id: \.self) { key in
                if let count = report.counts[key] {
                    HStack {
                        Text(report.field.label(key)).lineLimit(1).truncationMode(.middle).help(report.field.label(key))
                            .frame(width: 204, alignment: .leading)
                        GeometryReader { geo in
                            PhotoCell(kind: .outline).frame(width: geo.size.width * CGFloat(count.total) / CGFloat(peak))
                            PhotoCell(kind: .filled).frame(width: geo.size.width * CGFloat(count.picks) / CGFloat(peak))
                        }.frame(height: 7)
                        columns("\(count.total.formatted())", "\(count.picks.formatted())", percent(count.keeperRate))
                    }.frame(height: Style.row)
                }
            }
        }
    }
}
