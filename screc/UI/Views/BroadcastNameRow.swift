import SwiftUI

/// Settings: the broadcaster's own name for the permanent link. Applies at once. Needs a
/// `LiveController` in the environment, and only belongs on screen while that is enabled.
struct BroadcastNameRow: View {
    @EnvironmentObject private var live: LiveController
    @State private var text = ""
    @State private var state = Look.none
    @State private var isCopied = false
    @State private var asksToRemove = false

    private enum Look: Equatable {
        case none, checking, available, taken, unknown, saving
        case problem(LiveName.Problem)
    }

    private var name: String { LiveName.cleaned(text) }
    private var isSaved: Bool { name == live.broadcastName }

    var body: some View {
        LabeledContent("Your name") {
            HStack(spacing: 6) {
                Text(verbatim: "screc.app/live/").foregroundStyle(.secondary)
                TextField("Your name", text: $text, prompt: Text("optional").foregroundStyle(.tertiary))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(width: 150)
                    .autocorrectionDisabled()
                    .onSubmit(save)
                if isSaved {
                    Button(isCopied ? "Copied" : "Copy") {
                        guard let link = live.nameLink else { return }
                        Clipboard.copy(link)
                        isCopied = true
                    }
                    .task(id: isCopied) {
                        guard isCopied else { return }
                        try? await Task.sleep(for: .seconds(1.5))
                        isCopied = false
                    }
                    Button("Remove…") { asksToRemove = true }
                        .alert("Remove the name?", isPresented: $asksToRemove) {
                            Button("Remove", role: .destructive) {
                                live.removeName()
                                text = ""
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Its address stops working, and somebody else can take the name. The link itself still works.")
                        }
                } else if !name.isEmpty {
                    Button("Use Name", action: save).disabled(state != .available)
                }
            }
            .controlSize(.small)
        }
        .onAppear { text = live.broadcastName ?? "" }
        .task(id: name) { await check() }
        remark
    }

    @ViewBuilder private var remark: some View {
        let (words, color): (LocalizedStringKey, Color) = switch state {
        case .none where isSaved: ("Leads to your broadcast link. People still ask to be let in.", .secondary)
        case .none: ("An address that is easy to remember, for the same link. Anyone who knows or guesses it can ask to watch.", .secondary)
        case .checking: ("Checking…", .secondary)
        case .saving: ("Saving…", .secondary)
        case .available: ("This name is free.", .green)
        case .taken: ("Somebody else has this name.", .red)
        case .unknown: ("Could not check whether the name is free. Are you connected to the internet?", .orange)
        case .problem(.length): ("3 to 30 characters.", .secondary)
        case .problem(.characters): ("Only letters from a to z, digits and hyphens in between.", .red)
        case .problem(.reserved): ("This name cannot be used.", .red)
        }
        Text(words).font(.caption).foregroundStyle(color)
    }

    private func check() async {
        let name = name
        guard !name.isEmpty, !isSaved else { return state = .none }
        if let problem = LiveName.problem(name) { return state = .problem(problem) }
        state = .checking
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled else { return }
        let answer = await live.look(forName: name)
        guard !Task.isCancelled else { return }
        state = switch answer {
        case .available, .mine: .available
        case .taken: .taken
        case .unknown: .unknown
        }
    }

    private func save() {
        guard state == .available else { return }
        let name = name
        state = .saving
        Task {
            let result = await live.setName(name)
            guard name == self.name else { return }
            state = switch result {
            case .done: .none
            case .taken: .taken
            case .unreachable: .unknown
            }
        }
    }
}
