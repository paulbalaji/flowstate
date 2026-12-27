import SwiftUI
import Grain

struct CreditEdit {
    var photographer: String?
    var copyright: String?
    private let initialPhotographer: String?
    private let initialCopyright: String?
    let shared: [String]
    let mixed: Bool
    var keywords: String
    private(set) var completion: Range<String.Index>?

    // A caret alone never makes an existing keyword replaceable. Only typing
    // a new fragment does, and moving the caret ends that completion.
    mutating func type(_ text: String, selection: NSRange, suggestions: [String]) {
        keywords = text
        completion = nil
        guard selection.length == 0, let caret = Range(selection, in: text)?.lowerBound,
              caret == text.endIndex || text[caret] == "," else { return }
        let start = text[..<caret].lastIndex(of: ",").map { text.index(after: $0) } ?? text.startIndex
        guard let first = text[start..<caret].firstIndex(where: { !$0.isWhitespace }) else { return }
        let word = String(text[first..<caret])
        guard word.last?.isWhitespace == false,
              !suggestions.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { return }
        completion = first..<caret
    }

    mutating func moveCaret(_ selection: NSRange?) {
        if let completion, selection != NSRange(completion.upperBound..<completion.upperBound, in: keywords) {
            self.completion = nil
        }
    }

    mutating func add(_ word: String) {
        if let completion {
            let last = completion.upperBound == keywords.endIndex
            keywords.replaceSubrange(completion, with: word + (last ? ", " : ""))
        } else {
            keywords = (Photo.keywords(keywords) + [word]).joined(separator: ", ") + ", "
        }
        completion = nil
    }

    init(_ photos: [Photo] = []) {
        let first = photos.first
        photographer = photos.allSatisfy { $0.photographer == first?.photographer } ? first?.photographer : nil
        copyright = photos.allSatisfy { ($0.copyright ?? "") == (first?.copyright ?? "") } ? first?.copyright ?? "" : nil
        initialPhotographer = photographer
        initialCopyright = copyright
        let common = photos.dropFirst().reduce(Set(first?.keywords ?? [])) { $0.intersection($1.keywords) }
        shared = first?.keywords.filter(common.contains) ?? []
        mixed = photos.contains { $0.keywords.count != common.count }
        keywords = shared.joined(separator: ", ")
    }

    func apply(to photo: inout Photo) {
        if let photographer, photographer != initialPhotographer { photo.photographer = photographer.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let copyright, copyright != initialCopyright { photo.copyright = copyright.trimmingCharacters(in: .whitespacesAndNewlines) }
        if keywords != shared.joined(separator: ", ") { photo.editKeywords(keywords, replacing: shared) }
    }
}

struct CreditFields: View {
    @Binding var edit: CreditEdit
    let suggestions: [String]
    @FocusState private var typing: Bool

    var body: some View {
        field("Credit", $edit.photographer)
        field("Copyright", $edit.copyright)
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(edit.mixed ? "Shared keywords" : "Keywords")
            StudioField("Separate with commas", text: Binding(get: { edit.keywords }, set: { text in
                let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                edit.type(text, selection: editor?.selectedRange() ?? NSRange(location: NSNotFound, length: 0),
                          suggestions: suggestions)
            }))
            .accessibilityLabel(edit.mixed ? "Shared keywords" : "Keywords").accessibilityHint("Separate with commas")
            .focused($typing)
            .onChange(of: typing) { if !typing { edit.moveCaret(nil) } }
            .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { event in
                guard typing, let editor = event.object as? NSTextView, editor.string == edit.keywords else { return }
                edit.moveCaret(editor.selectedRange())
            }
            if edit.mixed { Text("Other keywords stay on each photo.").font(.system(size: Style.small)).foregroundStyle(Color.quietInk) }
            let typed = edit.completion.map { String(edit.keywords[$0]) } ?? ""
            let current = Set(Photo.keywords(edit.keywords).map { $0.lowercased() })
            let matches = suggestions.filter {
                !current.contains($0.lowercased()) && (typed.isEmpty || $0.localizedCaseInsensitiveContains(typed))
            }
            ForEach(matches.prefix(4), id: \.self) { word in
                Button("+ " + word) { edit.add(word) }.lineLimit(1)
            }
        }
    }

    private func field(_ label: String, _ value: Binding<String?>) -> some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(label)
            HStack {
                StudioField(value.wrappedValue == nil ? "Multiple values · leave unchanged" : "Leave blank to remove",
                          text: Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0 }))
                    .accessibilityLabel(label)
                    .accessibilityHint(value.wrappedValue == nil ? "Multiple values, leave unchanged" : "Leave blank to remove")
                if value.wrappedValue == nil {
                    Button("Clear all") { value.wrappedValue = "" }
                }
            }
        }
    }
}
