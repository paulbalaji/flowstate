import SwiftUI
import Grain

struct StatisticsSheet: View {
    let photos: [Photo]
    let scope: String
    let dismiss: () -> Void
    @ViewState private var field = MetadataField.focalLength
    @ViewState private var report: ShootingStats?

    var body: some View {
        // Its height depends on the numbers, so it waits for them. After that the old ones stay until the new ones are there.
        ZStack { if let report { statistics(report) } }
        .task(id: Request(field: field, total: photos.count)) {
            let selected = field
            let result = await Task.detached(priority: .userInitiated) { [photos] in
                ShootingStats(photos, by: selected)
            }.value
            if !Task.isCancelled { report = result }
        }
    }

    private func statistics(_ report: ShootingStats) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Shooting Statistics").font(.system(size: Style.title, weight: .medium))
                Spacer()
                Text(scope + "  ·  " + report.size.label).font(.figures(Style.body)).captionInk().lineLimit(1)
            }
            if photos.isEmpty {
                EmptyMessage(title: "No photos in this view") {}
            } else {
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
                StudioForm { table(report) }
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
