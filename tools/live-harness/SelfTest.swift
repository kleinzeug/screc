import CScrecRTC
import CScrecRTCLoopback
import Foundation

/// Proves that the vendored stack works as built: signatures, ICE, DTLS, SRTP and
/// SCTP, between two peers in this process. Uses no STUN and binds to 127.0.0.1,
/// so nothing leaves the Mac and macOS asks for nothing.
enum SelfTest {
    static func run() -> Bool {
        let checks: [(String, () -> Bool)] = [
            ("schnorr signature round trip", schnorr),
            ("peers connect and exchange media", { connect(rounds: 1) }),
            ("20 connections come and go", { connect(rounds: 20) }),
            ("a full retransmission store goes away quietly", { connect(rounds: 1, frames: 4000) }),
        ]
        var passed = true
        for (name, check) in checks {
            let result = check()
            print(result ? "ok   \(name)" : "FAIL \(name)")
            passed = passed && result
        }
        return passed
    }

    private static func schnorr() -> Bool {
        func random() -> [UInt8] { (0..<32).map { _ in .random(in: 0...255) } }
        let secret = random()
        var message = random()
        var key = [UInt8](repeating: 0, count: 32)
        var signature = [UInt8](repeating: 0, count: 64)
        guard srtc_schnorr_public_key(secret, &key),
              srtc_schnorr_sign(secret, message, random(), &signature),
              srtc_schnorr_verify(key, message, message.count, signature) else { return false }
        message[0] ^= 1
        return !srtc_schnorr_verify(key, message, message.count, signature)
    }

    private static func connect(rounds: Int, frames: Int = 1) -> Bool {
        (0..<rounds).allSatisfy { _ in connectOnce(frames: frames) }
    }

    private static func connectOnce(frames: Int) -> Bool {
        let events = EventLog()
        guard let peer = makePeer(events) else { return fail("no peer") }
        defer { srtc_peer_destroy(peer) }
        guard srtc_peer_start(peer), wait({ events.has(SRTC_EVENT_GATHERED) }) else {
            return fail("no candidates")
        }
        let offer = string { srtc_peer_copy_offer(peer, $0, $1) }
        guard let viewer = srtc_loopback_create(offer) else { return fail("offer refused") }
        defer { srtc_loopback_destroy(viewer) }
        guard wait({ srtc_loopback_copy_answer(viewer, nil, 0) > 0 }) else {
            return fail("no answer")
        }
        let answer = string { srtc_loopback_copy_answer(viewer, $0, $1) }

        guard !srtc_peer_set_answer(peer, "v=nonsense"),
              !srtc_peer_set_answer(peer, String(repeating: "a", count: 17_000)) else {
            return fail("took a broken answer")
        }
        guard srtc_peer_set_answer(peer, answer) else { return fail("answer refused") }
        guard !srtc_peer_set_answer(peer, answer) else { return fail("took a second answer") }
        guard wait({ events.has(SRTC_EVENT_VIDEO_OPEN) && events.has(SRTC_EVENT_CHANNEL_OPEN) })
        else { return fail("not connected") }

        // One NAL unit larger than a packet, so that fragmentation runs too.
        let unit: [UInt8] = [0x65] + [UInt8](repeating: 0xAB, count: 3000)
        let frame = withUnsafeBytes(of: UInt32(unit.count).bigEndian, Array.init) + unit
        guard srtc_peer_send_video(peer, frame, frame.count, 90_000, true),
              (1..<frames).allSatisfy({
                  srtc_peer_send_video(peer, frame, frame.count, UInt32(90_000 + $0 * 3000), true)
              }),
              srtc_peer_send_audio(peer, [0xF8, 0xFF, 0xFE], 3, 48_000),
              srtc_peer_send_message(peer, "hello") else { return fail("could not send") }
        guard wait({
            let counts = srtc_loopback_get_counts(viewer)
            return counts.connected && counts.video_packets >= 3 && counts.audio_packets >= 1
                && counts.messages == 1
        }) else { return fail("media did not arrive: \(srtc_loopback_get_counts(viewer))") }

        guard srtc_loopback_request_keyframe(viewer),
              srtc_loopback_send_message(viewer, "hi"),
              wait({ events.has(SRTC_EVENT_KEYFRAME_REQUEST) && events.messages == ["hi"] })
        else { return fail("nothing came back") }
        return true
    }

    private static func makePeer(_ events: EventLog) -> OpaquePointer? {
        "127.0.0.1".withCString { address in
            var config = srtc_peer_config()
            config.bind_address = address
            config.video_history = 8192
            return srtc_peer_create(&config, Unmanaged.passUnretained(events).toOpaque()) {
                context, event, _, text in
                guard let context else { return }
                Unmanaged<EventLog>.fromOpaque(context).takeUnretainedValue()
                    .add(event, text.map { String(cString: $0) })
            }
        }
    }

    private static func string(_ copy: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> String {
        var buffer = [CChar](repeating: 0, count: copy(nil, 0) + 1024)
        _ = copy(&buffer, buffer.count)
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func wait(seconds: Double = 5, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            usleep(2000)
        }
        return condition()
    }

    private static func fail(_ why: String) -> Bool {
        print("     \(why)")
        return false
    }
}

/// What a peer reported, from any thread.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: Set<UInt32> = []
    private var texts: [String] = []

    func add(_ event: srtc_event, _ text: String?) {
        lock.withLock {
            events.insert(event.rawValue)
            if let text { texts.append(text) }
        }
    }
    func has(_ event: srtc_event) -> Bool { lock.withLock { events.contains(event.rawValue) } }
    var messages: [String] { lock.withLock { texts } }
}
