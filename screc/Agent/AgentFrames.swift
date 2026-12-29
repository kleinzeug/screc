import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Synchronization
import VideoToolbox

/// Numbers pictures across recordings. The engine counts from 1 in each one, so
/// a number from the previous recording could otherwise pass for "unchanged".
struct AgentFrameNumbers {
    private var recordingID: String?
    private var base = 0
    private var highest = 0

    mutating func number(_ number: Int, in recordingID: String) -> Int {
        if recordingID != self.recordingID {
            self.recordingID = recordingID
            base = highest
        }
        highest = max(highest, base + number)
        return base + number
    }
}

/// Copies pictures out of the buffers of the capture. ScreenCaptureKit has five
/// of those, and the recording loses pictures if others keep them, so whoever
/// watches shares this one actor: it holds at most one at a time, and only for
/// as long as copying takes. Compressing works on the copy.
actor AgentCamera {
    enum Shot: Sendable {
        case unchanged(width: Int, height: Int)
        /// At most `maxEdge` long, never enlarged.
        case picture(CGImage)
    }

    static let shared = AgentCamera()

    #if DEBUG
    /// How many buffers were ever held at the same time.
    static let held = Mutex((now: 0, most: 0))
    #endif

    /// Nil while there is no current picture. Must stay free of suspensions,
    /// or a second caller gets in.
    func shoot(maxEdge: Int, from current: @Sendable () -> (CVPixelBuffer, Int)?,
               isKnown: @Sendable (Int) -> Bool) -> (shot: Shot, number: Int)? {
        #if DEBUG
        Self.held.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
        defer { Self.held.withLock { $0.now -= 1 } }
        #endif
        return autoreleasepool {
            guard let (pixels, number) = current() else { return nil }
            let size = AgentPicture.size(CVPixelBufferGetWidth(pixels),
                                         CVPixelBufferGetHeight(pixels), edge: Double(maxEdge))
            if isKnown(number) {
                return (.unchanged(width: size.width, height: size.height), number)
            }
            return Self.copy(pixels, size).map { (.picture($0), number) }
        }
    }

    private static func copy(_ pixels: CVPixelBuffer, _ size: (width: Int, height: Int)) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        // Also drawn if the size is right: the image is only a view of the buffer.
        return image.flatMap { AgentPicture.draw($0, size) }
    }
}

/// A picture of the recording, small enough for an agent.
struct AgentPicture {
    /// What Claude Code takes with its default limits.
    static let maxBytes = 700_000

    var jpeg: Data
    var width: Int
    var height: Int

    /// With a limit in bytes, first the quality gives way and then the size.
    static func make(_ image: CGImage, quality: Double = 0.8,
                     maxBytes: Int? = nil) -> AgentPicture? {
        var image = image
        while max(image.width, image.height) >= 16 {
            for quality in maxBytes == nil ? [quality] : [quality, 0.65, 0.5, 0.35] {
                guard let jpeg = encode(image, quality: quality) else { return nil }
                if jpeg.count < maxBytes ?? .max {
                    return .init(jpeg: jpeg, width: image.width, height: image.height)
                }
            }
            let edge = Double(max(image.width, image.height)) * 0.75
            guard let smaller = draw(image, size(image.width, image.height, edge: edge))
            else { return nil }
            image = smaller
        }
        return nil
    }

    static func size(_ width: Int, _ height: Int, edge: Double) -> (width: Int, height: Int) {
        let scale = min(1, edge / Double(max(width, height)))
        return (max(1, Int((Double(width) * scale).rounded())),
                max(1, Int((Double(height) * scale).rounded())))
    }

    /// Always into memory of its own.
    static func draw(_ image: CGImage, _ size: (width: Int, height: Int)) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    private static func encode(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
