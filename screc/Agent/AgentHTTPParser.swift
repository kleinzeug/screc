import Foundation

struct AgentHTTPRequest: Sendable, Equatable {
    var method: String
    /// As sent, query included.
    var target: String
    /// In order; names lowercased.
    var headers: [(name: String, value: String)] = []
    var body = Data()
    /// Tells the connection whose it is, so that it can be closed when that
    /// tool is disconnected.
    var claim: @Sendable (AgentTool) -> Void = { _ in }

    var path: String { String(target.prefix { $0 != "?" }) }

    func header(_ name: String) -> String? {
        headers.first { $0.name == name.lowercased() }?.value
    }

    static func == (a: Self, b: Self) -> Bool {
        a.method == b.method && a.target == b.target && a.body == b.body
            && a.headers.elementsEqual(b.headers, by: ==)
    }
}

/// One HTTP/1.1 request, arriving in pieces. Strict where being lenient is how
/// requests get past checks: there is one way to say how long the body is, and
/// the headers that decide about access may appear only once.
struct AgentHTTPParser {
    enum Progress: Equatable {
        case needsMore
        case request(AgentHTTPRequest)
        /// The status to refuse the request with.
        case refused(Int)
    }

    static let maxHeaderBytes = 32 * 1024
    static let maxBodyBytes = 1024 * 1024
    private static let single: Set<String> = ["host", "origin", "authorization", "content-length"]

    private var buffer = Data()
    private var request: AgentHTTPRequest?
    private var bodyLength = 0
    private var finished: Progress?

    mutating func append(_ data: Data) -> Progress {
        if let finished { return finished }
        buffer.append(data)
        if request == nil {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return buffer.count > Self.maxHeaderBytes ? finish(.refused(431)) : .needsMore
            }
            let head = buffer.distance(from: buffer.startIndex, to: end.lowerBound)
            guard head <= Self.maxHeaderBytes else { return finish(.refused(431)) }
            switch Self.parseHead(buffer[..<end.lowerBound]) {
            case .failure(let refusal): return finish(.refused(refusal.status))
            case .success(let (parsed, length)):
                guard length <= Self.maxBodyBytes else { return finish(.refused(413)) }
                request = parsed
                bodyLength = length
            }
            buffer = Data(buffer[end.upperBound...])
        }
        guard var request, buffer.count >= bodyLength else { return .needsMore }
        // Anything beyond that would be a second request; there is only one
        // per connection.
        request.body = Data(buffer.prefix(bodyLength))
        return finish(.request(request))
    }

    private mutating func finish(_ progress: Progress) -> Progress {
        finished = progress
        buffer = Data()
        return progress
    }

    private struct Refusal: Error { var status: Int }

    private static func parseHead(_ data: Data)
        -> Result<(AgentHTTPRequest, Int), Refusal> {
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.init(status: 400)) }
        var lines = text.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, !first[0].isEmpty, first[1].hasPrefix("/") else {
            return .failure(.init(status: 400))
        }
        guard first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else {
            return .failure(.init(status: 505))
        }
        var request = AgentHTTPRequest(method: String(first[0]), target: String(first[1]))
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .failure(.init(status: 400)) }
            let name = line[..<colon].lowercased()
            // Includes continuation lines, and blanks before the colon.
            guard !name.isEmpty, name.utf8.allSatisfy(isTokenByte) else {
                return .failure(.init(status: 400))
            }
            if single.contains(name), request.header(name) != nil {
                return .failure(.init(status: 400))
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !value.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\t" }) else {
                return .failure(.init(status: 400))
            }
            request.headers.append((name, value))
        }
        guard request.header("transfer-encoding") == nil else {
            return .failure(.init(status: 501))
        }
        var length = 0
        if let value = request.header("content-length") {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return .failure(.init(status: 400))
            }
            // Longer than any number is longer than allowed.
            length = Int(value) ?? .max
        }
        return .success((request, length))
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122: true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}

/// The `Range` header, as far as it is supported: one range of bytes.
enum AgentByteRange: Equatable {
    case whole
    case part(Range<Int>)
    case unsatisfiable

    static func parse(_ header: String?, size: Int) -> AgentByteRange {
        // Anything not understood is ignored, which RFC 9110 allows.
        guard let header, header.lowercased().hasPrefix("bytes=") else { return .whole }
        let spec = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let ends = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, ends.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return .whole }
        switch (ends[0].isEmpty, ends[1].isEmpty) {
        case (true, true):
            return .whole
        case (true, false):
            // The last n bytes.
            let count = Int(ends[1]) ?? .max
            return count == 0 || size == 0 ? .unsatisfiable : .part(max(size - count, 0)..<size)
        case (false, _):
            guard let first = Int(ends[0]), first < size else { return .unsatisfiable }
            let last = ends[1].isEmpty ? size - 1 : min(Int(ends[1]) ?? .max, size - 1)
            return last < first ? .whole : .part(first..<last + 1)
        }
    }
}
