import CScrecRTC
import CryptoKit
import Foundation

/// A throwaway signing key. Relays require signed events; the signature says
/// nothing about who sent one.
struct NostrKey: Sendable {
    let publicKey: String
    private let secret: [UInt8]

    init() {
        while true {
            // Fails once in 2^128 tries.
            if let key = NostrKey(secret: Self.randomBytes()) { self = key; return }
        }
    }

    init?(secret: [UInt8]) {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard secret.count == 32, srtc_schnorr_public_key(secret, &bytes) else { return nil }
        self.secret = secret
        publicKey = Data(bytes).hex
    }

    /// BIP-340. `message` is a 32-byte hash.
    func sign(_ message: Data, auxiliary: [UInt8]? = nil) -> Data {
        let auxiliary = auxiliary ?? Self.randomBytes()
        precondition(message.count == 32 && auxiliary.count == 32)
        var signature = [UInt8](repeating: 0, count: 64)
        let signed = srtc_schnorr_sign(secret, Array(message), auxiliary, &signature)
        precondition(signed, "the key was checked when it was made")
        return Data(signature)
    }

    static func verify(_ signature: Data, of message: Data, by publicKey: Data) -> Bool {
        signature.count == 64 && publicKey.count == 32
            && srtc_schnorr_verify(Array(publicKey), Array(message), message.count,
                                   Array(signature))
    }

    private static func randomBytes() -> [UInt8] {
        SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }
    }
}

/// The one kind of NIP-01 event screc uses: ephemeral, with a topic and a sealed
/// message.
struct NostrEvent: Codable, Equatable, Sendable {
    /// In the ephemeral range: relays pass such events on and need not store them.
    static let kind = 24817

    let id: String
    let pubkey: String
    let created_at: Int
    let kind: Int
    let tags: [[String]]
    let content: String
    let sig: String

    /// `content` must be base64url.
    init(topic: String, content: String, at date: Date, key: NostrKey) {
        pubkey = key.publicKey
        created_at = Int(date.timeIntervalSince1970)
        kind = Self.kind
        tags = [["x", topic]]
        self.content = content
        let hash = Self.hash(pubkey: pubkey, createdAt: created_at, topic: topic, content: content)
        id = hash.hex
        sig = key.sign(hash).hex
    }

    var topic: String? {
        guard tags.count == 1, tags[0].count == 2, tags[0][0] == "x" else { return nil }
        return tags[0][1]
    }

    /// Whether the event is one of ours and `id` is the hash of its contents.
    /// Duplicates are dropped by id, so a relay must not be able to spoil the copy
    /// another relay delivers. The signature needs no check: the sealed message
    /// proves its sender better than a throwaway key could.
    var isGenuine: Bool {
        guard kind == Self.kind, let topic, Self.isPlain(topic), Self.isPlain(content),
              Self.isPlain(pubkey) else { return false }
        return id == Self.hash(pubkey: pubkey, createdAt: created_at, topic: topic,
                               content: content).hex
    }

    /// NIP-01 hashes this exact JSON. All strings are hex or base64url, so nothing
    /// ever needs escaping. JSONSerialization would escape and space differently.
    private static func hash(pubkey: String, createdAt: Int, topic: String,
                             content: String) -> Data {
        let json = #"[0,"\#(pubkey)",\#(createdAt),\#(kind),[["x","\#(topic)"]],"\#(content)"]"#
        return Data(SHA256.hash(data: Data(json.utf8)))
    }

    private static func isPlain(_ text: String) -> Bool {
        text.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }
    }
}
