import SwiftUI
import Grain

struct MetadataFilters: View {
    let lib: Library

    var body: some View {
        VStack(spacing: 0) {
            ForEach(MetadataField.allCases, id: \.self) { field in
                MetadataRow(lib: lib, field: field)
            }
        }.buttonStyle(BareButtonStyle())
    }
}

private struct MetadataRow: View {
    let lib: Library
    let field: MetadataField
    @ViewState private var showing = false
    @ViewState private var hovering = false

    private var summary: String {
        guard let range = lib.metadata.ranges[field] else { return "" }
        let first = field.label(range.lowerBound)
        if range.lowerBound == range.upperBound { return first }
        return first + " to " + field.label(range.upperBound)
    }

    var body: some View {
        HStack(spacing: 5) {
            Button { showing.toggle() } label: {
                HStack(spacing: 4) {
                    Text(field.rawValue).fixedSize()
                    Spacer(minLength: 1)
                    Text(summary).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(Color.active)
                }.frame(height: 22).contentShape(Rectangle())
            }
            .onHover { hovering = $0 }
            .help(field.rawValue + " · " + (summary.isEmpty ? "Any" : summary)).accessibilityValue(summary.isEmpty ? "Any" : summary)
            .popover(isPresented: $showing, arrowEdge: .trailing) {
                StudioPresentation { space in
                    MetadataChoices(lib: lib, field: field, space: space)
                }
            }
            if lib.metadata.ranges[field] != nil {
                Button { lib.metadata.ranges[field] = nil } label: { Image(systemName: "xmark") }
                    .help("Clear " + field.rawValue.lowercased())
            } else {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium)).foregroundStyle(Color.quietInk).allowsHitTesting(false)
            }
        }.padding(.horizontal, 6).frame(height: 22)
            .chip(hovering || showing ? .control : .clear).padding(.horizontal, -6)
    }
}

private struct MetadataChoices: View {
    let lib: Library
    let field: MetadataField
    let space: CGSize
    @ViewState private var query = ""
    @ViewState private var anchor: MetadataValue?
    @ViewState private var hovered: MetadataValue?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let counts = lib.counts(for: field)
        let choices = counts.keys.filter { query.isEmpty || field.label($0).localizedCaseInsensitiveContains(query) }.sorted()
        let range = lib.metadata.ranges[field]
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(field.rawValue).font(.system(size: Style.heading, weight: .semibold))
                Spacer()
                Button("Clear") {
                    lib.metadata.ranges[field] = nil
                    anchor = nil
                }.disabled(range == nil)
                Button("Done") { dismiss() }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            }.buttonStyle(StudioButtonStyle())
            if field.supportsRange {
                Text("Click a value, then Shift-click another for a range.")
                    .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
            }
            StudioField("Find a value", text: $query)
            if choices.isEmpty {
                Text("No matching values").foregroundStyle(Color.quietInk)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(choices, id: \.self) { choice in
                        let selected = range?.contains(choice) == true
                        Button {
                            let end = NSEvent.modifierFlags.contains(.shift) ? anchor ?? range?.lowerBound : nil
                            lib.metadata.select(field, value: choice, through: end)
                            if end == nil { anchor = choice }
                            if !field.supportsRange || choice == .missing { dismiss() }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark").opacity(selected ? 1 : 0)
                                Text(field.label(choice)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(counts[choice, default: 0])").foregroundStyle(selected || hovered == choice ? Color.restInk : .quietInk).monospacedDigit()
                            }
                            .padding(.horizontal, 6).frame(height: 24)
                            .chip(hovered == choice ? .controlHover : selected ? .selected : .clear)
                            .contentShape(Rectangle())
                        }.buttonStyle(BareButtonStyle()).help(field.label(choice))
                        .onHover { if $0 { hovered = choice } else if hovered == choice { hovered = nil } }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }.frame(height: min(max(24, space.height - 144), space.height * 0.48, CGFloat(min(16, choices.count) * 24)))
        }
        .padding(12).frame(width: min(space.width, min(390, max(300, space.width * 0.3))))
        .font(.system(size: 12)).background(Color.panel)
    }
}
