import CryptoKit
import Foundation
import os

extension Log {
    /// Never links, names, addresses or contents of messages.
    static let live = Logger(subsystem: "app.screc", category: "live")
}

/// Connections to several relays at once, any one of which is enough. Publishes to
/// all, hands every message on once, and keeps trying those that fail.
///
/// Confined to the owner's queue.
final class RelayPool: @unchecked Sendable {
    struct Timing: Sendable {
        var connectTimeout = 10.0
        var pingInterval = 25.0
        /// Doubles from the first to the last with every failure in a row.
        var firstRetry = 1.0, lastRetry = 60.0
        /// After three failures in a row, as long as another relay works.
        var rest = 600.0
        /// Relays block who sends more.
        var burst = 4.0, eventsPerSecond = 1.0
        /// What could not be sent for this long is of no use any more.
        var messageLifetime = 20.0
    }

    private static let subscription = "s"
    private static let maxSeen = 4000

    private let queue: DispatchQueue
    private let timing: Timing
    private let onMessage: @Sendable (_ topic: String, _ content: String, _ relay: Int) -> Void
    private let onConnections: @Sendable (Int) -> Void
    private let session: URLSession
    private let delegate: SocketDelegate
    private var relays: [Relay] = []
    private var topics: [String] = []
    /// Digests of contents already handed on: anybody can send some, of any size up to
    /// the limit. The same message has another event id on every
    /// relay, because each connection signs with its own key; the sealed text is
    /// unique by itself.
    private var seen: Set<Data> = []
    private var seenOrder: [Data] = []
    private let now: @Sendable () -> Date
    private var isStopped = false

    /// `onMessage`, with the number of the relay that was first, and `onConnections`, which reports how many relays work, run on `queue`.
    init(urls: [String], queue: DispatchQueue, timing: Timing = Timing(),
         now: @escaping @Sendable () -> Date = { Date() },
         onMessage: @escaping @Sendable (String, String, Int) -> Void,
         onConnections: @escaping @Sendable (Int) -> Void) {
        self.queue = queue
        self.timing = timing
        self.onMessage = onMessage
        self.onConnections = onConnections
        self.now = now
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        // The default would name the app and the system version.
        configuration.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0"]
        delegate = SocketDelegate()
        let operations = OperationQueue()
        operations.underlyingQueue = queue
        session = URLSession(configuration: configuration, delegate: delegate,
                             delegateQueue: operations)
        relays = urls.compactMap { URL(string: $0) }.enumerated()
            .map { Relay(url: $1, number: $0, pool: self) }
    }

    deinit { stop() }

    /// Replaces what is listened to, and connects if necessary.
    func subscribe(to topics: [String]) {
        guard !isStopped else { return }
        self.topics = topics
        for relay in relays {
            if relay.isOpen { relay.subscribe(topics) } else { relay.connect() }
        }
    }

    /// `isFirst`: goes before everything else that has to wait, and makes the rest for the
    /// same topic pointless.
    func publish(topic: String, content: String, isFirst: Bool = false) {
        let message = Relay.Message(topic: topic, content: content, time: Self.uptime, isFirst: isFirst)
        relays.forEach { $0.publish(message) }
    }

    /// Something that can be left out, to one relay only. False if it has more important
    /// things to do: some of its allowance is kept for those.
    func publishIfIdle(topic: String, content: String, relay: Int) -> Bool {
        guard relays.indices.contains(relay) else { return false }
        return relays[relay].publishIfIdle(.init(topic: topic, content: content, time: Self.uptime))
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        relays.forEach { $0.stop() }
        session.invalidateAndCancel()
    }

    // MARK: For the relays

    fileprivate static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    fileprivate func received(_ event: NostrEvent, from relay: Int) {
        guard !isStopped, let topic = event.topic, topics.contains(topic),
              event.content.utf8.count <= LiveSecrets.maxWireLength, event.isGenuine else { return }
        let digest = Data(SHA256.hash(data: Data(event.content.utf8)))
        guard seen.insert(digest).inserted else { return }
        seenOrder.append(digest)
        if seenOrder.count > Self.maxSeen {
            for old in seenOrder.prefix(Self.maxSeen / 2) { seen.remove(old) }
            seenOrder.removeFirst(Self.maxSeen / 2)
        }
        onMessage(topic, event.content, relay)
    }

    fileprivate func connectionsChanged() {
        guard !isStopped else { return }
        onConnections(openRelays)
        if openRelays == 0 { relays.forEach { $0.wake() } }
    }

    private var openRelays: Int { relays.filter(\.isOpen).count }

    // MARK: One relay

    private final class Relay: @unchecked Sendable {
        struct Message {
            let topic: String, content: String, time: Double
            var isFirst = false
            var isRetry = false
        }

