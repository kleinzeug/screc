import CryptoKit
import Foundation

/// What live streaming keeps between recordings: the permanent link with its private
/// key, the accounts that need not ask, and a TURN server.
///
/// A file only its owner can read. The Keychain would ask for permission again after
/// every build from source.
struct LiveStore {
    struct Contents: Codable, Equatable {
        var link: Link?
        /// Names of Discord accounts, by id.
        var alwaysAllowed: [String: String] = [:]
        var turn: TURN?
        var name: Name?
        /// Signs claims to names. Stays the same, also for another name or link: pages
        /// recognise the Mac by it.
        var nameKey: Data?
        /// Given up, but no relay has heard of it yet.
        var formerNames: [String]?

        init() {}

        /// Files from before have no accounts, but browsers that were let in; those have to
        /// ask now.
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            link = try values.decodeIfPresent(Link.self, forKey: .link)
            alwaysAllowed = try values.decodeIfPresent([String: String].self, forKey: .alwaysAllowed) ?? [:]
            turn = try values.decodeIfPresent(TURN.self, forKey: .turn)
            name = try values.decodeIfPresent(Name.self, forKey: .name)
            nameKey = try values.decodeIfPresent(Data.self, forKey: .nameKey)
            formerNames = try values.decodeIfPresent([String].self, forKey: .formerNames)
        }
    }

    struct Link: Codable, Equatable {
        var relays: UInt16
        var secret: Data
        var privateKey: Data
    }

    /// For `screc.app/live/<name>`.
    struct Name: Codable, Equatable {
        var name: String
        /// Unix time.
        var since: Int
    }

    struct TURN: Codable, Equatable {
        var host: String
        var port: UInt16
        var user: String
        var password: String
        /// Whether viewers get the credentials, too.
        var isShared = false
    }

    private let file: URL
    private(set) var contents: Contents

    static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "screc/live.json")
    }

    /// A file that cannot be read is set aside, not overwritten: it may hold a link
    /// that has been given to people.
    init(file: URL = Self.defaultFile) {
        self.file = file
        contents = Contents()
        guard let data = try? Data(contentsOf: file) else { return }
        do {
            contents = try JSONDecoder().decode(Contents.self, from: data)
        } catch {
            Log.live.error("live.json is damaged, starting afresh")
            let aside = file.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
        }
    }

    mutating func update(_ change: (inout Contents) -> Void) {
        let old = contents
        change(&contents)
        guard contents != old else { return }
        do {
            try save()
        } catch {
            Log.live.error("live.json not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Never readable by others, not even for a moment, and never half written.
    private func save() throws {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(contents)
        let new = folder.appending(path: ".live-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: new.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]),
              rename(new.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: new)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: Permanent link

    /// Made on first use.
    mutating func permanentLink() -> LiveHostKeys {
        if let link = contents.link, link.secret.count == LiveLink.secretLength,
           let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: link.privateKey) {
            return LiveHostKeys(kind: .permanent, relays: RelaySet(bits: link.relays),
                                secret: link.secret, privateKey: key)
        }
        return resetLink()
    }

    /// The old link stops working. Accounts that need not ask still need the new one.
    @discardableResult
    mutating func resetLink() -> LiveHostKeys {
        let keys = LiveHostKeys(kind: .permanent)
        update {
            $0.link = Link(relays: keys.link.relays.bits, secret: keys.link.secret,
                           privateKey: keys.privateKey.rawRepresentation)
        }
        return keys
    }
}
