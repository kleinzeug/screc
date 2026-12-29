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

/// From a visitor to the Mac, through the relays.
enum VisitorMessage: Equatable, Sendable {
    /// `proof` is the one the Mac sent last, if any.
    case hello(session: LiveToken, name: String, proof: LiveToken?)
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
        }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: json) else { return nil }
        switch fields.t {
        case "hello":
            self = .hello(session: fields.sid, name: VisitorName.cleaned(fields.name ?? ""),
                          proof: fields.hn)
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
    /// The user has been asked. The proof is for the next hello.
    case wait(session: LiveToken, proof: LiveToken)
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
        }
        let fields = switch self {
        case .prove(let session, let proof): Fields(t: "prove", sid: session, hn: proof)
        case .wait(let session, let proof): Fields(t: "wait", sid: session, hn: proof)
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
    /// How to play until the viewer chooses: smoothly and seconds behind, or in realtime.
    case quality(Bool)
    /// The last message, saying why.
    case ended, kicked, replaced, full

    var json: String {
        switch self {
        case .paused: #"{"t":"paused"}"#
        case .resumed: #"{"t":"resumed"}"#
        case .slow(let isSlow): #"{"t":"slow","on":\#(isSlow)}"#
        case .viewers(let count): #"{"t":"viewers","n":\#(count)}"#
        case .quality(let isOn): #"{"t":"quality","on":\#(isOn)}"#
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
    case stats(isCongested: Bool)
    /// The page is being closed.
    case bye

    private static let maxLength = 4096

    init?(json: String) {
        struct Fields: Decodable {
            let t: String
            let name: String?
            let congested: Bool?
        }
        guard json.utf8.count <= Self.maxLength,
              let fields = try? JSONDecoder().decode(Fields.self, from: Data(json.utf8))
        else { return nil }
        switch fields.t {
        case "name": self = .name(VisitorName.cleaned(fields.name ?? ""))
        case "stats": self = .stats(isCongested: fields.congested ?? false)
        case "bye": self = .bye
        default: return nil
        }
    }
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
