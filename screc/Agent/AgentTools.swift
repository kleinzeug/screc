import Foundation
import Synchronization

struct AgentToolResult: Sendable {
    var json: AgentJSON
    var jpeg: Data?
}

/// What the tools do. Runs off the main actor except where the app itself is
/// asked, so that an alert waiting for the user holds up as little as possible.
final class AgentTools: Sendable {
    private let state: AppState
    private let store: RecordingStore
    private let pairings: AgentPairings
    private let control: AgentControl
    let cards: AgentCardCenter
    let watching: AgentWatching
    let log = AgentEventLog()
    let tickets: AgentTickets
    let downloads: AgentDownloads
    private let streams: AgentLiveStreams
    private let frameNumbers = Mutex(AgentFrameNumbers())
    /// The status as last seen, for when the main actor is busy.
    private let lastStatus: Mutex<AgentJSON>
    @MainActor private var isClosed = false

    @MainActor
    init(state: AppState, store: RecordingStore, pairings: AgentPairings, port: UInt16,
         lastCall: @escaping (AgentTool) -> Date?) {
        self.state = state
        self.store = store
        self.pairings = pairings
        tickets = AgentTickets(isCurrent: pairings.isCurrent)
        downloads = AgentDownloads(tickets: tickets, port: port)
        streams = AgentLiveStreams(tickets: tickets, port: port)
        control = AgentControl(state: state)
        watching = AgentWatching()
        cards = AgentCardCenter(
            exclusion: { [state] in state.ownWindowsExcluded },
            isListening: { [log] in log.isListening($0) }, lastCall: lastCall,
            deliver: { [log] card, button, text in
                let isReply = button != nil || text != nil
                log.append(type: isReply ? "panel.reply" : "panel.dismissed", by: .user,
                           fields: ["card_id": .string(card.id)]
                               .merging(button.map { ["button": .string($0)] } ?? [:]) { $1 }
                               .merging(text.map { ["text": .string($0)] } ?? [:]) { $1 },
                           audience: card.tool)
            })
        state.onExclusionChange = { [weak cards] in cards?.refresh() }
        lastStatus = Mutex(AgentStatus.json(state))
    }

    /// Ends every wait and download and takes the cards away.
    @MainActor
    func close() {
        isClosed = true
        pairings.endAccesses()
        cards.close()
        log.revokeWaits()
        streams.hangUp()
    }

    /// Everything the tool has open. Its access has been taken back before.
    @MainActor
    func disconnect(_ tool: AgentTool) {
        cards.removeAll(of: tool)
        watching.disconnected(tool)
        log.revokeWaits(of: tool)
        streams.hangUp(on: tool)
    }

    func call(_ name: AgentToolInfo.Name, _ arguments: AgentArguments, from caller: AgentCaller,
              progress: @escaping AgentServer.Progress) async throws -> AgentToolResult {
        let result = try await answer(name, arguments, caller, progress)
        try check(caller)
        return result
    }

    private static let disconnected = AgentCallError(
        code: .disconnected, message: "The user has disconnected this tool in screc.")

    private func check(_ caller: AgentCaller) throws {
        guard pairings.isCurrent(caller) else { throw Self.disconnected }
    }

    private func answer(_ name: AgentToolInfo.Name, _ arguments: AgentArguments,
                        _ caller: AgentCaller,
                        _ progress: @escaping AgentServer.Progress) async throws -> AgentToolResult {
        switch name {
        case .getStatus: .init(json: await getStatus())
        case .listTargets: .init(json: try await onMain(caller) { AgentTargets.json() })
        case .listRecordings: .init(json: try await listRecordings(arguments, caller))
        case .waitForEvent: .init(json: try await waitForEvent(arguments, caller, progress))
        case .getFrame: try await getFrame(arguments, caller)
        case .openLiveStream: .init(json: try await openLiveStream(arguments, caller))
        case .startRecording: .init(json: try await start(arguments, caller))
        case .controlRecording: .init(json: try await control(arguments, caller))
        case .changeSettings: .init(json: try await change(arguments, caller))
        case .showCard: .init(json: try await showCard(arguments, caller))
        }
    }

    // MARK: - Commands

    private func start(_ arguments: AgentArguments, _ caller: AgentCaller) async throws -> AgentJSON {
        let request = try AgentStartRequest(arguments)
        return try await onMain(caller) { self.control.start(request, from: caller.tool) }.value.get()
    }

