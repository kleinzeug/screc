import CryptoKit
import Foundation
import Security

/// Recordings live in /tmp/screc by default: macOS wipes /private/tmp at boot
/// and a daily tmp_cleaner daemon removes stale files, so disk space frees
/// itself. The sandboxed (App Store) build cannot reach /tmp — it uses the
/// container's temporary directory instead and re-creates the boot-wipe
/// semantics itself by deleting recordings from before the current boot at
/// launch. The recents list is persisted in UserDefaults and validated
/// against disk, since the files can vanish underneath us by design.
@MainActor
final class RecordingStore {
    struct Recording: Codable, Equatable {
        var path: String
        var date: Date
        var bytes: Int64
        /// Put together at launch from what a crash left behind. Optional so
        /// that lists written by older builds still decode.
        var recovered: Bool?
        /// `fileID(for:)` when it was added, and the run that produced it.
        var fileID: String?
        var recordingID: String?
        var details: RecordingDetails?

        var url: URL { URL(fileURLWithPath: path) }
        var name: String { url.lastPathComponent }
    }

    /// True in the sandboxed (App Store) build, read from this binary's own
    /// signed entitlements.
    ///
    /// NOT from the environment: `APP_SANDBOX_CONTAINER_ID` is absent and
    /// `HOME` is un-redirected even in a genuinely sandboxed build (verified
    /// 2026-07-29), and guessing wrong here would point recordings at /tmp,
    /// which the sandbox refuses — every recording would fail.
    static let isSandboxed: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.security.app-sandbox" as CFString, nil)
        else { return false }
        return (value as? NSNumber)?.boolValue ?? false
    }()

    /// Resolved from settings: the self-cleaning temp location, ~/Movies/screc
    /// (self-built only — the sandbox offers no blanket Movies access), or a
    /// custom folder (bookmark-backed under the sandbox).
    static var directory: URL {
        switch Prefs.storageChoice {
        case "movies" where !isSandboxed:
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Movies/screc", isDirectory: true)
        case "custom":
            if let custom = customDirectory() { return custom }
            return temporaryDirectory
        default:
            return temporaryDirectory
        }
    }

    private static var temporaryDirectory: URL {
        isSandboxed
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("screc", isDirectory: true)
            : URL(fileURLWithPath: "/tmp/screc", isDirectory: true)
    }

    // MARK: Custom folder (security-scoped under the sandbox)

    /// Resolved once per launch; the security scope stays open for the
    /// process lifetime (recordings can land there at any time).
    private static var resolvedCustomDirectory: URL??

    static func customDirectory() -> URL? {
        if let cached = resolvedCustomDirectory { return cached }
        let url = resolveCustomDirectory()
        resolvedCustomDirectory = url
        return url
    }

    private static func resolveCustomDirectory() -> URL? {
        if let data = UserDefaults.standard.data(forKey: DefaultsKey.customStorageBookmark) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data,
                                  options: [.withSecurityScope],
                                  relativeTo: nil,
                                  bookmarkDataIsStale: &stale) {
                if stale, let fresh = try? url.bookmarkData(
                        options: [.withSecurityScope],
                        includingResourceValuesForKeys: nil, relativeTo: nil) {
                    UserDefaults.standard.set(fresh, forKey: DefaultsKey.customStorageBookmark)
                }
                if !url.startAccessingSecurityScopedResource() {
                    Log.store.notice("security scope not granted for \(url.path) — trying anyway")
                }
                return url
            }
            Log.store.error("custom-folder bookmark failed to resolve — falling back to the path")
        }
        let path = Prefs.customStoragePath
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Called by Settings when the user picks a folder: persist path (for
    /// display) + security-scoped bookmark (for access across relaunches in
    /// the sandbox — a bare path dies with the NSOpenPanel grant).
    static func rememberCustomFolder(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: DefaultsKey.customStoragePath)
        do {
            let bookmark = try url.bookmarkData(options: [.withSecurityScope],
                                                includingResourceValuesForKeys: nil,
                                                relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: DefaultsKey.customStorageBookmark)
        } catch {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.customStorageBookmark)
            Log.store.error("could not create folder bookmark: \(error.localizedDescription)")
        }
        resolvedCustomDirectory = nil
    }

    private static let maxEntries = 10

    private(set) var recordings: [Recording] = []

    /// The GIF currently being converted from an existing recording. (Files
    /// of a recording in progress live in its hidden buffer.) Excluded from the
    /// older-files scan so an unfinalized file can never be opened or cleared
    /// from the menu.
    var activeRecordingURL: URL?

    init() {
        Log.store.notice("""
            storage: sandboxed=\(Self.isSandboxed, privacy: .public) \
            choice=\(Prefs.storageChoice, privacy: .public) \
            dir=\(Self.directory.path, privacy: .public)
            """)
        // Before there can be a new recording.
        _ = RecordingMark.since
        purgePreBootFootage()
        purgePreBootRecordings()
        load()
        validate()
    }

    /// Sandbox stand-in for /tmp's boot wipe: recordings in the container's
    /// temp location that predate the current boot are deleted at launch.
    private func purgePreBootRecordings() {
        guard Self.isSandboxed, Prefs.storageChoice == "tmp",
              let boot = Self.bootDate() else { return }
        let extensions: Set<String> = ["mp4", "gif"]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: Self.directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])
        else { return }
        for url in entries where extensions.contains(url.pathExtension.lowercased()) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if modified < boot {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// The same for buffered footage, whatever location is selected now:
    /// otherwise a crash followed by a reboot would be recovered from storage
    /// that promises to forget.
    private func purgePreBootFootage() {
        guard Self.isSandboxed, let boot = Self.bootDate() else { return }
        for url in FootageSession.directories(in: Self.temporaryDirectory) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if modified < boot {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Footage buffers

    /// Starts buffering in the current storage location. It is remembered, so
    /// that recovery finds the footage even if the location changes first.
    static func makeFootageSession(manifest: FootageSession.Manifest) throws -> FootageSession {
        let storage = directory
        UserDefaults.standard.set(storage.path, forKey: DefaultsKey.lastFootageLocation)
        return try FootageSession(storage: storage, manifest: manifest)
    }

    /// Every buffer folder in the locations screc records to.
    static func footageDirectories() -> [URL] {
        footageLocations().flatMap(FootageSession.directories)
    }

    /// Lists as "recovered" what a crash left behind.
    func recoverFootage() async {
        await FootageRecovery.run(Self.footageDirectories()) { movie, session in
            let url = try place(movie.url, in: session.storage, date: session.manifest.started)
            add(url, recovered: true,
                details: .init(source: session.manifest.source,
                               ringSeconds: session.manifest.ringSeconds))
            Log.store.notice("recovered \(url.lastPathComponent, privacy: .public)")
        }
    }

    /// Told when recordings may have been deleted.
    var onFilesChange: (() -> Void)?

    /// Footage kept for the next ring recording goes with the file it became.
    private func dropFootageOfMissingFiles() {
        ParkedFootage.tidy(in: Self.footageLocations())
        onFilesChange?()
    }

    static func footageLocations() -> [URL] {
        var locations = [directory, temporaryDirectory]
        if let last = UserDefaults.standard.string(forKey: DefaultsKey.lastFootageLocation) {
            locations.append(URL(fileURLWithPath: last, isDirectory: true))
        }
        var seen = Set<String>()
        return locations.filter { seen.insert(resolvedPath($0.path)).inserted }
    }

    private static func bootDate() -> Date? {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &bootTime, &size, nil, 0) == 0,
              bootTime.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(bootTime.tv_sec))
    }

    var totalBytes: Int64 {
        recordings.reduce(0) { $0 + $1.bytes }
    }

    /// Moves a finished file out of its session folder to its final name.
    func place(_ file: URL, in directory: URL, date: Date) throws -> URL {
        let url = newOutputURL(in: directory, date: date, fileExtension: file.pathExtension)
        try FileManager.default.moveItem(at: file, to: url)
        return url
    }

    private func newOutputURL(in directory: URL, date: Date, fileExtension: String) -> URL {
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        let name = RecordingNames.make(pattern: Prefs.fileNamePattern, now: date)
        // Second recording within the same second: suffix instead of
        // colliding with the first.
        var url = directory.appendingPathComponent("\(name).\(fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(name)-\(counter).\(fileExtension)")
            counter += 1
        }
        return url
    }

    /// Re-read a file's size (e.g. after the GIF frame editor rewrote it).
    func updateBytes(for url: URL) {
        guard let index = recordings.firstIndex(where: { $0.path == url.path }) else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        recordings[index].bytes = (attributes?[.size] as? NSNumber)?.int64Value ?? recordings[index].bytes
        recordings[index].details?.seconds = nil
        persist()
    }

    /// Names a file for agents. Derived from the file, so that entries that
    /// scrolled out of the recents, or that an older build wrote, have one too.
    static func fileID(for url: URL) -> String {
        let path = resolvedPath(url.path)
        let created = (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate]
            as? Date
        let key = "\(path)|\(created?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(key.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Whether screc has recorded what is in the file now. An entry alone does
    /// not say so: the list also has GIFs made from other videos, and the user
    /// can put another file in a recording's place.
    func isRecording(_ entry: Recording) -> Bool {
        if RecordingMark.isRecording(entry.url) { return true }
        return (entry.recordingID != nil || entry.recovered == true)
            && entry.fileID == Self.fileID(for: entry.url)
    }

    /// `source`: the movie a GIF was made from later on.
    /// `replaced`: the recording this one took the place of.
    @discardableResult
    func add(_ url: URL, recovered: Bool = false, recordingID: String? = nil,
             convertedFrom source: URL? = nil, replacing replaced: URL? = nil,
             details: RecordingDetails? = nil) -> RecordingEvent.File {
        if recovered || recordingID != nil || source.map({ RecordingMark.isRecording($0) }) == true {
            RecordingMark.set(on: url)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let fileID = Self.fileID(for: url)
        if let replaced {
            let paths = [Self.resolvedPath(url.path), Self.resolvedPath(replaced.path)]
            recordings.removeAll { paths.contains(Self.resolvedPath($0.path)) }
        }
        recordings.insert(Recording(path: url.path, date: Date(), bytes: bytes,
                                    recovered: recovered ? true : nil,
                                    fileID: fileID, recordingID: recordingID,
                                    details: details), at: 0)
        while recordings.count > Self.maxEntries {
            // Entry only — the file stays on disk and moves to the
            // "Older Recordings" submenu. Deleting here would silently
            // destroy user files in permanent storage locations.
            recordings.removeLast()
        }
        persist()
        return .init(fileID: fileID, recordingID: recordingID, url: url)
    }

    // MARK: Details

    /// Read from files whose entries lack them, by path and size.
    private var fileDetails: [String: RecordingDetails] = [:]

    private static func detailsKey(_ url: URL, _ bytes: Int64) -> String {
        "\(resolvedPath(url.path))|\(bytes)"
    }

    /// What is known about a file without opening it.
    func details(of url: URL, bytes: Int64) -> RecordingDetails {
        let entry = recordings.first { $0.path == url.path }?.details ?? .init()
        guard !entry.isMeasured,
              let read = fileDetails[Self.detailsKey(url, bytes)] else { return entry }
        return .init(seconds: read.seconds, width: read.width, height: read.height,
                     source: entry.source, ringSeconds: entry.ringSeconds)
    }

    /// Opens the file, in the background, if that has not been done yet.
    /// `handler` is only called if there is anything new.
    func measure(_ url: URL, bytes: Int64, then handler: @escaping (RecordingDetails) -> Void) {
        let key = Self.detailsKey(url, bytes)
        guard fileDetails[key] == nil, !details(of: url, bytes: bytes).isMeasured else { return }
        // Not again for a file that cannot be read.
        fileDetails[key] = .init()
        Task {
            let read = await Task.detached(priority: .userInitiated) {
                await RecordingDetails().measured(url)
            }.value
            guard read.isMeasured else { return }
            fileDetails[key] = read
            let details = details(of: url, bytes: bytes)
            if let index = recordings.firstIndex(where: { $0.path == url.path && $0.bytes == bytes }) {
                recordings[index].details = details
                persist()
            }
            handler(details)
        }
    }

    struct OlderFile {
        var url: URL
        var bytes: Int64
        var date: Date
    }

    /// Recordings on disk beyond the recents list — entries that scrolled out,
    /// or files left by an earlier run: every mp4/gif in the storage
    /// directory, newest first. The recents themselves and the file currently
    /// being written are excluded. Paths are compared symlink-resolved,
    /// because /tmp is a symlink to /private/tmp and directory enumeration
    /// returns the resolved form.
    func olderRecordings() -> [OlderFile] {
        var known = Set(recordings.map { Self.resolvedPath($0.path) })
        if let active = activeRecordingURL {
            known.insert(Self.resolvedPath(active.path))
        }
        let extensions: Set<String> = ["mp4", "gif"]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: Self.directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])
        else { return [] }
        return entries
            .filter {
                extensions.contains($0.pathExtension.lowercased())
                    && !known.contains(Self.resolvedPath($0.path))
            }
            .map { url in
                let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                return OlderFile(url: url,
                                 bytes: Int64(values?.fileSize ?? 0),
                                 date: values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
    }

    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Drop entries whose file no longer exists (reboot, tmp_cleaner, user).
    func validate() {
        let existing = recordings.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.count != recordings.count {
            recordings = existing
            persist()
        }
        dropFootageOfMissingFiles()
    }

    /// Removes everything screc lists: the recents plus the older files in
    /// the storage directory. Permanent locations go through the Trash so a
    /// mistaken click stays recoverable; /tmp is deleted outright — those
    /// files are throwaway by design.
    func clearAll(toTrash: Bool) {
        remove(recordings.map(\.url) + olderRecordings().map(\.url), toTrash: toTrash)
        recordings = []
        persist()
        dropFootageOfMissingFiles()
    }

    /// Everything screc lists, newest first.
    func allRecordings() -> [Listed] {
        (recordings.map { Listed(url: $0.url, bytes: $0.bytes, date: $0.date, isRecovered: $0.recovered == true) }
            + olderRecordings().map { Listed(url: $0.url, bytes: $0.bytes, date: $0.date) })
            .sorted { $0.date > $1.date }
    }

    struct Listed {
        var url: URL
        var bytes: Int64
        var date: Date
        var isRecovered = false
    }

    /// Removes these and nothing else, as far as they are still there.
    func clear(_ urls: [URL], toTrash: Bool) {
        let wanted = Set(urls.map { Self.resolvedPath($0.path) })
        remove(allRecordings().map(\.url).filter { wanted.contains(Self.resolvedPath($0.path)) },
               toTrash: toTrash)
        validate()
    }

    /// Deletes a single recording, whether it is in the recents list or among
    /// the older files. Same policy as Clear All: permanent storage goes
    /// through the Trash so a mis-click stays recoverable, /tmp is erased
    /// outright since those files are throwaway by design.
    func delete(_ url: URL) {
        remove([url], toTrash: Prefs.storageChoice != "tmp")
        dropFootageOfMissingFiles()
        let resolved = Self.resolvedPath(url.path)
        if let index = recordings.firstIndex(where: {
            Self.resolvedPath($0.path) == resolved
        }) {
            recordings.remove(at: index)
            persist()
        }
    }

    private func remove(_ urls: [URL], toTrash: Bool) {
        for url in urls {
            do {
                if toTrash {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } else {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                Log.store.error("could not remove \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.recentRecordings),
              let list = try? JSONDecoder().decode([Recording].self, from: data)
        else { return }
        recordings = list
    }

    private func persist() {
        let data = (try? JSONEncoder().encode(recordings)) ?? Data()
        UserDefaults.standard.set(data, forKey: DefaultsKey.recentRecordings)
    }
}
