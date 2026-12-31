import SwiftUI
import Grain

struct StatisticsSheet: View {
    let photos: [Photo]
    let scope: String
    let dismiss: () -> Void
    @ViewState private var field = MetadataField.focalLength
    @ViewState private var report: ShootingStats?

    var body: some View {
        GeometryReader { geometry in
            let space = geometry.size
            let width = min(space.width, min(920, max(500, space.width * 0.72)))
            let height = min(space.height, min(820, max(360, space.height * 0.82)))
            statistics(width: width, compact: height < 400 || width < 540)
                .frame(width: width, height: height).dialogueSurface()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .task(id: Request(field: field, total: photos.count)) {
            let selected = field
            let result = await Task.detached(priority: .userInitiated) { [photos] in
                ShootingStats(photos, by: selected)
            }.value
            if !Task.isCancelled { report = result }
        }
    }

    private func statistics(width: CGFloat, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 12) {
            HStack {
                Text("Shooting Statistics").font(.system(size: Style.title, weight: .medium))
                Spacer()
                Text(scope + (report.map { "  ·  " + $0.overall.size.label } ?? "")).font(.figures(Style.body)).captionInk().lineLimit(1)
            }
            if photos.isEmpty {
                EmptyMessage(title: "No photos in this view") {}
            } else {
                if let report {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        metric(percent(report.overall.keeperRate) + " keepers", compact)
                        metric(report.overall.picks.formatted() + " picked", compact)
                        metric(report.rejected.formatted() + " rejected", compact)
                        metric(report.unflagged.formatted() + " unflagged", compact)
                    }
                }
                HStack {
                    if width >= 480 { Text("Group by") }
                    StudioPicker("Group by", selection: $field,
                                 options: MetadataField.allCases.filter { $0 != .flag && $0 != .capture },
                                 title: { $0.rawValue }).frame(maxWidth: 145)
                    Spacer()
                    columns("Photos", "Picked", "Keepers", key: true).captionInk()
                        .help("Keepers are picked photos out of all photos in the group, unflagged ones included.")
                }
                if let report, report.field == field, report.overall.size.files == photos.count {
                    table(report, width: width)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            }
        }
        .font(.system(size: Style.body)).foregroundStyle(Color.ink).padding(Style.margin)
    }

    private struct Request: Equatable {
        let field: MetadataField
        let total: Int
    }

    private func percent(_ rate: Double?) -> String {
        rate?.formatted(.percent.precision(.fractionLength(0))) ?? "N/A"
    }

    private func metric(_ phrase: String, _ compact: Bool) -> some View {
        Figures(phrase, size: compact ? 20 : 26).fixedSize().frame(maxWidth: .infinity, alignment: .leading)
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

    private func table(_ report: ShootingStats, width: CGFloat) -> some View {
        // Photos without the detail come last, below the ones that say something.
        let keys = report.counts.keys.sorted { ($0 == .missing ? 1 : 0, $0) < ($1 == .missing ? 1 : 0, $1) }
        let peak = report.counts.values.map(\.total).max() ?? 1
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    if let count = report.counts[key] {
                        HStack {
                            Text(field.label(key)).lineLimit(1).truncationMode(.middle).help(field.label(key))
                                .frame(width: min(290, width * 0.3), alignment: .leading)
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
}
