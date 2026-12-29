import SwiftUI

/// Who watches the live stream and who wants to, with everything that can be done
/// about it.
struct ViewersPopoverContent: View {
    enum Action {
        case allow(LiveProtocol.Visitor), allowAlways(LiveProtocol.Visitor)
        case deny(LiveProtocol.Visitor), kick(LiveProtocol.Visitor)
        case copyRecordingLink, copyPermanentLink, stopSharing
    }

    var rows: [LiveVisitorList.Row]
    /// Who has the page open and has not said who they are.
    var atDoor = 0
    /// Not after *Stop Sharing*, until the next recording.
    var isPermanentLinkOpen: Bool
    var isSharing: Bool
    var perform: (Action) -> Void

    private static let rowHeight: CGFloat = 26
    /// More have to be scrolled to.
    private static let maxRows = 9

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if rows.isEmpty {
                Text(isSharing ? "Nobody is watching." : "Sharing has been stopped.")
                    .foregroundStyle(.secondary)
            } else if rows.count > Self.maxRows {
                ScrollView { list }
                    // One that is always visible would cover the buttons.
                    .scrollIndicators(.never)
                    // Half a row more shows that there is something below.
                    .frame(height: (CGFloat(Self.maxRows) + 0.5) * Self.rowHeight)
            } else {
                list
            }
            if isSharing, atDoor > 0 {
                note(atDoor == 1 ? "1 person is at the door: they have opened the link and not asked yet."
                    : "\(atDoor) people are at the door: they have opened the link and not asked yet.")
            }
            if rows.contains(where: { $0.state == .waiting && $0.account == nil }) {
                note("People choose their names themselves. If in doubt, ask for the code: they see it on their page.")
            }
            Divider()
            HStack(spacing: 8) {
                Button("Copy Link for This Recording") { perform(.copyRecordingLink) }
                Button("Copy Live Streaming Link") { perform(.copyPermanentLink) }
                    .disabled(!isPermanentLinkOpen)
                    .help("The permanent link, for this and all future recordings")
            }
            if isSharing {
                Button("Stop Sharing", role: .destructive) { perform(.stopSharing) }
                    .help("Disconnects everyone and closes both links. The recording goes on.")
            }
            if !isPermanentLinkOpen {
                note("The permanent live link works again from the next recording on.")
            }
        }
        .controlSize(.small)
        .padding(12)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Text(verbatim: Self.name(row))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(Text(verbatim: Self.name(row)))
                    LiveIdentity(code: row.code, account: row.account)
                    Spacer(minLength: 0)
                    controls(row)
                        .fixedSize()
                }
                .frame(height: Self.rowHeight)
            }
        }
    }

    static func name(_ row: LiveVisitorList.Row) -> String {
        row.name.isEmpty ? "No name" : row.name
    }

    @ViewBuilder private func controls(_ row: LiveVisitorList.Row) -> some View {
        switch row.state {
        case .waiting:
            Button("Deny") { perform(.deny(row.visitor)) }
                .accessibilityLabel("Deny \(Self.name(row))")
                .help("They cannot ask again during this recording")
            if row.account != nil {
                Button("Always Allow") { perform(.allowAlways(row.visitor)) }
                    .accessibilityLabel("Always allow \(Self.name(row))")
                    .help("This Discord account need not ask in future recordings either")
            }
            Button("Allow") { perform(.allow(row.visitor)) }
                .help("For this recording")
                .accessibilityLabel("Allow \(Self.name(row))")
        case .connected(_, let since):
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                remark(Self.duration(ProcessInfo.processInfo.systemUptime - since))
                    .monospacedDigit()
            }
            Button("Kick") { perform(.kick(row.visitor)) }
                .accessibilityLabel("Kick \(Self.name(row))")
                .help("They cannot come back during this recording")
        case .connecting: remark("Connecting…")
        case .denied: remark("Denied")
        case .kicked: remark("Kicked")
        case .left: remark("Gone")
        }
    }

    private func remark(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(.secondary)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let duration = Duration.seconds(max(seconds, 0).rounded(.down))
        return duration.formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }
}