    private func control(_ arguments: AgentArguments, _ caller: AgentCaller) async throws -> AgentJSON {
        let action = arguments.string("action") ?? "", id = arguments.string("recording_id") ?? ""
        let requestID = arguments.string("request_id")
        let answer = try await onMain(caller) {
            self.control.control(action, recordingID: id, requestID: requestID, from: caller.tool)
        }.value.get()
        return .fields(["outcome": answer["outcome"], "status": await status()])
    }

    private func change(_ arguments: AgentArguments,
                        _ caller: AgentCaller) async throws -> AgentJSON {
        try await onMain(caller) { Result { try self.control.change(arguments) } }.get()
    }

    private func showCard(_ arguments: AgentArguments,
                          _ caller: AgentCaller) async throws -> AgentJSON {
        let change = AgentCards.Change(arguments)
        let id = try await onMain(caller) {
            Result { try self.cards.show(change, from: caller.tool) }
        }.get()
        return ["card_id": .string(id)]
    }

    /// Runs on the main actor, or not at all. While an alert there waits for
    /// the user, a command must not stay queued: it would take effect whenever
    /// the user answers, long after the agent has given up on it.
    ///
    /// Disconnect happens on the main actor too. So one that comes first has
    /// been heard of here, and nothing is done for that tool any more.
    private func onMain<T: Sendable>(_ caller: AgentCaller,
                                     _ work: @escaping @MainActor () -> T) async throws -> T {
        let guarded: @MainActor () -> Result<T, AgentCallError> = {
            guard !self.isClosed, self.pairings.isCurrent(caller) else {
                return .failure(Self.disconnected)
            }
            return .success(work())
        }
        guard let result = await Self.onMain(within: .seconds(5), guarded) else {
            throw AgentCallError(code: .busy, message: "screc is waiting for the user to answer "
                + "a question on screen. Nothing was done.", status: lastStatus.withLock { $0 })
        }
        return try result.get()
    }

    /// Nil if the main actor did not get to it in time. The work is then
    /// dropped.
    private static func onMain<T: Sendable>(within limit: Duration,
                                            _ work: @escaping @MainActor () -> T) async -> T? {
        await withCheckedContinuation { (answered: CheckedContinuation<T?, Never>) in
            let isPending = Mutex(true)
            @Sendable func claim() -> Bool {
                isPending.withLock { pending in
                    defer { pending = false }
                    return pending
                }
            }
            let timeout = Task { @Sendable in  // older compilers do not see that it is
                try await Task.sleep(for: limit)
                if claim() { answered.resume(returning: nil) }
            }
            Task { @MainActor in
                guard claim() else { return }
                timeout.cancel()
                answered.resume(returning: work())
            }
        }
    }

    // MARK: - Events

    /// How often a wait says that it is still there. Claude Code gives up on a
    /// call after 60 silent seconds.
    private static let progressInterval = Duration.seconds(20)

    @MainActor
    func record(_ event: RecordingEvent) {
        refreshStatus()
        if case .finished = event.kind { watching.recordingEnded() }
        var file: RecordingEvent.File?
        var fields: [String: AgentJSON] = [:]
        let type: String
        switch event.kind {
        case .started(let mode):
            type = "recording.started"
            fields["mode"] = .string(mode)
        case .startFailed(let reason, let message):
            type = "recording.start_failed"
            fields["reason"] = .string(reason.rawValue)
            fields["error"] = message.map { .string($0) }
        case .paused(let reason):
            type = "recording.paused"
            fields["reason"] = .string(reason.rawValue)
        case .resumed(let reason):
            type = "recording.resumed"
            fields["reason"] = .string(reason.rawValue)
        case .clipSaved(let saved):
            type = "clip.saved"
            file = saved
        case .clipFailed(let error):
            type = "clip.failed"
            if let error { fields["error"] = .string(error) } else { fields["nothing_new"] = true }
        case .finished(let ending, let note):
            type = "recording.finished"
            fields["note"] = note.map { .string($0) }
            switch ending {
            case .saved(let saved):
                file = saved
                fields["outcome"] = "saved"
            case .discarded: fields["outcome"] = "discarded"
            case .nothingNew: fields["outcome"] = "nothing_new"
            case .failed(let error):
                fields["outcome"] = "failed"
                fields["error"] = .string(error)
            }
        }
        log.append(type: type, by: event.by, recordingID: event.recordingID, file: file,
                   fields: fields)
    }

