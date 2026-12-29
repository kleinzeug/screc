import CoreMedia
import Foundation
import VideoToolbox

/// One encoded picture of the stream.
struct LivePicture: Sendable {
    /// NAL units with four-byte length prefixes; SPS and PPS come before a keyframe.
    let data: Data
    /// Capture time on the host clock.
    let time: CMTime
    let isKeyframe: Bool
    /// No later picture refers to this one, so a slow viewer can go without it.
    let isDroppable: Bool
}

/// The stream's own encoder, separate from the recording's: H.264 Constrained
/// Baseline, which every browser takes, keyframes only when somebody needs one, and
/// a bitrate that can change at any time.
///
/// Always works on the newest frame. While two are being encoded, the next one waits
/// and is replaced by any that follow.
final class LiveVideoEncoder: @unchecked Sendable {
    /// H.264 level 5.2, which is as far as browsers go.
    static let maxSide = 4096, maxArea = 4096 * 2304
    private static let maxInFlight = 2
    static let keyframeSpacing = 0.5
    /// Chrome asks for a keyframe after three seconds without a picture, forever.
    private static let idleInterval = 1.0

    let width: Int, height: Int
    private let session: VTCompressionSession
    private let queue = DispatchQueue(label: "app.screc.live.video", qos: .userInteractive)
    private let onPicture: @Sendable (LivePicture) -> Void

    // MARK: Written by the capture queue, under the lock
    private let lock = NSLock()
    /// The newest frame; the engine holds on to the same one. Kept for repeats.
    private var latest: (pixels: CVPixelBuffer, time: CMTime)?
    private var isLatestNew = false

    // MARK: Confined to `queue`
    private var timer: DispatchSourceTimer?
    private var inFlight = 0
    private var isKeyframeWanted = true
    private var isKeyframeInFlight = false
    private var lastKeyframe = -Double.infinity
    private var lastSubmission = -Double.infinity
    private var lastTime = CMTime.negativeInfinity
    /// The encoder dropped the newest frame; it is still missing at the other end.
    private var needsRepeat = false
    private var hasColor = false
    private var isStopped = false

    /// `onPicture` runs on the encoder's queue, in order.
    init(width: Int, height: Int, fps: Int, bitrate: Int, baseLayerShare: Double? = nil,
         onPicture: @escaping @Sendable (LivePicture) -> Void) throws {
        (self.width, self.height) = Self.streamSize(width: width, height: height)
        self.onPicture = onPicture
        // Without low-latency rate control the encoder overshoots its target by far.
        let specification = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(self.width), height: Int32(self.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else {
            throw ScrecError.writerFailed("live encoder (\(self.width)×\(self.height), \(status))")
        }
        session = created
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel:
                kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            // Every other picture is droppable.
            kVTCompressionPropertyKey_BaseLayerFrameRateFraction: 0.5,
        ]
        if let baseLayerShare {
            properties[kVTCompressionPropertyKey_BaseLayerBitRateFraction] = baseLayerShare
        }
        for (key, value) in properties { set(key, value) }
    }

    deinit { VTCompressionSessionInvalidate(session) }

