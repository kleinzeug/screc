import Foundation

/// How much upload live streaming needs at most.
enum LiveUpload {
    /// Bits per second. The viewers share one encoder, but each gets a copy.
    static func needed(viewers: Int, video: Int, audio: Int) -> Double {
        // 5 % for the packets around it.
        Double(viewers * (video + audio)) * 1.05
    }

    static func text(_ bitsPerSecond: Double) -> String {
        let megabits = bitsPerSecond / 1_000_000
        return megabits < 9.95 ? String(format: "%.1f Mbit/s", locale: .current, megabits)
            : "\(Int(megabits.rounded())) Mbit/s"
    }
}

/// The TURN server as typed in Settings.
struct TURNInput: Equatable {
    var server = ""
    var user = ""
    var password = ""
    var isShared = false

    init() {}

    init(_ turn: LiveStore.TURN?) {
        guard let turn else { return }
        server = turn.port == Self.defaultPort ? turn.host : "\(turn.host):\(turn.port)"
        user = turn.user
        password = turn.password
        isShared = turn.isShared
    }

    static let defaultPort: UInt16 = 3478

    enum Problem: Error, Equatable {
        case tls, tcp, stun, ipv6, port, address

        var text: String {
            switch self {
            case .tls: "screc cannot use turns: (TLS). Most servers offer turn: over UDP as well, usually on port 3478."
            case .tcp: "screc reaches TURN servers over UDP only, not over TCP."
            case .stun: "This is a STUN server. It cannot pass on video; screc already uses one."
            case .ipv6: "Enter the server's name or IPv4 address."
            case .port: "The port has to be a number from 1 to 65535."
            case .address: "Enter a server like turn.example.com or turn:turn.example.com:3478."
            }
        }
    }

    /// Accepts what providers give out: `turn:host:port?transport=udp`, or parts of it.
    static func parse(_ text: String) -> Result<(host: String, port: UInt16), Problem> {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        let lower = rest.lowercased()
        if lower.hasPrefix("turns:") { return .failure(.tls) }
        if lower.hasPrefix("stun:") || lower.hasPrefix("stuns:") { return .failure(.stun) }
        if lower.hasPrefix("turn:") { rest = rest.dropFirst(5) }
        if rest.hasPrefix("//") { rest = rest.dropFirst(2) }
        if let mark = rest.firstIndex(of: "?") {
            let query = rest[rest.index(after: mark)...].lowercased()
            rest = rest[..<mark]
            if query == "transport=tcp" { return .failure(.tcp) }
            guard query == "transport=udp" else { return .failure(.address) }
        }
        if rest.hasPrefix("[") || rest.filter({ $0 == ":" }).count > 1 { return .failure(.ipv6) }
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        let host = String(parts.first ?? "")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        guard host.contains(where: { $0.isLetter || $0.isNumber }), host.utf8.count <= 253,
              host.unicodeScalars.allSatisfy(allowed.contains) else { return .failure(.address) }
        guard parts.count == 2 else { return .success((host, defaultPort)) }
        guard parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(parts[1]), port > 0
        else { return .failure(.port) }
        return .success((host, port))
    }

    /// Nil while there is nothing to complain about, or nothing yet.
    var problem: Problem? {
        guard !server.trimmingCharacters(in: .whitespaces).isEmpty,
              case .failure(let problem) = Self.parse(server) else { return nil }
        return problem
    }

    /// Nil until it is complete.
    var turn: LiveStore.TURN? {
        guard case .success(let address) = Self.parse(server), !user.isEmpty, !password.isEmpty
        else { return nil }
        return .init(host: address.host, port: address.port, user: user, password: password,
                     isShared: isShared)
    }
}
