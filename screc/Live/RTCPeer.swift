import CoreMedia
import CScrecRTC
import Foundation

/// One viewer's connection. Confined to the owner's queue, where events arrive too.
final class RTCPeer: @unchecked Sendable {
    enum Event: Sendable {
        case connected
        /// Failed or closed for good.
        case gone
        case gathered
        /// The UDP port on this Mac, before `gathered`.
        case port(UInt16)
        case videoOpen
        case channelOpen
        case keyframeRequest
        case message(String)
        /// Bits per second.
        case estimate(Double)
        /// 0…1.
        case loss(Double)
    }

    struct Servers: Equatable, Sendable {
        struct TURN: Equatable, Sendable {
            var host: String
            var port: UInt16
            var user: String
            var password: String
        }
        /// "Free and unlimited" per Cloudflare's documentation.
        var stunHost: String? = "stun.cloudflare.com"
        var stunPort: UInt16 = 3478
        var turn: TURN?
        /// Tests stay on 127.0.0.1.
        var bindAddress: String?
    }

    static let videoClockRate: UInt32 = 90_000

    private var peer: OpaquePointer?
    /// What the library's threads call. Outlives the peer.
    private final class Handler: Sendable {
        let queue: DispatchQueue
        let handle: @Sendable (Event) -> Void
        init(queue: DispatchQueue, handle: @escaping @Sendable (Event) -> Void) {
            self.queue = queue
            self.handle = handle
        }
    }
    private let handler: Unmanaged<Handler>

    /// `playoutDelay` is the least number of milliseconds from capture to display.
    init?(servers: Servers, videoHistory: Int, playoutDelay: Int, queue: DispatchQueue,
          onEvent: @escaping @Sendable (Event) -> Void) {
        handler = .passRetained(Handler(queue: queue, handle: onEvent))
        // The library copies the strings, so they only have to survive the call.
        let created = Self.withStrings([servers.stunHost, servers.turn?.host, servers.turn?.user,
                                        servers.turn?.password, servers.bindAddress]) { strings in
            var config = srtc_peer_config()
            config.stun_host = strings[0]
            config.stun_port = servers.stunPort
            config.turn_host = strings[1]
            config.turn_port = servers.turn?.port ?? 0
            config.turn_user = strings[2]
            config.turn_password = strings[3]
            config.bind_address = strings[4]
            config.video_history = UInt32(videoHistory)
            config.playout_delay = UInt32(playoutDelay)
            return srtc_peer_create(&config, handler.toOpaque()) { context, event, value, text in
                guard let context, let event = Event(event, value, text) else { return }
                // The library holds a lock during this call: hand over, never wait.
                let handler = Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue()
                handler.queue.async { handler.handle(event) }
            }
        }
        guard let created else {
            handler.release()
            return nil
        }
        peer = created
    }

    deinit { close() }

    /// Events already on their way may still arrive.
    func close() {
        guard let closing = peer else { return }
        peer = nil
        nonisolated(unsafe) let closed = closing
        let handler = handler
        // Waits for the library's threads.
        DispatchQueue.global(qos: .utility).async {
            srtc_peer_destroy(closed)
            handler.release()
        }
    }

    func start() -> Bool { peer.map { srtc_peer_start($0) } ?? false }

    /// With the addresses known so far.
    var offer: String? { peer.flatMap { peer in Self.string { srtc_peer_copy_offer(peer, $0, $1) } } }

    /// How the two ends reach each other, once connected: "host", "srflx", "prflx" or "relay" for
    /// the Mac and for the viewer, and the viewer's address. That must not be logged.
    private var path: [Substring] {
        peer.flatMap { peer in Self.string { srtc_peer_copy_route(peer, $0, $1) } }?.split(separator: " ") ?? []
    }
    var route: String? { path.count < 2 ? nil : path.prefix(2).joined(separator: " ") }
    var viewerAddress: String? { path.count < 3 ? nil : String(path[2]) }

    func accept(answer: String) -> Bool {
        peer.map { srtc_peer_set_answer($0, Self.withoutNames(answer)) } ?? false
    }

    func send(_ picture: LivePicture) -> Bool {
        guard let peer else { return false }
        let timestamp = Self.timestamp(of: picture)
        return picture.data.withUnsafeBytes {
            srtc_peer_send_video(peer, $0.bindMemory(to: UInt8.self).baseAddress!, $0.count,
                                 timestamp, picture.isKeyframe)
        }
    }

