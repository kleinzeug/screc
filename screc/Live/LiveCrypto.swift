import CryptoKit
import Foundation

/// A visitor's P-256 public key, made by their browser for one link. It is their
/// whole identity: names are self-chosen.
struct VisitorKey: Hashable, Sendable {
    /// Uncompressed, 65 bytes.
    let bytes: Data

    init?(bytes: Data) {
        guard let key = try? P256.KeyAgreement.PublicKey(x963Representation: bytes) else {
            return nil
        }
        self.init(key)
    }

    init(_ key: P256.KeyAgreement.PublicKey) { bytes = key.x963Representation }

    fileprivate var publicKey: P256.KeyAgreement.PublicKey {
        get throws { try P256.KeyAgreement.PublicKey(x963Representation: bytes) }
    }
}

enum LiveCryptoError: Error { case malformed, tooLong, wrongSender }

/// Everything both ends derive from a link's shared secret.
///
/// Relays see only `topic` names and `seal` output; both are indistinguishable
/// from random data without the link.
struct LiveSecrets: Sendable {
    fileprivate static let context = Data("screc-live-v1".utf8)

    /// Messages to the Mac.
    let up: String
    /// Hints from the Mac to everyone waiting.
    let all: String
    private let secret: SymmetricKey
    private let envelopeKey: SymmetricKey

    init(secret: Data) {
        self.secret = SymmetricKey(data: secret)
        up = Self.derive(self.secret, "up").hex
        all = Self.derive(self.secret, "all").hex
        envelopeKey = SymmetricKey(data: Self.derive(self.secret, "env"))
    }

    /// Messages from the Mac to one visitor.
    func down(_ visitor: VisitorKey) -> String {
        Self.derive(secret, "down", visitor.bytes).hex
    }

    /// Eight characters shown on both ends, so that a self-chosen name can be checked
    /// over the phone. Who has the link can look for a key with somebody else's code; 40
    /// bits make that take longer than a recording, unless they go to great lengths.
    func code(_ visitor: VisitorKey) -> String {
        // No 0/O or 1/I.
        let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        return String(Self.derive(secret, "code", visitor.bytes).prefix(8).map {
            alphabet[Int($0 & 31)]
        })
    }

    private static func derive(_ secret: SymmetricKey, _ label: String,
                               _ input: Data = Data()) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: context,
                               info: Data(label.utf8) + input, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    // MARK: Outer layer

    /// Longer messages are dropped unread.
    static let maxWireLength = 32 * 1024

    func seal(_ content: Data, topic: String) throws -> String {
        let box = try AES.GCM.seal(content, using: envelopeKey, authenticating: Data(topic.utf8))
        // `combined` is only nil for nonces of unusual length.
        guard let combined = box.combined else { throw LiveCryptoError.malformed }
        let wire = Base64URL.encode(combined)
        guard wire.utf8.count <= Self.maxWireLength else { throw LiveCryptoError.tooLong }
        return wire
    }

    func open(_ wire: String, topic: String) throws -> Data {
        guard wire.utf8.count <= Self.maxWireLength else { throw LiveCryptoError.tooLong }
        guard let combined = Base64URL.decode(wire) else { throw LiveCryptoError.malformed }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: envelopeKey,
                                authenticating: Data(topic.utf8))
    }
}

/// The inner layer: HPKE in auth mode (RFC 9180), which proves who sent a message
/// and keeps it from other holders of the link.
///
/// Content is `sender's public key (65) ‖ HPKE enc (65) ‖ ciphertext`.
enum LiveEnvelope {
    static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    private static let keyLength = 65
    private static let blockLength = 512

    static func seal(_ message: Data, from sender: P256.KeyAgreement.PrivateKey,
                     to recipient: P256.KeyAgreement.PublicKey, topic: String,
                     secrets: LiveSecrets) throws -> String {
        var hpke = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite,
                                   info: LiveSecrets.context, authenticatedBy: sender)
        let ciphertext = try hpke.seal(padded(message), authenticating: Data(topic.utf8))
        return try secrets.seal(
            sender.publicKey.x963Representation + hpke.encapsulatedKey + ciphertext, topic: topic)
    }

    /// `message` still carries its padding, which JSON parsers ignore.
    static func open(_ wire: String, with recipient: P256.KeyAgreement.PrivateKey, topic: String,
                     secrets: LiveSecrets) throws -> (sender: VisitorKey, message: Data) {
        let content = try secrets.open(wire, topic: topic)
        guard content.count > 2 * keyLength else { throw LiveCryptoError.malformed }
        let senderKey = try P256.KeyAgreement.PublicKey(
            x963Representation: content.prefix(keyLength))
        var hpke = try HPKE.Recipient(
            privateKey: recipient, ciphersuite: suite, info: LiveSecrets.context,
            encapsulatedKey: content.subdata(in: keyLength..<2 * keyLength),
            authenticatedBy: senderKey)
        let message = try hpke.open(content.suffix(from: 2 * keyLength),
                                    authenticating: Data(topic.utf8))
        return (VisitorKey(senderKey), message)
    }

    /// JSON filled up with spaces, so that its length says little about a name or
    /// about the number of network addresses.
    static func padded(_ json: Data) -> Data {
        let excess = json.count % blockLength
        guard excess > 0 || json.isEmpty else { return json }
        return json + Data(repeating: 0x20, count: blockLength - excess)
    }
}

/// The Mac's side of one link.
struct LiveHostKeys: Sendable {
    let link: LiveLink
    let secrets: LiveSecrets
    let privateKey: P256.KeyAgreement.PrivateKey

    init(kind: LiveLink.Kind, relays: RelaySet = RelayTable.current) {
        self.init(kind: kind, relays: relays,
                  secret: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) },
                  privateKey: P256.KeyAgreement.PrivateKey())
    }

    init(kind: LiveLink.Kind, relays: RelaySet, secret: Data,
         privateKey: P256.KeyAgreement.PrivateKey) {
        link = LiveLink(kind: kind, relays: relays, secret: secret, hostKey: privateKey.publicKey)
        secrets = LiveSecrets(secret: secret)
        self.privateKey = privateKey
    }

    func open(_ wire: String) throws -> (sender: VisitorKey, message: Data) {
        try LiveEnvelope.open(wire, with: privateKey, topic: secrets.up, secrets: secrets)
    }

    func seal(_ message: Data, to visitor: VisitorKey) throws -> String {
        try LiveEnvelope.seal(message, from: privateKey, to: visitor.publicKey,
                              topic: secrets.down(visitor), secrets: secrets)
    }

    /// The `live` hint. Any holder of the link could have made it, so the page takes
    /// it only as a reason to say hello again.
    func sealHint() throws -> String {
        try secrets.seal(LiveEnvelope.padded(Data(#"{"t":"live"}"#.utf8)), topic: secrets.all)
    }
}
