import Foundation

enum UniqueJSON {
    struct Duplicate: LocalizedError {
        let key: String
        var errorDescription: String? { "Duplicate key \(String(reflecting: key)). Supply it once." }
    }

    struct TrailingComma: LocalizedError {
        var errorDescription: String? { "JSON cannot end an object or array with a comma." }
    }

    struct Encoding: LocalizedError {
        var errorDescription: String? { "Use UTF-8 JSON." }
    }

    static func read(_ data: Data) throws -> Any {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw Encoding() }
        let decoded = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        let bytes = Array(data)
        var objects = [Set<String>?]()
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case 123: objects.append(Set()) // {
            case 91: objects.append(nil) // [
            case 125, 93: _ = objects.popLast()
            case 44:
                while index + 1 < bytes.count, [9, 10, 13, 32].contains(bytes[index + 1]) { index += 1 }
                if index + 1 < bytes.count, [125, 93].contains(bytes[index + 1]) { throw TrailingComma() }
            case 34: // Foundation has already checked string and escape syntax.
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                let end = index + 1
                while index + 1 < bytes.count, [9, 10, 13, 32].contains(bytes[index + 1]) { index += 1 }
                if index + 1 < bytes.count, bytes[index + 1] == 58,
                   let last = objects.indices.last, objects[last] != nil {
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<end]))
                    if objects[last]?.insert(key).inserted == false { throw Duplicate(key: key) }
                }
            default: break
            }
            index += 1
        }
        return decoded
    }
}
