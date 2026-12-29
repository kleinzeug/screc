import Foundation

/// The hidden folder one recording buffers its footage in:
/// `<storage>/.screc-buffer/<uuid>/`. Being hidden and a folder down keeps it
/// out of the older-files scan and Clear All; living next to the recordings
/// means finished clips are renamed into place rather than copied, and that
/// the footage shares the storage location's lifetime.
///
/// A lock held for as long as the process lives tells footage in use from
/// footage a crash left behind — also between two running copies of screc.
final class FootageSession: @unchecked Sendable {
    /// What recovery needs to know about a recording it never saw.
    struct Manifest: Codable {
        var started: Date
        var micGain: Double
        var audioBitrateKbps: Int
        var audioChannels: Int
        /// What was recorded, for the list of recordings.
        var source: String?
        var ringSeconds: Int?
    }

    static let folderName = ".screc-buffer"
    private static let manifestName = "session.json"
    private static let lockName = "lock"
    /// Clips that are complete but were not yet moved into place.
    static let clipPrefix = "clip-"

    let directory: URL
    let manifest: Manifest
    private var lock: Int32

    init(storage: URL, manifest: Manifest) throws {
        self.manifest = manifest
        directory = storage.appendingPathComponent(Self.folderName, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lock = Self.acquireLock(in: directory, create: true) ?? -1
        try JSONEncoder().encode(manifest)
            .write(to: directory.appendingPathComponent(Self.manifestName))
    }

    /// Takes over a session no running process holds; nil if one does.
    init?(abandoned directory: URL) {
        guard let lock = Self.acquireLock(in: directory, create: true) else { return nil }
        self.lock = lock
        self.directory = directory
        manifest = (try? Data(contentsOf: directory.appendingPathComponent(Self.manifestName)))
            .flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
            ?? Manifest(started: Date(), micGain: 1, audioBitrateKbps: 96, audioChannels: 2)
    }

    deinit { unlock() }

    var storage: URL { directory.deletingLastPathComponent().deletingLastPathComponent() }

    /// A place to build a clip, on the same volume as its destination.
    func scratchURL(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Differs whenever something in the folder was written, added or deleted.
    var activity: String {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        return ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys))) ?? []).map { url in
                let values = try? url.resourceValues(forKeys: keys)
                return "\(url.lastPathComponent) \(values?.fileSize ?? 0) "
                    + "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            }.sorted().joined(separator: "\n")
    }

    /// Chunks that no clip has taken over yet.
    var hasFootage: Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .contains { $0.hasSuffix(".\(ChunkFile.pathExtension)") }
    }

    /// Lets go of the footage without deleting it: the next launch recovers it.
    func abandon() { unlock() }

    func remove() {
        unlock()
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Log.store.error("could not remove buffer: \(error.localizedDescription)")
        }
        // The shared parent goes once the last session has; fails otherwise.
        rmdir(directory.deletingLastPathComponent().path)
    }

    private func unlock() {
        if lock >= 0 { close(lock) }
        lock = -1
    }

    private static func acquireLock(in directory: URL, create: Bool) -> Int32? {
        let path = directory.appendingPathComponent(lockName).path
        let descriptor = open(path, O_RDWR | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// All sessions, in use or not, under a storage location.
    static func directories(in storage: URL) -> [URL] {
        let root = storage.appendingPathComponent(folderName, isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }
}
