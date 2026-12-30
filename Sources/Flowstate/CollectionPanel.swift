import Grain
import SwiftUI

/// Collections and, below them, the saved searches that Lightroom calls smart collections.
struct CollectionPanel: View {
    let lib: Library

    var body: some View {
        SidebarGroup("Collections", empty: lib.albums.isEmpty && lib.savedFilters.isEmpty) {
            LazyVStack(spacing: 0) {
                ForEach(lib.albums, id: \.self) { name in
                    let scope = Scope.album(name)
                    let target = lib.targetCollection == name
                    SidebarRow(title: name, count: lib.tally[scope, default: .zero], symbol: target ? "target" : nil,
                               selected: lib.scope == scope) { lib.scope = scope }
                        .help(target ? "Add to \(name) (B)" : name)
                        .dropDestination(for: CollectionItem.self) { items, _ in lib.addToCollection(name, dropped: items) }
                        .contextMenu {
                            Button(target ? "Clear Target Collection" : "Set as Target Collection (B)") {
                                lib.targetCollection = target ? nil : name
                            }
                            Button("Rename…") { lib.scope = scope; lib.sheet = .rename }
                            Button("Remove Collection") { lib.replaceCollection(name, with: nil) }
                        }
                }
                ForEach(lib.savedFilters, id: \.name) { saved in
                    // No number. It would mean searching the whole project after every change.
                    SidebarRow(title: saved.name, symbol: "magnifyingglass", selected: lib.smartCollection == saved) { lib.recall(saved) }
                        .help("Smart collection. Searches all photos for " + saved.name)
                        .contextMenu { Button("Delete Smart Collection") { lib.deleteFilter(saved) } }
                }
            }
        } actions: { shown in
            HeadingMenu(title: "Add a collection", shown: shown) { close in
                Button("New Collection from Selection…") { close(); lib.sheet = .album }.disabled(lib.current == nil)
                if !lib.develop {
                    Button("New Smart Collection from Filters…") { close(); lib.sheet = .smart }
                        .disabled(lib.filter == SavedFilter(name: ""))
                }
                if !lib.albums.isEmpty, lib.current != nil {
                    Hairline().padding(.vertical, 4)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(lib.albums, id: \.self) { name in
                                Button("Add to \(name)") {
                                    close()
                                    lib.change { $0.albums.insert(name) }
                                }.lineLimit(1).truncationMode(.middle).help(name)
                            }
                        }
                    }.frame(height: CGFloat(min(10, lib.albums.count)) * 24)
                }
            }
        }
    }
}
