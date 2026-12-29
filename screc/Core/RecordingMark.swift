import Foundation

/// Tells the files screc has recorded from others in the same folder, which can
/// be any folder of the user's. Agents are offered only the former.
///
/// The mark is an extended attribute: it stays with a file that is renamed or
/// moved, and is not on one that takes its place.
enum RecordingMark {
    static let name = "app.screc.recording"

    /// Recordings from before have no mark and are told by other signs. Those
    /// are weaker, so they do not count for anything newer.
    static let since: Date = {
        let key = DefaultsKey.recordingsMarkedSince
        if let since = UserDefaults.standard.object(forKey: key) as? Date { return since }
        let now = Date()
        UserDefaults.standard.set(now, forKey: key)
        return now
    }()

    static func set(on url: URL) {
        guard setxattr(url.path, name, "1", 1, 0, XATTR_NOFOLLOW) != 0 else { return }
        // Some volumes have no attributes. Agents then get the file only while
        // it is among the recent recordings.
        Log.store.notice("recording not marked: \(String(cString: strerror(errno)), privacy: .public)")
    }

    /// In doubt, no.
    static func isRecording(_ url: URL, since: Date = since,
                            timeZone: TimeZone = .current) -> Bool {
        // Not a link: it could lead anywhere.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return false }
        if attribute(name, of: url) != nil { return true }
        guard let created = attributes[.creationDate] as? Date, created < since else { return false }
        return isOlderRecording(url, created: created, timeZone: timeZone)
    }

    // MARK: - From before there was a mark

    private static func isOlderRecording(_ url: URL, created: Date, timeZone: TimeZone) -> Bool {
        // macOS notes on every file of a sandboxed app who wrote it. screc also
        // writes GIFs made from other people's videos, but only its own movies.
        if url.pathExtension.lowercased() == "mp4",
           let quarantine = attribute("com.apple.quarantine", of: url),
           quarantine.split(separator: ";", omittingEmptySubsequences: false).dropFirst(2).first
            == "screc" { return true }
        return hasOwnName(url, created: created, timeZone: timeZone)
    }

    /// The standard name, with the time the recording began. The file was
    /// created then or when the recording was over.
    private static func hasOwnName(_ url: URL, created: Date, timeZone: TimeZone) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent
        guard let match = name.wholeMatch(of: /screc-(\d{8}-\d{6})(-\d{1,3})?/) else { return false }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = "yyyyMMdd-HHmmss"
        guard let began = format.date(from: String(match.1)) else { return false }
        return (-2...24 * 3600).contains(created.timeIntervalSince(began))
    }

    private static func attribute(_ name: String, of url: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = getxattr(url.path, name, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        return count < 0 ? nil : String(decoding: bytes.prefix(count), as: UTF8.self)
    }
}
