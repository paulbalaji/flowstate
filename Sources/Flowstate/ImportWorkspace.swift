import Grain
import SwiftUI
import UniformTypeIdentifiers

/// Photos in a folder are added where they are. Only a card is copied without asking, since it leaves
/// the Mac again. Someone who asks for copies of a folder keeps that choice while the window is open.
struct ImportMode: Equatable {
    private(set) var copy = false
    private var fromCard = false, asked = false

    mutating func choose(copy: Bool) {
        if !fromCard { asked = copy }
        self.copy = copy
    }

    mutating func open(card: Bool, reviewing: Bool = false) {
        if reviewing { asked = false }
        fromCard = card
        copy = card || asked
    }
}

struct ImportWorkspace: View {
    let lib: Library
    @ViewState private var selection = ImportSelection()
    @ViewState private var source = URL.picturesDirectory
    @ViewState private var destination: URL?
    @ViewState private var second: URL?
    @ViewState private var importing = ImportMode()
    @ViewState private var name = ""
    @ViewState private var byPhotographer = false
    @ViewState private var message: String?
    @ViewState private var dropping = false
    @ViewState private var reviewing = false

    private var copy: Bool { importing.copy }

    private var target: URL? {
        guard copy, let destination else { return nil }
        return try? CardImport.destination(in: destination, photographer: byPhotographer ? name : nil)
    }

    /// What the lit choice does, beside it.
    private var meaning: String {
        if !copy { return "Leaves your files where they are. No second file." }
        return target.map { "Copies to " + $0.path } ?? "Copies into another folder"
    }

    /// What is still in the way of the import.
    private var obstacle: String? {
        if let message { return message }
        guard copy, target == nil else { return nil }
        return destination == nil ? "Choose a destination on the right" : "Enter a valid photographer folder name"
    }

    var body: some View {
        GeometryReader { area in
            let layout = WorkspaceLayout(size: area.size, leftVisible: true, rightVisible: copy)
            VStack(spacing: 1) {
                HStack {
                    Text(reviewing ? "Review new photos" : "Import photos").font(.system(size: 16, weight: .medium))
                    HStack(spacing: 0) {
                        mode("Add", enabled: false)
                        mode("Copy", enabled: true)
                    }.padding(.leading, 18)
                    Text(meaning).font(.system(size: 12)).foregroundStyle(Color.secondary)
                        .lineLimit(1).truncationMode(.middle).help(copy ? meaning + "\nIdentical files are skipped." : meaning)
                    Spacer()
                    Button("Choose files…", action: chooseFiles)
                        .help("Select individual files or multiple folders with macOS")
                }
                .padding(.horizontal, 14).frame(height: 46).background(Color(white: 0.10))
                HStack(spacing: 1) {
                    ImportBrowser(folder: Binding(get: { source }, set: { select([$0]) }), title: "Source")
                        .frame(width: max(210, layout.left))
                    ImportGrid(selection: selection)
                        .overlay {
                            if dropping { Rectangle().strokeBorder(Color.white, lineWidth: 2).allowsHitTesting(false) }
                        }
                        .dropDestination(for: URL.self) { urls, _ in
                            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                            select(urls)
                            return true
                        } isTargeted: { dropping = $0 }
                    if copy {
                        VStack(spacing: 0) {
                            ImportBrowser(folder: Binding(get: { destination ?? .picturesDirectory },
                                                          set: { destination = $0 }), title: "Destination")
                            HStack {
                                Button("Second copy…", action: chooseSecond)
                                    .help("Make another checked copy on a different drive")
                                if let second {
                                    Text(second.path).font(.system(size: 11)).lineLimit(1)
                                        .truncationMode(.head).help(second.path)
                                    Button { self.second = nil; message = nil } label: {
                                        Image(systemName: "xmark")
                                    }.help("Remove second copy")
                                }
                            }.padding(.horizontal, 10).frame(height: 22)
                        }.frame(width: max(210, layout.right))
                    }
                }
                HStack(spacing: 10) {
                    Text("Photographer")
                    TextField("Use embedded artist", text: $name).frame(maxWidth: 195)
                    if !lib.credits.isEmpty {
                        let credit = Binding<String?>(get: { nil }, set: { if let value = $0 { name = value } })
                        StudioPicker("Existing photographer", selection: credit, options: lib.credits.map(Optional.some)) {
                            $0 ?? "Existing"
                        }.frame(width: 95)
                    }
                    if copy { Toggle("Create photographer subfolder", isOn: $byPhotographer) }
                    Spacer(minLength: 0)
                    if let obstacle {
                        Text(obstacle).lineLimit(1).truncationMode(.middle).help(obstacle)
                            .foregroundStyle(message == nil ? Color.secondary : Color.orange)
                    }
                    Button("Cancel") { lib.sheet = nil }.keyboardShortcut(.cancelAction)
                    Button("Import \(selection.selectedCount)", action: submit)
                        .buttonStyle(StudioButtonStyle(primary: true))
                        .disabled(lib.job != nil || selection.scanning || selection.selectedCount == 0 || (copy && target == nil))
                }.padding(.horizontal, 12).frame(height: 44).background(Color.panel)
            }
        }
        .background(Color(white: 0.065)).border(.black)
        .buttonStyle(StudioButtonStyle()).textFieldStyle(StudioFieldStyle())
        .toggleStyle(StudioToggleStyle()).font(.system(size: 12))
        .onAppear {
            if !lib.reviewAdditions.isEmpty {
                select(lib.reviewAdditions, review: true)
                return
            }
            guard let card = lib.offeredCard else { return }
            guard let folder = CardImport.cameraFolder(on: card) else {
                message = "Card unavailable. Choose another source."
                return
            }
            select([folder])
        }
        .onDisappear { selection.cancel() }
        .onChange(of: name) { message = nil }
        .onChange(of: destination) { message = nil }
        .onChange(of: byPhotographer) { message = nil }
    }

