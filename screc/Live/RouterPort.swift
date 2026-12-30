import dnssd
import Foundation

/// Asks the router to let anybody in on one UDP port of this Mac, for as long as this object
/// lives (NAT-PMP, PCP or UPnP; the system speaks them). Without that, a router may only let in
/// addresses the Mac has sent something to, and viewers on some networks, cellular ones above
/// all, come from another one than they know of. Who gets in is still up to ICE and DTLS.
///
/// Confined to the owner's queue, where the answer arrives too.
final class RouterPort {
    struct Address: Equatable, Sendable {
        let host: String
        let port: UInt16
    }

    enum Answer: Equatable, Sendable {
        case open(Address)
        /// The router cannot, may not, or has no public address itself.
        case refused(Int32)
    }

    private final class Handler {
        let handle: (Answer) -> Void
        init(_ handle: @escaping (Answer) -> Void) { self.handle = handle }
    }

    private var service: DNSServiceRef?
    private let handler: Unmanaged<Handler>
    private let queue: DispatchQueue

    /// `onAnswer` may be called again when the router changes its mind.
    init?(port: UInt16, queue: DispatchQueue, onAnswer: @escaping (Answer) -> Void) {
        self.queue = queue
        handler = .passRetained(Handler(onAnswer))
        let error = DNSServiceNATPortMappingCreate(
            &service, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_UDP), port.bigEndian, 0, 0,
            { _, _, _, error, address, _, _, port, _, context in
                guard let context else { return }
                let handler = Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue()
                handler.handle(RouterPort.answer(error: error, address: address, port: port))
            }, handler.toOpaque())
        guard error == kDNSServiceErr_NoError, let service else {
            handler.release()
            return nil
        }
        DNSServiceSetDispatchQueue(service, queue)
    }

    /// Closes the port again.
    deinit {
        guard let service else { return }
        nonisolated(unsafe) let closing = service
        let handler = handler
        // Has to happen where the answers arrive; the last reference may go elsewhere.
        queue.async {
            DNSServiceRefDeallocate(closing)
            handler.release()
        }
    }

    /// Address and port are in network byte order.
    static func answer(error: Int32, address: UInt32, port: UInt16) -> Answer {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard error == 0, port != 0, isPublic(bytes) else { return .refused(error) }
        return .open(.init(host: bytes.map(String.init).joined(separator: "."), port: UInt16(bigEndian: port)))
    }

    /// Behind a second router, or a provider that shares addresses, an open port is no use.
    static func isPublic(_ address: [UInt8]) -> Bool {
        switch (address[0], address[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (172, 16...31), (100, 64...127), (224..., _): false
        default: true
        }
    }
}

/// What the lines about addresses in an offer or answer say.
enum LiveCandidates {
    /// Adds an address the connection itself does not know about.
    static func adding(_ address: RouterPort.Address, to sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        guard let last = lines.lastIndex(where: { $0.hasPrefix("a=candidate:") }),
              !lines.contains(where: { $0.contains(" \(address.host) \(address.port) typ ") }) else { return sdp }
        // Behind the Mac's own addresses, ahead of a TURN server.
        let priority = 100 << 24 | 65_534 << 8 | 255
        lines.insert("a=candidate:router 1 UDP \(priority) \(address.host) \(address.port) typ srflx raddr 0.0.0.0 rport 0", at: last + 1)
        return lines.joined(separator: "\r\n")
    }

    /// For the log: which kinds there are, never which addresses. "host 4, host 6, srflx 4";
    /// "hidden" are the names that browsers use for addresses in the local network.
    static func kinds(in sdp: String) -> String {
        var kinds: [String] = []
        for line in sdp.split(whereSeparator: \.isNewline) where line.hasPrefix("a=candidate:") {
            let fields = line.split(separator: " ")
            guard fields.count >= 8 else { continue }
            let family = fields[4].hasSuffix(".local") ? "hidden" : fields[4].contains(":") ? "6" : "4"
            let kind = ["host", "srflx", "prflx", "relay"].first { $0 == fields[7] } ?? "other"
            if !kinds.contains("\(kind) \(family)") { kinds.append("\(kind) \(family)") }
        }
        return kinds.isEmpty ? "none" : kinds.joined(separator: ", ")
    }
}
