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
    static func movie(from clip: Clip, number: Int, in session: FootageSession) async throws -> Movie {
        let partial = session.scratchURL("partial-\(number).mp4")
        let url = session.scratchURL(String(format: "%@%06d.mp4", FootageSession.clipPrefix, number))
        let tracks = try await ClipJoiner.join(clip, to: partial)
        try FileManager.default.moveItem(at: partial, to: url)
        clip.release()
        return Movie(url: url, tracks: tracks)
    }

    /// Folds the microphone into one mixed track (browsers only play the first
    /// audio track of an MP4), applying the gain slider. On failure the
    /// two-track movie is untouched.
    static func mixMicrophone(into movie: Movie, gain: Double,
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
        } catch {
            try? FileManager.default.removeItem(at: mixed)
            throw error
        }
    }
}

/// Footage a crash (or a full disk) left behind, turned into movies at launch.
enum FootageRecovery {
    /// Sessions another running copy of screc is recording into are left alone.
    @MainActor
    static func run(store: RecordingStore) async {
        for directory in RecordingStore.footageDirectories() {
            guard let session = FootageSession(abandoned: directory) else { continue }
            let movies: [ClipFinisher.Movie]
            do {
                movies = try await recover(session)
            } catch {
                // Most likely no room to write; the footage stays for the
                // next launch.
                Log.store.error("recovery postponed: \(error.localizedDescription)")
                session.abandon()
                continue
            }
            var placed = true
            for movie in movies {
                do {
                    let url = try store.place(movie.url, in: session.storage,
                                              date: session.manifest.started)
                    store.add(url, recovered: true)
                    Log.store.notice("recovered \(url.lastPathComponent, privacy: .public)")
                } catch {
                    placed = false
                    Log.store.error("recovery: \(error.localizedDescription)")
                }
            }
            if placed { session.remove() } else { session.abandon() }
        }
    }

    private static func recover(_ session: FootageSession) async throws -> [ClipFinisher.Movie] {
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: session.directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        // Clips that were finished but not yet moved into place.
        var movies: [ClipFinisher.Movie] = []
        for url in files where url.pathExtension == "mp4"
            && url.lastPathComponent.hasPrefix(FootageSession.clipPrefix) {
            let audio = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count
            movies.append(.init(url: url, tracks: [.video] + (audio == 2
                ? [.systemAudio, .microphone] : audio == 1 ? [.systemAudio] : [])))
        }
        var number = (movies.last?.url.deletingPathExtension().lastPathComponent
            .dropFirst(FootageSession.clipPrefix.count)).flatMap { Int($0) } ?? 0

        var chunks: [ChunkFile.Contents] = []
        for url in files where url.pathExtension == ChunkFile.pathExtension {
            do {
                chunks.append(try ChunkFile.read(url))
            } catch {
                Log.store.error("""
                    dropping \(url.lastPathComponent, privacy: .public): \
                    \(error.localizedDescription, privacy: .public)
                    """)
            }
        }
        // One movie, unless a stretch in the middle is missing.
        for run in contiguousRuns(chunks) {
            number += 1
            let partial = session.scratchURL("partial-\(number).mp4")
            let url = session.scratchURL("recovered-\(number).mp4")
            let tracks = try await ClipJoiner.join(chunks: run, start: run[0].start,
                                                   end: run[run.count - 1].effectiveEnd,
                                                   to: partial)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: partial, to: url)
            movies.append(.init(url: url, tracks: tracks))
        }
        for movie in movies {
            do {
                try await ClipFinisher.mixMicrophone(
                    into: movie, gain: session.manifest.micGain,
                    audioBitrateKbps: session.manifest.audioBitrateKbps,
                    channels: session.manifest.audioChannels)
            } catch {
                Log.engine.error("mic mix-down failed: \(error.localizedDescription)")
            }
        }
        return movies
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