    private func mode(_ title: String, enabled: Bool) -> some View {
        Button(title) { importing.choose(copy: enabled); message = nil }
            .buttonStyle(StudioButtonStyle(primary: copy == enabled))
            .accessibilityAddTraits(copy == enabled ? .isSelected : [])
            .help(enabled ? "Copy the photos into a folder and check each copy" : "Use the files where they are, without a second file")
    }

    private func select(_ roots: [URL], review: Bool = false) {
        guard let first = roots.first else { return }
        reviewing = review
        source = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
        let folders = Set(roots.map { $0.hasDirectoryPath ? $0 : $0.deletingLastPathComponent() })
        let cards = Set(folders.compactMap { CardImport.volume(containing: $0) })
        if cards != lib.importCards { name = "" }
        lib.offeredCard = nil
        lib.importCards = cards
        message = nil
        let wasCopying = copy
        importing.open(card: !cards.isEmpty, reviewing: review)
        if wasCopying, !copy { byPhotographer = false }
        if !cards.isEmpty {
            byPhotographer = true
            if destination == nil { destination = lib.lastCardDestination }
        }
        if review {
            selection.review(roots, folderCount: folders.count)
            return
        }
        if roots.count == 1, first.path == "/" || first.standardizedFileURL == URL.homeDirectory.standardizedFileURL {
            selection.scan([])
            message = "Choose a photo folder inside this location."
            return
        }
        selection.scan(roots)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.directoryURL = source
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Imaging.extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { select(panel.urls) }
    }

    private func chooseSecond() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK { second = panel.url; message = nil }
    }

    private func submit() {
        guard !selection.scanning, selection.selectedCount > 0, lib.job == nil else { return }
        var folder: URL?, backup: URL?
        if copy {
            guard let destination else { return }
            do {
                _ = try CardImport.checkDrives(destination, second, cards: lib.importCards)
                if let second {
                    backup = try CardImport.prepare(in: second, photographer: byPhotographer ? name : nil, cards: lib.importCards)
                }
                folder = try CardImport.prepare(in: destination, photographer: byPhotographer ? name : nil,
                                                cards: lib.importCards)
                if !lib.importCards.isEmpty { lib.lastCardDestination = destination }
            } catch {
                message = error.localizedDescription
                return
            }
        }
        lib.ingest(selection.selectedFiles, destination: folder, second: backup,
                   omitted: selection.files.count - selection.selectedCount,
                   photographer: name.trimmingCharacters(in: .whitespacesAndNewlines), reviewing: reviewing)
        lib.sheet = nil
    }
}
