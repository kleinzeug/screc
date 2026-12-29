import SwiftUI

/// All cards, below each other.
struct AgentCardStack: View {
    static let width: CGFloat = 344

    @ObservedObject var center: AgentCardCenter
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 8) {
                ForEach(center.cards) { card in
                    AgentCardView(card: card, center: center)
                        .transition(reducesMotion ? .opacity
                            : .move(edge: .trailing).combined(with: .opacity))
                }
                if center.hiddenCount > 0 || center.isExpanded {
                    Button(center.isExpanded ? "Show less" : "\(center.hiddenCount) more") {
                        center.isExpanded.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
                }
            }
            .padding(12)
            .animation(.easeOut(duration: 0.2), value: center.cards.map(\.id))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                center.contentChanged(height: $0)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: Self.width)
    }
}

/// One card. The header always says whose it is, and everything the agent
/// wrote is plain text, so that no card can pass for a system dialog.
struct AgentCardView: View {
    let card: AgentCards.Card
    @ObservedObject var center: AgentCardCenter
    @State private var isHovered = false

    private var isListening: Bool { center.listening.contains(card.tool) }
    private var isReplying: Bool { center.replyingTo == card.id }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            symbol
                .frame(width: 18, height: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                header
                Text(verbatim: card.title)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !card.text.isEmpty {
                    Text(verbatim: card.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(card.state == .question || isHovered ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let progress = card.progress {
                    ProgressView(value: progress)
                        .controlSize(.small)
                        .accessibilityLabel("Progress")
                }
                if card.isStale { note("No longer updated") }
                if card.state == .question { question }
                if card.state.isFinished { reply }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background {
            // The shadow of the outline alone; on the whole card, every letter
            // would cast one.
            shape.fill(.regularMaterial)
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .overlay(shape.strokeBorder(.separator))
        .onHover { inside in
            isHovered = inside
            if inside { center.hovered.insert(card.id) } else { center.hovered.remove(card.id) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.tool.label), \(card.state.spokenName)")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    @ViewBuilder private var symbol: some View {
        switch card.state {
        case .working:
            if card.progress == nil, !card.isStale {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "hourglass").foregroundStyle(.secondary)
            }
        case .question:
            Image(systemName: "questionmark.bubble.fill").foregroundStyle(.blue)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Text("\(card.tool.label) · via screc")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Button { center.dismiss(card.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
    }

    @ViewBuilder private var question: some View {
        if !card.buttons.isEmpty {
            // Below each other if they do not fit side by side.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons(fill: false) }
                VStack(spacing: 6) { buttons(fill: true) }
            }
            .padding(.top, 4)
        }
        if card.hasTextField { field(placeholder: card.placeholder ?? "Your answer", focuses: false) }
        if !isListening {
            note("\(card.tool.label) is not waiting right now. Your answer will be kept.")
        }
    }

    private func buttons(fill: Bool) -> some View {
        ForEach(Array(card.buttons.enumerated()), id: \.element) { index, label in
            Button { center.answer(card.id, button: label) } label: {
                Text(verbatim: label).lineLimit(1).frame(maxWidth: fill ? .infinity : nil)
            }
            // Only in the card that has the keyboard; there may be others.
            .keyboardShortcut(center.typingIn == card.id
                ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command) : nil)
            .help("⌘\(index + 1)")
        }
    }

    @ViewBuilder private var reply: some View {
        if isReplying {
            field(placeholder: "Reply to \(card.tool.label)", focuses: true)
        } else if isListening, isHovered {
            Button("Reply…") { center.replyingTo = card.id }
                .controlSize(.small)
                .padding(.top, 2)
        }
    }

    private func field(placeholder: String, focuses: Bool) -> some View {
        HStack(spacing: 6) {
            AgentTextField(text: Binding(get: { center.drafts[card.id] ?? "" },
                                         set: { center.drafts[card.id] = $0 }),
                           placeholder: placeholder, focuses: focuses,
                           onFocus: { center.startTyping(in: card.id) },
                           onSend: { center.answer(card.id) }, onCancel: { center.stopTyping() })
            Button { center.answer(card.id) } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .disabled((center.drafts[card.id] ?? "").allSatisfy(\.isWhitespace))
            .accessibilityLabel("Send")
        }
        .padding(.top, 4)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A text field that gives its panel the keyboard when it is clicked, and only
/// then.
struct AgentTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    /// The user has just asked for the field, so it may start out active.
    let focuses: Bool
    let onFocus: () -> Void
    let onSend: () -> Void
    let onCancel: () -> Void

    /// More than any answer needs, and little enough for a tool result.
    private static let maxLength = 2000

    final class Field: NSTextField {
        var onFocus: () -> Void = {}

        override func mouseDown(with event: NSEvent) {
            onFocus()
            super.mouseDown(with: event)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(placeholder)
        if focuses {
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                field.onFocus()
                window.makeFirstResponder(field)
            }
        }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.onFocus = onFocus
        field.placeholderString = placeholder
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AgentTextField
        init(_ parent: AgentTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if field.stringValue.count > AgentTextField.maxLength {
                field.stringValue = String(field.stringValue.prefix(AgentTextField.maxLength))
            }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): parent.onSend()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            default: return false
            }
            return true
        }
    }
}
