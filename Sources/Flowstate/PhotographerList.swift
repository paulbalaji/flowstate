import Grain
import SwiftUI

/// Who took the photos on a card. A wrong name is worse than a click, so nobody is chosen on their own.
struct PhotographerList: View {
    @Binding var name: String
    /// Someone new is being typed in.
    let adding: Bool
    let people: [String]
    /// The only one in the project who has used this camera.
    let regular: String?
    /// How many full rows show at once. The rest scroll.
    let rows: Int
    let focused, onNew, reachesAll: Bool
    @FocusState.Binding var typing: Bool
    let choose: (String) -> Void
    let add: () -> Void

    private static let row: CGFloat = 24
    private var choices: [String] { [""] + people }
    /// The photos get this one, whether clicked or typed.
    private var credit: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Half a row says that there are more.
    private var height: CGFloat {
        let shown: CGFloat = choices.count > rows ? CGFloat(rows) + 0.5 : CGFloat(choices.count)
        return shown * Self.row
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices, id: \.self) { person in row(person).id(person) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: height)
                // Add and Copy each have a list, and the window can shrink.
                .onChange(of: rows, initial: true) { scroll.scrollTo(credit) }
                .onChange(of: credit) { if !adding { scroll.scrollTo(credit) } }
                Hairline()
                if adding {
                    TextField("Name", text: $name).textFieldStyle(.plain).focused($typing)
                        .padding(.horizontal, 10).padding(.leading, 17).frame(height: Self.row)
                        .accessibilityLabel("Photographer")
                } else {
                    Button(action: add) { Text("Someone new…").padding(.leading, 17) }
                        .focusable(reachesAll)
                        .onKeyPress(.space) { add(); return .handled }
                        .overlay { if focused && onNew { Rectangle().strokeBorder(Color.active, lineWidth: 1.5).padding(1) } }
                }
            }
            // Keyboard navigation also visits the buttons individually.
            .buttonStyle(StudioMenuRowStyle(ring: reachesAll))
        }
        .background(Color.well).clipShape(RoundedRectangle(cornerRadius: Style.radius))
        .focusRing(focused || typing)
        .accessibilityElement(children: .contain).accessibilityLabel("Photographers")
    }

    private func row(_ person: String) -> some View {
        let chosen: Bool = person == credit, title: String = person.isEmpty ? "From the photo" : person
        let note: String? = !person.isEmpty && person == regular ? "used this camera before" : nil
        let help: String = [title, note].compactMap { $0 }.joined(separator: "\n")
        return Button { choose(person) } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)).frame(width: 10).opacity(chosen ? 1 : 0)
                Text(title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if let note {
                    Spacer(minLength: 4)
                    Text(note).font(.system(size: Style.small)).foregroundStyle(Color.quietInk).lineLimit(1)
                }
            }
        }
        .focusable(reachesAll)
        .onKeyPress(.space) { choose(person); return .handled }
        .background(chosen ? Color.selected : .clear)
        .help(help)
        .accessibilityLabel(title).accessibilityValue(note ?? "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// Whoever imported last, then everyone else by name.
    static func people(_ photos: [Photo], known: some Sequence<String>) -> [String] {
        func credit(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
        let last = photos.last { !credit($0.photographer).isEmpty }.map { credit($0.photographer) }
        // Sorted twice, so that two spellings of a name keep their places.
        let others = Set(known.map(credit)).subtracting(["", last ?? ""]).sorted().sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (last.map { [$0] } ?? []) + others
    }
}
