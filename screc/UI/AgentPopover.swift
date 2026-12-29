import SwiftUI

/// What a click on the agents' zone of the status item opens.
@MainActor
final class AgentPopover {
    private let agents: AgentController
    private let popover = StatusPopover<AgentPopoverContent>()
    /// Those that were watching when it was opened stay in it, so that
    /// *Disconnect* does not vanish under the pointer.
    private var tools: [AgentTool] = []

    init(agents: AgentController) { self.agents = agents }

    var isShown: Bool { popover.isShown }
    func wasShown(at click: NSEvent) -> Bool { popover.wasShown(at: click) }

    func show(at rect: NSRect, of view: NSView) {
        close()
        tools = agents.watching
        guard !tools.isEmpty || agents.openQuestions > 0 else { return }
        popover.show(content, at: rect, of: view)
    }

    func close() { popover.close() }

    /// Who is watching, or what is asked, may have changed.
    func refresh() {
        guard isShown else { return }
        for tool in agents.watching where !tools.contains(tool) { tools.append(tool) }
        tools.removeAll { agents.pairings.pairing(of: $0) == nil }
        guard !tools.isEmpty || agents.openQuestions > 0 else { return close() }
        popover.update(content)
    }

    private var content: AgentPopoverContent {
        AgentPopoverContent(
            tools: tools, watching: agents.watching, questions: agents.openQuestions,
            disconnect: { [weak self] in self?.disconnect($0) },
            answer: { [weak self] in self?.answer() })
    }

    func disconnect(_ tool: AgentTool) {
        agents.disconnect(tool)
        refresh()
    }

    func answer() {
        close()
        agents.focusQuestions()
    }

    #if DEBUG
    var debugRows: [String] { isShown ? content.rows : [] }
    #endif
}

struct AgentPopoverContent: View {
    var tools: [AgentTool]
    var watching: [AgentTool]
    var questions: Int
    var disconnect: (AgentTool) -> Void
    var answer: () -> Void

    private func text(_ tool: AgentTool) -> String {
        "\(tool.label) \(watching.contains(tool) ? "is watching" : "was watching")"
    }

    private var questionText: String { "Agent Questions (\(questions))" }

    var rows: [String] { tools.map(text) + (questions > 0 ? [questionText] : []) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(tools, id: \.self) { tool in
                HStack(spacing: 16) {
                    Label(text(tool), systemImage: "sparkles")
                    Spacer(minLength: 0)
                    Button("Disconnect") { disconnect(tool) }
                        .accessibilityLabel("Disconnect \(tool.label)")
                        .help("\(tool.label) needs a new setup afterwards")
                }
            }
            if questions > 0 {
                if !tools.isEmpty { Divider() }
                Button(questionText, action: answer)
            }
        }
        .controlSize(.small)
        .padding(12)
        .fixedSize()
    }
}
