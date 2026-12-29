import Foundation
import Synchronization

/// What the tools do. Runs off the main actor except where the app itself is
/// asked, so that an alert waiting for the user holds up as little as possible.
final class AgentTools: Sendable {
    private let state: AppState
    private let store: RecordingStore
    private let control: AgentControl
    let cards: AgentCardCenter
    let log = AgentEventLog()
    let tickets = AgentTickets()
    let downloads: AgentDownloads
    /// The status as last seen, for when the main actor is busy.
    private let lastStatus: Mutex<AgentJSON>

    @MainActor
    init(state: AppState, store: RecordingStore, port: UInt16,
         lastCall: @escaping (AgentTool) -> Date?) {
        self.state = state
        self.store = store
        downloads = AgentDownloads(tickets: tickets, port: port)
        control = AgentControl(state: state)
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
        cards.close()
        log.revokeWaits()
        tickets.revoke()
    }

    /// Everything the tool has open.
    @MainActor
    func disconnect(_ tool: AgentTool) {
        cards.removeAll(of: tool)
        log.revokeWaits(of: tool)
        tickets.revoke(tool)
    }

    func call(_ name: AgentToolInfo.Name, _ arguments: AgentArguments, from tool: AgentTool,
              progress: @escaping AgentServer.Progress) async throws -> AgentJSON {
        switch name {
        case .getStatus: await getStatus()
        case .listTargets: try await onMain { AgentTargets.json() }
        case .listRecordings: try await listRecordings(arguments, tool)
        case .waitForEvent: try await waitForEvent(arguments, tool, progress)
        case .startRecording: try await start(arguments, tool)
        case .controlRecording: try await control(arguments, tool)
        case .changeSettings: try await change(arguments)
        case .showCard: try await showCard(arguments, tool)
        }
    }

    // MARK: - Commands

    private func start(_ arguments: AgentArguments, _ tool: AgentTool) async throws -> AgentJSON {
        let request = try AgentStartRequest(arguments)
        return try await onMain { self.control.start(request, from: tool) }.value.get()
    }

    private func control(_ arguments: AgentArguments, _ tool: AgentTool) async throws -> AgentJSON {
        let action = arguments.string("action") ?? "", id = arguments.string("recording_id") ?? ""
        let requestID = arguments.string("request_id")
        let answer = try await onMain {
            self.control.control(action, recordingID: id, requestID: requestID, from: tool)
        }.value.get()
        return .fields(["outcome": answer["outcome"], "status": await status()])
    }

    private func change(_ arguments: AgentArguments) async throws -> AgentJSON {
        try await onMain { Result { try self.control.change(arguments) } }.get()
    }

    private func showCard(_ arguments: AgentArguments, _ tool: AgentTool) async throws -> AgentJSON {
        let change = AgentCards.Change(arguments)
        let id = try await onMain { Result { try self.cards.show(change, from: tool) } }.get()
        return ["card_id": .string(id)]
    }

    /// Runs on the main actor, or not at all. While an alert there waits for
    /// the user, a command must not stay queued: it would take effect whenever
    /// the user answers, long after the agent has given up on it.
    private func onMain<T: Sendable>(_ work: @escaping @MainActor () -> T) async throws -> T {
        guard let result = await Self.onMain(within: .seconds(5), work) else {
            throw AgentCallError(code: .busy, message: "screc is waiting for the user to answer "
                + "a question on screen. Nothing was done.", status: lastStatus.withLock { $0 })
        }
        return result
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
            let timeout = Task {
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

    private func waitForEvent(_ arguments: AgentArguments, _ tool: AgentTool,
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
                                       types: arguments.strings("types").map(Set.init), tool: tool,
                                       timeout: .seconds(arguments.int("timeout_s") ?? 1800))
        } catch AgentEventLog.WaitError.tooMany {
            throw AgentCallError(code: .tooManyWaits, message: "At most \(AgentEventLog.maxWaits) "
                + "waits can be open at once. One is enough: it returns every event.")
        } catch AgentEventLog.WaitError.revoked {
            throw AgentCallError(code: .disconnected,
                                 message: "The user has disconnected this tool in screc.")
        }
        var events: [AgentJSON] = []
        for event in batch.events { events.append(await json(event, for: tool)) }
        return ["events": .array(events), "cursor": .string(batch.cursor),
                "truncated": .bool(batch.truncated), "timed_out": .bool(batch.timedOut),
                "status": await status()]
    }

    private func json(_ event: AgentEvent, for tool: AgentTool) async -> AgentJSON {
        var fields = event.fields
        fields["id"] = .string(event.id)
        fields["type"] = .string(event.type)
        fields["at"] = .string(event.date.formatted(.iso8601))
        fields["by"] = .string(event.by.name)
        fields["recording_id"] = event.recordingID.map { .string($0) }
        if let file = event.file {
            fields["file"] = await json(AgentFiles.Entry(
                fileID: file.fileID, recordingID: file.recordingID, url: file.url,
                created: event.date), for: tool)
        }
        return .object(fields)
    }

    // MARK: - Files

    private func json(_ entry: AgentFiles.Entry, for tool: AgentTool) async -> AgentJSON {
        await AgentFiles.json(entry, downloadURL: downloads.url(for: entry.url, tool: tool))
    }

    private func listRecordings(_ arguments: AgentArguments,
                                _ tool: AgentTool) async throws -> AgentJSON {
        let fileID = arguments.string("file_id"), recordingID = arguments.string("recording_id")
        let entries = try await onMain { self.files() }.filter {
            (fileID == nil || $0.fileID == fileID)
                && (recordingID == nil || $0.recordingID == recordingID)
        }
        var files: [AgentJSON] = []
        for entry in entries.prefix(arguments.int("limit") ?? 10) {
            files.append(await json(entry, for: tool))
        }
        return ["files": .array(files)]
    }

    /// The recent recordings and the older files in the storage folder.
    @MainActor
    private func files() -> [AgentFiles.Entry] {
        store.validate()
        return store.recordings.map {
            .init(fileID: $0.fileID ?? RecordingStore.fileID(for: $0.url),
                  recordingID: $0.recordingID, url: $0.url, created: $0.date,
                  recovered: $0.recovered == true)
        } + store.olderRecordings().map {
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
