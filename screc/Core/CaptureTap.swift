import CoreMedia
import CoreVideo

/// Sees a recording's finished frames and raw audio before they are encoded.
/// Live streaming and the agent interface attach one each, and only while somebody
/// is watching.
///
/// Everything is called on the engine's `sampleQueue`, so a tap must not block. It
/// may keep at most one frame beyond the call: ScreenCaptureKit's pool has five
/// buffers. Times are capture times on the host clock, never the recording's
/// timeline, and strictly increase per tap. Nothing captured during a pause arrives.
protocol CaptureTap: AnyObject, Sendable {
    /// With the input overlay drawn in. Must not be modified.
    func frame(_ pixels: CVPixelBuffer, capturedAt time: CMTime)
    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt time: CMTime)
    func paused()
    /// Followed by the picture from before the pause, stamped now.
    func resumed()
    /// The last call.
    func ended()
}

/// The engine's side: who is attached and what they may see. Confined to
/// `sampleQueue`, and knows nothing about the recording, which must not depend on
/// who is watching.
struct CaptureTaps {
    private enum Stage { case running, paused, ended }

    private struct Attachment {
        let tap: any CaptureTap
        var lastTime = CMTime.negativeInfinity
    }

    private var attachments: [Attachment] = []
    private var stage = Stage.running
    /// What the recording shows right now. Unlike the engine's `lastFrame`, it also
    /// follows the overlay on a still screen.
    private var picture: CVPixelBuffer?
    /// Rises with every real change of the picture.
    private var pictureNumber = 0

    /// Nil while paused, once ended and before the first frame.
    var currentFrame: (pixels: CVPixelBuffer, number: Int)? {
        guard stage == .running, let picture else { return nil }
        return (picture, pictureNumber)
    }

    // MARK: Who watches

    /// Delivers the current picture at once, because a still screen sends none.
    mutating func attach(_ tap: any CaptureTap, at now: CMTime) {
        guard !attachments.contains(where: { $0.tap === tap }) else { return }
        guard stage != .ended else {
            tap.ended()
            return
        }
        attachments.append(Attachment(tap: tap))
        if stage == .paused {
            tap.paused()
        } else if let picture {
            deliver(picture, to: attachments.count - 1, at: now)
        }
    }

    mutating func detach(_ tap: any CaptureTap) {
        attachments.removeAll { $0.tap === tap }
    }

    // MARK: What happens

    mutating func frame(_ pixels: CVPixelBuffer, at time: CMTime) {
        guard stage != .ended else { return }
        picture = pixels
        pictureNumber += 1
        // One from just before the pause can arrive late. It is delivered on resuming.
        guard stage == .running else { return }
        for index in attachments.indices { deliver(pixels, to: index, at: time) }
    }

    func audio(_ sample: CMSampleBuffer, track: FootageTrack, at time: CMTime) {
        guard stage == .running else { return }
        for attachment in attachments {
            attachment.tap.audio(sample, track: track, capturedAt: time)
        }
    }

    mutating func pause() {
        guard stage == .running else { return }
        stage = .paused
        attachments.forEach { $0.tap.paused() }
    }

    mutating func resume(at now: CMTime) {
        guard stage == .paused else { return }
        stage = .running
        for index in attachments.indices {
            attachments[index].tap.resumed()
            if let picture { deliver(picture, to: index, at: now) }
        }
    }

    mutating func end() {
        guard stage != .ended else { return }
        stage = .ended
        picture = nil
        attachments.forEach { $0.tap.ended() }
        attachments = []
    }

    /// A repeat stamped "now" can overtake a frame captured a moment earlier. That
    /// frame may be the last one for a long time, so it is moved rather than dropped.
    private mutating func deliver(_ pixels: CVPixelBuffer, to index: Int, at time: CMTime) {
        let last = attachments[index].lastTime
        let time = time > last ? time
            : CMTimeAdd(last, CMTime(value: 1, timescale: VideoClock.timescale))
        attachments[index].lastTime = time
        attachments[index].tap.frame(pixels, capturedAt: time)
    }
}