    func send(_ packet: OpusEncoder.Packet) {
        guard let peer else { return }
        packet.data.withUnsafeBytes {
            _ = srtc_peer_send_audio(peer, $0.bindMemory(to: UInt8.self).baseAddress!, $0.count,
                                     UInt32(truncatingIfNeeded: packet.position))
        }
    }

    @discardableResult
    func send(_ text: String) -> Bool { peer.map { srtc_peer_send_message($0, text) } ?? false }

    // MARK: Helpers

    static func timestamp(of picture: LivePicture) -> UInt32 {
        let time = CMTimeConvertScale(picture.time, timescale: 1_000_000_000,
                                      method: .roundHalfAwayFromZero)
        return srtc_rtp_time(UInt64(max(time.value, 0)), videoClockRate)
    }

    /// How many packets to keep for retransmission: four seconds' worth, so that
    /// viewers who buffer can still ask for what they miss.
    static func history(bitrate: Int) -> Int { min(max(bitrate * 4 / 8 / 1100, 512), 8192) }

    /// Browsers replace addresses in the local network by names ending in `.local`.
    /// Looking them up would make macOS ask for permission, and is not needed: the
    /// viewer can reach the Mac's own address. No other name belongs there either, and
    /// none is looked up. The library reads these lines its own way, so it gets them
    /// written anew, from what was understood here.
    static func withoutNames(_ description: String) -> String {
        description.split { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }.compactMap { line in
            guard line.lowercased().contains("candidate:") else { return String(line) }
            let prefix = "a=candidate:"
            var fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 8, fields[0].hasPrefix(prefix), fields[0].count > prefix.count,
                  UInt32(fields[1]) != nil, UInt32(fields[3]) != nil,
                  let address = numericAddress(fields[4]), UInt16(fields[5]) != nil,
                  fields[6] == "typ" else { return nil }
            fields[4] = address
            return fields.joined(separator: " ")
        }.map { $0 + "\r\n" }.joined()
    }

    /// Nil for anything the system would have to look up.
    private static func numericAddress(_ text: String) -> String? {
        var v4 = in_addr(), v6 = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let written = if inet_pton(AF_INET, text, &v4) == 1 {
            inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count))
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count))
        } else {
            UnsafePointer<CChar>?.none
        }
        return written.map { String(cString: $0) }
    }

    private static func string(_ copy: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> String? {
        let length = copy(nil, 0)
        guard length > 0 else { return nil }
        // It may have grown in between: more candidates.
        var buffer = [CChar](repeating: 0, count: length + 4096)
        let copied = copy(&buffer, buffer.count)
        guard copied > 0, copied < buffer.count else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func withStrings<Result>(
        _ strings: [String?], _ body: ([UnsafePointer<CChar>?]) -> Result
    ) -> Result {
        let copies = strings.map { $0.flatMap { strdup($0) } }
        defer { copies.forEach { free($0) } }
        return body(copies.map { UnsafePointer($0) })
    }
}

private extension RTCPeer.Event {
    /// Nil for what does not matter to the owner.
    init?(_ event: srtc_event, _ value: Int64, _ text: UnsafePointer<CChar>?) {
        switch event {
        case SRTC_EVENT_STATE:
            switch UInt32(truncatingIfNeeded: value) {
            case SRTC_STATE_CONNECTED.rawValue: self = .connected
            // Disconnected may mend itself; ICE gives up and fails if not.
            case SRTC_STATE_FAILED.rawValue, SRTC_STATE_CLOSED.rawValue: self = .gone
            default: return nil
            }
        case SRTC_EVENT_GATHERED: self = .gathered
        case SRTC_EVENT_PORT:
            guard let port = UInt16(exactly: value) else { return nil }
            self = .port(port)
        case SRTC_EVENT_VIDEO_OPEN: self = .videoOpen
        case SRTC_EVENT_CHANNEL_OPEN: self = .channelOpen
        case SRTC_EVENT_KEYFRAME_REQUEST: self = .keyframeRequest
        case SRTC_EVENT_ESTIMATE: self = .estimate(Double(value))
        case SRTC_EVENT_LOSS: self = .loss(Double(value) / 256)
        case SRTC_EVENT_MESSAGE:
            guard let text else { return nil }
            self = .message(String(cString: text))
        default: return nil
        }
    }
}
