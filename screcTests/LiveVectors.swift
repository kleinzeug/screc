import CryptoKit
import Foundation

/// screcTests/Fixtures/live-vectors.json: official test vectors, and one sample
/// made by each side for the other. Written by tools/live-e2e/vectors.mjs.
struct LiveVectors: Decodable {
    struct Encryption: Decodable { let aad, ct, pt: String }
    struct Official: Decodable {
        let info, skRm, pkSm, enc: String
        let encryptions: [Encryption]
    }
    struct Signature: Decodable {
        let index: Int
        let secretKey, publicKey, aux, message, signature: String
        let valid: Bool
    }
    struct Message: Decodable { let json, wire: String }
    struct Relay: Decodable { let url: String; let current: Bool }
    struct Sample: Decodable {
        let fragment, kind: String
        let relays: UInt16
        let secret, hostPrivate, hostPublic, visitorPrivate, visitorPublic: String
        let up, down, all, code: String
        let toHost, toVisitor: Message
        let hint: String
        let event: NostrEvent
        let relayTable: [Relay]
    }

    let hpke: Official
    let bip340: [Signature]
    let swift: Sample
    let page: Sample

    static func load() throws -> LiveVectors {
        let url = repository.appending(path: "screcTests/Fixtures/live-vectors.json")
        return try JSONDecoder().decode(LiveVectors.self, from: Data(contentsOf: url))
    }

    static let repository = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
}

extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map {
            let start = hex.index(hex.startIndex, offsetBy: $0)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}