        private let url: URL
        private let number: Int
        /// Alive as long as `task` is set: the pool only goes away after `stop`.
        private unowned let pool: RelayPool
        private var task: URLSessionWebSocketTask?
        private(set) var isOpen = false
        private var key = NostrKey()
        private var isStopped = false
        private var failures = 0
        private var isResting = false
        private var timer: DispatchSourceTimer?
        private var waiting: [Message] = []
        /// Sent and not yet confirmed, by event id.
        private var unconfirmed: [String: Message] = [:]
        private var allowance = 0.0
        private var allowanceTime = 0.0
        private var isFlushScheduled = false
        /// Correction for a Mac whose clock is wrong: relays refuse events that seem old.
        /// For this relay only, as it may be the one that is wrong.
        private var clockOffset: TimeInterval = 0

        init(url: URL, number: Int, pool: RelayPool) {
            self.url = url
            self.number = number
            self.pool = pool
        }

        func connect() {
            guard task == nil, timer == nil, !pool.isStopped else { return }
            key = NostrKey()
            let task = pool.session.webSocketTask(with: url)
            task.maximumMessageSize = 2 * LiveSecrets.maxWireLength
            self.task = task
            pool.delegate.onOpen[task.taskIdentifier] = { [weak self, weak task] in
                if let self, let task { opened(task) }
            }
            task.resume()
            schedule(after: pool.timing.connectTimeout) { [weak self, weak task] in
                if let self, let task { failed(task, "no answer") }
            }
        }

        /// The others are gone, so this one is needed after all.
        func wake() {
            guard isResting else { return }
            isResting = false
            schedule(after: pool.timing.firstRetry) { [weak self] in self?.connect() }
        }

        func stop() {
            isStopped = true
            timer?.cancel()
            timer = nil
            isOpen = false
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            waiting = []
        }

        private func opened(_ task: URLSessionWebSocketTask) {
            guard task === self.task else { return }
            isOpen = true
            failures = 0
            isResting = false
            allowance = pool.timing.burst
            allowanceTime = RelayPool.uptime
            subscribe(pool.topics)
            receive(on: task)
            ping(task)
            flush()
            pool.connectionsChanged()
        }

        private func failed(_ task: URLSessionWebSocketTask, _ reason: String) {
            guard task === self.task else { return }
            Log.live.notice("relay \(self.url.host() ?? "", privacy: .public): \(reason, privacy: .public)")
            pool.delegate.onOpen[task.taskIdentifier] = nil
            task.cancel()
            self.task = nil
            isOpen = false
            unconfirmed = [:]
            failures += 1
            let timing = pool.timing
            var delay = min(timing.firstRetry * pow(2, Double(failures - 1)), timing.lastRetry)
            // Not when all fail: then it is the Mac that is offline.
            isResting = failures >= 3 && pool.openRelays > 0
            if isResting { delay = timing.rest }
            schedule(after: delay * .random(in: 0.8...1.2)) { [weak self] in self?.connect() }
            pool.connectionsChanged()
        }

