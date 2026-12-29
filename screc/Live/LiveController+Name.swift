import Foundation

/// The broadcaster's own name for the permanent link. Nothing is asked or told while
/// streaming is switched off.
extension LiveController {
    enum NameResult: Equatable { case done, taken, unreachable }

    /// `screc.app/live/<name>`. Nil without a name, or while switched off.
    var nameLink: String? {
        guard isEnabled, let broadcastName else { return nil }
        return LiveLink.page + broadcastName
    }

    private var nameRelays: LiveNameRelays {
        #if DEBUG
        if let relays = UserDefaults.standard.string(forKey: "liveRelays") {
            return LiveNameRelays(urls: relays.split(separator: ",").map(String.init))
        }
        #endif
        return LiveNameRelays(urls: RelayTable.current.urls)
    }

    /// Whether somebody else has it. `name` has to be a valid one.
    func look(forName name: String) async -> LiveNameRelays.Answer {
        guard isEnabled else { return .unknown }
        let mine = store.contents.nameKey.flatMap { NostrKey(secret: Array($0))?.publicKey }
        let relays = nameRelays
        return await Task.detached { await relays.look(for: .init(name), mine: mine) }.value
    }

    /// Checks once more, takes the name and gives up the one before.
    func setName(_ name: String) async -> NameResult {
        guard name != store.contents.name?.name else { return .done }
        switch await look(forName: name) {
        case .taken: return .taken
        case .unknown: return .unreachable
        case .available, .mine: break
        }
        guard isEnabled else { return .unreachable }
        store.update {
            Self.giveUp(&$0)
            $0.formerNames?.removeAll { $0 == name }
            $0.name = .init(name: name, since: Int(Date().timeIntervalSince1970))
        }
        broadcastName = name
        publishName()
        return .done
    }

    func removeName() {
        store.update { Self.giveUp(&$0) }
        broadcastName = nil
        publishName()
    }

    private static func giveUp(_ contents: inout LiveStore.Contents) {
        guard let old = contents.name else { return }
        contents.formerNames = (contents.formerNames ?? []) + [old.name]
        contents.name = nil
    }

    /// Tells the relays where the name leads, and which ones were given up. Called whenever
    /// that changes, and at the start of every recording.
    func publishName() {
        guard isEnabled else { return }
        let contents = store.contents
        let former = contents.formerNames ?? []
        guard contents.name != nil || !former.isEmpty else { return }
        let key: NostrKey
        if let secret = contents.nameKey, let known = NostrKey(secret: Array(secret)) {
            key = known
        } else {
            let secret = LiveToken.random().bytes + LiveToken.random().bytes
            guard let new = NostrKey(secret: Array(secret)) else { return }
            key = new
            store.update { $0.nameKey = secret }
        }
        let link = store.permanentLink().link
        let relays = nameRelays
        let before = nameTask
        nameTask = Task { [weak self] in
            await before?.value
            for name in former {
                // Taken again meanwhile.
                guard self?.store.contents.formerNames?.contains(name) == true else { continue }
                if await Self.tell(relays, name, nil, since: 0, key) {
                    self?.store.update { $0.formerNames?.removeAll { $0 == name } }
                }
            }
            // Only if it is still the latest: another call is on its way otherwise.
            guard let self, isEnabled, let name = contents.name, name == store.contents.name,
                  store.permanentLink().link.fragment == link.fragment else { return }
            _ = await Self.tell(relays, name.name, link, since: name.since, key)
        }
    }

    private static func tell(_ relays: LiveNameRelays, _ name: String, _ link: LiveLink?,
                             since: Int, _ key: NostrKey) async -> Bool {
        await Task.detached {
            guard let claim = try? LiveNameClaim(.init(name), link: link, since: since,
                                                 at: Int(Date().timeIntervalSince1970), key: key)
            else { return false }
            return await relays.publish(claim) > 0
        }.value
    }
}

private extension LiveToken {
    var bytes: Data { Base64URL.decode(text) ?? Data() }
}
