import SwiftUI
import Grain

/// Everything that narrows the photos in view. Closed until needed. Clear stays in sight while something is hidden.
struct FilterPanel: View {
    let lib: Library

    var body: some View {
        let clear = lib.filter == SavedFilter(name: "")
        SidebarGroup("Filters", open: false) {
            FilterRow(title: "Rating", value: rating) { lib.filter.stars = 0; lib.filter.exact = false } choices: { _, close in
                ChoiceList(choices: Self.ratings, title: Self.title, selected: RatingFilter(stars: lib.filter.stars, exact: lib.filter.exact)) {
                    lib.filter.stars = $0.stars
                    lib.filter.exact = $0.exact
                    close()
                }
            }
            if lib.creditsDiffer || !lib.filter.credit.isEmpty {
                FilterRow(title: "Photographer", value: lib.filter.credit) { lib.filter.credit = "" } choices: { _, close in
                    ChoiceList(choices: [""] + lib.credits, title: { $0.isEmpty ? "Any" : $0 }, selected: lib.filter.credit) {
                        lib.filter.credit = $0
                        close()
                    }
                }
            }
            ForEach(MetadataField.allCases, id: \.self) { field in
                FilterRow(title: field.rawValue, value: summary(field)) { lib.metadata.ranges[field] = nil } choices: { space, _ in
                    MetadataChoices(lib: lib, field: field, space: space)
                }
            }
        } actions: { shown in
            if !clear {
                Button("Clear") { lib.clearFilters() }.buttonStyle(HeadingButtonStyle(shown: true, symbol: false))
                    .accessibilityLabel("Clear filters")
            }
        }
    }

    var activeTitle: String {
        (["Filtered"] + (lib.smartCollection.map { [$0.name] } ?? parts)).joined(separator: " · ")
    }

    private var parts: [String] {
        let ranges = MetadataField.allCases.filter { lib.metadata.ranges[$0] != nil }.map { $0.rawValue + " " + summary($0) }
        return ([rating, lib.filter.search, lib.filter.credit] + ranges).filter { !$0.isEmpty }
    }

    /// Of how many photos none is here, and what was asked of them. Several filters go on a line of their own.
    var nothing: (title: String, detail: String) {
        let scope = lib.scope
        let here = scope == .unavailable ? lib.unavailableCount : lib.selectedFolder.map(lib.photoCount) ?? lib.tally[scope] ?? .zero
        if here.photos == 0 {
            let all = lib.tally[.all] ?? .zero, one = all.photos == 1
            let what = switch scope {
            case .picks: "picked"
            case .rejects: "rejected"
            case .duplicates: one ? "a duplicate" : "duplicates"
            default: "in " + scope.title
            }
            return ("0 of \(all.short) \(one ? "is" : "are") \(what)", "")
        }
        let kind = switch scope {
        case .picks: "picked "
        case .rejects: "rejected "
        case .duplicates: "duplicate "
        case .unavailable: "unavailable "
        default: ""
        }
        let place = scope == .all || !kind.isEmpty ? "" : " in " + scope.title, one = here.photos == 1
        let name = lib.smartCollection?.name ?? (parts == [lib.filter.search] ? lib.filter.search : nil)
        return ("0 of \(here.photos.formatted()) \(kind)\(one ? "photo" : "photos")\(place) \(one ? "matches" : "match") " + (name.map { "“\($0)”" } ?? "the filters"),
                name == nil ? parts.joined(separator: " · ") : "")
    }

    private struct RatingFilter: Hashable { let stars: Int, exact: Bool }

    private static let ratings = [RatingFilter(stars: 0, exact: false)] + (1...5).map { RatingFilter(stars: $0, exact: false) } +
        (0...4).map { RatingFilter(stars: $0, exact: true) }

    private static func title(_ rating: RatingFilter) -> String {
        if rating.stars == 0 { return rating.exact ? "Unrated" : "Any" }
        let stars = String(repeating: "★", count: rating.stars)
        return rating.exact ? "Only " + stars : rating.stars == 5 ? stars : stars + " and up"
    }

    private var rating: String {
        let value = RatingFilter(stars: lib.filter.stars, exact: lib.filter.exact)
        return value == Self.ratings[0] ? "" : Self.title(value)
    }

