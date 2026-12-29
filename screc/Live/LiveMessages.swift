import Foundation

/// 16 random bytes, as base64url. Ties a reply to one attempt to connect.
struct LiveToken: Hashable, Codable, Sendable {
    let text: String

    init?(_ text: String) {
        guard Base64URL.decode(text)?.count == 16 else { return nil }
        self.text = text
    }

    init(bytes: Data) {
        precondition(bytes.count == 16)
        text = Base64URL.encode(bytes)
    }

    static func random() -> LiveToken {
        LiveToken(bytes: Data((0..<16).map { _ in .random(in: 0...255) }))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let token = LiveToken(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a token")
        }
        self = token
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// A login with Discord as the page passes it on: a code that is good for one use, and
/// what ties it to this Mac and this visitor.
struct LiveLogin: Hashable, Sendable {
    let code: String
    let salt: String

    static let maxLength = 256

    init?(code: String, salt: String) {
        func isPlain(_ text: String) -> Bool {
            (1...Self.maxLength).contains(text.utf8.count) && text.utf8.allSatisfy {
                switch $0 {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                     UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
                default: false
                }
            }
        }
        guard isPlain(code), isPlain(salt) else { return nil }
        self.code = code
        self.salt = salt
    }
}

/// Whom Discord says a visitor is. The id stays the same, the name may change.
struct LiveAccount: Hashable, Sendable {
    let id: String
    let name: String
}

/// From a visitor to the Mac, through the relays.
enum VisitorMessage: Equatable, Sendable {
    enum Introduction: Equatable, Sendable {
        /// Chosen freely, and empty if they left it out.
        case name(String)
        case discord(LiveLogin)
    }

    /// Knocks. `proof` is the one the Mac sent last, if any.
    case hello(session: LiveToken, proof: LiveToken?)
    /// Wants to be let in.
    case ask(session: LiveToken, proof: LiveToken?, as: Introduction)
    case answer(session: LiveToken, nonce: LiveToken, sdp: String)

    static let maxDescriptionLength = 16 * 1024

    /// Nil for anything that is not a well-formed message of a known type.
    init?(json: Data) {
        struct Fields: Decodable {
            let t: String
            let sid: LiveToken
            let name: String?
            let hn: LiveToken?
            let sdp: String?
            let discord: Login?
            struct Login: Decodable { let code: String, salt: String }
        }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: json) else { return nil }
        switch fields.t {
        case "hello":
            self = .hello(session: fields.sid, proof: fields.hn)
        case "ask":
            if let discord = fields.discord {
                guard let login = LiveLogin(code: discord.code, salt: discord.salt) else { return nil }
                self = .ask(session: fields.sid, proof: fields.hn, as: .discord(login))
            } else {
                guard let name = fields.name else { return nil }
                self = .ask(session: fields.sid, proof: fields.hn,
                            as: .name(VisitorName.cleaned(name)))
            }
        case "answer":
            guard let nonce = fields.hn, let sdp = fields.sdp,
                  sdp.utf8.count <= Self.maxDescriptionLength else { return nil }
            self = .answer(session: fields.sid, nonce: nonce, sdp: sdp)
        default:
            return nil
        }
    }
}

/// From the Mac to one visitor, through the relays. Once connected, everything
/// else goes over the data channel.
enum HostMessage: Equatable, Sendable {
    /// Say hello again with this proof: anybody could have sent the first one again.
    case prove(session: LiveToken, proof: LiveToken)
    /// Nobody has been asked yet; the visitor may. The proof is for that and for the next
    /// hello. `stills`: whether a blurred preview will come.
    case door(session: LiveToken, proof: LiveToken, stills: Bool)
    case still(session: LiveToken, number: Int, LiveStill)
    /// The user has been asked. `name` is the verified one, if there is one.
    case wait(session: LiveToken, proof: LiveToken, name: String?)
    /// The login did not work.
    case login(session: LiveToken, proof: LiveToken)
    case full(session: LiveToken)
    case denied(session: LiveToken)
    case slowdown(session: LiveToken)
    case offer(session: LiveToken, nonce: LiveToken, sdp: String, ice: [LiveICEServer])

