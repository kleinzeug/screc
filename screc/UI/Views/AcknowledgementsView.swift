import SwiftUI

struct AcknowledgementsButton: View {
    @State private var isShown = false

    var body: some View {
        Button("Acknowledgements…") { isShown = true }
            .controlSize(.small)
            .sheet(isPresented: $isShown) { AcknowledgementsView() }
    }
}

/// The software by others inside screc, with the licences that have to come along.
struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var components = Acknowledgement.bundled
    @State var selection: String?

    private var selected: Acknowledgement? {
        components.first { $0.id == selection } ?? components.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(components, selection: Binding(
                    get: { selected?.id }, set: { selection = $0 })) { component in
                        Text(verbatim: component.name)
                    }
                    .frame(width: 160)
                Divider()
                if let selected { detail(selected) }
            }
            Divider()
            HStack {
                Text("screc contains this software by others. Thank you!")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 620, height: 460)
    }

    private func detail(_ component: Acknowledgement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: component.name).font(.headline)
                Text(verbatim: "\(component.version) · \(component.licence)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Link("Source code", destination: component.source)
                    .font(.caption)
            }
            ScrollView {
                Text(verbatim: component.text)
                    .font(.system(size: 9, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Another licence starts at its beginning.
            .id(component.id)
        }
        .padding(12)
    }
}