        /// One thing at a time: giving up on connecting, the next ping, the next try.
        private func schedule(after delay: Double, _ action: @escaping () -> Void) {
            timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: pool.queue)
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                self?.timer = nil
                action()
            }
            timer.resume()
            self.timer = timer
        }

        private func ping(_ task: URLSessionWebSocketTask) {
            schedule(after: pool.timing.pingInterval) { [weak self, weak task] in
                guard let self, let task, task === self.task else { return }
                let queue = pool.queue
                // Without an answer the receive call never fails by itself.
                schedule(after: pool.timing.connectTimeout) { [weak self, weak task] in
                    if let self, let task { failed(task, "no answer to ping") }
                }
                task.sendPing { [weak self, weak task] error in
                    guard let self, let task else { return }
                    queue.async {
                        guard task === self.task else { return }
                        if let error {
                            self.failed(task, error.localizedDescription)
                        } else {
                            self.ping(task)
                        }
                    }
                }
            }
        }

        // MARK: Out

        func subscribe(_ topics: [String]) {
            // `limit: 0`: only what is sent from now on.
            struct Filter: Encodable {
                let kinds = [NostrEvent.kind]
                let topics: [String]
                let limit = 0
                enum CodingKeys: String, CodingKey { case kinds, topics = "#x", limit }
            }
            guard let filter = try? JSONEncoder().encode(Filter(topics: topics)) else { return }
            send(topics.isEmpty ? #"["CLOSE","\#(RelayPool.subscription)"]"#
                : #"["REQ","\#(RelayPool.subscription)",\#(String(decoding: filter, as: UTF8.self))]"#)
        }

        func publish(_ message: Message) {
            if message.isFirst {
                waiting.removeAll { !$0.isFirst && $0.topic == message.topic }
                waiting.insert(message, at: waiting.firstIndex { !$0.isFirst } ?? waiting.endIndex)
            } else {
                waiting.append(message)
            }
            flush()
        }

        func publishIfIdle(_ message: Message) -> Bool {
            refill()
            guard isOpen, waiting.isEmpty, allowance >= pool.timing.burst - 0.5 else { return false }
            publish(message)
            return true
        }

        private func refill() {
            let now = RelayPool.uptime, timing = pool.timing
            allowance = min(timing.burst, allowance + (now - allowanceTime) * timing.eventsPerSecond)
            allowanceTime = now
        }

        private func flush() {
            // `pool` may be gone by the time a delayed call gets here.
            guard !isStopped else { return }
            let now = RelayPool.uptime, timing = pool.timing
            waiting.removeAll { now - $0.time > timing.messageLifetime }
            guard isOpen else { return }
            refill()
            while allowance >= 1, !waiting.isEmpty {
                allowance -= 1
                let message = waiting.removeFirst()
                let event = NostrEvent(topic: message.topic, content: message.content,
                                       at: pool.now().addingTimeInterval(clockOffset), key: key)
                guard let json = try? JSONEncoder().encode(event) else { continue }
                if unconfirmed.count > 50 { unconfirmed = [:] }  // it does not confirm at all
                unconfirmed[event.id] = message
                send(#"["EVENT",\#(String(decoding: json, as: UTF8.self))]"#)
            }
            guard !waiting.isEmpty, !isFlushScheduled else { return }
            isFlushScheduled = true
            let wait = (1 - allowance) / timing.eventsPerSecond
            pool.queue.asyncAfter(deadline: .now() + wait + 0.01) { [weak self] in
                self?.isFlushScheduled = false
                self?.flush()
            }
        }

        private func send(_ text: String) {
            guard let task else { return }
            let queue = pool.queue
            task.send(.string(text)) { [weak self, weak task] error in
                guard let error, let self, let task else { return }
                queue.async { self.failed(task, error.localizedDescription) }
            }
        }

        // MARK: In

        private func receive(on task: URLSessionWebSocketTask) {
            let queue = pool.queue
            task.receive { [weak self, weak task] result in
                guard let self, let task else { return }
                queue.async {
                    guard task === self.task else { return }
                    switch result {
                    case .success(let message):
                        if case .string(let text) = message { self.handle(text, from: task) }
                        self.receive(on: task)
                    case .failure(let error):
                        self.failed(task, error.localizedDescription)
                    }
                }
            }
        }

        private func handle(_ text: String, from task: URLSessionWebSocketTask) {
            switch RelayMessage(text) {
            case .event(let event): pool.received(event, from: number)
            case .result(let id, let accepted, let reason):
                guard let message = unconfirmed.removeValue(forKey: id), !accepted else { return }
                Log.live.notice("""
                    relay \(self.url.host() ?? "", privacy: .public) refused: \(reason, privacy: .public)
                    """)
                if RelayMessage.isAboutTime(reason), !message.isRetry { correctClock(for: message) }
            case .closed(let reason): failed(task, reason)
            case nil: break
            }
        }

        /// The relay's web server knows the time.
        private func correctClock(for message: Message) {
            guard var address = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
            address.scheme = address.scheme == "ws" ? "http" : "https"
            guard let url = address.url else { return }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "HEAD"
            let queue = pool.queue
            pool.session.dataTask(with: request) { [weak self] _, response, _ in
                let date = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date")
                    .flatMap(RelayMessage.date)
                guard let self, let date else { return }
                queue.async {
                    guard !self.isStopped else { return }
                    self.clockOffset = date.timeIntervalSince(self.pool.now())
                    var retry = message
                    retry.isRetry = true
                    self.publish(retry)
                }
            }.resume()
        }
    }
}

/// What a relay says, as far as it matters here (NIP-01).
enum RelayMessage: Equatable {
    case event(NostrEvent)
    case result(id: String, accepted: Bool, reason: String)
    /// It ended the subscription.
    case closed(reason: String)

    init?(_ text: String) {
        struct Parts: Decodable {
            let message: RelayMessage
            init(from decoder: Decoder) throws {
                var parts = try decoder.unkeyedContainer()
                switch try parts.decode(String.self) {
                case "EVENT":
                    _ = try parts.decode(String.self)
                    message = .event(try parts.decode(NostrEvent.self))
                case "OK":
                    message = .result(id: try parts.decode(String.self),
                                      accepted: try parts.decode(Bool.self),
                                      reason: (try? parts.decode(String.self)) ?? "")
                case "CLOSED":
                    _ = try parts.decode(String.self)
                    message = .closed(reason: (try? parts.decode(String.self)) ?? "closed")
                default:
                    throw DecodingError.dataCorruptedError(in: parts, debugDescription: "not for us")
                }
            }
        }
        guard let parts = try? JSONDecoder().decode(Parts.self, from: Data(text.utf8)) else { return nil }
        self = parts.message
    }

    /// Relays word it differently: "created_at too early", "ephemeral event expired",
    /// "event too much in the future", "too old".
    static func isAboutTime(_ reason: String) -> Bool {
        let reason = reason.lowercased()
        return ["created_at", "too old", "expired", "future", "too early", "too late", "timestamp"]
            .contains { reason.contains($0) }
    }

    /// "Tue, 29 Dec 2026 03:00:00 GMT"
    static func date(_ header: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header)
    }
}

/// Runs on the pool's queue, as all of the session does.
private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: [Int: () -> Void] = [:]

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen.removeValue(forKey: webSocketTask.taskIdentifier)?()
    }
}
