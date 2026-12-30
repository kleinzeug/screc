#if DEBUG
import CoreGraphics
import Foundation

/// What `tools/live-e2e/app.mjs` needs to play the user. Only launch arguments switch
/// it on, and it is in no build that is given to anyone.
///
///   -liveRelays <url,…>     instead of the built-in table
///   -liveBind <address>     peers use this address only, and no STUN server
///   -livePage <url>         links lead there, for example to a server on this Mac
///   -liveTestLogins YES     instead of Discord, "test-<id>-<name>-<anything>" is a valid login
///   -liveTestRecord YES     starts a recording two seconds after launch
///   -liveTestServer <url>   asks there for commands ten times a second
@MainActor
enum LiveDebug {
    static func adjust(_ configuration: inout LiveSession.Configuration) {
        let defaults = UserDefaults.standard
        if let relays = defaults.string(forKey: "liveRelays") {
            configuration.relays = relays.split(separator: ",").map(String.init)
        }
        if defaults.bool(forKey: "liveTestLogins") { configuration.verify = testLogin }
        if let address = defaults.string(forKey: "liveBind") {
            configuration.servers.bindAddress = address
            configuration.servers.stunHost = nil
            configuration.opensRouter = false
        }
    }

    /// "test-<id>-<name>-<anything>" is the login of that account.
    private static let testLogin: @Sendable (LiveLogin, VisitorKey, LiveHostKeys) async -> LiveAccount? = { login, _, _ in
        let parts = login.code.split(separator: "-", maxSplits: 3).map(String.init)
        guard parts.count >= 3, parts[0] == "test" else { return nil }
        return LiveAccount(id: parts[1], name: parts[2])
    }

    static func start(_ live: LiveController, state: AppState) {
        if UserDefaults.standard.bool(forKey: "liveTestRecord") {
            Task {
                try? await Task.sleep(for: .seconds(2))
                state.record(.display(CGMainDisplayID()))
            }
        }
        guard let server = UserDefaults.standard.string(forKey: "liveTestServer")
            .flatMap(URL.init) else { return }
        Task {
            var answer: Any = NSNull()
            while true {
                var request = URLRequest(url: server)
                request.httpMethod = "POST"
                request.httpBody = try? JSONSerialization.data(
                    withJSONObject: ["state": describe(live, state), "answer": answer])
                answer = NSNull()
                if let (data, _) = try? await URLSession.shared.data(for: request),
                   let command = String(data: data, encoding: .utf8), !command.isEmpty {
                    answer = perform(command, live, state) ?? NSNull()
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private static func describe(_ live: LiveController, _ state: AppState) -> [String: Any] {
        ["phase": "\(state.phase)", "paused": state.isUserPaused, "enabled": live.isEnabled,
         "session": live.status != nil, "relays": live.status?.relays ?? 0,
         "encoding": live.status?.isEncoding ?? false,
         "waiting": live.status?.waiting.map(\.code) ?? [],
         "viewers": live.status?.viewers.map(\.code) ?? [],
         "door": live.status?.knocking ?? 0,
         "allowed": live.alwaysAllowed.values.sorted()]
    }

    private static func perform(_ command: String, _ live: LiveController, _ state: AppState) -> Any? {
        let words = command.split(separator: " ").map(String.init)
        let viewer = live.status?.viewers.first { $0.code == words.last }
        let waiting = live.status?.waiting.first { $0.code == words.last }
        switch words[0] {
        case "record": state.record(.display(CGMainDisplayID()))
        case "record-as-agent":
            state.perform(.start(.capture(.display(CGMainDisplayID()))), origin: .agent(.claudeCode))
        case "pause", "resume": state.togglePause()
        case "stop": state.stopRecording()
        case "on": live.setEnabled(true)
        case "off": live.setEnabled(false)
        case "permanent": return live.permanentLink
        case "link": return live.recordingLink()
        case "reset": live.resetPermanentLink()
        case "allow": if let waiting { live.allow(waiting.visitor) }
        case "kick": if let viewer { live.kick(viewer.visitor, account: viewer.account) }
        case "kick-and-stop":
            if let viewer { live.kick(viewer.visitor, account: viewer.account) }
            state.stopRecording()
        case "pause-broadcast": live.setPaused(true)
        case "resume-broadcast": live.setPaused(false)
        case "pause-viewer": if let viewer { live.setPaused(true, for: viewer.visitor) }
        case "resume-viewer": if let viewer { live.setPaused(false, for: viewer.visitor) }
        case "reset-broadcast": return live.reset()
        case "viewers": return live.status?.viewers.map { "\($0)" }
        case "stop-sharing": live.stopSharing()
        case "allow-always": if let waiting { live.allow(waiting.visitor, always: true) }
        case "forget": live.alwaysAllowed.keys.forEach { live.forget(account: $0) }
        default: return "unknown"
        }
        return "ok"
    }
}
#endif