    /// The recording's size, scaled down if browsers could not decode it.
    static func streamSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = min(1, Double(maxSide) / Double(max(width, height)),
                        (Double(maxArea) / Double(width * height)).squareRoot())
        guard scale < 1 else { return (width, height) }
        return (max(2, Int(Double(width) * scale) & ~1), max(2, Int(Double(height) * scale) & ~1))
    }

    // MARK: Input, from any thread

    func start() {
        queue.async { [self] in
            guard timer == nil, !isStopped else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func encode(_ pixels: CVPixelBuffer, at time: CMTime) {
        lock.withLock {
            latest = (pixels, time)
            isLatestNew = true
        }
        queue.async { [self] in submitNew() }
    }

    /// Stays pending until a keyframe has come out: the rate controller may drop the
    /// very frame it was requested for.
    func requestKeyframe() {
        queue.async { [self] in
            isKeyframeWanted = true
            repeatLatest()
        }
    }

    func setBitrate(_ bitrate: Int) {
        queue.async { [self] in set(kVTCompressionPropertyKey_AverageBitRate, bitrate) }
    }

    /// Forgets the picture, and starts with a keyframe when the next one comes.
    func pause() {
        lock.withLock { latest = nil; isLatestNew = false }
        queue.async { [self] in isKeyframeWanted = true }
    }

    /// Waits for the frames being encoded. Nothing comes out any more afterwards.
    func stop() {
        lock.withLock { latest = nil; isLatestNew = false }
        queue.sync {
            isStopped = true
            timer?.cancel()
            timer = nil
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    // MARK: Encoding, on `queue`

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private func tick() {
        let isIdle = Self.now.seconds - lastSubmission >= Self.idleInterval
        if isIdle || isKeyframeWanted || needsRepeat { repeatLatest() }
    }

    private func submitNew() {
        guard inFlight < Self.maxInFlight else { return }
        let frame = lock.withLock {
            defer { isLatestNew = false }
            return isLatestNew ? latest : nil
        }
        if let frame { submit(frame.pixels, at: frame.time) }
    }

    /// The same picture again, stamped now.
    private func repeatLatest() {
        guard inFlight < Self.maxInFlight else { return }
        let frame = lock.withLock {
            isLatestNew = false
            return latest
        }
        // Waiting for the spacing: not worth a picture that shows nothing new.
        if isKeyframeWanted, !mayForceKeyframe, !needsRepeat,
           Self.now.seconds - lastSubmission < Self.idleInterval { return }
        if let frame { submit(frame.pixels, at: Self.now) }
    }

    private var mayForceKeyframe: Bool {
        !isKeyframeInFlight && Self.now.seconds - lastKeyframe >= Self.keyframeSpacing
    }

    private func submit(_ pixels: CVPixelBuffer, at time: CMTime) {
        guard !isStopped else { return }
        if !hasColor {
            hasColor = true
            adoptColor(of: pixels)
        }
        // A repeat stamped "now" can overtake a frame captured a moment earlier.
        let time = time > lastTime ? time
            : CMTimeAdd(lastTime, CMTime(value: 1, timescale: 90_000))
        let forced = isKeyframeWanted && mayForceKeyframe
        lastTime = time
        lastSubmission = Self.now.seconds
        needsRepeat = false
        inFlight += 1
        if forced { isKeyframeInFlight = true }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: time, duration: .invalid,
            frameProperties: forced
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            let picture = status == noErr ? sample.flatMap(LivePicture.init) : nil
            queue.async { self.finished(picture, forced: forced, time: time) }
        }
        if status != noErr {
            Log.engine.error("live encoder: \(status)")
            inFlight -= 1
            if forced { isKeyframeInFlight = false }
        }
    }

    private func finished(_ picture: LivePicture?, forced: Bool, time: CMTime) {
        inFlight -= 1
        if forced { isKeyframeInFlight = false }
        guard !isStopped else { return }
        if let picture {
            if picture.isKeyframe {
                isKeyframeWanted = false
                lastKeyframe = Self.now.seconds
            }
            onPicture(picture)
        } else if time == lastTime {
            needsRepeat = true
        }
        submitNew()
        if isKeyframeWanted, mayForceKeyframe { repeatLatest() }
    }

    private func set(_ key: CFString, _ value: Any) {
        let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        if status != noErr { Log.engine.notice("live encoder ignored \(key as String): \(status)") }
    }

    /// Browsers assume BT.601 or 709 by size unless told.
    private func adoptColor(of pixels: CVPixelBuffer) {
        for (attachment, property) in [
            (kCVImageBufferColorPrimariesKey, kVTCompressionPropertyKey_ColorPrimaries),
            (kCVImageBufferTransferFunctionKey, kVTCompressionPropertyKey_TransferFunction),
            (kCVImageBufferYCbCrMatrixKey, kVTCompressionPropertyKey_YCbCrMatrix),
        ] {
            if let value = CVBufferCopyAttachment(pixels, attachment, nil) { set(property, value) }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }
}

extension LivePicture {
    init?(_ sample: CMSampleBuffer) {
        guard let body = try? sample.dataBuffer?.dataBytes() else { return nil }
        let attachments = (CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        isKeyframe = !(attachments?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        isDroppable = attachments?[kCMSampleAttachmentKey_IsDependedOnByOthers] as? Bool == false
        time = sample.presentationTimeStamp
        guard isKeyframe, let format = sample.formatDescription else {
            data = body
            return
        }
        var parameters = Data()
        for index in 0..<2 {
            var bytes: UnsafePointer<UInt8>?
            var count = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &bytes,
                parameterSetSizeOut: &count, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil) == noErr, let bytes else { return nil }
            withUnsafeBytes(of: UInt32(count).bigEndian) { parameters.append(contentsOf: $0) }
            parameters.append(bytes, count: count)
        }
        data = parameters + body
    }
}
