import CScrecRTC
import CoreMedia
import CryptoKit
import Foundation

/// The Mac's side of a stream for tools/live-e2e/run.mjs: records the synthetic
/// screen with the real engine and streams it with the real session. Takes commands
/// on standard input and prints events as lines of JSON.
///
/// Options:
///   --relays <url,…>       instead of the built-in table
///   --frames <n>           the picture stands still after n frames
///   --rhythm <n>:<m>       moves for n frames, then stands still for m, over and over
///   --bitrate <kbit/s>     default 4000
///   --viewers <n>          viewer limit, default 5
///   --clock <seconds>      sets the clock used for events wrong by this much
///   --stun <host:port>     default none: peers are bound to 127.0.0.1
///   --turn <host:port>
///   --noise <share>        how much of the picture's noise band to stream, default 0.1. All of
///                          it needs several Mbit/s even at the worst quality
///   --keys <file>          of the permanent link; made if missing, so that a link outlives this
///   --no-stills            no blurred preview before somebody is let in
///   --router               asks the real router for a port
///   --router-says <host:port>  as if it had opened this one
///   --silent               a recording without sound
///   --beeps                sound only in the first 200 ms of each second
/// "test-<id>-<name>-<anything>" is a valid Discord login here, anything else is not.
/// Commands: pause, resume, allow <code> [always], forget <account>, deny <code>, kick <code>, stop-sharing,
///   link, limit <kbit/s> <loss %>, times, metrics, end, quit
@MainActor
enum HostCommand {
    static func run(folder: URL, options: [String]) async throws -> Never {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "live harness")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func option(_ name: String) -> String? {
            options.firstIndex(of: "--\(name)").flatMap { options.dropFirst($0 + 1).first }
        }
        func address(_ name: String) -> (host: String, port: UInt16)? {
            let parts = option(name)?.split(separator: ":") ?? []
            guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
            return (String(parts[0]), port)
        }

        // In memory only; nothing is saved to any preferences.
        UserDefaults.standard.register(defaults: [DefaultsKey.micEnabled: true])
        var config = RecordingConfig()
        config.maxWidth = 1280
        config.videoBitrateKbps = option("bitrate").flatMap(Int.init) ?? 4000
        let footage = try FootageSession(storage: folder, manifest: .init(
            started: Date(), micGain: 1, audioBitrateKbps: 96, audioChannels: 2))
        let engine = ScreenRecorderEngine(target: .synthetic(CGSize(width: 640, height: 360)),
                                          config: config, session: footage)
        engine.syntheticFrameLimit = option("frames").flatMap(Int.init)
        if let parts = option("rhythm")?.split(separator: ":").compactMap({ Int($0) }), parts.count == 2 {
            engine.syntheticRhythm = (parts[0], parts[1])
        }
        let source = ObservedSource(engine, beeps: options.contains("--beeps"),
                                    isSilent: options.contains("--silent"),
                                    noise: option("noise").flatMap(Double.init) ?? 0.1)

