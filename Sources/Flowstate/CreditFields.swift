import SwiftUI
import Grain

struct CreditEdit {
    var photographer: String?
    var copyright: String?
    let shared: [String]
    let mixed: Bool
    var keywords: String

    init(_ photos: [Photo] = []) {
        let first = photos.first
        photographer = photos.allSatisfy { $0.photographer == first?.photographer } ? first?.photographer : nil
        copyright = photos.allSatisfy { ($0.copyright ?? "") == (first?.copyright ?? "") } ? first?.copyright ?? "" : nil
        let common = photos.dropFirst().reduce(Set(first?.keywords ?? [])) { $0.intersection($1.keywords) }
        shared = first?.keywords.filter(common.contains) ?? []
        mixed = photos.contains { $0.keywords.count != common.count }
        keywords = shared.joined(separator: ", ")
    }

    func apply(to photo: inout Photo) {
        if let photographer { photo.photographer = photographer.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let copyright { photo.copyright = copyright.trimmingCharacters(in: .whitespacesAndNewlines) }
        if keywords != shared.joined(separator: ", ") { photo.editKeywords(keywords, replacing: shared) }
    }
}

struct CreditFields: View {
    @Binding var edit: CreditEdit
    let suggestions: [String]

    var body: some View {
        field("Credit", $edit.photographer)
        field("Copyright", $edit.copyright)
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(edit.mixed ? "Shared keywords" : "Keywords")
            TextField("Separate with commas", text: $edit.keywords)
            if edit.mixed { Text("Other keywords stay on each photo.").font(.system(size: Style.small)).foregroundStyle(Color.quietInk) }
            let typed = edit.keywords.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? ""
            let current = Set(Photo.keywords(edit.keywords).map { $0.lowercased() })
            let matches = suggestions.filter {
                !current.contains($0.lowercased()) && (typed.isEmpty || $0.localizedCaseInsensitiveContains(typed))
            }
            ForEach(matches.prefix(4), id: \.self) { word in
                Button("+ " + word) {
                    let prefix = edit.keywords.lastIndex(of: ",").map { String(edit.keywords[...$0]) + " " } ?? ""
                    edit.keywords = prefix + word + ", "
                }.lineLimit(1)
            }
        }
    }

    private func field(_ label: String, _ value: Binding<String?>) -> some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            Text(label)
            HStack {
                TextField(value.wrappedValue == nil ? "Multiple values · leave unchanged" : "Leave blank to remove",
                          text: Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0 }))
                if value.wrappedValue == nil {
                    Button("Clear all") { value.wrappedValue = "" }
                }
            }
        }
    }
}
