import CryptoKit
import XCTest

/// The app's half of the crypto checks; tools/live-e2e/vectors.mjs is the page's.
final class LiveCryptoTests: XCTestCase {
    private var vectors: LiveVectors!

    override func setUpWithError() throws { vectors = try LiveVectors.load() }

    /// A sample taken apart: both private keys, and what each side derives.
    private struct Ends {
        let host: LiveHostKeys
        let visitorKey: P256.KeyAgreement.PrivateKey
        var visitor: VisitorKey { VisitorKey(visitorKey.publicKey) }
        var secrets: LiveSecrets { host.secrets }

        init(_ sample: LiveVectors.Sample) throws {
            let link = try LiveLink(fragment: sample.fragment)
            host = LiveHostKeys(
                kind: link.kind, relays: link.relays, secret: link.secret,
                privateKey: try .init(rawRepresentation: Data(hex: sample.hostPrivate)))
            visitorKey = try .init(rawRepresentation: Data(hex: sample.visitorPrivate))
        }
    }

    // MARK: Official vectors

    /// CryptoKit cannot be given an ephemeral key, so only opening can be checked
    /// here. The page's code is checked in both directions.
    func testOpensTheRFC9180Vector() throws {
        let vector = vectors.hpke
        var recipient = try HPKE.Recipient(
            privateKey: P256.KeyAgreement.PrivateKey(rawRepresentation: Data(hex: vector.skRm)),
            ciphersuite: LiveEnvelope.suite, info: Data(hex: vector.info),
            encapsulatedKey: Data(hex: vector.enc),
            authenticatedBy: P256.KeyAgreement.PublicKey(
                x963Representation: Data(hex: vector.pkSm)))
        for encryption in vector.encryptions {
            XCTAssertEqual(try recipient.open(Data(hex: encryption.ct),
                                              authenticating: Data(hex: encryption.aad)).hex,
                           encryption.pt)
        }
    }

    func testBIP340Vectors() throws {
        XCTAssertGreaterThan(vectors.bip340.count, 15)
        for vector in vectors.bip340 {
            let message = Data(hex: vector.message)
            // Nostr only ever signs 32-byte hashes.
            if !vector.secretKey.isEmpty, message.count == 32 {
                let key = try XCTUnwrap(NostrKey(secret: Array(Data(hex: vector.secretKey))))
                XCTAssertEqual(key.publicKey.uppercased(), vector.publicKey)
                XCTAssertEqual(
                    key.sign(message, auxiliary: Array(Data(hex: vector.aux))).hex.uppercased(),
                    vector.signature, "row \(vector.index)")
            }
            XCTAssertEqual(NostrKey.verify(Data(hex: vector.signature), of: message,
                                           by: Data(hex: vector.publicKey)),
                           vector.valid, "row \(vector.index)")
        }
    }

    // MARK: Samples from both sides