    func json() throws -> Data {
        struct Fields: Encodable {
            let t: String
            let sid: LiveToken
            var hn: LiveToken?
            var sdp: String?
            var ice: [LiveICEServer]?
            var stills: Bool?
            var name: String?
            var n: Int?
            var w: Int?
            var h: Int?
            var p: String?
        }
        let fields = switch self {
        case .prove(let session, let proof): Fields(t: "prove", sid: session, hn: proof)
        case .door(let session, let proof, let stills):
            Fields(t: "door", sid: session, hn: proof, stills: stills)
        case .still(let session, let number, let still):
            Fields(t: "still", sid: session, n: number, w: still.width, h: still.height,
                   p: Base64URL.encode(still.pixels))
        case .wait(let session, let proof, let name):
            Fields(t: "wait", sid: session, hn: proof, name: name)
        case .login(let session, let proof): Fields(t: "login", sid: session, hn: proof)
        case .full(let session): Fields(t: "full", sid: session)
        case .denied(let session): Fields(t: "denied", sid: session)
        case .slowdown(let session): Fields(t: "slowdown", sid: session)
        case .offer(let session, let nonce, let sdp, let ice):
            Fields(t: "offer", sid: session, hn: nonce, sdp: sdp, ice: ice.isEmpty ? nil : ice)
        }
        return try JSONEncoder().encode(fields)
    }
}

/// From the Mac to a connected viewer, over the data channel.
enum HostNotice: Equatable, Sendable {
    case paused, resumed
    /// Whether only a keyframe comes now and then, because the connection is too slow.
    case slow(Bool)
    /// How many are watching.
    case viewers(Int)
    /// The last message, saying why.
    case ended, kicked, replaced, full

    var json: String {
        switch self {
        case .paused: #"{"t":"paused"}"#
        case .resumed: #"{"t":"resumed"}"#
        case .slow(let isSlow): #"{"t":"slow","on":\#(isSlow)}"#
        case .viewers(let count): #"{"t":"viewers","n":\#(count)}"#
        case .ended: #"{"t":"ended"}"#
        case .kicked: #"{"t":"kicked"}"#
        case .replaced: #"{"t":"replaced"}"#
        case .full: #"{"t":"full"}"#
        }
    }
}

/// From a connected viewer, over the data channel. Fields and types the Mac does not
/// know are ignored, so that the page can learn new ones.
enum ViewerNotice: Equatable, Sendable {
    case name(String)
    /// Sent every second. The page decides what counts as congestion, because it can
    /// be improved later while apps already sold cannot.
    /// `delay`: from the Mac's screen to theirs, in seconds; `loss`: 0…1. Only to be shown.
    case stats(isCongested: Bool, delay: Double? = nil, loss: Double? = nil)
    /// The page is being closed.
    case bye

    private static let maxLength = 4096

    init?(json: String) {
        struct Fields: Decodable {
            let t: String
            let name: String?
            let congested: Bool?
            let delay: Double?
            let loss: Double?
        }
        guard json.utf8.count <= Self.maxLength,
              let fields = try? JSONDecoder().decode(Fields.self, from: Data(json.utf8))
        else { return nil }
        switch fields.t {
        case "name": self = .name(VisitorName.cleaned(fields.name ?? ""))
        case "stats": self = .stats(
            isCongested: fields.congested ?? false,
            delay: fields.delay.flatMap { (0...600_000).contains($0) ? $0 / 1000 : nil },
            loss: fields.loss.flatMap { (0...1).contains($0) ? $0 : nil })
        case "bye": self = .bye
        default: return nil
        }
    }
}

/// The recording's picture, so small that nothing can be read in it.
struct LiveStill: Equatable, Sendable {
    static let columns = 32, rows = 18
    /// Always as long, so that the length of a message says nothing.
    static let byteCount = 2 * columns * rows

    /// Of the real picture.
    let width: Int, height: Int
    /// RGB565, big-endian, row by row from the top. Squeezed to this shape.
    let pixels: Data
}

/// A TURN server for the viewer, in the form browsers take.
struct LiveICEServer: Codable, Equatable, Sendable {
    let urls: String
    let username: String
    let credential: String
}

enum VisitorName {
    static let maxLength = 40

    /// Names are self-chosen and shown in a menu next to Allow. Takes out whatever
    /// could break its layout or reverse its text, and may return an empty string.
    static func cleaned(_ name: String) -> String {
        let joiner: Unicode.Scalar = "\u{200D}"  // holds emoji together
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                if scalars.last != " " { scalars.append(" ") }
            case .format where scalar != joiner, .surrogate, .privateUse, .unassigned:
                break
            default:
                scalars.append(scalar)
            }
        }
        // Counts code points, since one visible character can carry any number of marks.
        var result = "", length = 0
        for character in String(scalars).trimmingCharacters(in: .whitespaces) {
            length += character.unicodeScalars.count
            if length > maxLength { break }
            result.append(character)
        }
        result = result.trimmingCharacters(in: .whitespaces)
        let isVisible = result.unicodeScalars.contains {
            $0 != joiner && !$0.properties.isDefaultIgnorableCodePoint
                && $0.properties.generalCategory != .nonspacingMark
        }
        return isVisible ? result : ""
    }
}
