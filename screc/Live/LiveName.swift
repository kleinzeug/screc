import CommonCrypto
import CryptoKit
import Foundation

/// The name in `screc.app/live/<name>`. Only a way to the permanent link: whoever opens it
/// still has to be let in. The page's side is docs/live/name.js.
enum LiveName {
    static let lengths = 3...30
    /// What is on the page's server already, and what people would take for screc's own.
    static let reserved: Set<String> = [
        "about", "admin", "api", "app", "assets", "help", "index", "live", "login",
        "privacy", "screc", "settings", "support", "vendor", "www",
    ]

    enum Problem: Equatable { case length, characters, reserved }

    static func cleaned(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// `name` is a cleaned one.
    static func problem(_ name: String) -> Problem? {
        guard name.utf8.allSatisfy({
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"): true
            default: false
            }
        }), !name.hasPrefix("-"), !name.hasSuffix("-") else { return .characters }
        guard lengths.contains(name.utf8.count) else { return .length }
        return reserved.contains(name) ? .reserved : nil
    }

    /// Where on the relays a claim to the name is, and the key that opens it. Slow on
    /// purpose: names can be guessed, and each guess should cost something.
    struct Secrets: Sendable {
        static let rounds: UInt32 = 200_000
        let topic: String
        fileprivate let key: SymmetricKey

        init(_ name: String) {
            let password = Array(name.utf8), salt = Array("screc-live-name-v1".utf8)
            var bytes = [UInt8](repeating: 0, count: 32)
            let status = password.withUnsafeBytes {
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0.bindMemory(to: CChar.self).baseAddress,
                                     password.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), Self.rounds,
                                     &bytes, bytes.count)
            }
            precondition(status == kCCSuccess)
            func part(_ label: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes), salt: salt,
                                       info: Data(label.utf8), outputByteCount: 32)
            }
            topic = part("topic").withUnsafeBytes { Data($0) }.hex
            key = part("key")
        }
    }
}

/// Says on a relay that a name leads to a link. An addressable event: a relay keeps the
/// latest by the same key for the same name.
struct LiveNameClaim: Codable, Equatable, Sendable {
    static let kind = 30078

    let id: String
    let pubkey: String
    let created_at: Int
    let kind: Int
    let tags: [[String]]
    /// Empty: given up. Otherwise the link's bytes and since when the name is taken, sealed.
    let content: String
    let sig: String

    /// `link` nil gives the name up.
    init(_ secrets: LiveName.Secrets, link: LiveLink?, since: Int, at time: Int, key: NostrKey) throws {
        pubkey = key.publicKey
        created_at = time
        kind = Self.kind
        tags = [["d", secrets.topic]]
        if let link, let bytes = Base64URL.decode(link.fragment) {
            let when = withUnsafeBytes(of: UInt32(clamping: since).bigEndian) { Data($0) }
            let box = try AES.GCM.seal(bytes + when, using: secrets.key,
                                       authenticating: Data((secrets.topic + key.publicKey).utf8))
            guard let combined = box.combined else { throw LiveCryptoError.malformed }
            content = Base64URL.encode(combined)
        } else {
            content = ""
        }
        let hash = Self.hash(pubkey, time, secrets.topic, content)
        id = hash.hex
        sig = key.sign(hash).hex
    }

    /// Whether it is what it says: made by its key, for this name.
    func isGenuine(for secrets: LiveName.Secrets) -> Bool {
        guard kind == Self.kind, tags == [["d", secrets.topic]], content.utf8.count < 1000,
              content.isEmpty || Base64URL.decode(content) != nil,
              let publicKey = Data(plainHex: pubkey), let signature = Data(plainHex: sig) else { return false }
        let hash = Self.hash(pubkey, created_at, secrets.topic, content)
        return id == hash.hex && NostrKey.verify(signature, of: hash, by: publicKey)
    }

    /// Nil if the name was given up, or it was not made for this.
    func open(_ secrets: LiveName.Secrets) -> (link: LiveLink, since: Int)? {
        guard let combined = Base64URL.decode(content), !combined.isEmpty,
              let box = try? AES.GCM.SealedBox(combined: combined),
              let bytes = try? AES.GCM.open(box, using: secrets.key,
                                            authenticating: Data((secrets.topic + pubkey).utf8)),
              bytes.count > 4, let link = try? LiveLink(fragment: Base64URL.encode(bytes.dropLast(4))),
              link.kind == .permanent else { return nil }
        return (link, bytes.suffix(4).reduce(0) { $0 << 8 | Int($1) })
    }

