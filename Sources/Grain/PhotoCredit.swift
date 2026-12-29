import Foundation
import GrainZig
import ImageIO

extension Photo {
    struct Keywords: Equatable, Codable, Sendable {
        let words: [String]

        init(_ words: [String]) { self.words = words }

        init(from decoder: Decoder) throws {
            let stored = try [String](from: decoder)
            words = Photo.keywords(stored.joined(separator: ","))
        }

        func encode(to encoder: Encoder) throws { try words.encode(to: encoder) }
    }

    package var keywords: [String] { creditKeywords?.words ?? [] }

    package static func keywords(_ text: String, existing: [String] = [], replacing shared: [String] = []) -> [String] {
        let prior = existing.joined(separator: ",").catalogueText
        let text = text.catalogueText
        var bytes = [UInt8](repeating: 0, count: prior.utf8.count + text.utf8.count + 1)
        let length = sg_delivery_keywords(prior, shared.joined(separator: ",").catalogueText, text, &bytes)
        return String(decoding: bytes.prefix(length), as: UTF8.self).split(separator: ",").map(String.init)
    }

    package mutating func editKeywords(_ text: String, replacing shared: [String]) {
        creditKeywords = Keywords(Self.keywords(text, existing: keywords, replacing: shared))
    }

    // Only the capture clock and explicitly requested credit fields reach ImageIO.
    func deliveryProperties(includeCredit: Bool, raw: Data? = nil) -> [CFString: Any] {
        var properties = [CFString: Any]()
        properties[kCGImagePropertyExifDictionary] = deliveryTime(raw: raw)
        guard includeCredit else { return properties }
        var iptc = [CFString: Any]()
        if !photographer.isEmpty {
            iptc[kCGImagePropertyIPTCCredit] = photographer
            iptc[kCGImagePropertyIPTCByline] = [photographer]
        }
        if let copyright, !copyright.isEmpty { iptc[kCGImagePropertyIPTCCopyrightNotice] = copyright }
        if !keywords.isEmpty { iptc[kCGImagePropertyIPTCKeywords] = keywords }
        if !iptc.isEmpty { properties[kCGImagePropertyIPTCDictionary] = iptc }
        return properties
    }
}
