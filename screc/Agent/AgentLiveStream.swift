import CoreMedia
import Foundation
import Synchronization

/// `/live/<ticket>`: the running recording as MJPEG, for ffmpeg in an agent's
/// shell. Everything it needs exists only while a connection is open.
final class AgentLiveStreams: Sendable {
    static let prefix = "/live/"
    /// Per tool.
    static let maxStreams = 2
    private static let boundary = "screc"

    let tickets: AgentTickets
    let port: UInt16
    /// Shows the tool in the menu bar, or says why there is no stream. Nothing
    /// is sent before it has returned.
    typealias Begin = @Sendable (AgentTickets.Ticket, AgentTickets.Live) async
        -> Result<ScreenRecorderEngine, AgentHTTPResponse.Refusal>
    /// Called once for every `Begin` that succeeded.
    typealias End = @Sendable (AgentTickets.Ticket, AgentTickets.Live) -> Void

    private struct WeakSession: Sendable {
        weak var session: AgentLiveSession?
        var tool: AgentTool
    }
    private let sessions = Mutex<[WeakSession]>([])

    init(tickets: AgentTickets, port: UInt16) {
        self.tickets = tickets
        self.port = port
    }

    func offer(_ live: AgentTickets.Live, to caller: AgentCaller) -> (url: String, expires: Date) {
        let ticket = tickets.issue(.live(live), to: caller)
        return ("http://127.0.0.1:\(port)\(Self.prefix)\(ticket.id)", ticket.expires)
    }

    /// Writes a picture whenever something visible has changed.
    static func example(_ url: String) -> String {
        "mkdir -p frames && ffmpeg -v error -f mpjpeg -use_wallclock_as_timestamps 1 -i '\(url)' "
            + "-vf 'fps=2,mpdecimate=hi=768:lo=320:frac=0.0001' -fps_mode vfr frames/%05d.jpg"
    }

    func handle(_ request: AgentHTTPRequest, begin: Begin,
                end: @escaping End) async -> AgentHTTPResponse {
        guard request.method == "GET" else {
            return .text(405, "Method not allowed", headers: ["Allow": "GET"])
        }
        let id = String(request.path.dropFirst(Self.prefix.count))
        guard let ticket = tickets.ticket(id), case .live(let live) = ticket.target
        else { return .text(404, "Not found. open_live_stream gives a new address.") }
        // `begin` looks whether it is still good.
        request.claim(ticket.tool)
        let engine: ScreenRecorderEngine
        switch await begin(ticket, live) {
        case .success(let started): engine = started
        case .failure(let refusal): return .text(refusal.status, refusal.reason)
        }
        // From here on the session sees to it that `end` is called, however
        // the connection ends, even if nobody ever asks it for a picture.
        let session = AgentLiveSession(
            engine: engine, live: live, boundary: Self.boundary,
            isRevoked: { [tickets] in tickets.isRevoked(ticket) }, onClose: { end(ticket, live) })
        sessions.withLock { sessions in
            sessions.removeAll { $0.session == nil }
            sessions.append(.init(session: session, tool: ticket.tool))
        }
        return AgentHTTPResponse(
            status: 200,
            headers: ["Content-Type": "multipart/x-mixed-replace; boundary=\(Self.boundary)",
                      "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"],
            body: .stream(AsyncThrowingStream { await session.next() }),
            // Without it ffmpeg reports an error when the recording ends.
            isChunked: true,
            onConnect: { [weak session] in session?.connected(hangUp: $0) })
    }

    /// At once, also if the reader has stopped reading.
    func hangUp(on tool: AgentTool? = nil) {
        let open = sessions.withLock { $0.filter { tool == nil || $0.tool == tool } }
        open.forEach { $0.session?.hangUp() }
    }
}

/// One connection. It asks for the next picture when it has sent the previous
/// one, so a slow reader loses pictures instead of falling behind.
final class AgentLiveSession: Sendable {
    /// How long a still or paused picture stays before it is sent again.
    private static let repeatInterval = Duration.seconds(1)
    /// For a reader to take what is left when the recording is over.
    private static let farewell = 5.0

