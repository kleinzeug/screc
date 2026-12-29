import AppKit
import AVFoundation

/// The stream's video encoder against real time: writes what it makes into a folder
/// and has ffprobe and ffmpeg look at it.
@MainActor
enum MediaCheck {
    static func run(folder: URL) async throws -> Bool {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "media check")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let report = Report()
        for (bitrate, width, height, fps, content) in [
            (4_000_000, 1280, 720, 30, Feed.Content.someNoise), (1_000_000, 1280, 720, 30, .someNoise),
            (4_000_000, 1280, 720, 30, .noise), (4_000_000, 1920, 1080, 60, .noise),
        ] {
            let stream = try await record(width, height, fps: fps, bitrate: bitrate, seconds: 11,
                                          content: content)
            let name = "\(width)x\(height)@\(fps), \(content), \(bitrate / 1000) kbit/s"
            // The first second starts with a large keyframe.
            let start = stream[0].time.seconds + 1
            let steady = stream.filter { $0.time.seconds >= start }
            let bits = steady.reduce(0) { $0 + $1.data.count } * 8
            let rate = Double(bits) / 10
            report.check("\(name): rate within 15 %", abs(rate / Double(bitrate) - 1) <= 0.15,
                         "\(Int(rate / 1000)) kbit/s, \(steady.count) of \(fps * 10) frames")
            report.check("\(name): one keyframe", stream.filter(\.isKeyframe).count == 1)
            let base = steady.filter { !$0.isDroppable }
            print(String(format: "note %@: base layer has %.0f %% of the frames and %.0f %% of the bits",
                         name, 100 * Double(base.count) / Double(steady.count),
                         100 * Double(base.reduce(0) { $0 + $1.data.count } * 8) / Double(bits)))
            report.check("\(name): marked droppable = no reference in the bitstream",
                         stream.allSatisfy { $0.isDroppable == !isReference($0) })
            check(stream, folder.appendingPathComponent("\(width)-\(content)-\(bitrate / 1000).h264"), report, name)
            check(stream.filter { !$0.isDroppable },
                  folder.appendingPathComponent("\(width)-\(content)-\(bitrate / 1000)-base.h264"), report,
                  "\(name), base layer")
        }
        try await layers(report)
        try await keyframes(report)
        try await still(report)
        try await large(folder, report)
        return report.passed
    }

    /// How much a viewer saves who gets every other picture only.
    private static func layers(_ report: Report) async throws {
        for content in [Feed.Content.scrollingText, .someNoise] {
            for share in [nil, 0.4, 0.6, 0.8] {
                for bitrate in [1_000_000, 4_000_000] {
                    let stream = try await record(1920, 1080, fps: 30, bitrate: bitrate, seconds: 7,
                                                  content: content, share: share)
                    let steady = stream.filter { $0.time.seconds >= stream[0].time.seconds + 2 }
                    let bits = steady.reduce(0) { $0 + $1.data.count } * 8
                    let base = steady.filter { !$0.isDroppable }.reduce(0) { $0 + $1.data.count } * 8
                    print(String(format: "note %@, %d kbit/s, base layer asked %@: got %.0f %%, "
                                    + "%d kbit/s, %d of 150 frames",
                                 "\(content)", bitrate / 1000, share.map { "\(Int($0 * 100)) %" } ?? "nothing",
                                 100 * Double(base) / Double(bits), bits / 5000, steady.count))
                }
            }
        }
    }

    /// The case the plan warns of: hardly any bitrate, noise, and a keyframe asked for.
    private static func keyframes(_ report: Report) async throws {
        let log = PictureLog()
        let feed = try Feed(1280, 720, fps: 30, bitrate: 300_000, log: log)
        try await pause(3)
        var delays: [Int] = []
        for _ in 0..<8 {
            let before = log.pictures.count, submitted = feed.frames
            feed.encoder.requestKeyframe()
            var frames = -1
            for _ in 0..<200 {
                try await pause(0.005)
                if log.pictures.dropFirst(before).contains(where: \.isKeyframe) {
                    frames = feed.frames - submitted
                    break
                }
            }
            delays.append(frames)
            try await pause(0.7)
        }
        feed.stop()
        report.check("keyframe within 3 frames at 300 kbit/s with noise",
                     delays.allSatisfy { (0...3).contains($0) }, "frames until it came: \(delays)")

        let burst = PictureLog()
        let again = try Feed(1280, 720, fps: 30, bitrate: 4_000_000, log: burst)
        try await pause(1)
        let since = hostSeconds()
        while hostSeconds() - since < 2 {
            again.encoder.requestKeyframe()
            try await pause(0.05)
        }
        again.stop()
        let times = burst.pictures.filter(\.isKeyframe).map(\.time.seconds)
        let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
        report.check("40 requests in 2 s: at most one keyframe per 500 ms",
                     gaps.dropFirst().allSatisfy { $0 > 0.45 } && (4...6).contains(times.count),
                     "\(times.count) keyframes, \(gaps.map { Int($0 * 1000) }) ms apart")
    }

    private static func still(_ report: Report) async throws {
        let log = PictureLog()
        let feed = try Feed(1280, 720, fps: 30, bitrate: 4_000_000, log: log, limit: 30)
        try await pause(5)
        let idle = log.pictures.filter { $0.time.seconds > log.pictures[0].time.seconds + 1.5 }
        report.check("still screen: one small picture a second", (2...4).contains(idle.count),
                     "\(idle.map(\.data.count)) bytes")
        let asked = hostSeconds(), before = log.pictures.count
        feed.encoder.requestKeyframe()
        try await pause(0.3)
        let key = log.pictures.dropFirst(before).first(where: \.isKeyframe)
        report.check("still screen: keyframe on request", key != nil,
                     key.map { "\(Int(($0.time.seconds - asked) * 1000)) ms" } ?? "")
        feed.encoder.pause()
        try await pause(0.2)
        let paused = log.pictures.count
        feed.encoder.requestKeyframe()
        try await pause(1.5)
        report.check("paused: nothing, not even on request", log.pictures.count == paused)
        report.check("times strictly increase", zip(log.pictures, log.pictures.dropFirst())
            .allSatisfy { $0.time < $1.time })
        feed.stop()
    }

    private static func large(_ folder: URL, _ report: Report) async throws {
        let stream = try await record(5120, 2880, fps: 10, bitrate: 8_000_000, seconds: 2)
        check(stream, folder.appendingPathComponent("5120.h264"), report, "5120x2880",
              expected: "4096,2304")
    }

    // MARK: Helpers

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private static func record(_ width: Int, _ height: Int, fps: Int, bitrate: Int,
                               seconds: Double, content: Feed.Content = .noise,
                               share: Double? = nil) async throws -> [LivePicture] {
        let log = PictureLog()
        let feed = try Feed(width, height, fps: fps, bitrate: bitrate, log: log, content: content,
                            share: share)
        try await pause(seconds)
        feed.stop()
        return log.pictures
    }

    private static func check(_ pictures: [LivePicture], _ file: URL, _ report: Report, _ name: String,
                              expected size: String? = nil) {
        do { try annexB(pictures).write(to: file) } catch { print("cannot write \(file.path)") }
        let info = tool(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
                         "stream=profile,width,height,has_b_frames", "-of", "csv=p=0", file.path])
        let types = tool(["ffprobe", "-v", "error", "-show_entries", "frame=pict_type", "-of",
                          "csv=p=0", file.path])
        let errors = tool(["ffmpeg", "-v", "error", "-i", file.path, "-f", "null", "-"])
        // Decoded in the order written: the numbers in the pictures must only go up.
        let row = tool(["ffmpeg", "-v", "error", "-i", file.path, "-vf", "crop=iw:2:0:ih/12,scale=20:1:flags=neighbor",
                        "-f", "rawvideo", "-pix_fmt", "gray", "-"], raw: true)
        let numbers = stride(from: 0, to: row.count - 19, by: 20).map { start in
            (0..<20).reduce(0) { $0 << 1 | (row[row.startIndex + start + $1] > 127 ? 1 : 0) }
        }
        report.check("\(name): Constrained Baseline, no B-frames, decodes cleanly",
                     info.hasPrefix("Constrained Baseline") && !types.contains("B") && errors.isEmpty
                         && (size.map { info.contains($0) } ?? true),
                     "\(info.trimmingCharacters(in: .whitespacesAndNewlines)) \(errors.prefix(200))")
        report.check("\(name): every picture decoded, in order",
                     numbers.count == pictures.count
                         && zip(numbers, numbers.dropFirst()).allSatisfy { $0 <= $1 },
                     "\(numbers.count) of \(pictures.count), last number \(numbers.last ?? -1)")
    }

    private static func units(_ picture: LivePicture) -> [Data] {
        var units: [Data] = [], offset = 0
        let data = picture.data
        while offset + 4 <= data.count {
            let length = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            units.append(data[offset + 4..<offset + 4 + length])
            offset += 4 + length
        }
        return units
    }

    private static func annexB(_ pictures: [LivePicture]) -> Data {
        pictures.reduce(into: Data()) { data, picture in
            for unit in units(picture) { data += Data([0, 0, 0, 1]) + unit }
        }
    }

    /// nal_ref_idc of the slices.
    private static func isReference(_ picture: LivePicture) -> Bool {
        units(picture).contains { [1, 5].contains($0.first! & 31) && $0.first! >> 5 & 3 != 0 }
    }

    private static func tool(_ arguments: [String]) -> String {
        String(decoding: tool(arguments, raw: true), as: UTF8.self)
    }

    private static func tool(_ arguments: [String], raw: Bool) -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return Data("could not run \(arguments[0])".utf8) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}

