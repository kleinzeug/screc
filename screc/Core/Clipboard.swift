import AppKit

/// The only way screc writes to the clipboard.
@MainActor
enum Clipboard {
    /// Clipboard managers keep no record of what is marked as secret.
    static func copy(_ text: String, isSecret: Bool = false) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if isSecret {
            pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        }
    }

    private static let pasteboard: NSPasteboard = {
        #if DEBUG
        // Test builds have an identity of their own, and leave the user's clipboard alone.
        if Bundle.main.bundleIdentifier != "app.screc" {
            return NSPasteboard(name: .init("app.screc.test-clipboard"))
        }
        #endif
        return .general
    }()

    #if DEBUG
    /// Nil if it is the user's.
    static var debugContents: String? {
        pasteboard.name == .general ? nil : pasteboard.string(forType: .string) ?? ""
    }
    #endif
}