    func testReadsSamplesFromBothSides() throws {
        for sample in [vectors.page, vectors.swift] {
            let ends = try Ends(sample)
            XCTAssertEqual(ends.host.link.fragment, sample.fragment)
            XCTAssertEqual(ends.host.link.kind, sample.kind == "recording" ? .recording : .permanent)
            XCTAssertEqual(ends.host.link.relays.bits, sample.relays)
            XCTAssertEqual(ends.host.link.secret.hex, sample.secret)
            XCTAssertEqual(ends.host.link.hostKey.x963Representation.hex, sample.hostPublic)
            XCTAssertEqual(ends.visitor.bytes.hex, sample.visitorPublic)
            XCTAssertEqual(ends.secrets.up, sample.up)
            XCTAssertEqual(ends.secrets.all, sample.all)
            XCTAssertEqual(ends.secrets.down(ends.visitor), sample.down)
            XCTAssertEqual(ends.secrets.code(ends.visitor), sample.code)

            let toHost = try ends.host.open(sample.toHost.wire)
            XCTAssertEqual(toHost.sender, ends.visitor)
            XCTAssertEqual(text(toHost.message), sample.toHost.json)
            XCTAssertEqual(toHost.message.count % 512, 0)

            let toVisitor = try LiveEnvelope.open(sample.toVisitor.wire, with: ends.visitorKey,
                                                  topic: sample.down, secrets: ends.secrets)
            XCTAssertEqual(toVisitor.sender.bytes.hex, sample.hostPublic)
            XCTAssertEqual(text(toVisitor.message), sample.toVisitor.json)

            let hint = try ends.secrets.open(sample.hint, topic: sample.all)
            XCTAssertEqual(text(hint), #"{"t":"live"}"#)
        }
    }

    func testReadsEventsFromBothSides() {
        for event in [vectors.page.event, vectors.swift.event] {
            XCTAssertTrue(event.isGenuine)
            XCTAssertTrue(NostrKey.verify(Data(hex: event.sig), of: Data(hex: event.id),
                                          by: Data(hex: event.pubkey)))
        }
    }

    // MARK: Rejections

    func testOuterLayerRejects() throws {
        let sample = vectors.page
        let ends = try Ends(sample)
        let wire = sample.toHost.wire
        func open(_ wire: String, topic: String? = nil, secrets: LiveSecrets? = nil) throws {
            _ = try LiveEnvelope.open(wire, with: ends.host.privateKey, topic: topic ?? sample.up,
                                      secrets: secrets ?? ends.secrets)
        }
        XCTAssertNoThrow(try open(wire))
        XCTAssertThrowsError(try open(wire, topic: sample.all), "wrong topic")
        XCTAssertThrowsError(try open(wire, secrets: LiveSecrets(secret: Data(count: 16))),
                             "another link")
        var bytes = try XCTUnwrap(Base64URL.decode(wire))
        bytes[40] ^= 1
        XCTAssertThrowsError(try open(Base64URL.encode(bytes)), "flipped bit")
        XCTAssertThrowsError(try open(String(wire.dropLast())), "truncated")
        XCTAssertThrowsError(try open(""), "empty")
        XCTAssertThrowsError(try open(String(repeating: "A", count: 32 * 1024 + 4)), "too long")
        XCTAssertThrowsError(try open(ends.secrets.seal(ends.visitor.bytes, topic: sample.up)),
                             "too short")
    }

    /// Someone else who holds the link can make a perfect outer layer. Only the
    /// inner one keeps them from posing as another visitor.
    func testInnerLayerRejects() throws {
        let sample = vectors.page
        let ends = try Ends(sample)
        let content = try ends.secrets.open(sample.toHost.wire, topic: sample.up)
        func reopen(_ content: Data) throws -> VisitorKey {
            try ends.host.open(ends.secrets.seal(content, topic: sample.up)).sender
        }
        XCTAssertEqual(try reopen(content), ends.visitor)

        var flipped = content
        flipped[flipped.startIndex + 200] ^= 1
        XCTAssertThrowsError(try reopen(flipped), "flipped bit")

        let other = P256.KeyAgreement.PrivateKey()
        XCTAssertThrowsError(try reopen(other.publicKey.x963Representation + content.dropFirst(65)),
                             "another sender claimed")
        let forged = try LiveEnvelope.seal(Data("{}".utf8), from: other, to: ends.host.link.hostKey,
                                           topic: sample.up, secrets: ends.secrets)
        XCTAssertEqual(try ends.host.open(forged).sender, VisitorKey(other.publicKey))
        let forgedContent = try ends.secrets.open(forged, topic: sample.up)
        XCTAssertThrowsError(try reopen(ends.visitor.bytes + forgedContent.dropFirst(65)),
                             "posing as the visitor")

        // Moved to another topic, with an outer layer that fits there.
        let moved = try ends.secrets.seal(content, topic: sample.all)
        XCTAssertThrowsError(try LiveEnvelope.open(moved, with: ends.host.privateKey,
                                                   topic: sample.all, secrets: ends.secrets))
        // Meant for somebody else.
        XCTAssertThrowsError(try LiveEnvelope.open(sample.toHost.wire, with: other,
                                                   topic: sample.up, secrets: ends.secrets))
    }

    func testVisitorKeysMustBeOnTheCurve() {
        XCTAssertNil(VisitorKey(bytes: Data()))
        XCTAssertNil(VisitorKey(bytes: Data([4]) + Data(repeating: 1, count: 64)))
    }

    func testPaddingHidesTheLength() {
        for length in [0, 1, 511, 512, 513] {
            let padded = LiveEnvelope.padded(Data(repeating: 65, count: length))
            XCTAssertEqual(padded.count, length <= 512 ? 512 : 1024)
        }
    }

    func testTwoLinksShareNothing() {
        let visitor = VisitorKey(P256.KeyAgreement.PrivateKey().publicKey)
        let one = LiveHostKeys(kind: .permanent), two = LiveHostKeys(kind: .permanent)
        XCTAssertNotEqual(one.secrets.up, two.secrets.up)
        XCTAssertNotEqual(one.secrets.down(visitor), two.secrets.down(visitor))
        XCTAssertEqual(Set([one.secrets.up, one.secrets.all, one.secrets.down(visitor)]).count, 3)
    }

    private func text(_ message: Data) -> String {
        String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}
