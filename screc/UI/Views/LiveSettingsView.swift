import SwiftUI

/// Settings › Broadcast. Applies at once, like the agents' section: whoever takes
/// back a link or a permission does not mean “after Apply”.
struct LiveSettingsSection: View {
    @EnvironmentObject private var live: LiveController
    @State private var limit = Prefs.liveViewerLimit
    @State private var showsStills = Prefs.liveShowsStills
    @State private var format = Self.savedFormat
    @State private var asksForReset = false
    @State private var isCopied = false
    /// Initially open, for pictures.
    var showsEverything = false

    var body: some View {
        Section("Broadcast") {
            Toggle("Let people watch recordings live", isOn: Binding(
                get: { live.isEnabled }, set: { live.setEnabled($0) }))
            caption("While you record, people with a link can watch in their browser. Picture and sound go directly from this Mac to them, so everyone who gets in learns your internet address. Public relay servers and a server of Cloudflare help to connect: they see your internet address, but not what you stream. If your router allows it, screc opens a port there for each viewer, for as long as they watch. Without a recording screc connects to nothing.")
            if live.isEnabled {
                link
                BroadcastNameRow()
                preview
                viewers
                AllowedAccounts(isExpanded: showsEverything)
                TURNSettings(saved: live.turn, isExpanded: showsEverything)
            }
            caption("Changes in this section apply immediately — Revert and Cancel do not undo them. Switching it off during a recording disconnects everyone; the recording goes on.")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var link: some View {
        LabeledContent("Broadcast Link") {
            HStack(spacing: 8) {
                // Its end tells a new link from the old one. The whole is a key.
                if let link = live.permanentLink {
                    Text(verbatim: "screc.app/live #…\(link.suffix(6))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .help("The last characters of the link")
                }
                Button(isCopied ? "Copied" : "Copy") {
                    guard let link = live.permanentLink else { return }
                    Clipboard.copy(link)
                    isCopied = true
                }
                .task(id: isCopied) {
                    guard isCopied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    isCopied = false
                }
                Button("Generate New Link…") { asksForReset = true }
                    .alert("Replace the Broadcast Link?", isPresented: $asksForReset) {
                        Button("Generate New Link", role: .destructive) {
                            live.resetPermanentLink()
                            isCopied = false
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The old link stops working for good and whoever is watching through it is disconnected. Everybody needs the new link, also the accounts you always allow.")
                    }
            }
            .controlSize(.small)
        }
        caption("For people who come back: it works for this and every future recording. Whoever opens it gives a name and asks to be let in, and you decide. For a link that is good for one recording only, use the broadcast menu in the menu bar.")
    }

    @ViewBuilder private var preview: some View {
        Toggle("Blurred preview before you allow someone", isOn: $showsStills)
            .onChange(of: showsStills) {
                UserDefaults.standard.set(showsStills, forKey: DefaultsKey.liveShowsStills)
            }
        caption("Until you let them in, people see a few blurred spots of color of what you record, 32 by 18 pixels, renewed every few seconds. Nothing can be read in it.")
    }

    @ViewBuilder private var viewers: some View {
        Stepper(value: $limit, in: 1...20) {
            LabeledContent("Viewers at the same time", value: "\(limit)")
        }
        .onChange(of: limit) { live.setViewerLimit(limit) }
        caption("With \(limit == 1 ? "one viewer" : "\(limit) viewers") at the saved recording format this takes about \(LiveUpload.text(LiveUpload.needed(viewers: limit, video: format.video, audio: format.audio))) of your upload. If there is less, the stream gets worse, never the recording.")
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in
                    let saved = Self.savedFormat
                    if saved != format { format = saved }
                }
    }

    /// What the next recording will use, in bits per second.
    private struct Format: Equatable { var video, audio: Int }
    private static var savedFormat: Format {
        let config = PresetLibrary.currentConfig
        let hasSound = Prefs.captureSystemAudio || Prefs.micEnabled
        return Format(video: config.encodedVideoBitrate,
                      audio: hasSound ? OpusEncoder.bitrate(channels: config.audioChannels) : 0)
    }
}

private struct AllowedAccounts: View {
    @EnvironmentObject private var live: LiveController
    @State var isExpanded = false

    var body: some View {
        if live.alwaysAllowed.isEmpty {
            LabeledContent("People you always allow", value: "Nobody yet")
        } else {
            DisclosureGroup("People you always allow (\(live.alwaysAllowed.count))", isExpanded: $isExpanded) {
                ForEach(live.allowedAccounts, id: \.id) { account in
                    let name = account.name.isEmpty ? "No name" : account.name
                    HStack(spacing: 8) {
                        Text(verbatim: name).lineLimit(1)
                        LiveIdentity(code: "", account: account)
                        Spacer()
                        Button("Remove") { live.forget(account: account.id) }
                            .controlSize(.small)
                            .accessibilityLabel("Remove \(name)")
                            .help("They have to ask again next time. Whoever is watching stays.")
                    }
                }
            }
        }
    }
}

private struct TURNSettings: View {
    @EnvironmentObject private var live: LiveController
    @State private var input: TURNInput
    @State private var saved: LiveStore.TURN?
    @State private var isExpanded: Bool

    init(saved: LiveStore.TURN?, isExpanded: Bool) {
        _saved = State(initialValue: saved)
        _input = State(initialValue: TURNInput(saved))
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            caption("Only needed if people cannot connect, for instance from a company network. A TURN server, your own or a rented one, then passes on the encrypted stream.")
            TextField("Server", text: $input.server, prompt: Text(verbatim: "turn.example.com:3478").foregroundStyle(.tertiary))
            if let problem = input.problem {
                Text(problem.text)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("User", text: $input.user)
            SecureField("Password", text: $input.password)
            Toggle("Viewers may use it, too", isOn: $input.isShared)
            caption("Helps if their network is the one in the way. Everyone you let in then receives the user name and password.")
            HStack(spacing: 8) {
                Text("Applies from the next recording on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if saved != nil {
                    Button("Remove") { save(nil) }
                }
                Button("Save") { save(input.turn) }
                    .disabled(input.turn == nil || input.turn == saved)
            }
            .controlSize(.small)
        } label: {
            LabeledContent("TURN server", value: saved?.host ?? "None")
        }
        .autocorrectionDisabled()
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
    }

    private func save(_ turn: LiveStore.TURN?) {
        live.setTURN(turn)
        saved = turn
        input = TURNInput(turn)
    }
}
