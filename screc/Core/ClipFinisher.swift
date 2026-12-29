import AVFoundation

/// The steps between a clip cut out of a recording and a file the user gets.
/// Everything is built inside the session's hidden folder, so a half-written
/// file is never visible, and none of it touches the UI.
enum ClipFinisher {
    struct Movie: Sendable {
        var url: URL
        /// In track order.
        var tracks: [FootageTrack]
    }

    /// Joins the footage into an MP4 and lets go of the chunks — in that
    /// order: until the finished movie has its final name in the session
    /// folder, a crash still finds the chunks.
    /// `keepsFootage`: the caller lets go of them. The name of the movie then
    /// says which chunks a crash leaves behind that are in it.
    static func movie(from clip: Clip, number: Int, in session: FootageSession,
                      keepsFootage: Bool = false) async throws -> Movie {
        let partial = session.scratchURL("partial-\(number).mp4")
        var name = String(format: "%@%06d", FootageSession.clipPrefix, number)
        if keepsFootage, let first = clip.chunks.first {
            name += "\(coversMark)\(first.id)"
        }
        let url = session.scratchURL(name + ".mp4")
        let tracks = try await ClipJoiner.join(clip, to: partial)
        try FileManager.default.moveItem(at: partial, to: url)
        if !keepsFootage { clip.release() }
        return Movie(url: url, tracks: tracks)
    }

    private static let coversMark = "-from-"

    /// The first of the chunks that are in this movie although they still
    /// exist: it and all after it.
    static func firstCoveredChunk(_ movie: URL) -> Int? {
        movie.deletingPathExtension().lastPathComponent.components(separatedBy: coversMark)
            .dropFirst().last.flatMap { Int($0) }
    }

    /// Folds the microphone into one mixed track (browsers only play the first
    /// audio track of an MP4), applying the gain slider. On failure the
    /// two-track movie is untouched.
    static func mixMicrophone(into movie: inout Movie, gain: Double,
                              audioBitrateKbps: Int, channels: Int) async throws {
        let audio = movie.tracks.filter { $0 != .video }
        guard audio.contains(.microphone) else { return }
        let mixed = movie.url.deletingLastPathComponent()
            .appendingPathComponent("mixing-\(movie.url.lastPathComponent)")
        do {
            try await AudioMixdown.mix(input: movie.url, output: mixed,
                                       gains: audio.map { $0 == .microphone ? Float(gain) : 1 },
                                       audioBitrateKbps: audioBitrateKbps,
                                       channels: channels == 1 ? 1 : 2)
            _ = try FileManager.default.replaceItemAt(movie.url, withItemAt: mixed)
            movie.tracks = [.video, .systemAudio]
        } catch {
            try? FileManager.default.removeItem(at: mixed)
            throw error
        }
    }
}

/// Footage a crash (or a full disk) left behind, turned into movies at launch.
/// Every file is deleted only once the movie it went into is in place; what
/// cannot be read or written stays for a later launch.
enum FootageRecovery {
    /// Gives a movie its final place.
    typealias Place = @MainActor (ClipFinisher.Movie, FootageSession) throws -> Void

    /// Sessions another running copy of screc is recording into are left alone,
    /// and so is footage kept for the next recording: it has been saved.
    @MainActor
    static func run(_ directories: [URL], place: Place) async {
        for directory in directories where !ParkedFootage.exists(in: directory) {
            guard let session = FootageSession(abandoned: directory) else { continue }
            guard !ParkedFootage.exists(in: directory) else {
                session.abandon()
                continue
            }
            if await recover(session, place) {
                session.remove()
            } else {
                session.abandon()
            }
        }
    }

    /// False if something had to be left behind.
    @MainActor
    private static func recover(_ session: FootageSession, _ place: Place) async -> Bool {
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: session.directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var complete = true

        /// Chunks from here on are in one of those clips.
        var covered = Int.max
        // Clips that were finished but not yet moved into place.
        for url in files where url.pathExtension == "mp4"
            && url.lastPathComponent.hasPrefix(FootageSession.clipPrefix) {
            let first = ClipFinisher.firstCoveredChunk(url) ?? .max
            covered = min(covered, first)
            do {
                let audio = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count
                try await finish(.init(url: url, tracks: [.video] + (audio == 2
                    ? [.systemAudio, .microphone] : audio == 1 ? [.systemAudio] : [])),
                                 from: session, place)
                for chunk in files where chunk.pathExtension == ChunkFile.pathExtension
                    && (id(of: chunk) ?? -1) >= first {
                    try? FileManager.default.removeItem(at: chunk)
                }
            } catch {
                complete = false
                Log.store.error("recovery: \(error.localizedDescription)")
            }
        }

        var chunks: [(url: URL, contents: ChunkFile.Contents)] = []
        for url in files where url.pathExtension == ChunkFile.pathExtension {
            if let id = id(of: url), id >= covered { continue }
            do {
                chunks.append((url, try ChunkFile.read(url)))
            } catch ChunkFile.Failure.empty {
                // Opened, and then nothing was recorded.
            } catch {
                complete = false
                Log.store.error("""
                    keeping \(url.lastPathComponent, privacy: .public): \
                    \(error.localizedDescription, privacy: .public)
                    """)
            }
        }
        // One movie, unless a stretch in the middle is missing.
        for (number, run) in contiguousRuns(chunks.map(\.contents)).enumerated() {
            let sources = chunks.prefix(run.count).map(\.url)
            chunks.removeFirst(run.count)
            do {
                let url = session.scratchURL("recovered-\(number).mp4")
                let tracks = try await ClipJoiner.join(chunks: run, start: run[0].start,
                                                       end: run[run.count - 1].effectiveEnd,
                                                       to: url)
                try await finish(.init(url: url, tracks: tracks), from: session, place)
                for source in sources { try? FileManager.default.removeItem(at: source) }
            } catch {
                // Most likely no room to write.
                complete = false
                Log.store.error("recovery postponed: \(error.localizedDescription)")
            }
        }
        return complete
    }

    @MainActor
    private static func finish(_ recovered: ClipFinisher.Movie, from session: FootageSession,
                               _ place: Place) async throws {
        var movie = recovered
        do {
            try await ClipFinisher.mixMicrophone(
                into: &movie, gain: session.manifest.micGain,
                audioBitrateKbps: session.manifest.audioBitrateKbps,
                channels: session.manifest.audioChannels)
        } catch {
            Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
        }
        try place(movie, session)
    }

    private static func id(of chunk: URL) -> Int? {
        Int(chunk.deletingPathExtension().lastPathComponent)
    }

    static func contiguousRuns(_ chunks: [ChunkFile.Contents]) -> [[ChunkFile.Contents]] {
        var runs: [[ChunkFile.Contents]] = []
        for chunk in chunks {
            if let previous = runs.last?.last, previous.end == chunk.start {
                runs[runs.count - 1].append(chunk)
            } else {
                runs.append([chunk])
            }
        }
        return runs
    }
}