        var servers = RTCPeer.Servers(stunHost: address("stun")?.host,
                                      stunPort: address("stun")?.port ?? 0,
                                      bindAddress: "127.0.0.1")
        servers.turn = address("turn").map { .init(host: $0.host, port: $0.port, user: "u", password: "p") }
        let offset = option("clock").flatMap(Double.init) ?? 0
        let permanent = try permanentKeys(in: option("keys").map { URL(filePath: $0) })
        let session = LiveSession(
            source: source,
            configuration: .init(
                permanentLink: permanent, viewerLimit: option("viewers").flatMap(Int.init) ?? 5,
                verify: { login, _, _ in
                    try? await Task.sleep(for: .milliseconds(300))
                    let parts = login.code.split(separator: "-", maxSplits: 3).map(String.init)
                    guard parts.count >= 3, parts[0] == "test" else { return nil }
                    return LiveAccount(id: parts[1], name: parts[2])
                },
                showsStills: { [showsStills = !options.contains("--no-stills")] in showsStills },
                format: .init(fps: config.maxFPS, bitrate: config.encodedVideoBitrate,
                              gains: options.contains("--silent") ? [:] : [.systemAudio: 1, .microphone: 0.5],
                              audioChannels: config.audioChannels),
                servers: servers, opensRouter: options.contains("--router"),
                routerSays: address("router-says").map { .open(.init(host: $0.host, port: $0.port)) },
                relays: option("relays")?.split(separator: ",").map(String.init),
                now: { Date().addingTimeInterval(offset) }),
            onRenamed: { emit(["event": "renamed", "name": $0.name]) },
            onStatus: { status in
                latest.set(status)
                emit(["event": "status", "relays": status.relays, "encoding": status.isEncoding,
                      "bitrate": status.bitrate, "waiting": status.waiting.map { $0.code },
                      "door": status.knocking,
                      "accounts": status.waiting.map { $0.account?.id ?? "" },
                      "waiting_names": status.waiting.map(\.name),
                      "names": status.viewers.map(\.name), "viewers": status.viewers.map(\.code),
                      "tiers": status.viewers.map(\.tier.rawValue)])
            })
        try await engine.start()
        emit(["event": "started", "permanent": permanent.link.url])

        let nameKey = NostrKey()
        for await line in commands() {
            let words = line.split(separator: " ").map(String.init)
            let waiting = latest.value.waiting.first { $0.code == words.dropFirst().first }
            switch words.first {
            case "pause": engine.pause()
            case "resume": engine.resume()
            // The broadcast only; the recording goes on.
            case "hold": session.setPaused(true)
            case "release": session.setPaused(false)
            case "allow": waiting.map { session.allow($0.visitor, always: words.last == "always") }
            case "forget": session.forget(account: words.last ?? "")
            case "deny": waiting.map { session.deny($0.visitor) }
            case "kick":
                latest.value.viewers.first { $0.code == words.last }.map { session.kick($0.visitor) }
            case "stop-sharing": session.stopSharing()
            case "link": emit(["event": "link", "recording": session.recordingLink() ?? NSNull()])
            case "limit":
                let done = srtc_set_test_link(Double(words[1]) ?? 0, Double(words[2]) ?? 0)
                emit(["event": "limit", "done": done])
            case "times": emit(["event": "times"].merging(source.times) { $1 })
            case "metrics":
                emit(["event": "metrics", "taps": source.taps].merging(Metrics.current) { $1 })
            // name <name> [off]: claims it for the permanent link, or gives it up.
            case "name":
                let relays = LiveNameRelays(urls: option("relays")?.split(separator: ",").map(String.init) ?? [])
                let secrets = LiveName.Secrets(words[1])
                let before = await relays.look(for: secrets, mine: nameKey.publicKey)
                let claim = try LiveNameClaim(secrets, link: words.last == "off" ? nil : permanent.link, since: 1_000,
                                              at: Int(Date().timeIntervalSince1970), key: nameKey)
                emit(["event": "name", "before": "\(before)", "taken_by": await relays.publish(claim),
                      "after": "\(await relays.look(for: secrets, mine: nameKey.publicKey))"])
            case "end": session.end()
            case "quit":
                session.end()
                _ = try? await engine.stop()
                footage.remove()
                exit(0)
            default: emit(["event": "unknown", "command": line])
            }
        }
        // Standard input closed: whoever started this is gone.
        _ = try? await engine.stop()
        footage.remove()
        exit(0)
    }

    private static func permanentKeys(in file: URL?) throws -> LiveHostKeys {
        guard let file else { return LiveHostKeys(kind: .permanent) }
        var bytes = (try? Data(contentsOf: file)) ?? Data()
        if bytes.isEmpty {
            bytes = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
                + P256.KeyAgreement.PrivateKey().rawRepresentation
            try bytes.write(to: file)
        }
        return LiveHostKeys(kind: .permanent, relays: RelayTable.current, secret: bytes.prefix(16),
                            privateKey: try .init(rawRepresentation: bytes.dropFirst(16)))
    }

    private static func commands() -> AsyncStream<String> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                while let line = readLine() { continuation.yield(line) }
                continuation.finish()
            }
        }
    }

    private nonisolated static let latest = Latest()

    private nonisolated static func emit(_ event: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: event) else { return }
        FileHandle.standardOutput.write(json + Data("\n".utf8))
    }

    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var status = LiveStatus()
        var value: LiveStatus { lock.withLock { status } }
        func set(_ status: LiveStatus) { lock.withLock { self.status = status } }
    }
}

