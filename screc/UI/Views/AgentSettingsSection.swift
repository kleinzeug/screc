import SwiftUI

/// Settings › AI Agents. Applies at once, like the hotkeys: a token that was
/// copied, or taken back, cannot wait for Apply.
struct AgentSettingsSection: View {
    @EnvironmentObject private var agents: AgentController
    @State private var asksForPort = false
    @State private var newPort = ""

    var body: some View {
        Section("AI Agents") {
            Toggle("Allow AI agents to use screc", isOn: Binding(
                get: { agents.isEnabled }, set: { agents.setEnabled($0) }))
            Text("Connected tools can start and stop recordings, read your recordings, see the names of open windows and show you messages. What they read is sent to their provider (Anthropic or OpenAI). The menu bar always shows when screc is recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
            problem
            ForEach(AgentTool.allCases, id: \.self) { AgentToolRow(tool: $0) }
            if suggestsFolder {
                Text("Agents may not be able to open files in screc's temporary storage and download them instead. A custom folder under Storage makes that easier.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Changes in this section apply immediately — Revert and Cancel do not undo them.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var validPort: UInt16? {
        UInt16(newPort.trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 1024 ? $0 : nil }
    }

    private var suggestsFolder: Bool {
        RecordingStore.isSandboxed && Prefs.storageChoice == "tmp" && agents.isEnabled
            && !agents.pairings.all.isEmpty
    }

    @ViewBuilder private var problem: some View {
        switch agents.status {
        case .portInUse(let port):
            HStack(spacing: 8) {
                errorText("Port \(String(port)) is used by another app.")
                Spacer()
                Button("Try Again") { agents.applySetting() }
                Button("Change Port…") {
                    newPort = String(port)
                    asksForPort = true
                }
                .alert("Change Port", isPresented: $asksForPort) {
                    TextField("Port", text: $newPort)
                    Button("Change") { if let port = validPort { agents.changePort(to: port) } }
                        .disabled(validPort == nil)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("A number from 1024 to 65535. Tools that are already connected look for screc at the old port and need a new setup afterwards.")
                }
            }
            .controlSize(.small)
        case .failed(let message):
            HStack(spacing: 8) {
                errorText("Agents cannot connect: \(message)")
                Spacer()
                Button("Try Again") { agents.applySetting() }
            }
            .controlSize(.small)
        case .off, .starting, .on:
            EmptyView()
        }
    }

    private func errorText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AgentToolRow: View {
    let tool: AgentTool
    @EnvironmentObject private var agents: AgentController

    var body: some View {
        // The first call of a tool, and how long ago the last one was, come
        // from outside.
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            row(pairing: agents.pairings.pairing(of: tool), now: timeline.date)
        }
    }

    private func row(pairing: AgentPairings.Pairing?, now: Date) -> some View {
        // Until the tool has called, for as long as the setup can be copied.
        let setup = pairing?.lastUsed == nil ? agents.setups[tool] : nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tool.label)
                    .frame(width: 90, alignment: .leading)
                status(pairing, now: now)
                Spacer()
                if pairing == nil {
                    Button("Connect…") { connect() }
                        .disabled(agents.status != .on)
                        .help("Copies commands for Terminal that connect \(tool.label)")
                } else if setup == nil {
                    Button("Disconnect") { agents.disconnect(tool) }
                    Menu {
                        Button("New Setup…") { connect() }
                            .disabled(agents.status != .on)
                        Button("Copy Skill Only") { Self.copy(AgentSetupText.bundledSkill) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("More for \(tool.label)")
                }
            }
            if let setup {
                hint("Copied. Paste it into Terminal and press Return.") {
                    Button("Copy Again") { Self.copy(setup, isSecret: true) }
                    Button("Copy Skill Only") { Self.copy(AgentSetupText.bundledSkill) }
                    Button("Cancel") { agents.cancelSetup(of: tool) }
                }
            } else if pairing == nil, agents.disconnected.contains(tool) {
                hint("\(tool.label) can no longer use screc. To remove it there as well:") {
                    Button("Copy Command") { Self.copy(AgentSetupText.removal(of: tool)) }
                }
            }
        }
    }

    private func connect() { Self.copy(agents.connect(tool), isSecret: true) }

    private func status(_ pairing: AgentPairings.Pairing?, now: Date) -> some View {
        let isUsable = agents.status == .on
        let (text, color): (String, Color?) = switch pairing {
        case nil: ("Not connected", nil)
        case _? where !agents.isEnabled: ("Connected, but access is off", nil)
        case _? where !isUsable: ("Cannot reach screc", nil)
        case let pairing?:
            if let used = pairing.lastUsed {
                ("Connected · used \(Self.ago(used, now: now))", .green)
            } else {
                ("Waiting for \(tool.label)…", .orange)
            }
        }
        return HStack(spacing: 5) {
            // Filled or empty, so that the colour is not needed.
            Image(systemName: color == nil ? "circle" : "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(color ?? .secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// `lastUsed` is only kept to the minute.
    private static func ago(_ date: Date, now: Date) -> String {
        now.timeIntervalSince(date) < 120 ? "just now"
            : date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    private func hint(_ text: String, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8, content: buttons)
                .controlSize(.small)
        }
    }

    /// Clipboard managers keep no record of what is marked as secret.
    private static func copy(_ text: String, isSecret: Bool = false) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if isSecret {
            pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        }
    }
}
