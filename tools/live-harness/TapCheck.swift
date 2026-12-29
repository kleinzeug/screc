import AVFoundation

/// Records the synthetic screen with the real engine while others look on, and
/// checks both what they see and that the recording does not notice.
@MainActor
enum TapCheck {
    static func run(folder: URL) async throws -> Bool {
        // App Nap and timer coalescing would show up as lost frames.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "tap check")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        // In memory only; nothing is saved to any preferences.
        UserDefaults.standard.register(defaults: [DefaultsKey.micEnabled: true])
        let report = Report()
        try await moving(folder, report)
        try await frozen(folder, report)
        try await overlay(folder, report)
        try await sameRecording(folder, report)
        return report.passed
    }

    // MARK: Checks

    private static func moving(_ folder: URL, _ report: Report) async throws {
        let recording = try await Recording(folder)
        let first = TapLog(), second = TapLog(), joiner = TapLog(), pausedJoiner = TapLog()
        recording.engine.attach(first)
        recording.engine.attach(second)
        try await pause(2)
        let joined = hostSeconds()
        recording.engine.attach(joiner)
        try await pause(1)
        recording.engine.pause()
        try await pause(0.3)
        recording.engine.attach(pausedJoiner)
        try await pause(0.7)
        report.check("current frame is nil while paused", recording.engine.currentFrame() == nil)
        let resumed = hostSeconds()
        recording.engine.resume()
        try await pause(2)
        let movie = try await recording.stop("paused")

        for (name, log) in [("first tap", first), ("second tap", second)] {
            // Resuming repeats the picture from before the pause; nothing else repeats.
            let numbers = log.numbers
            let steps = zip(numbers, numbers.dropFirst()).map { $1 - $0 }
            report.check("\(name) sees every frame once",
                         steps.filter { $0 == 0 }.count <= 1 && steps.filter { $0 > 1 }.count <= 1
                             && steps.allSatisfy { $0 >= 0 },
                         "\(numbers.count) frames, \(numbers.first ?? -1)…\(numbers.last ?? -1), "
                             + "unusual steps \(steps.filter { $0 != 1 })")
            report.check("\(name): times strictly increase", log.timesIncrease)
            report.check("\(name): nothing from the pause", log.duringPause.isEmpty,
                         "\(log.audioCount) audio buffers")
            report.check("\(name): ended last", log.endedLast)
        }
        report.check("both taps see the same", first.numbers == second.numbers)
        report.within("attached while running", joiner.firstFrameArrival.map { $0 - joined })
        report.check("attached while paused: nothing before the resume",
                     pausedJoiner.duringPause.isEmpty && (pausedJoiner.firstFrameArrival ?? 0) > resumed)
        report.within("attached while paused", pausedJoiner.firstFrameArrival.map { $0 - resumed })
        try await probe(movie, report, name: "paused recording")
    }

    private static func frozen(_ folder: URL, _ report: Report) async throws {
        let recording = try await Recording(folder, frames: 30)
        let tap = TapLog(), late = TapLog()
        recording.engine.attach(tap)
        try await pause(2.5)
        let before = recording.engine.currentFrame()
        report.check("frozen: current frame is the last one",
                     before.map { SyntheticSource.number(in: $0.0) } == 29,
                     "number \(before?.1 ?? -1)")
        let attached = hostSeconds()
        recording.engine.attach(late)
        try await pause(0.3)
        report.within("frozen: attached", late.firstFrameArrival.map { $0 - attached })
        report.check("frozen: attached sees the last picture", late.numbers == [29])

        let count = tap.numbers.count
        recording.engine.pause()
        try await pause(0.5)
        report.check("frozen: nothing during the pause", tap.numbers.count == count)
        let resumed = hostSeconds()
        recording.engine.resume()
        try await pause(0.3)
        report.within("frozen: picture after the resume",
                      tap.numbers.count == count + 1 ? tap.lastFrameArrival.map { $0 - resumed } : nil)
        report.check("frozen: number unchanged", recording.engine.currentFrame()?.1 == before?.1)
        report.check("frozen: times strictly increase", tap.timesIncrease && late.timesIncrease)
        _ = try await recording.stop("frozen")
    }

    /// A click on a still screen has to reach the taps, and to disappear again.
    private static func overlay(_ folder: URL, _ report: Report) async throws {
        let source = InputOverlaySource()
        var state = InputVisualState()
        state.showsClicks = true
        // Below the number and the noise, where the picture is black.
        state.mouse = NSPoint(x: 320, y: 60)
        source.publish(state)
        let recording = try await Recording(folder, frames: 30, overlay: source)
        let tap = TapLog()
        recording.engine.attach(tap)
        try await pause(1.8)
        let still = recording.engine.currentFrame()
        state.buttons = [0]
        source.publish(state)
        try await pause(0.4)
        let clicked = recording.engine.currentFrame()
        state.buttons = []
        source.publish(state)
        try await pause(0.4)
        let after = recording.engine.currentFrame()
        report.check("overlay: a click raises the number",
                     (clicked?.1 ?? 0) > (still?.1 ?? 0) && (after?.1 ?? 0) > (clicked?.1 ?? 0),
                     "\(still?.1 ?? -1) → \(clicked?.1 ?? -1) → \(after?.1 ?? -1)")
        let brightness = [still, clicked, after].map { $0.map { ringBrightness($0.0) } ?? -1 }
        report.check("overlay: the click is drawn and gone again",
                     brightness[0] == 0 && brightness[1] > 0 && brightness[2] == 0, "\(brightness)")
        report.check("overlay: the tap saw it come and go",
                     tap.ringBrightness.contains { $0 > 0 } && tap.ringBrightness.last == 0)
        // Clicked while the screen still moved: the recording's own repeat keeps that frame.
        _ = try await recording.stop("overlay")
        try await staleClick(folder, report)
    }

