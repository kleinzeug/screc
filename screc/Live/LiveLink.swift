import CryptoKit
import Foundation

/// What a viewer needs to find and recognise this Mac, as carried in the part of
/// the address after `#`, which browsers never send to the server.
struct LiveLink: Sendable {
    /// Only selects the page's wording. The Mac decides by the key a message was
    /// encrypted to.
    enum Kind: UInt8, Sendable {
        case permanent = 0
        case recording = 1
    }

    enum Failure: Error, Equatable {
        case malformed
        /// Made by a version of screc newer than this code.
        case unknownVersion
    }

    static let version: UInt8 = 1
    private static let publishedPage = "https://screc.app/live/"
    static var page: String {
        #if DEBUG
        // -livePage <url>: to try the page before it is published.
        if let page = UserDefaults.standard.string(forKey: "livePage") { return page }
        #endif
        return publishedPage
    }
    static let secretLength = 16
    /// Version and kind, relays, secret, compressed public key.
    private static let length = 1 + 2 + secretLength + 33

    let kind: Kind
    let relays: RelaySet
    let secret: Data
    let hostKey: P256.KeyAgreement.PublicKey

    var fragment: String {
        var bytes = Data([Self.version << 4 | kind.rawValue,
                          UInt8(relays.bits >> 8), UInt8(relays.bits & 0xFF)])
        bytes += secret
        bytes += hostKey.compressedRepresentation
        return Base64URL.encode(bytes)
    }

    var url: String { Self.page + "#" + fragment }

    init(kind: Kind, relays: RelaySet, secret: Data, hostKey: P256.KeyAgreement.PublicKey) {
        precondition(secret.count == Self.secretLength)
        self.kind = kind
        self.relays = relays
        self.secret = secret
        self.hostKey = hostKey
    }

    init(fragment: String) throws(Failure) {
        // The version comes first: a later one may well have another length.
        guard let bytes = Base64URL.decode(fragment), let first = bytes.first else {
            throw .malformed
        }
        guard first >> 4 == Self.version else { throw .unknownVersion }
        guard bytes.count == Self.length, let kind = Kind(rawValue: first & 0x0F),
              let hostKey = try? P256.KeyAgreement.PublicKey(
                compressedRepresentation: bytes.suffix(33)) else { throw .malformed }
        self.init(kind: kind, relays: RelaySet(bits: UInt16(bytes[1]) << 8 | UInt16(bytes[2])),
                  secret: bytes.subdata(in: 3..<3 + Self.secretLength), hostKey: hostKey)
    }
}

/// RFC 4648 section 5 without padding. Decoding is strict, so that every value has
/// exactly one spelling.
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), encode(data) == text else { return nil }
        return data
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
