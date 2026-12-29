import Foundation

/// The Nostr relays that carry connection messages.
///
/// The same table is in `docs/live/relays.js`, and a test compares the two. A
/// relay's number is its position: append only, never reorder, and never give a
/// dead number to another relay, because links in the wild refer to them. A relay
/// that should no longer be used stays in the table with `isCurrent: false`.
/// New relays go onto the page before an app that uses them ships.
enum RelayTable {
    struct Relay: Equatable, Sendable {
        let url: String
        /// Used by default. Others are only used when a link names them.
        let isCurrent: Bool
    }

    static let relays = [
        Relay(url: "wss://relay.primal.net", isCurrent: true),
        Relay(url: "wss://relay.snort.social", isCurrent: true),
        Relay(url: "wss://nos.lol", isCurrent: true),
        Relay(url: "wss://relay.nostr.net", isCurrent: true),
        Relay(url: "wss://relay.ditto.pub", isCurrent: true),
        Relay(url: "wss://offchain.pub", isCurrent: true),
    ]

    static let current = RelaySet(numbers: relays.indices.filter { relays[$0].isCurrent })
}

/// Relay numbers as they appear in a link: relay `n` is the bit of value `1 << n`.
struct RelaySet: Equatable, Hashable, Sendable {
    var bits: UInt16

    init(bits: UInt16) { self.bits = bits }
    init(numbers: some Sequence<Int>) { bits = numbers.reduce(0) { $0 | 1 << $1 } }

    /// Numbers this version does not know are ignored.
    var urls: [String] {
        RelayTable.relays.indices.filter { bits & 1 << $0 != 0 }.map { RelayTable.relays[$0].url }
    }

    func union(_ other: RelaySet) -> RelaySet { RelaySet(bits: bits | other.bits) }
}