    private func waitForEvent(_ arguments: AgentArguments, _ caller: AgentCaller,
                              _ progress: @escaping AgentServer.Progress) async throws -> AgentJSON {
        let ticker = Task {
            while true {
                try await Task.sleep(for: Self.progressInterval)
                try await progress("Nothing has happened yet.")
            }
        }
        defer { ticker.cancel() }
        let batch: AgentEventLog.Batch
        do {
            batch = try await log.wait(after: arguments.string("cursor"),
                                       types: arguments.strings("types").map(Set.init),
                                       tool: caller.tool,
                                       timeout: .seconds(arguments.int("timeout_s") ?? 1800),
                                       isCurrent: { [pairings] in pairings.isCurrent(caller) })
        } catch AgentEventLog.WaitError.tooMany {
            throw AgentCallError(code: .tooManyWaits, message: "At most \(AgentEventLog.maxWaits) "
                + "waits can be open at once. One is enough: it returns every event.")
        } catch AgentEventLog.WaitError.revoked {
            throw Self.disconnected
        }
        var events: [AgentJSON] = []
        for event in batch.events {
            try check(caller)
            events.append(await json(event, for: caller))
        }
        return ["events": .array(events), "cursor": .string(batch.cursor),
                "truncated": .bool(batch.truncated), "timed_out": .bool(batch.timedOut),
                "status": await status()]
    }

    private func json(_ event: AgentEvent, for caller: AgentCaller) async -> AgentJSON {
        var fields = event.fields
        fields["id"] = .string(event.id)
        fields["type"] = .string(event.type)
        fields["at"] = .string(event.date.formatted(.iso8601))
        fields["by"] = .string(event.by.name)
        fields["recording_id"] = event.recordingID.map { .string($0) }
        if let file = event.file {
            fields["file"] = await json(AgentFiles.Entry(
                fileID: file.fileID, recordingID: file.recordingID, url: file.url,
                created: event.date), for: caller)
        }
        return .object(fields)
    }

    // MARK: - Pictures

    /// A recording that can be looked at.
    struct Source: Sendable {
        var recordingID: String
        var engine: ScreenRecorderEngine
    }

    @MainActor
    private func source() throws -> Source {
        guard state.phase == .recording, let engine = state.engine, let run = state.run else {
            throw AgentCallError(code: .notRecording, message: "Nothing is being recorded.",
                                 status: refreshStatus())
        }
        guard !state.isUserPaused, !state.pinnedWindowGone else {
            throw AgentCallError(code: .paused, message: "The recording is paused, so there is "
                + "no current picture.", status: refreshStatus())
        }
        return Source(recordingID: run.id, engine: engine)
    }

