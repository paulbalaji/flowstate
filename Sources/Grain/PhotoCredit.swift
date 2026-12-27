import Foundation
import GrainZig
import ImageIO

extension Photo {
    struct Keywords: Codable, Sendable {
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

    // ImageIO receives an allow-list built from the catalogue, never the original's properties.
    var deliveryProperties: [CFString: Any] {
        var iptc = [CFString: Any]()
        if !photographer.isEmpty {
            iptc[kCGImagePropertyIPTCCredit] = photographer
            iptc[kCGImagePropertyIPTCByline] = [photographer]
        }
        if let copyright, !copyright.isEmpty { iptc[kCGImagePropertyIPTCCopyrightNotice] = copyright }
        if !keywords.isEmpty { iptc[kCGImagePropertyIPTCKeywords] = keywords }
        return iptc.isEmpty ? [:] : [kCGImagePropertyIPTCDictionary: iptc]
    }
}
