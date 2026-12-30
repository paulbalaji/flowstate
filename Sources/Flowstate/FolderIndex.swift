import Foundation
import Grain
import GrainZig

struct FolderRow: Identifiable {
    let path: String
    let name: String
    let depth: Int
    let count: Int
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
    private var counts = [Int]()
    private var groupNodes = [Int]()
    private var nodes = [sg_folder_node]()
    private var paths = [String]()
    private var positions = [PathKey: Int]()
    private var expanded = Set<PathKey>()

    private(set) var pairs = [(raw: Photo.ID, jpeg: Photo.ID)]()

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
        }
        for photo in photos.dropFirst(indexedCount) {
            let bytes = photo.url.path.utf8
            let slash = bytes.lastIndex(of: 47) ?? bytes.startIndex
            let path = PathKey(slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self))
            let group = groups[path] ?? counts.count
            if group == counts.count {
                groups[path] = group
                counts.append(0)
            }
            slotGroups.append(group)
            counts[group] += 1
        }

        // Count the same originals as Import, without opening any files on a sleeping drive.
        // Virtual copies keep their own place, even when their master has a partner.
        var shots = counts
        pairs.removeAll(keepingCapacity: true)
        if photos.contains(where: { $0.isRaw }), photos.contains(where: { ["JPG", "JPEG"].contains($0.format) }) {
            let listing = ImportedPhotos.Listing(review: photos.compactMap { $0.virtualCopy == nil ? $0.url : nil })
            for (raw, jpeg) in listing.jpeg {
                pairs.append((PathKey(raw.path), PathKey(jpeg.path)))
                if let group = groups[PathKey(raw.deletingLastPathComponent().path)] { shots[group] -= 1 }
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
            inputs.append(sg_folder_input(offset: bytes.count, length: item.path.count, direct: shots[item.group]))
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
        expanded = expanded.filter { positions[$0] != nil }
    }

    func range(_ path: String, recursive: Bool) -> Range<Int> {
        guard let index = positions[PathKey(path)] else { return 0..<0 }
        return index..<(recursive ? nodes[index].end : index + 1)
    }

    func count(_ path: String, recursive: Bool) -> Int {
        positions[PathKey(path)].map { recursive ? nodes[$0].total : nodes[$0].direct } ?? 0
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
                                    count: recursive ? node.total : node.direct, expanded: open, hasChildren: branch))
            index = open ? index + 1 : node.end
        }
        return result
    }
}