    /// Not about the tap: does the recording repeat a click that is long over? Only
    /// reported, since this milestone must not change recordings.
    private static func staleClick(_ folder: URL, _ report: Report) async throws {
        let source = InputOverlaySource()
        var state = InputVisualState()
        state.showsClicks = true
        state.mouse = NSPoint(x: 320, y: 60)
        state.buttons = [0]
        source.publish(state)
        let recording = try await Recording(folder, frames: 30, overlay: source)
        try await pause(1.2)
        state.buttons = []
        source.publish(state)
        try await pause(3)
        let last = recording.engine.currentFrame().map { ringBrightness($0.0) } ?? -1
        let movie = try await recording.stop("stale-click")
        let frames = try await decode(movie) { ringBrightness($0) }
        report.check("overlay: taps do not see a click that is over", last == 0)
        print("note the recording itself \(frames.last! > 20 ? "ENDS WITH THE OLD CLICK" : "ends clean")"
            + " (ring brightness, last frames: \(frames.suffix(4)))")
    }

    private static func sameRecording(_ folder: URL, _ report: Report) async throws {
        // The source stops at a given frame, so that a timer running late on a busy Mac
        // cannot pass for a lost frame.
        for (frames, name) in [(150, "short"), (1800, "long")] {
            let alone = try await Recording(folder, frames: frames)
            try await alone.reached(frames)
            let plain = try await alone.stop("\(name)-alone")

            let watched = try await Recording(folder, frames: frames)
            let fast = TapLog(), stuck = StuckTap()
            watched.engine.attach(fast)
            watched.engine.attach(stuck)
            try await watched.reached(frames)
            let tapped = try await watched.stop("\(name)-watched")

            var counts: [Int] = []
            for movie in [plain, tapped] {
                let numbers = try await decode(movie) { SyntheticSource.number(in: $0) }
                counts.append(numbers.count)
                report.check("\(movie.lastPathComponent): no frame missing",
                             numbers == Array(0..<numbers.count), "\(numbers.count) frames")
                try await probe(movie, report, name: movie.lastPathComponent)
            }
            report.check("\(name): as many frames watched as alone", abs(counts[0] - counts[1]) <= 1,
                         "\(counts), the blocked tap handled \(stuck.handled)")
        }
    }

    // MARK: Helpers

    @MainActor
    private final class Recording {
        let engine: ScreenRecorderEngine
        private let folder: URL
        private let session: FootageSession

        init(_ folder: URL, frames: Int? = nil, overlay: InputOverlaySource? = nil) async throws {
            self.folder = folder
            var config = RecordingConfig()
            config.maxWidth = 1280
            config.videoBitrateKbps = 4000
            session = try FootageSession(storage: folder, manifest: .init(
                started: Date(), micGain: 1, audioBitrateKbps: 96, audioChannels: 2))
            engine = ScreenRecorderEngine(
                target: .synthetic(CGSize(width: 640, height: 360)), config: config, session: session,
                overlay: overlay, overlayArea: CGRect(x: 0, y: 0, width: 640, height: 360))
            engine.syntheticFrameLimit = frames
            try await engine.start()
        }

        func reached(_ frame: Int) async throws {
            while engine.currentFrame()?.1 ?? 0 < frame { try await pause(0.01) }
        }

        func stop(_ name: String) async throws -> URL {
            let result = try await engine.stop()
            guard let clip = result.rest else { throw ScrecError.nothingCaptured }
            let movie = folder.appendingPathComponent("\(name).mp4")
            try await ClipJoiner.join(clip, to: movie)
            clip.release()
            session.remove()
            return movie
        }
    }

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private static func decode<Value>(_ movie: URL,
                                      _ read: (CVPixelBuffer) -> Value) async throws -> [Value] {
        let asset = AVURLAsset(url: movie)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: try await asset.loadTracks(withMediaType: .video)[0],
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var values: [Value] = []
        while let sample = output.copyNextSampleBuffer() {
            if let pixels = CMSampleBufferGetImageBuffer(sample) { values.append(read(pixels)) }
        }
        return values
    }

