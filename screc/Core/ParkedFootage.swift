import CoreMedia
import Foundation

/// What two ring recordings have to have in common for one to go on with the
/// other: the same settings, of the same kind of thing, equally large.
struct RingKind: Codable, Equatable, Sendable {
    var config: RecordingConfig
    /// Region, display, … as in `CaptureRequest.modeName`.
    var mode: String
    var width: Int
    var height: Int
    /// The sound tracks, in order.
    var sound: [UInt8]
    /// What agents record never takes the place of the user's file, nor the other way round.
    var byAgent = false
}

/// The footage of a ring recording that is over and saved. It stays in its
/// hidden folder, so that the next recording of the same kind can go on with it.
/// Tied to the file it was saved as: if that is deleted or changed, the footage
/// goes too.
struct ParkedFootage {
    static let manifestName = "parked.json"
    /// So many kinds of recording can be gone on with.
    static let limit = 3

    /// The file as screc wrote it. The user may have put another in its place.
    struct SavedFile: Codable, Equatable {
        var path: String
        var bytes: Int64
        var created: Date
        var modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? NSNumber,
                  let created = attributes[.creationDate] as? Date,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            path = url.path
            self.bytes = bytes.int64Value
            self.created = created
            self.modified = modified
        }

        var url: URL { URL(fileURLWithPath: path) }
        var isUnchanged: Bool { SavedFile(url) == self }
    }

    struct Chunk: Codable, Equatable {
        var id: Int
        var start: CMTimeValue
        var end: CMTimeValue
        var bytes: Int64
    }

    struct Manifest: Codable {
        var kind: RingKind
        var file: SavedFile
        /// In ticks of `VideoClock`.
        var chunks: [Chunk]
        var parked: Date
        /// What was recorded, if there is a name for it.
        var source: String?
        /// Another recording has gone on with it, and parts of it are gone.
        var isSpent = false
    }

    let directory: URL
    var manifest: Manifest

    init?(_ directory: URL) {
        guard Self.exists(in: directory),
              let data = try? Data(contentsOf: directory.appendingPathComponent(Self.manifestName)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return nil }
        self.directory = directory
        self.manifest = manifest
    }

    /// Whatever state it is in, it is nothing a crash left behind: all of it has
    /// been saved.
    static func exists(in directory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(manifestName).path)
    }

    /// Newest first.
    static func all(in storages: [URL]) -> [ParkedFootage] {
        storages.flatMap(FootageSession.directories).compactMap(ParkedFootage.init)
            .sorted { $0.manifest.parked > $1.manifest.parked }
    }

    /// Not while a recording is going on with it.
    @discardableResult
    func drop() -> Bool {
        guard let session = FootageSession(abandoned: directory) else { return false }
        session.remove()
        return true
    }

    /// Drops what no recording will go on with any more.
    static func tidy(in storages: [URL]) {
        var kept: [ParkedFootage] = []
        for directory in storages.flatMap(FootageSession.directories) where exists(in: directory) {
            if let parked = ParkedFootage(directory), !parked.manifest.isSpent,
               parked.manifest.file.isUnchanged {
                kept.append(parked)
            } else if let session = FootageSession(abandoned: directory) {
                session.remove()
            }
        }
        kept.sort { $0.manifest.parked > $1.manifest.parked }
        kept.dropFirst(limit).forEach { $0.drop() }
    }

    /// Only the most recent recording of a kind can be gone on with.
    static func drop(_ kind: RingKind, in storages: [URL], except directory: URL? = nil) {
        for parked in all(in: storages) where parked.manifest.kind == kind
            && parked.directory.lastPathComponent != directory?.lastPathComponent {
            parked.drop()
        }
    }

    /// Drops the oldest until there is `needed` space or nothing left to drop.
    /// Whether anything was.
    @discardableResult
    static func makeRoom(for needed: Int64, in storage: URL, free: () -> Int64?) -> Bool {
        var dropped = false
        for parked in all(in: [storage]).reversed() {
            guard let space = free(), space < needed else { break }
            if parked.drop() { dropped = true }
        }
        return dropped
    }

    // MARK: - Parking

    /// Keeps what `clip` was made of in the folder of its recording, and nothing
    /// else. `file` is what it was saved as. The session is over after that.
    static func park(_ clip: Clip, of session: FootageSession, kind: RingKind, file: URL,
                     source: String?) throws {
        guard let saved = SavedFile(file), let lastURL = clip.chunkURLs.last,
              clip.chunks.count == clip.chunkURLs.count else { throw CocoaError(.fileNoSuchFile) }
        // The next recording begins where a sound packet of this one ends, at
        // most 21 ms from here.
        let end = CMTimeConvertScale(AudioLane.packetEnd(notBefore: clip.end),
                                     timescale: VideoClock.timescale, method: .default)
        let last = try ChunkFile.read(lastURL)
        guard hasSound(kind.sound, upTo: end, last) else {
            throw ScrecError.writerFailed("its sound is not complete")
        }
        try ChunkFile.extend(lastURL, to: end)

        let chunks = try zip(clip.chunks, clip.chunkURLs).map { chunk, url in
            Chunk(id: chunk.id, start: ticks(chunk.start), end: ticks(chunk.end ?? end),
                  bytes: try size(of: url))
        }
        var manifest = Manifest(kind: kind, file: saved, chunks: chunks, parked: Date(),
                                source: source)
        manifest.chunks[chunks.count - 1].end = end.value
        // First, so that nothing here is ever taken for footage nobody has saved.
        try write(manifest, in: session.directory)
        for url in clip.chunkURLs
        where url.deletingLastPathComponent().path != session.directory.path {
            try FileManager.default.moveItem(
                at: url, to: session.directory.appendingPathComponent(url.lastPathComponent))
        }
        let kept = Set(clip.chunkURLs.map(\.lastPathComponent))
        for url in (try? FileManager.default.contentsOfDirectory(
            at: session.directory, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "mp4" || url.pathExtension == "gif"
            || (url.pathExtension == ChunkFile.pathExtension
                && !kept.contains(url.lastPathComponent)) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    fileprivate static func write(_ manifest: Manifest, in directory: URL) throws {
        try JSONEncoder().encode(manifest)
            .write(to: directory.appendingPathComponent(manifestName), options: .atomic)
    }

    private static func ticks(_ time: CMTime) -> CMTimeValue {
        CMTimeConvertScale(time, timescale: VideoClock.timescale, method: .default).value
    }

    fileprivate static func time(_ ticks: CMTimeValue) -> CMTime {
        CMTime(value: ticks, timescale: VideoClock.timescale)
    }

    private static func size(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// One packet of each track has to end right at `end`.
    fileprivate static func hasSound(_ tracks: [UInt8], upTo end: CMTime,
                                     _ last: ChunkFile.Contents) -> Bool {
        tracks.allSatisfy { raw in
            last.samples.contains { $0.track.rawValue == raw && $0.end == end }
        }
    }

    // MARK: - Going on

    /// The parked footage a recording is going on with, locked until then.
    final class Taken: @unchecked Sendable {
        let manifest: Manifest
        let footage: EarlierFootage
        private let session: FootageSession
        private let lock = NSLock()
        private var spent = false

        fileprivate init(manifest: Manifest, footage: EarlierFootage, session: FootageSession) {
            self.manifest = manifest
            self.footage = footage
            self.session = session
        }

        var isSpent: Bool { lock.withLock { spent } }

        /// How long it is.
        var duration: TimeInterval {
            guard let first = footage.chunks.first else { return 0 }
            return CMTimeSubtract(footage.end, first.start).seconds
        }

        /// Parts of it are about to be deleted, or what it became has been saved.
        func spend() {
            guard lock.withLock({ defer { spent = true }; return !spent }) else { return }
            var manifest = manifest
            manifest.isSpent = true
            do {
                try ParkedFootage.write(manifest, in: session.directory)
            } catch {
                // It is told by its missing chunks then.
                Log.store.error("parked footage: \(error.localizedDescription)")
            }
        }

        /// The recording is over: the footage goes, or stays for the next one.
        func finish() { isSpent ? session.remove() : session.abandon() }

        #if DEBUG
        /// Only the lock goes with the process.
        func finishAsInACrash() { session.abandon() }
        #endif
    }

    /// The most recent footage of this kind, if it can be gone on with.
    static func take(_ kind: RingKind, in storage: URL) -> Taken? {
        let candidates = all(in: [storage]).filter { $0.manifest.kind == kind }
        candidates.dropFirst().forEach { $0.drop() }
        guard let parked = candidates.first,
              let session = FootageSession(abandoned: parked.directory) else { return nil }
        do {
            return Taken(manifest: parked.manifest, footage: try parked.footage(), session: session)
        } catch {
            Log.store.notice("starting afresh: \(error.localizedDescription, privacy: .public)")
            session.remove()
            return nil
        }
    }

    private func footage() throws -> EarlierFootage {
        func check(_ condition: Bool, _ reason: String) throws {
            if !condition { throw ScrecError.writerFailed(reason) }
        }
        try check(!manifest.isSpent, "the footage was used up")
        try check(manifest.file.isUnchanged, "the file was changed")
        var chunks: [ChunkLedger.Chunk] = []
        for chunk in manifest.chunks {
            let url = ChunkFile.url(in: directory, id: chunk.id)
            try check((try? Self.size(of: url)) == chunk.bytes, "footage is damaged")
            try check(chunks.last.map { $0.id < chunk.id && $0.end == Self.time(chunk.start) } ?? true,
                      "footage is missing")
            chunks.append(.init(id: chunk.id, start: Self.time(chunk.start),
                                end: Self.time(chunk.end), bytes: chunk.bytes))
        }
        guard let last = chunks.last, let end = last.end else {
            throw ScrecError.writerFailed("no footage")
        }
        let contents = try ChunkFile.read(ChunkFile.url(in: directory, id: last.id))
        try check(contents.end == end && Self.hasSound(manifest.kind.sound, upTo: end, contents),
                  "footage is damaged")
        let leadIn = CMTimeSubtract(end, FootageRecorder.audioLeadIn)
        return EarlierFootage(
            directory: directory, chunks: chunks, formats: contents.formatData,
            // Copies: the file may be deleted while the recording runs.
            recentAudio: contents.samples.filter {
                $0.track != .video && $0.end > leadIn && $0.pts < end
            }.map { sample in
                var copy = sample
                copy.data = Data(sample.data)
                return copy
            })
    }

    // MARK: - Replacing the file

    /// Puts `movie` where the recording was that it goes on with. Until the
    /// moment it is there, the old file is. Nil if the old one is not as screc
    /// left it, and nothing has been done then.
    static func replace(_ old: SavedFile, with movie: URL) throws -> URL? {
        guard old.isUnchanged else { return nil }
        let ending = movie.pathExtension
        var url = old.url
        if url.pathExtension.lowercased() != ending {
            // A GIF that got too long stays a movie.
            url = url.deletingPathExtension().appendingPathExtension(ending)
            guard !FileManager.default.fileExists(atPath: url.path) else { return nil }
            try FileManager.default.moveItem(at: movie, to: url)
            try? FileManager.default.removeItem(at: old.url)
            return url
        }
        // Not `replaceItemAt`: it gives the new file the old one's dates, and
        // agents would take it for the file they know.
        guard rename(movie.path, url.path) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return url
    }
}
