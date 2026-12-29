import CoreMedia
import CoreVideo
import Foundation

/// The blurred preview for people who have not been let in: a few pixels of what is being
/// recorded. Attached only while somebody is there to see it. The capture queue only drops
/// the newest frame off here; it is looked at when a picture is due, once a second at most.
final class LiveStills: CaptureTap, @unchecked Sendable {
    private let onEnd: @Sendable () -> Void
    private let lock = NSLock()
    /// Nil during a pause.
    private var latest: CVPixelBuffer?

    init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }

    func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime) { lock.withLock { latest = pixels } }
    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime) {}
    func paused() { lock.withLock { latest = nil } }
    /// Followed by the picture.
    func resumed() {}
    func ended() {
        paused()
        onEnd()
    }

    /// Nil while there is nothing to show.
    var current: LiveStill? { lock.withLock { latest }.flatMap(LiveStill.init) }
}

extension LiveStill {
    /// Points looked at per pixel, in each direction. More would only take longer.
    private static let samples = 12

    /// The least a pixel stands for, in each direction. A small region would otherwise be
    /// sent as good as it is, and could be read.
    static let minBlock = 48

    /// The average over each part of the picture, so that no ordinary letter gets through.
    /// Nil for anything but BGRA, which is what the engine delivers.
    init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        // The middle of each of the points, spread evenly over the picture.
        func places(_ count: Int, _ length: Int) -> [Int] {
            let all = count * Self.samples
            return (0..<all).map { (2 * $0 + 1) * length / (2 * all) }
        }
        // As many parts as there are blocks. The still has its fixed size regardless.
        let columns = min(Self.columns, max(1, width / Self.minBlock))
        let rows = min(Self.rows, max(1, height / Self.minBlock))
        let xs = places(columns, width), ys = places(rows, height)
        var sums = [Int](repeating: 0, count: 3 * columns)
        var parts: [[Int]] = []
        let count = Self.samples * Self.samples
        for (line, y) in ys.enumerated() {
            let row = bytes + y * rowBytes
            for (index, x) in xs.enumerated() {
                let column = 3 * (index / Self.samples)
                for part in 0..<3 { sums[column + part] += Int(row[4 * x + part]) }
            }
            guard line % Self.samples == Self.samples - 1 else { continue }
            parts.append((0..<columns).map { column in
                func level(_ part: Int, _ steps: Int) -> Int {
                    (sums[3 * column + part] * steps + count * 255 / 2) / (count * 255)
                }
                return level(2, 31) << 11 | level(1, 63) << 5 | level(0, 31)
            })
            for index in sums.indices { sums[index] = 0 }
        }
        var pixels = Data(capacity: Self.byteCount)
        for y in 0..<Self.rows {
            for x in 0..<Self.columns {
                let color = parts[y * rows / Self.rows][x * columns / Self.columns]
                pixels.append(UInt8(color >> 8))
                pixels.append(UInt8(color & 255))
            }
        }
        self.init(width: width, height: height, pixels: pixels)
    }
}

/// Who gets the next still. Relays carry about one message a second, and people who want
/// to be let in come first, so there is one a second for everybody together.
struct LiveStillSchedule {
    /// One and three seconds, for a timer that is not exact.
    static let interval = 0.95
    static let visitorInterval = 2.95
    static let maxVisitors = 10

    private(set) var still: LiveStill?
    private(set) var number = 0
    private var last = -Double.infinity
    private var sent: [LiveProtocol.Visitor: (number: Int, time: Double)] = [:]

    /// `visitors`: in the order in which they came. `picture` is only asked for if somebody
    /// could get one. `send` is called until it succeeds: whoever cannot be reached must not
    /// keep the others waiting.
    mutating func send(to visitors: [LiveProtocol.Visitor], at now: Double, picture: () -> LiveStill?,
                       _ send: (LiveProtocol.Visitor, Int, LiveStill) -> Bool) {
        let visitors = visitors.prefix(Self.maxVisitors)
        sent = sent.filter { visitors.contains($0.key) }
        guard now - last >= Self.interval else { return }
        let due = visitors.filter { now - (sent[$0]?.time ?? -.infinity) >= Self.visitorInterval }
        guard !due.isEmpty, let current = picture() else { return }
        if current != still {
            still = current
            number += 1
        }
        // Whoever has waited longest first, otherwise in their order.
        let order = due.filter { sent[$0]?.number != number }.enumerated().sorted {
            let first = sent[$0.element]?.time ?? -.infinity, second = sent[$1.element]?.time ?? -.infinity
            return first == second ? $0.offset < $1.offset : first < second
        }
        guard let visitor = order.first(where: { send($0.element, number, current) })?.element else { return }
        last = now
        sent[visitor] = (number, now)
    }

    /// Their page is new, so it has none.
    mutating func startOver(_ visitor: LiveProtocol.Visitor) {
        if sent[visitor] != nil { sent[visitor]?.number = 0 }
    }
}