    /// The menu bar shows who is looking before the picture leaves screc. If it
    /// cannot, there is no picture.
    private func getFrame(_ arguments: AgentArguments,
                          _ caller: AgentCaller) async throws -> AgentToolResult {
        let source = try await onMain(caller) {
            Result {
                let source = try self.source()
                self.watching.look(caller.tool)
                return source
            }
        }.get()
        // Right after the start there is none yet.
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            if let answer = try await picture(of: source, arguments) { return answer }
            _ = try await onMain(caller) { Result { try self.source() } }.get()
            guard ContinuousClock.now < deadline else {
                throw AgentCallError(code: .unavailable, message: "The recording has no picture "
                    + "yet. Try again in a moment.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Nil while there is none.
    private func picture(of source: Source,
                         _ arguments: AgentArguments) async throws -> AgentToolResult? {
        let known = arguments.int("after_frame")
        let number: @Sendable (Int) -> Int = { [self] number in
            frameNumbers.withLock { $0.number(number, in: source.recordingID) }
        }
        guard let (shot, raw) = await AgentCamera.shared.shoot(
            maxEdge: arguments.int("max_edge") ?? 1568, from: { source.engine.currentFrame() },
            isKnown: { known != nil && known == number($0) }) else { return nil }
        let frame = number(raw)
        switch shot {
        case .unchanged(let width, let height):
            return AgentToolResult(json: [
                "frame": .int(frame), "changed": false, "width": .int(width),
                "height": .int(height), "message": "The picture has not changed."])
        case .picture(let image):
            guard let picture = AgentPicture.make(image, maxBytes: AgentPicture.maxBytes) else {
                throw AgentCallError(code: .internal, message: "The picture could not be encoded.")
            }
            return AgentToolResult(json: ["frame": .int(frame), "changed": true,
                                          "width": .int(picture.width),
                                          "height": .int(picture.height)], jpeg: picture.jpeg)
        }
    }

    // MARK: - Live stream

    private static let tooManyStreams = "At most \(AgentLiveStreams.maxStreams) streams can be "
        + "open at once."

    private func openLiveStream(_ arguments: AgentArguments,
                                _ caller: AgentCaller) async throws -> AgentJSON {
        let recordingID = try await onMain(caller) {
            Result {
                let source = try self.source()
                guard self.watching.openStreams(of: caller.tool) < AgentLiveStreams.maxStreams
                else {
                    throw AgentCallError(code: .tooManyStreams, message: Self.tooManyStreams)
                }
                return source.recordingID
            }
        }.get()
        let (url, expires) = streams.offer(.init(
            recordingID: recordingID, maxEdge: arguments.int("max_edge") ?? 1280,
            fps: arguments.int("fps") ?? 10), to: caller)
        return ["url": .string(url), "format": "mjpeg",
                "expires_at": .string(expires.formatted(.iso8601)),
                "example": .string(AgentLiveStreams.example(url))]
    }

    func live(_ request: AgentHTTPRequest) async -> AgentHTTPResponse {
        await streams.handle(request, begin: { ticket, live in
            await Self.onMain(within: .seconds(5)) { self.beginStream(ticket, live) }
                ?? .failure(.init(status: 503, reason: "screc is waiting for the user to answer "
                    + "a question on screen."))
        }, end: { ticket, live in
            Task { @MainActor in
                // Nothing to notice any more after these two.
                let hasGlow = self.state.run?.id == live.recordingID
                    && !self.tickets.isRevoked(ticket)
                self.watching.endStream(ticket.tool, hasGlow: hasGlow)
            }
        })
    }

    /// Counts and shows the stream in one go: the same address can be opened
    /// several times.
    @MainActor
    private func beginStream(_ ticket: AgentTickets.Ticket, _ live: AgentTickets.Live)
        -> Result<ScreenRecorderEngine, AgentHTTPResponse.Refusal> {
        guard !tickets.isRevoked(ticket), let source = try? source(ofRecording: live.recordingID)
        else {
            return .failure(state.run?.id == live.recordingID && state.phase == .recording
                ? .init(status: 409, reason: "The recording is paused.")
                : .init(status: 404, reason: "This recording is over."))
        }
        guard watching.openStreams(of: ticket.tool) < AgentLiveStreams.maxStreams else {
            return .failure(.init(status: 429, reason: Self.tooManyStreams))
        }
        watching.beginStream(ticket.tool)
        return .success(source.engine)
    }

    @MainActor
    private func source(ofRecording id: String) throws -> Source? {
        let source = try source()
        return source.recordingID == id ? source : nil
    }

    // MARK: - Files

    private func json(_ entry: AgentFiles.Entry, for caller: AgentCaller) async -> AgentJSON {
        await AgentFiles.json(entry, downloadURL: downloads.url(for: entry.url, caller: caller))
    }

    private func listRecordings(_ arguments: AgentArguments,
                                _ caller: AgentCaller) async throws -> AgentJSON {
        let fileID = arguments.string("file_id"), recordingID = arguments.string("recording_id")
        let entries = try await onMain(caller) { self.files() }.filter {
            (fileID == nil || $0.fileID == fileID)
                && (recordingID == nil || $0.recordingID == recordingID)
        }
        var files: [AgentJSON] = []
        for entry in entries.prefix(arguments.int("limit") ?? 10) {
            try check(caller)
            files.append(await json(entry, for: caller))
        }
        return ["files": .array(files)]
    }

    /// The recent recordings and the older files in the storage folder, which can
    /// be any folder of the user's: only what screc has recorded.
    @MainActor
    private func files() -> [AgentFiles.Entry] {
        store.validate()
        return store.recordings.filter(store.isRecording).map {
            .init(fileID: $0.fileID ?? RecordingStore.fileID(for: $0.url),
                  recordingID: $0.recordingID, url: $0.url, created: $0.date,
                  recovered: $0.recovered == true)
        } + store.olderRecordings().filter { RecordingMark.isRecording($0.url) }.map {
            .init(fileID: RecordingStore.fileID(for: $0.url), url: $0.url, created: $0.date)
        }
    }

    // MARK: - Status

    private func getStatus() async -> AgentJSON {
        // The cursor first: what happens in between is then in the status and
        // comes again as an event, but is never missed.
        let cursor = log.cursor
        let status = await status()
        return ["status": status, "presets": .array(AgentStatus.presets.map { .string($0.name) }),
                "cursor": .string(cursor)]
    }

    /// While the main actor is blocked, the status of the last event has to do.
    private func status() async -> AgentJSON {
        await Self.onMain(within: .seconds(1)) { self.refreshStatus() }
            ?? lastStatus.withLock { $0 }
    }

    @MainActor
    @discardableResult
    private func refreshStatus() -> AgentJSON {
        let status = AgentStatus.json(state)
        lastStatus.withLock { $0 = status }
        return status
    }
}
