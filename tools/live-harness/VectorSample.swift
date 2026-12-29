import CryptoKit
import Foundation

/// One link with messages in both directions, made by the Swift side. The page's
/// code has to read it: see tools/live-e2e/vectors.mjs, which stores it in
/// screcTests/Fixtures/live-vectors.json.
enum VectorSample {
    static func json() throws -> Data {
        let link = LiveHostKeys(kind: .recording, relays: RelaySet(numbers: [0, 2, 9]))
        let secrets = link.secrets
        let visitorKey = P256.KeyAgreement.PrivateKey()
        let visitor = VisitorKey(visitorKey.publicKey)
        let hello = #"{"t":"hello","name":"Zoë 👋","v":1}"#
        let offer = #"{"t":"offer","sdp":"\#(String(repeating: "a=candidate ", count: 60))"}"#
        let event = NostrEvent(topic: secrets.up, content: "c2NyZWM", at: Date(), key: NostrKey())

        let sample: [String: Any] = [
            "fragment": link.link.fragment,
            "kind": "recording",
            "relays": Int(link.link.relays.bits),
            "secret": link.link.secret.hex,
            "hostPrivate": link.privateKey.rawRepresentation.hex,
            "hostPublic": link.privateKey.publicKey.x963Representation.hex,
            "visitorPrivate": visitorKey.rawRepresentation.hex,
            "visitorPublic": visitor.bytes.hex,
            "up": secrets.up, "all": secrets.all, "down": secrets.down(visitor),
            "code": secrets.code(visitor),
            "toHost": ["json": hello, "wire": try LiveEnvelope.seal(
                Data(hello.utf8), from: visitorKey, to: link.privateKey.publicKey,
                topic: secrets.up, secrets: secrets)],
            "toVisitor": ["json": offer, "wire": try link.seal(Data(offer.utf8), to: visitor)],
            "hint": try link.sealHint(),
            "event": try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)),
            "relayTable": RelayTable.relays.map { ["url": $0.url, "current": $0.isCurrent] },
        ]
        return try JSONSerialization.data(withJSONObject: sample,
                                          options: [.prettyPrinted, .sortedKeys])
    }
}