    /// Notices the end of the recording. Keeps no pictures: the engine has the
    /// current one.
    private final class Tap: CaptureTap {
        private let onEnd: @Sendable () -> Void
        private let state = Mutex(false)
        var hasEnded: Bool { state.withLock { $0 } }

        init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }
        func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {}
        func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {}
        func paused() {}
        func resumed() {}
        func ended() {
            state.withLock { $0 = true }
            onEnd()
        }
    }

    private struct State {
        var number: Int?
        var part: Data?
        var sent = ContinuousClock.now
        var next = ContinuousClock.now
    }

    private struct Line {
        var hangUp: (@Sendable () -> Void)?
        var isClosed = false
    }

    #if DEBUG
    static let open = Mutex(0)
    #endif

    private let engine: ScreenRecorderEngine
    private let live: AgentTickets.Live
    private let boundary: String
    private let isRevoked: @Sendable () -> Bool
    private let onClose: @Sendable () -> Void
    private let tap: Tap
    private let state = Mutex(State())
    private let line: LineBox

    private final class LineBox: Sendable { let line = Mutex(Line()) }

    init(engine: ScreenRecorderEngine, live: AgentTickets.Live, boundary: String,
         isRevoked: @escaping @Sendable () -> Bool, onClose: @escaping @Sendable () -> Void) {
        self.engine = engine
        self.live = live
        self.boundary = boundary
        self.isRevoked = isRevoked
        self.onClose = onClose
        let line = LineBox()
        self.line = line
        tap = Tap {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.farewell) {
                line.line.withLock { $0.hangUp }?()
            }
        }
        #if DEBUG
        Self.open.withLock { $0 += 1 }
        #endif
        engine.attach(tap)
    }

    deinit { close() }

    func connected(hangUp: @escaping @Sendable () -> Void) {
        let isClosed = line.line.withLock { line in
            line.hangUp = hangUp
            return line.isClosed
        }
        if isClosed { hangUp() }
    }

    func hangUp() {
        close()
        line.line.withLock { $0.hangUp }?()
    }

    private func close() {
        let isFirst = line.line.withLock { line in
            defer { line.isClosed = true }
            return !line.isClosed
        }
        guard isFirst else { return }
        engine.detach(tap)
        state.withLock { $0.part = nil }
        #if DEBUG
        Self.open.withLock { $0 -= 1 }
        #endif
        onClose()
    }

    /// Nil at the end. There is no closing boundary: ffmpeg would take it for
    /// an error.
    func next() async -> Data? {
        while true {
            try? await Task.sleep(until: state.withLock { $0.next }, clock: .continuous)
            guard !Task.isCancelled, !line.line.withLock({ $0.isClosed }), !isRevoked() else { break }
            let now = ContinuousClock.now
            state.withLock { state in
                // Not to be caught up on after a slow reader.
                state.next = max(state.next + .seconds(1) / live.fps, now)
            }
            let known = state.withLock { $0.number }
            if let (shot, number) = await AgentCamera.shared.shoot(
                maxEdge: live.maxEdge, from: { [engine] in engine.currentFrame() },
                isKnown: { $0 == known }), case .picture(let image) = shot {
                guard let picture = AgentPicture.make(image, quality: 0.7) else { break }
                let part = Data(("--\(boundary)\r\nContent-Type: image/jpeg\r\n"
                    + "Content-Length: \(picture.jpeg.count)\r\n\r\n").utf8)
                    + picture.jpeg + Data("\r\n".utf8)
                state.withLock { state in
                    state.number = number
                    state.part = part
                    state.sent = now
                }
                return part
            }
            if tap.hasEnded { break }
            // Still or paused. Without this ffmpeg would wait forever.
            let again = state.withLock { state -> Data? in
                guard let part = state.part, now - state.sent >= Self.repeatInterval else { return nil }
                state.sent = now
                return part
            }
            if let again { return again }
        }
        close()
        return nil
    }
}
