import Foundation
import Grain
import GrainZig

struct FolderRow: Identifiable {
    let path: String
    let name: String
    let depth: Int
    let count: PhotoCount
    let expanded: Bool
    let hasChildren: Bool
    var id: PathKey { PathKey(path) }

    static func label(_ path: String) -> String {
        path == "/" ? "/" : (path as NSString).lastPathComponent
    }
}

// Intern parent paths for the sidebar tree and folder moves.
struct FolderIndex {
    private var slotGroups = [Int]()
    private var groups = [PathKey: Int]()
    private var counts = [PhotoCount]()
    private var pairsBefore = [Int]()
    private var groupNodes = [Int]()
    private var nodes = [sg_folder_node]()
    private var paths = [String]()
    private var positions = [PathKey: Int]()
    private var expanded = Set<PathKey>()

    // Copy appends to the index in batches. Only revisit a stem when another file joins it.
    private enum Stem { case single(Int), multiple }
    private var stems = [PathKey: Stem]()
    private(set) var pairs = [PathKey: (raw: Photo.ID, jpeg: Photo.ID)]()

    func partner(of photo: Photo) -> Photo.ID? {
        guard !pairs.isEmpty, photo.virtualCopy == nil,
              let pair = pairs[PathKey(photo.url.deletingPathExtension().path)] else { return nil }
        return photo.id == pair.raw ? pair.jpeg : pair.raw
    }

    var indexedCount: Int { slotGroups.count }

    func originalFolders(_ photos: [Photo]) -> Set<URL> {
        var urls = Set(groups.keys.lazy.map { URL(fileURLWithPath: $0.value, isDirectory: true) })
        // A card can mount between batches while Import is appending photos.
        for photo in photos.dropFirst(indexedCount) { urls.insert(photo.url.deletingLastPathComponent()) }
        return urls
    }

    func folder(at slot: Int) -> String {
        let node = groupNodes[slotGroups[slot]]
        return node < 0 ? "" : paths[node]
    }

    mutating func update(_ photos: [Photo], moved: Bool = false) {
        if moved {
            slotGroups.removeAll(keepingCapacity: true)
            groups.removeAll(keepingCapacity: true)
            counts.removeAll(keepingCapacity: true)
            stems.removeAll(keepingCapacity: true)
            pairs.removeAll(keepingCapacity: true)
        }
        for slot in photos.indices.dropFirst(indexedCount) {
            let photo = photos[slot]
            let bytes = photo.url.path.utf8
            let slash = bytes.lastIndex(of: 47) ?? bytes.startIndex
            let path = PathKey(slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self))
            let group = groups[path] ?? counts.count
            if group == counts.count {
                groups[path] = group
                counts.append(.zero)
            }
            slotGroups.append(group)
            counts[group].files += 1
            guard photo.virtualCopy == nil else { continue }
            let stem = PathKey(photo.url.deletingPathExtension().path)
            switch stems[stem] {
            case nil: stems[stem] = .single(slot)
            case .single(let other):
                stems[stem] = .multiple
                if let pair = ImportedPhotos.pair([photos[other].url, photo.url]) {
                    pairs[stem] = (PathKey(pair.raw.path), PathKey(pair.jpeg.path))
                    counts[group].pairs += 1
                }
            case .multiple:
                // Three files with the same stem are ambiguous, just as in Import.
                if pairs.removeValue(forKey: stem) != nil { counts[group].pairs -= 1 }
            }
        }

        // Keep descendants adjacent even when another folder starts with the
        // same characters (e.g. Trip, Trip/Day 1, Trip-2).
        let ordered = groups.map { path, group in
            let bytes = Array(path.value.utf8)
            return (path: bytes, key: bytes.map { $0 == UInt8(ascii: "/") ? 0 : $0 }, group: group)
        }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        var bytes = [UInt8]()
        var inputs = [sg_folder_input]()
        for item in ordered {
            // An invalid path in an imported catalogue must not hide valid folders.
            let path = item.path
            guard path.first == UInt8(ascii: "/"), !path.contains(0) else { continue }
            if path.count > 1 && path.dropFirst().split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
                .contains(where: { $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }) { continue }
            inputs.append(sg_folder_input(offset: bytes.count, length: item.path.count, direct: counts[item.group].files))
            bytes.append(contentsOf: item.path)
        }
        let size = sg_folder_tree(bytes, bytes.count, inputs, inputs.count, nil, 0)
        nodes = Array(repeating: sg_folder_node(), count: max(0, size))
        if size > 0, sg_folder_tree(bytes, bytes.count, inputs, inputs.count, &nodes, size) != size {
            nodes.removeAll()
        }
        paths = nodes.map { String(decoding: bytes[$0.offset..<($0.offset + $0.length)], as: UTF8.self) }
        positions = Dictionary(uniqueKeysWithValues: paths.enumerated().map { (PathKey($1), $0) })
        groupNodes = Array(repeating: -1, count: groups.count)
        for (path, group) in groups { groupNodes[group] = positions[path] ?? -1 }
        // Nodes in a subtree are adjacent. Count their pairs in constant
        // time even when the parent itself has no photos.
        pairsBefore = Array(repeating: 0, count: nodes.count + 1)
        for (group, node) in groupNodes.enumerated() where node >= 0 { pairsBefore[node + 1] = counts[group].pairs }
        for i in nodes.indices { pairsBefore[i + 1] += pairsBefore[i] }
        expanded = expanded.filter { positions[$0] != nil }
    }

    func range(_ path: String, recursive: Bool) -> Range<Int> {
        guard let index = positions[PathKey(path)] else { return 0..<0 }
        return index..<(recursive ? nodes[index].end : index + 1)
    }

    func count(_ path: String, recursive: Bool) -> PhotoCount {
        guard let index = positions[PathKey(path)] else { return .zero }
        return count(index, recursive: recursive)
    }

    private func count(_ index: Int, recursive: Bool) -> PhotoCount {
        let node = nodes[index]
        return PhotoCount(files: recursive ? node.total : node.direct,
                          pairs: pairsBefore[recursive ? node.end : index + 1] - pairsBefore[index])
    }

    func contains(slot: Int, in range: Range<Int>) -> Bool {
        slot < slotGroups.count && range.contains(groupNodes[slotGroups[slot]])
    }

    mutating func toggle(_ path: String) {
        if !expanded.insert(PathKey(path)).inserted { expanded.remove(PathKey(path)) }
    }

    mutating func reveal(_ path: String) {
        guard var index = positions[PathKey(path)] else { return }
        while nodes[index].parent >= 0 {
            index = nodes[index].parent
            expanded.insert(PathKey(paths[index]))
        }
    }

    func rows(recursive: Bool) -> [FolderRow] {
        var result = [FolderRow]()
        var index = 0
        while index < nodes.count {
            let node = nodes[index]
            let path = paths[index]
            let branch = node.end > index + 1
            let open = branch && expanded.contains(PathKey(path))
            result.append(FolderRow(path: path, name: FolderRow.label(path), depth: node.depth,
                                    count: count(index, recursive: recursive), expanded: open, hasChildren: branch))
            index = open ? index + 1 : node.end
        }
        return result
    }
}
