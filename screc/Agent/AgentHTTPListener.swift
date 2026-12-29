import Foundation
import Network
import Synchronization

struct AgentHTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        case stream(AsyncThrowingStream<Data, Error>)
    }

    var status: Int
    var headers: [String: String] = [:]
    var body = Body.data(Data())
    /// Marks the end of a stream whose length is not known in advance, so that
    /// the client can tell it from a connection that broke.
    var isChunked = false
    /// Gets a way to end the connection from outside, also while the client is
    /// not reading.
    var onConnect: (@Sendable (_ hangUp: @escaping @Sendable () -> Void) -> Void)?

    /// Why there is nothing to send.
    struct Refusal: Error {
        var status: Int
        var reason: String
    }

    static func text(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Self {
        .init(status: status,
              headers: headers.merging(["Content-Type": "text/plain; charset=utf-8"]) { a, _ in a },
              body: .data(Data((text + "\n").utf8)))
    }
}

/// HTTP/1.1 on this Mac's loopback address, one request per connection. Knows
/// nothing about what is asked: the handler does. When a client hangs up, the
/// task that is handling its request is cancelled.
final class AgentHTTPListener: Sendable {
    typealias Handler = @Sendable (AgentHTTPRequest) async -> AgentHTTPResponse

    enum StartError: Error, Equatable {
        case portInUse
        case failed(String)
    }

    static let maxConnections = 64
    /// For the request to arrive in full.
    static let requestTimeout: TimeInterval = 10

