import Foundation

/// How this copy of screc was obtained. App Store builds carry a receipt;
/// anything else was built from source (or downloaded directly), which is
/// where pointing at the repository and the tip jar makes sense.
enum BuildFlavor {
    /// The semantic version, from MARKETING_VERSION in project.yml.
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        as? String ?? "—"

    /// The branch it was built from, none for main, and the commit (tools/version.sh).
    static let branch = stamp("ScrecBranch")
    static let commit = stamp("ScrecCommit")

    private static func stamp(_ key: String) -> String? {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// "1.1.120", or "1.1.120 (feature/x)".
    static let versionAndBranch = version + (branch.map { " (\($0))" } ?? "")

    /// PLACEHOLDER — not linked from anywhere yet, deliberately: the real URL
    /// contains the numeric app id, which only exists once the App Store
    /// Connect record does. Fill it in and wire up a "Rate screc" link then
    /// (docs/APPSTORE.md §6).
    static let appStoreURL = URL(string: "https://apps.apple.com/app/screc")!
    static let siteURL = URL(string: "https://screc.app")!
    static let privacyURL = URL(string: "https://screc.app/privacy")!
    static let repositoryURL = URL(string: "https://github.com/kleinzeug/screc")!
    static let coffeeURL = URL(string: "https://www.buymeacoffee.com/holzschneider")!

    static var isAppStoreBuild: Bool {
        // Mac App Store copies carry Contents/_MASReceipt/receipt. Checking
        // the path directly avoids the deprecated appStoreReceiptURL.
        let receipt = Bundle.main.bundleURL
            .appendingPathComponent("Contents/_MASReceipt/receipt")
        return FileManager.default.fileExists(atPath: receipt.path)
    }

    /// Self-compiled or direct download: show the source and support links.
    static var showsSourceLinks: Bool { !isAppStoreBuild }
}
