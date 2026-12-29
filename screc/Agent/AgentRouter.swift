import Foundation

/// Decides who gets through, and to what. Nothing behind it sees a request that
/// has not passed all checks.
struct AgentRouter: Sendable {
    let port: UInt16
    let pairings: AgentPairings
    /// `/mcp`, with the tool the token belongs to.
    let mcp: @Sendable (AgentHTTPRequest, AgentCaller) async -> AgentHTTPResponse
    /// `/files/…`, which has its own kind of permission.
    let files: @Sendable (AgentHTTPRequest) -> AgentHTTPResponse
    /// `/live/…`, likewise.
    let live: @Sendable (AgentHTTPRequest) async -> AgentHTTPResponse
    #if DEBUG
    let debug: @Sendable (AgentHTTPRequest, AgentTool) async -> AgentHTTPResponse?
    #endif

    func handle(_ request: AgentHTTPRequest) async -> AgentHTTPResponse {
        // A name that resolves to 127.0.0.1 is how a web page would get here.
        guard let host = request.header("host")?.lowercased(),
              host == "127.0.0.1:\(port)" || host == "localhost:\(port)"
        else { return .text(421, "Unknown host") }
        // Only browsers send this, and no supported client is a web page.
        // Never answered with CORS headers.
        guard request.header("origin") == nil else { return .text(403, "Not for web pages") }
        if request.path.hasPrefix(AgentDownloads.prefix) { return files(request) }
        if request.path.hasPrefix(AgentLiveStreams.prefix) { return await live(request) }
        guard let token = AgentPairings.bearerToken(request.header("authorization")),
              let caller = pairings.authenticate(token)
        else { return Self.unauthorized }
        #if DEBUG
        // Only these: the main actor may be busy, and the rest must not wait.
        if request.path.hasPrefix("/debug/"), let response = await debug(request, caller.tool) {
            return response
        }
        #endif
        guard request.path == "/mcp" else { return .text(404, "Not found") }
        // Claimed first, then checked: Disconnect takes the access away and then
        // closes what is claimed, so it cannot slip through in between.
        request.claim(caller.tool)
        guard pairings.isCurrent(caller) else { return Self.unauthorized }
        let response = await mcp(request, caller)
        return pairings.isCurrent(caller) ? response : Self.unauthorized
    }

    private static let unauthorized = AgentHTTPResponse.text(
        401, "Set up this connection in screc: Settings, AI Agents.",
        headers: ["WWW-Authenticate": "Bearer"])
}