    /// NIP-01 hashes this exact JSON; nothing in it needs escaping.
    private static func hash(_ pubkey: String, _ time: Int, _ topic: String, _ content: String) -> Data {
        let json = #"[0,"\#(pubkey)",\#(time),\#(kind),[["d","\#(topic)"]],"\#(content)"]"#
        return Data(SHA256.hash(data: Data(json.utf8)))
    }
}

private extension Data {
    init?(plainHex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0, digits.allSatisfy({
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }) else { return nil }
        self.init(stride(from: 0, to: digits.count, by: 2).map {
            UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)!
        })
    }
}

/// Asks the relays about names, and tells them. Connects for that moment only.
struct LiveNameRelays: Sendable {
    enum Answer: Equatable, Sendable { case available, taken, mine, unknown }

    var urls: [String]
    var timeout = 8.0

    /// `mine`: the key claims are signed with here.
    func look(for name: LiveName.Secrets, mine: String?) async -> Answer {
        let answers = await each { await Self.query($0, name) }
        let heard = answers.compactMap { $0 }
        // Of every key only its latest word counts, whichever relay has it.
        var latest: [String: LiveNameClaim] = [:]
        for claim in heard.joined() where claim.isGenuine(for: name) {
            if claim.created_at >= latest[claim.pubkey]?.created_at ?? .min { latest[claim.pubkey] = claim }
        }
        let owners = latest.values.filter { $0.open(name) != nil }.map(\.pubkey)
        if owners.contains(where: { $0 != mine }) { return .taken }
        if !owners.isEmpty { return .mine }
        // A few that do not answer are normal. All but a few could know better.
        return heard.count * 2 >= urls.count && !heard.isEmpty ? .available : .unknown
    }

    /// How many relays have taken it.
    func publish(_ claim: LiveNameClaim) async -> Int {
        await each { await Self.publish($0, claim) ? true : nil }.compactMap { $0 }.count
    }

    private func each<Result: Sendable>(
        _ ask: @escaping @Sendable (URLSessionWebSocketTask) async -> Result?) async -> [Result?] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let timeout = timeout
        return await withTaskGroup(of: Result?.self) { group in
            for url in urls.compactMap({ URL(string: $0) }) {
                group.addTask {
                    let socket = session.webSocketTask(with: url)
                    socket.maximumMessageSize = 64 * 1024
                    socket.resume()
                    let limit = Task {
                        try await Task.sleep(for: .seconds(timeout))
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                    defer {
                        limit.cancel()
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                    return await ask(socket)
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    /// Nil unless the relay said that this is all it has.
    private static func query(_ socket: URLSessionWebSocketTask,
                              _ name: LiveName.Secrets) async -> [LiveNameClaim]? {
        let filter = ##"{"kinds":[\##(LiveNameClaim.kind)],"#d":["\##(name.topic)"],"limit":50}"##
        guard (try? await socket.send(.string(#"["REQ","n",\#(filter)]"#))) != nil else { return nil }
        var claims: [LiveNameClaim] = []
        while case .string(let text) = try? await socket.receive() {
            switch Word(text) {
            case .claim(let claim) where claims.count < 100: claims.append(claim)
            case .end: return claims
            case .closed: return nil
            default: break
            }
        }
        return nil
    }

    private static func publish(_ socket: URLSessionWebSocketTask, _ claim: LiveNameClaim) async -> Bool {
        guard let json = try? JSONEncoder().encode(claim),
              (try? await socket.send(.string(#"["EVENT",\#(String(decoding: json, as: UTF8.self))]"#))) != nil
        else { return false }
        while case .string(let text) = try? await socket.receive() {
            if case .result(claim.id, let accepted, let reason) = Word(text) {
                if !accepted { Log.live.notice("a relay refused a name: \(reason, privacy: .public)") }
                return accepted
            }
        }
        return false
    }

    private enum Word {
        case claim(LiveNameClaim), end, closed
        case result(String, Bool, String)

        init?(_ text: String) {
            struct Parts: Decodable {
                var word: Word?
                init(from decoder: Decoder) throws {
                    var parts = try decoder.unkeyedContainer()
                    switch try parts.decode(String.self) {
                    case "EVENT":
                        _ = try parts.decode(String.self)
                        word = .claim(try parts.decode(LiveNameClaim.self))
                    case "EOSE": word = .end
                    case "CLOSED": word = .closed
                    case "OK":
                        word = .result(try parts.decode(String.self), try parts.decode(Bool.self),
                                       (try? parts.decode(String.self)) ?? "")
                    default: break
                    }
                }
            }
            guard let word = (try? JSONDecoder().decode(Parts.self, from: Data(text.utf8)))?.word
            else { return nil }
            self = word
        }
    }
}
