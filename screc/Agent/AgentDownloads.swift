import Foundation

/// `/files/<ticket>/<name>`. The ticket alone decides which file is sent; the
/// name is there for the client and is not looked at.
struct AgentDownloads: Sendable {
    static let prefix = "/files/"
    private static let chunkSize = 256 * 1024

    let tickets: AgentTickets
    let port: UInt16

    func url(for file: URL, caller: AgentCaller) -> String {
        let ticket = tickets.issue(.file(file), to: caller)
        // Also encodes what a shell would take apart.
        let name = file.lastPathComponent.addingPercentEncoding(
            withAllowedCharacters: .init(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")) ?? "file"
        return "http://127.0.0.1:\(port)\(Self.prefix)\(ticket.id)/\(name)"
    }

    func handle(_ request: AgentHTTPRequest) -> AgentHTTPResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return .text(405, "Method not allowed", headers: ["Allow": "GET, HEAD"])
        }
        let id = String(request.path.dropFirst(Self.prefix.count).prefix { $0 != "/" })
        // Expired, revoked, invented, deleted: all look the same from outside.
        guard let ticket = tickets.ticket(id), case .file(let url) = ticket.target,
              claim(ticket, request), let handle = try? FileHandle(forReadingFrom: url),
              let size = try? handle.seekToEnd()
        else { return .text(404, "Not found. list_recordings gives a new address.") }

        var headers = [
            "Accept-Ranges": "bytes", "Cache-Control": "no-store",
            "Content-Type": Self.contentType(of: url),
            "Content-Disposition": "attachment", "X-Content-Type-Options": "nosniff",
        ]
        let range: Range<Int>, status: Int
        switch AgentByteRange.parse(request.header("range"), size: Int(size)) {
        case .unsatisfiable:
            return .text(416, "Range not satisfiable", headers: ["Content-Range": "bytes */\(size)"])
        case .whole:
            range = 0..<Int(size)
            status = 200
        case .part(let part):
            range = part
            status = 206
            headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(size)"
        }
        headers["Content-Length"] = String(range.count)
        return .init(status: status, headers: headers,
                     body: .stream(read(handle, range: range, ticket: ticket)))
    }

    private func claim(_ ticket: AgentTickets.Ticket, _ request: AgentHTTPRequest) -> Bool {
        request.claim(ticket.tool)
        return !tickets.isRevoked(ticket)
    }

    /// One piece at a time, when the connection has taken the previous one.
    private func read(_ handle: FileHandle, range: Range<Int>,
                      ticket: AgentTickets.Ticket) -> AsyncThrowingStream<Data, Error> {
        let reader = Reader(handle: handle, range: range)
        return AsyncThrowingStream {
            // Disconnecting the tool also ends what is under way; a ticket that
            // merely runs out does not.
            guard !tickets.isRevoked(ticket) else { throw CancellationError() }
            return try await reader.next(Self.chunkSize)
        }
    }

    private actor Reader {
        private let handle: FileHandle
        private var range: Range<Int>

        init(handle: FileHandle, range: Range<Int>) {
            self.handle = handle
            self.range = range
        }

        func next(_ limit: Int) throws -> Data? {
            guard !range.isEmpty else {
                try? handle.close()
                return nil
            }
            try handle.seek(toOffset: UInt64(range.lowerBound))
            // Shorter than announced: hang up rather than pretend it is whole.
            guard let data = try handle.read(upToCount: min(limit, range.count)), !data.isEmpty
            else { throw CocoaError(.fileReadCorruptFile) }
            range = range.lowerBound + data.count..<range.upperBound
            return data
        }
    }

    private static func contentType(of url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "gif": "image/gif"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        default: "application/octet-stream"
        }
    }
}