    private func summary(_ field: MetadataField) -> String {
        guard let range = lib.metadata.ranges[field] else { return "" }
        let first = field.label(range.lowerBound)
        return range.lowerBound == range.upperBound ? first : first + " to " + field.label(range.upperBound)
    }
}

/// A name on the left and what it is set to on the right.
private struct FilterRow<Choices: View>: View {
    let title: String
    let value: String
    let clear: () -> Void
    @ViewBuilder let choices: (CGSize, @escaping () -> Void) -> Choices
    @ViewState private var showing = false

    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 8) {
                Text(title).fixedSize()
                Spacer(minLength: 0)
                Text(value.isEmpty ? "Any" : value).lineLimit(1).truncationMode(.middle)
                    .captionInk(value.isEmpty ? nil : .active)
            }.padding(.leading, Style.indent)
        }
        .buttonStyle(SidebarRowStyle())
        .help(title + " · " + (value.isEmpty ? "Any" : value))
        .accessibilityLabel(title).accessibilityValue(value.isEmpty ? "Any" : value)
        .contextMenu { Button("Clear " + title.lowercased(), action: clear).disabled(value.isEmpty) }
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            StudioPresentation { space in choices(space) { showing = false } }
        }
    }
}

private struct ChoiceList<T: Hashable>: View {
    let choices: [T]
    let title: (T) -> String
    let selected: T
    let choose: (T) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(choices, id: \.self) { choice in
                    Button { choose(choice) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)).opacity(choice == selected ? 1 : 0)
                            Text(title(choice)).lineLimit(1).truncationMode(.middle)
                        }
                    }.accessibilityAddTraits(choice == selected ? .isSelected : [])
                }
            }.buttonStyle(StudioMenuRowStyle())
        }.scrollBounceBehavior(.basedOnSize).frame(width: 210, height: CGFloat(min(14, choices.count)) * 24)
            .padding(.vertical, 4).modifier(PanelSurface(kind: .floating))
    }
}

struct MetadataChoices: View {
    @Environment(\.workspaceAppearance) private var appearance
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
                Text(field.rawValue).font(.system(size: Style.heading, weight: .medium))
                Spacer()
                Button("Clear") {
                    lib.metadata.ranges[field] = nil
                    anchor = nil
                }.disabled(range == nil)
                Button("Done") { dismiss() }.buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            }.buttonStyle(StudioButtonStyle())
            if field.supportsRange {
                Text("Click a value, then Shift-click another for a range.")
                    .font(.system(size: Style.small)).foregroundStyle(appearance.caption)
            }
            StudioField("Find a value", text: $query)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(choices, id: \.self) { choice in
                        let selected = range?.contains(choice) == true
                        Button {
                            let end = NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? anchor ?? range?.lowerBound : nil
                            lib.metadata.select(field, value: choice, through: end)
                            if end == nil { anchor = choice }
                            if !field.supportsRange || choice == .missing { dismiss() }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark").opacity(selected ? 1 : 0)
                                Text(field.label(choice)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(counts[choice, default: 0])").foregroundStyle(selected || hovered == choice ? Color.restInk : appearance.caption).font(.figures(Style.body))
                            }
                            .padding(.horizontal, 6).frame(height: 24)
                            .chip(hovered == choice ? .controlHover : selected ? .selected : .clear)
                            .contentShape(Rectangle())
                        }.buttonStyle(BareButtonStyle()).help(field.label(choice))
                        .onHover { if $0 { hovered = choice } else if hovered == choice { hovered = nil } }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .overlay(alignment: .topLeading) { if choices.isEmpty { Text("No matching values").foregroundStyle(appearance.caption).padding(6) } }
            // The height for all values, also while searching. Otherwise the list would jump with every letter.
            .frame(height: min(max(24, space.height - 144), space.height * 0.48, CGFloat(min(16, max(1, counts.count)) * 24)))
        }
        .padding(12).frame(width: min(space.width, min(390, max(300, space.width * 0.3))))
        .font(.system(size: 12)).modifier(PanelSurface(kind: .floating))
    }
}