    /// The ring buffer plan's checks on finished files.
    private static func probe(_ movie: URL, _ report: Report, name: String) async throws {
        let text = tool(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
                         "packet=pts_time:format=start_time", "-of", "csv=p=0", movie.path])
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: [","]) }
        let times = lines.dropLast().compactMap(Double.init).sorted()
        let start = lines.last.flatMap(Double.init) ?? -1
        let audio = tool(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
                          "stream=codec_name", "-of", "csv=p=0", movie.path])
        // Passthrough: otherwise ffmpeg rounds times to whole frame intervals, and complains
        // about two frames the synthetic source's timer put close together.
        let errors = tool(["ffmpeg", "-v", "error", "-i", movie.path, "-fps_mode", "passthrough",
                           "-enc_time_base", "demux", "-f", "null", "-"])
        report.check("\(name): ffprobe and ffmpeg are content",
                     start == 0 && times.first == 0 && Set(times).count == times.count
                         && audio.contains("aac") && errors.isEmpty,
                     "start \(start), \(times.count) packets, last at \(times.last ?? -1) s, "
                         + "audio \(audio.split(separator: "\n").count), errors '\(errors.prefix(200))'")
    }

    private static func tool(_ arguments: [String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return "could not run \(arguments[0])" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The brightest spot around the click at the bottom, where the picture is black.
    /// Looks at few pixels, because taps call it and must not hold up the engine.
    nonisolated static func ringBrightness(_ pixels: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let base = CVPixelBufferGetBaseAddress(pixels)!
        var brightest = 0
        for y in stride(from: height * 3 / 4, to: height * 11 / 12, by: 4) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels))
                .assumingMemoryBound(to: UInt8.self)
            for x in stride(from: width * 9 / 20 * 4, to: width * 11 / 20 * 4, by: 16) {
                brightest = max(brightest, Int(row[x]), Int(row[x + 1]), Int(row[x + 2]))
            }
        }
        return brightest
    }
}

func hostSeconds() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

@MainActor
final class Report {
    private(set) var passed = true

    func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        print("\(condition ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        fflush(stdout)
        passed = passed && condition
    }

    func within(_ name: String, _ delay: Double?, limit: Double = 0.05) {
        check("\(name): picture within \(Int(limit * 1000)) ms", delay.map { $0 <= limit } ?? false,
              delay.map { String(format: "%.1f ms", $0 * 1000) } ?? "none")
    }
}

/// Writes down everything it is told.
private final class TapLog: CaptureTap, @unchecked Sendable {
    private struct Frame { let number: Int, ring: Int, time: Double, arrival: Double }
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var audio: [Double] = []
    private var pauses: [(from: Double, to: Double?)] = []
    private var ends = 0
    private var callsAfterEnd = 0

    private func write(_ change: () -> Void) {
        lock.withLock {
            if ends > 0 { callsAfterEnd += 1 }
            change()
        }
    }

    func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
        let frame = Frame(number: SyntheticSource.number(in: pixels),
                          ring: TapCheck.ringBrightness(pixels),
                          time: time.seconds, arrival: hostSeconds())
        write { frames.append(frame) }
    }
    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {
        write { audio.append(time.seconds) }
    }
    func paused() { write { pauses.append((hostSeconds(), nil)) } }
    func resumed() { write { pauses[pauses.count - 1].to = hostSeconds() } }
    func ended() { write { ends += 1 } }

    var numbers: [Int] { lock.withLock { frames.map(\.number) } }
    var ringBrightness: [Int] { lock.withLock { frames.map(\.ring) } }
    var audioCount: Int { lock.withLock { audio.count } }
    var firstFrameArrival: Double? { lock.withLock { frames.first?.arrival } }
    var lastFrameArrival: Double? { lock.withLock { frames.last?.arrival } }
    var endedLast: Bool { lock.withLock { ends == 1 && callsAfterEnd == 0 } }
    var timesIncrease: Bool {
        lock.withLock { zip(frames, frames.dropFirst()).allSatisfy { $0.time < $1.time } }
    }
    /// Capture times inside a pause. The engine's pause begins a moment before the tap
    /// hears of it and ends a moment before, too: the first picture is stamped then.
    var duringPause: [Double] {
        lock.withLock {
            (frames.map(\.time) + audio).filter { time in
                pauses.contains { time > $0.from && time < ($0.to ?? .infinity) - 0.005 }
            }
        }
    }
}

/// Works like a consumer whose machine is overloaded: takes half a second per frame,
/// on its own queue, holding one frame at most.
private final class StuckTap: CaptureTap, @unchecked Sendable {
    private let queue = DispatchQueue(label: "stuck")
    private let lock = NSLock()
    private var isBusy = false
    private var count = 0
    var handled: Int { lock.withLock { count } }

    func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) {
        guard lock.withLock({ defer { isBusy = true }; return !isBusy }) else { return }
        nonisolated(unsafe) let pixels = pixels
        queue.async { [self] in
            usleep(500_000)
            _ = CVPixelBufferGetWidth(pixels)
            lock.withLock { isBusy = false; count += 1 }
        }
    }
    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {}
    func paused() {}
    func resumed() {}
    func ended() {}
}