/// The engine, with notes on when each frame and beep was captured. The page notes
/// when it shows and plays them, which gives the true offset between the two.
private final class ObservedSource: LiveSource, @unchecked Sendable {
    private let engine: ScreenRecorderEngine
    private let beeps: Bool
    private let isSilent: Bool
    private let noise: Double
    private let lock = NSLock()
    private var proxies: [ObjectIdentifier: Proxy] = [:]
    private var frames: [(Int, Double)] = []
    private var beepTimes: [Double] = []

    init(_ engine: ScreenRecorderEngine, beeps: Bool, isSilent: Bool, noise: Double) {
        self.engine = engine
        self.beeps = beeps
        self.isSilent = isSilent
        self.noise = noise
    }

    var taps: Int { lock.withLock { proxies.count } }
    var times: [String: Any] {
        lock.withLock { ["frames": frames.suffix(4500).map { [Double($0.0), $0.1] }, "beeps": beepTimes,
                           // What the page's clock says when the host clock says zero.
                           "origin": Date().timeIntervalSince1970 - hostSeconds()] }
    }

    func attach(_ tap: any CaptureTap) {
        let proxy = Proxy(tap, self)
        lock.withLock { proxies[ObjectIdentifier(tap)] = proxy }
        engine.attach(proxy)
    }

    func detach(_ tap: any CaptureTap) {
        if let proxy = lock.withLock({ proxies.removeValue(forKey: ObjectIdentifier(tap)) }) {
            engine.detach(proxy)
        }
    }

    private final class Proxy: CaptureTap, @unchecked Sendable {
        private let tap: any CaptureTap
        private unowned let source: ObservedSource
        private var wasOn: [FootageTrack: Bool] = [:]

        init(_ tap: any CaptureTap, _ source: ObservedSource) {
            self.tap = tap
            self.source = source
        }

        func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
            // Looks at a frame now and then, which says nothing about the stream.
            guard !(tap is LiveStills) else { return tap.frame(pixels, capturedAt: time) }
            // The recording gets to see this, too, but it is thrown away here.
            pixels.keepNoise(source.noise)
            source.lock.withLock { source.frames.append((SyntheticSource.number(in: pixels), time.seconds)) }
            tap.frame(pixels, capturedAt: time)
        }

        func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {
            guard !source.isSilent else { return }
            guard source.beeps else { return tap.audio(sample, track: track, capturedAt: time) }
            let isOn = track == .systemAudio && time.seconds.truncatingRemainder(dividingBy: 1) < 0.2
            if isOn, wasOn[track] == false { source.lock.withLock { source.beepTimes.append(time.seconds) } }
            wasOn[track] = isOn
            // A quiet microphone still delivers buffers.
            let silence = SyntheticSource.makeTone(frequency: 0, position: 0, count: sample.numSamples, at: time)
            if let sample = isOn ? sample : silence { tap.audio(sample, track: track, capturedAt: time) }
        }

        func paused() { tap.paused() }
        func resumed() { tap.resumed() }
        func ended() { tap.ended() }
    }
}

private enum Metrics {
    static var current: [String: Any] {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        task_threads(mach_task_self_, &threads, &count)
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads![index]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))

        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        return ["threads": Int(count), "footprint": Int(info.phys_footprint),
                "blocks": Int(heap.blocks_in_use), "heap": Int(heap.size_in_use)]
    }
}