private final class PictureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [LivePicture] = []
    var pictures: [LivePicture] { lock.withLock { list } }
    func add(_ picture: LivePicture) { lock.withLock { list.append(picture) } }
}

extension CVPixelBuffer {
    /// Blackens all but a share of the synthetic picture's noise.
    func keepNoise(_ share: Double) {
        CVPixelBufferLockBaseAddress(self, [])
        defer { CVPixelBufferUnlockBaseAddress(self, []) }
        let height = CVPixelBufferGetHeight(self), stride = CVPixelBufferGetBytesPerRow(self)
        let kept = Int(Double(CVPixelBufferGetWidth(self)) * share) * 4
        for y in height / 2..<height / 2 + height / 8 {
            memset(CVPixelBufferGetBaseAddress(self)! + y * stride + kept, 0, stride - kept)
        }
    }
}

/// The synthetic screen, straight into the encoder.
private final class Feed: @unchecked Sendable {
    enum Content { case noise, someNoise, scrollingText }

    let encoder: LiveVideoEncoder
    private let queue = DispatchQueue(label: "feed", qos: .userInteractive)
    private var source: SyntheticSource!
    private let lock = NSLock()
    private var count = 0
    var frames: Int { lock.withLock { count } }

    init(_ width: Int, _ height: Int, fps: Int, bitrate: Int, log: PictureLog,
         limit: Int? = nil, content: Content = .noise, share: Double? = nil) throws {
        encoder = try LiveVideoEncoder(width: width, height: height, fps: fps, bitrate: bitrate,
                                       baseLayerShare: share, onPicture: { log.add($0) })
        let text = content == .scrollingText ? Self.text(width: width, height: 4 * height) : nil
        encoder.start()
        source = SyntheticSource(width: width, height: height, fps: fps, tones: [], frameLimit: limit,
                                 queue: queue, onFrame: { [unowned self] in
            lock.withLock { count += 1 }
            switch content {
            case .noise: break
            case .someNoise: $0.keepNoise(0.1)
            case .scrollingText: Self.fill($0, with: text!, offset: 6 * frames)
            }
            encoder.encode($0, at: $1)
        }, onAudio: { _, _ in })
        source.start()
    }

    func stop() {
        queue.sync { source.stop() }
        encoder.stop()
    }

    /// Shows a page moving past below the number.
    private static func fill(_ pixels: CVPixelBuffer, with page: CGContext, offset: Int) {
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let height = CVPixelBufferGetHeight(pixels), stride = CVPixelBufferGetBytesPerRow(pixels)
        for y in height / 4..<height {
            memcpy(CVPixelBufferGetBaseAddress(pixels)! + y * stride,
                   page.data! + (y + offset) % page.height * page.bytesPerRow, page.width * 4)
        }
    }

    private static func text(width: Int, height: Int) -> CGContext {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let words = "func stream over the network while recording let picture = encoder return".split(separator: " ")
        for line in 0..<height / 30 {
            let text = (0..<width / 90).map { _ in String(words.randomElement()!) }.joined(separator: " ")
            NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular),
                .foregroundColor: [NSColor.black, .systemBlue, .systemRed].randomElement()!,
            ]).draw(at: NSPoint(x: 20, y: line * 30))
        }
        NSGraphicsContext.restoreGraphicsState()
        return context
    }
}
