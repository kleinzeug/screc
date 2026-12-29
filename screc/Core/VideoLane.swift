import AVFoundation
import VideoToolbox

/// Frames in, encoded frames out, from one VideoToolbox session that runs for
/// the whole recording. Owning the session (instead of letting AVAssetWriter
/// hide it) is what allows a keyframe exactly where a clip has to start.
///
/// Confined to the caller's queue, except for the encoder's own callback,
/// which only touches the locked `finished` list.
final class VideoLane: @unchecked Sendable {
    /// More frames than this inside the encoder means it cannot keep up.
    private static let maxInFlight = 16

    private let session: VTCompressionSession
    private let queue: DispatchQueue
    private let onFormat: (CMFormatDescription) -> Void
    private let onFrame: (EncodedSample) -> Void
    /// The encoder dropped a frame that was to be a keyframe.
    private let onLostKeyframe: () -> Void
    private var format: CMFormatDescription?
    private var hasStarted = false

    private let lock = NSLock()
    private var finished: [CMSampleBuffer] = []
    private var inFlight = 0
    private var failure: OSStatus = noErr
    private var lostKeyframe = false

    /// Buffers in the session's preferred layout, for frames composed here.
    var pixelBufferPool: CVPixelBufferPool? { VTCompressionSessionGetPixelBufferPool(session) }

    init(width: Int, height: Int, config: RecordingConfig, queue: DispatchQueue,
         onFormat: @escaping (CMFormatDescription) -> Void,
         onFrame: @escaping (EncodedSample) -> Void,
         onLostKeyframe: @escaping () -> Void) throws {
        self.queue = queue
        self.onLostKeyframe = onLostKeyframe
        self.onFormat = onFormat
        self.onFrame = onFrame
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let hevc = config.format == .hevc
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let session = created else {
            throw ScrecError.writerFailed("video settings rejected (\(width)×\(height), \(status))")
        }
        self.session = session

        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AverageBitRate: config.encodedVideoBitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: config.maxFPS,
            // Long GOP: screen content is mostly static. In ring mode the
            // chunk cuts set the pace (by time, not frames), and the encoder's
            // own keyframes would only come in between.
            kVTCompressionPropertyKey_MaxKeyFrameInterval:
                config.maxFPS * max(config.keyframeSeconds, 1) * (config.ringSeconds > 0 ? 2 : 1),
            kVTCompressionPropertyKey_AllowFrameReordering: config.allowBFrames,
        ]
        if hevc {
            // HEVC may otherwise lead a keyframe with frames that need the
            // previous GOP — a clip starting there could not decode them.
            properties[kVTCompressionPropertyKey_AllowOpenGOP] = false
        } else {
            properties[kVTCompressionPropertyKey_ProfileLevel] = switch config.h264Profile {
            case "baseline": kVTProfileLevel_H264_Baseline_AutoLevel
            case "main": kVTProfileLevel_H264_Main_AutoLevel
            default: kVTProfileLevel_H264_High_AutoLevel
            }
            // CABAC requires Main/High profile.
            if config.h264CABAC, config.h264Profile != "baseline" {
                properties[kVTCompressionPropertyKey_H264EntropyMode] =
                    kVTH264EntropyMode_CABAC
            }
        }
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if status != noErr {
                Log.engine.notice("encoder ignored \(key as String): \(status)")
            }
        }
    }

    /// Passes the capture's colour tags on, as AVAssetWriter does. The session
    /// takes them only as properties, and only before its first frame.
    private func adoptColor(of pixels: CVPixelBuffer) {
        for (attachment, property) in [
            (kCVImageBufferColorPrimariesKey, kVTCompressionPropertyKey_ColorPrimaries),
            (kCVImageBufferTransferFunctionKey, kVTCompressionPropertyKey_TransferFunction),
            (kCVImageBufferYCbCrMatrixKey, kVTCompressionPropertyKey_YCbCrMatrix),
        ] {
            guard let value = CVBufferCopyAttachment(pixels, attachment, nil) else { continue }
            VTSessionSetProperty(session, key: property, value: value)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    /// False if the frame was dropped because the encoder is behind.
    func encode(_ pixels: CVPixelBuffer, at time: CMTime, keyframe: Bool) throws -> Bool {
        let behind = lock.withLock { inFlight >= Self.maxInFlight }
        if behind, !keyframe { return false }
        if !hasStarted {
            hasStarted = true
            adoptColor(of: pixels)
        }
        #if DEBUG
        if keyframe, swallowsNextKeyframe {
            swallowsNextKeyframe = false
            lock.withLock { lostKeyframe = true }
            queue.async { [weak self] in self?.deliver() }
            return true
        }
        #endif
        lock.withLock { inFlight += 1 }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: time, duration: .invalid,
            frameProperties: keyframe
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            lock.withLock {
                inFlight -= 1
                if status != noErr {
                    failure = status
                } else if let sample {
                    finished.append(sample)
                } else if keyframe {
                    lostKeyframe = true
                }
            }
            // Under `flush` the caller collects these itself, and this finds
            // nothing left to do.
            queue.async { [weak self] in self?.deliver() }
        }
        guard status == noErr else {
            lock.withLock { inFlight -= 1 }
            throw ScrecError.writerFailed("video encoder (\(status))")
        }
        return true
    }

    /// Hands out every frame accepted so far before returning.
    func flush() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        deliver()
    }

    /// Set once the encoder has failed; it does not recover.
    var error: Error? {
        let status = lock.withLock { failure }
        return status == noErr ? nil : ScrecError.writerFailed("video encoder (\(status))")
    }

    #if DEBUG
    /// What VideoToolbox reports when a hardware encoder breaks down.
    func simulateFailure() { lock.withLock { failure = kVTVideoEncoderMalfunctionErr } }
    /// The encoder swallows the next keyframe without an error.
    var swallowsNextKeyframe = false
    #endif

    private func deliver() {
        let (samples, lostKeyframe) = lock.withLock {
            defer {
                finished.removeAll()
                self.lostKeyframe = false
            }
            return (finished, self.lostKeyframe)
        }
        if lostKeyframe { onLostKeyframe() }
        for sample in samples {
            if let description = sample.formatDescription, description != format {
                format = description
                onFormat(description)
            }
            guard let data = try? sample.dataBuffer?.dataBytes() else { continue }
            let notSync = (CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: false) as? [[CFString: Any]])?
                .first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            let dts = sample.decodeTimeStamp
            onFrame(EncodedSample(track: .video, pts: sample.presentationTimeStamp,
                                  dts: dts.isNumeric ? dts : sample.presentationTimeStamp,
                                  duration: .invalid, isSync: !notSync, data: data))
        }
    }
}
