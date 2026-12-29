import Foundation
import MCP

/// The only file that knows the MCP SDK. One server and one stateless transport
/// answer both protocol eras; which tool is calling is decided by the router.
final class AgentServer: Sendable {
    /// Reports that a call is still being worked on.
    typealias Progress = @Sendable (_ message: String) async throws -> Void
    typealias Call = @Sendable (AgentToolInfo.Name, AgentArguments, AgentCaller, @escaping Progress)
        async throws -> AgentToolResult

    /// Set by us on the request handed to the SDK, never taken from a client.
    /// `<tool> <access>`.
    private static let toolHeader = "X-Screc-Tool"

    private let server: Server
    private let transport = StatelessHTTPServerTransport(validators: [
        // Host, Origin and the token have been checked by the router.
        AcceptHeaderValidator(mode: .requiresJSON), ContentTypeValidator(),
        ProtocolVersionValidator(),
    ])

    init(version: String, call: @escaping Call) async throws {
        server = Server(name: "screc", version: version, instructions: AgentToolInfo.instructions,
                        capabilities: .init(tools: .init(listChanged: false)))
        for info in AgentToolInfo.all {
            await server.addTool(Self.tool(info)) {
                (arguments: [String: Value], context: Server.HandlerContext) async throws
                    -> CallTool.Result in
                try await Self.run(info, arguments, context, call)
            }
        }
        try await server.start(transport: transport)
    }

    private static func run(_ info: AgentToolInfo, _ arguments: [String: Value],
                            _ context: Server.HandlerContext,
                            _ call: Call) async throws -> CallTool.Result {
        guard let caller = context.httpRequest?.value(forHeader: toolHeader)
            .flatMap(AgentCaller.init(header:))
        else { throw MCPError.invalidRequest("Unknown caller") }
        do {
            let arguments = try AgentArguments(arguments.mapValues(agentJSON),
                                               schema: info.inputSchema)
            let steps = StepCounter()
            return result(of: try await call(info.name, arguments, caller) { message in
                try await context.reportProgress(await steps.next(), message: message)
            })
        } catch let error as AgentArgumentError {
            return result(AgentCallError(code: .invalidArguments, message: error.message).json,
                          isError: true)
        } catch let error as AgentCallError {
            return result(error.json, isError: true)
        }
    }

    func stop() async { await server.stop() }

    func handle(_ request: AgentHTTPRequest, from caller: AgentCaller) async -> AgentHTTPResponse {
        var headers: [String: String] = [:]
        for (name, value) in request.headers {
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        headers[Self.toolHeader.lowercased()] = caller.header
        let response = await transport.handleRequest(HTTPRequest(
            method: request.method, headers: headers, body: request.body, path: request.path))
        let body: AgentHTTPResponse.Body = switch response.body {
        case .empty: .data(Data())
        case .data(let data): .data(data)
        case .stream(let stream): .stream(stream)
        }
        return .init(status: response.statusCode, headers: response.headers, body: body)
    }

    private actor StepCounter {
        private var steps = 0.0
        func next() -> Double {
            steps += 1
            return steps
        }
    }

    private static func tool(_ info: AgentToolInfo) -> Tool {
        Tool(name: info.name.rawValue, description: info.description,
             inputSchema: sdkValue(info.inputSchema),
             annotations: .init(readOnlyHint: info.isReadOnly,
                                destructiveHint: info.isDestructive, openWorldHint: false))
    }

    /// With a picture there is no structured content: a client that prefers that
    /// would not show the picture to the model.
    private static func result(of answer: AgentToolResult) -> CallTool.Result {
        guard let jpeg = answer.jpeg else { return result(answer.json) }
        return CallTool.Result(content: [
            .image(jpeg, mimeType: "image/jpeg"),
            .text(answer.json.text),
        ])
    }

    /// Clients differ in which of the two they show the model.
    private static func result(_ json: AgentJSON, isError: Bool = false) -> CallTool.Result {
        CallTool.Result(content: [.text(json.text)], structuredContent: sdkValue(json),
                        isError: isError)
    }
}

// Functions rather than initialisers: inside `AgentJSON`, `Value` is the type of
// its dictionary literals.

private func agentJSON(_ value: Value) -> AgentJSON {
    switch value {
    case .null: .null
    case .bool(let value): .bool(value)
    case .int(let value): .int(value)
    case .double(let value): .double(value)
    case .string(let value): .string(value)
    case .array(let value): .array(value.map(agentJSON))
    case .object(let value): .object(value.mapValues(agentJSON))
    }
}

private func sdkValue(_ json: AgentJSON) -> Value {
    switch json {
    case .null: .null
    case .bool(let value): .bool(value)
    case .int(let value): .int(value)
    case .double(let value): .double(value)
    case .string(let value): .string(value)
    case .array(let value): .array(value.map(sdkValue))
    case .object(let value): .object(value.mapValues(sdkValue))
    }
}
