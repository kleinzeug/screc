import Foundation
import Synchronization

/// Which tools may connect. Only the hash of a token is kept; the token itself
/// exists in the setup the user copies and in the tool's own configuration.
final class AgentPairings: Sendable {
    struct Pairing: Codable, Equatable, Sendable {
        var tool: AgentTool
        var tokenHash: String
        var created: Date
        /// Nil until the tool has called for the first time.
        var lastUsed: Date?
    }

    static let tokenPrefix = "screc_"
    /// How exact `lastUsed` is on disk.
    private static let useInterval: TimeInterval = 60

    private let pairings: Mutex<[Pairing]>
    private let save: @Sendable ([Pairing]) -> Void

    init(_ pairings: [Pairing] = [], save: @escaping @Sendable ([Pairing]) -> Void = { _ in }) {
        self.pairings = Mutex(pairings)
        self.save = save
    }

    var all: [Pairing] { pairings.withLock { $0 } }

    func pairing(of tool: AgentTool) -> Pairing? { all.first { $0.tool == tool } }

    /// A new token for the tool. The one it had stops working.
    func pair(_ tool: AgentTool, now: Date = Date()) -> String {
        let token = Self.tokenPrefix + AgentSecret.make()
        change {
            $0.removeAll { $0.tool == tool }
            $0.append(Pairing(tool: tool, tokenHash: AgentSecret.hash(token), created: now))
        }
        return token
    }

    func revoke(_ tool: AgentTool) {
        change { $0.removeAll { $0.tool == tool } }
    }

    /// The tool a token belongs to, and notes that it was used.
    func authenticate(_ token: String, now: Date = Date()) -> AgentTool? {
        let hash = AgentSecret.hash(token)
        var changed: [Pairing]?
        let tool = pairings.withLock { pairings -> AgentTool? in
            var match: Int?
            for index in pairings.indices
            where AgentSecret.isEqual(pairings[index].tokenHash, hash) { match = index }
            guard let match else { return nil }
            if pairings[match].lastUsed.map({ now.timeIntervalSince($0) >= Self.useInterval })
                ?? true {
                pairings[match].lastUsed = now
                changed = pairings
            }
            return pairings[match].tool
        }
        if let changed { save(changed) }
        return tool
    }

    /// The value of an `Authorization` header → its token.
    static func bearerToken(_ header: String?) -> String? {
        guard let header, header.count > 7, header.prefix(7).lowercased() == "bearer "
        else { return nil }
        return header.dropFirst(7).trimmingCharacters(in: .whitespaces)
    }

    private func change(_ body: (inout [Pairing]) -> Void) {
        save(pairings.withLock {
            body(&$0)
            return $0
        })
    }
}