    private struct State {
        var connections: [ObjectIdentifier: Connection] = [:]
        var owners: [ObjectIdentifier: AgentTool] = [:]
        var isStopped = false
    }

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "app.screc.agent.http")
    private let state = Mutex(State())

    /// Listening once this returns.
    init(port: UInt16, onFailure: @escaping @Sendable (StartError) -> Void,
         handler: @escaping Handler) async throws {
        guard let port = NWEndpoint.Port(rawValue: port) else {
            throw StartError.failed("Port \(port) cannot be used.")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        // Connections of an earlier listener that are still winding down must
        // not block the port. Another program listening on it still does.
        parameters.allowLocalEndpointReuse = true
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Self.startError(error)
        }
        self.handler = handler
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.accept(connection)
        }
        let listener = listener
        do {
            try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, Error>) in
                let isPending = Mutex(true)
                listener.stateUpdateHandler = { state in
                    let result: Result<Void, Error>
                    switch state {
                    case .ready: result = .success(())
                    case .failed(let error), .waiting(let error):
                        result = .failure(Self.startError(error))
                    case .cancelled: result = .failure(StartError.failed("cancelled"))
                    default: return
                    }
                    let first = isPending.withLock { pending in
                        defer { pending = false }
                        return pending
                    }
                    if first {
                        started.resume(with: result)
                    } else if case .failure(let error as StartError) = result,
                              case .failed = state {
                        onFailure(error)
                    }
                }
                listener.start(queue: queue)
            }
        } catch {
            listener.cancel()
            throw error
        }
    }

    private static func startError(_ error: Error) -> StartError {
        if case .posix(.EADDRINUSE)? = error as? NWError { return .portInUse }
        return .failed(error.localizedDescription)
    }

    /// Hangs up on everyone and returns once the port is free.
    func stop() async {
        let open = state.withLock { state in
            state.isStopped = true
            defer { state.connections = [:] }
            return Array(state.connections.values)
        }
        open.forEach { $0.close() }
        await withCheckedContinuation { (stopped: CheckedContinuation<Void, Never>) in
            let isPending = Mutex(true)
            listener.stateUpdateHandler = { state in
                guard case .cancelled = state else { return }
                let first = isPending.withLock { pending in
                    defer { pending = false }
                    return pending
                }
                if first { stopped.resume() }
            }
            queue.async { [listener] in
                // A listener that failed earlier never reports this again.
                if case .cancelled = listener.state {
                    listener.stateUpdateHandler?(.cancelled)
                } else {
                    listener.cancel()
                }
            }
        }
    }

    /// Closes the connections of a tool. Once this returns, nothing more is sent
    /// on them, not even what was waiting to be. The queue never waits for the
    /// main thread.
    func hangUp(on tool: AgentTool) {
        let open = state.withLock { state in
            state.owners.filter { $0.value == tool }.keys.compactMap { state.connections[$0] }
        }
        queue.sync { open.forEach { $0.cut() } }
    }

    var openConnections: Int { state.withLock { $0.connections.count } }

    private func accept(_ connection: NWConnection) {
        let connection = Connection(connection, queue: queue)
        let id = ObjectIdentifier(connection)
        let accepted = state.withLock { state in
            guard !state.isStopped, state.connections.count < Self.maxConnections else {
                return false
            }
            state.connections[id] = connection
            return true
        }
        guard accepted else { return connection.close() }
        connection.run({ [weak self, handler] request in
            var request = request
            request.claim = { [weak self] tool in
                self?.state.withLock { state in
                    if state.connections[id] != nil { state.owners[id] = tool }
                }
            }
            return await handler(request)
        }, onEnd: { [weak self] in
            self?.state.withLock { state in
                state.connections[id] = nil
                state.owners[id] = nil
            }
        })
    }

    /// Everything mutable is confined to `queue`.
    private final class Connection: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private var parser = AgentHTTPParser()
        private var task: Task<Void, Never>?
        private var deadline: DispatchWorkItem?
        private var onEnd: (@Sendable () -> Void)?

        init(_ connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            self.queue = queue
        }

        func run(_ handler: @escaping Handler, onEnd: @escaping @Sendable () -> Void) {
            queue.async { [self] in
                self.onEnd = onEnd
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .failed, .cancelled: self?.ended()
                    default: break
                    }
                }
                let deadline = DispatchWorkItem { [weak self] in self?.connection.cancel() }
                self.deadline = deadline
                queue.asyncAfter(deadline: .now() + requestTimeout, execute: deadline)
                connection.start(queue: queue)
                receive(handler)
            }
        }

        func close() {
            queue.async { [self] in
                // Without a start there is no state change to end it.
                connection.cancel()
                ended()
            }
        }

        /// On the queue.
        func cut() {
            connection.forceCancel()
            ended()
        }

        private func ended() {
            deadline?.cancel()
            deadline = nil
            task?.cancel()
            task = nil
            onEnd?()
            onEnd = nil
        }

        private func receive(_ handler: @escaping Handler) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                [self] data, _, isComplete, error in
                switch parser.append(data ?? Data()) {
                case .needsMore:
                    if isComplete || error != nil {
                        connection.cancel()
                    } else {
                        receive(handler)
                    }
                case .refused(let status):
                    deadline?.cancel()
                    respond { _ in .text(status, "Bad request") }
                case .request(let request):
                    deadline?.cancel()
                    respond(isHead: request.method == "HEAD") { _ in await handler(request) }
                    watchForHangUp()
                }
            }
        }

        /// Clients send nothing more; what arrives is the end.
        private func watchForHangUp() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) {
                [weak self] _, _, isComplete, error in
                guard let self else { return }
                if isComplete || error != nil {
                    task?.cancel()
                } else {
                    watchForHangUp()
                }
            }
        }

        private func respond(isHead: Bool = false,
                             with handler: @escaping @Sendable (Connection) async -> AgentHTTPResponse) {
            task = Task { [self] in
                let response = await handler(self)
                do {
                    try await write(response, isHead: isHead)
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { [connection] _ in
                                        connection.cancel()
                                    })
                } catch {
                    connection.cancel()
                }
            }
        }

        private func write(_ response: AgentHTTPResponse, isHead: Bool) async throws {
            response.onConnect? { [weak self] in self?.close() }
            var headers = response.headers.filter { $0.key.lowercased() != "connection" }
            if case .data(let data) = response.body,
               !headers.keys.contains(where: { $0.lowercased() == "content-length" }) {
                headers["Content-Length"] = String(data.count)
            }
            if response.isChunked { headers["Transfer-Encoding"] = "chunked" }
            headers["Connection"] = "close"
            let head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
                + headers.sorted { $0.key < $1.key }.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
            try await send(Data(head.utf8))
            guard !isHead else { return }
            switch response.body {
            case .data(let data):
                if !data.isEmpty { try await send(data) }
            case .stream(let chunks):
                for try await chunk in chunks where !chunk.isEmpty {
                    guard response.isChunked else {
                        try await send(chunk)
                        continue
                    }
                    try await send(Data((String(chunk.count, radix: 16) + "\r\n").utf8) + chunk
                        + Data("\r\n".utf8))
                }
                if response.isChunked { try await send(Data("0\r\n\r\n".utf8)) }
            }
        }

        private func send(_ data: Data) async throws {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { sent.resume(throwing: error) } else { sent.resume() }
                })
            }
        }

        private static func reason(_ status: Int) -> String {
            switch status {
            case 200: "OK"
            case 202: "Accepted"
            case 206: "Partial Content"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            case 409: "Conflict"
            case 416: "Range Not Satisfiable"
            case 421: "Misdirected Request"
            case 429: "Too Many Requests"
            case 503: "Service Unavailable"
            default: "Status \(status)"
            }
        }
    }
}
