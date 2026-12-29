import CoreMedia
import Foundation

/// The tracks of a recording. Raw values are stored in chunk files.
enum FootageTrack: UInt8, CaseIterable, Sendable {
    case video = 0, systemAudio = 1, microphone = 2
}

/// One encoded frame or audio packet, on the recording's own timeline: it
/// starts at zero with the first frame, and pauses do not exist on it.
struct EncodedSample: Sendable {
    var track: FootageTrack
    var pts: CMTime
    var dts: CMTime
    /// Audio packets only; a frame lasts until the next one.
    var duration: CMTime
    var isSync: Bool
    var data: Data

    var end: CMTime { CMTimeAdd(pts, duration) }
}

/// Receives everything the encoder produces, in order. The chunk writer is one
/// such receiver; anything else that needs the encoded stream plugs in here.
protocol EncodedSampleSink: AnyObject {
    func trackReady(_ track: FootageTrack, format: CMFormatDescription)
    func append(_ sample: EncodedSample)
}

/// A stretch of encoded footage on disk that can be decoded on its own: it
/// opens with a keyframe and carries the formats and the audio lead-in it
/// needs. An append-only log of records rather than a movie file, because then
///  - whatever was written before a crash is readable, with no index to finish
///  - consecutive chunks join sample by sample, with no per-file edit lists or
///    re-applied encoder priming to undo
/// It only ever lives in the hidden buffer folder; users get MP4s.
///
/// Record: kind (1 byte), payload length (UInt32 LE), payload.
enum ChunkFile {
    static let pathExtension = "footage"

    enum Failure: LocalizedError {
        case unreadable(String)
        /// Nothing in it: the recording broke off right after opening it.
        case empty
        var errorDescription: String? {
            switch self {
            case .unreadable(let why): "Unreadable footage: \(why)"
            case .empty: "Empty footage"
            }
        }
    }

    private enum Kind: UInt8 { case start = 1, format, sample, end }
    private static let sampleHeaderLength = 2 + 3 * 12

    static func url(in directory: URL, id: Int) -> URL {
        directory.appendingPathComponent(String(format: "%06d", id))
            .appendingPathExtension(pathExtension)
    }

    // MARK: Writing

    final class Writer {
        private let handle: FileHandle

        init(url: URL, start: CMTime) throws {
            try Data().write(to: url, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: url)
            try write(.start, ChunkFile.encode(start))
        }

        @discardableResult
        func write(format: CMFormatDescription, for track: FootageTrack) throws -> Int {
            try write(.format, Data([track.rawValue]) + ChunkFile.encode(format))
        }

        @discardableResult
        func write(_ sample: EncodedSample) throws -> Int {
            var payload = Data(capacity: ChunkFile.sampleHeaderLength + sample.data.count)
            payload.append(sample.track.rawValue)
            payload.append(sample.isSync ? 1 : 0)
            payload.append(ChunkFile.encode(sample.pts))
            payload.append(ChunkFile.encode(sample.dts))
            payload.append(ChunkFile.encode(sample.duration))
            payload.append(sample.data)
            return try write(.sample, payload)
        }

        func close(end: CMTime) throws {
            try write(.end, ChunkFile.encode(end))
            try handle.close()
        }

        @discardableResult
        private func write(_ kind: Kind, _ payload: Data) throws -> Int {
            var record = Data(capacity: 5 + payload.count)
            record.append(kind.rawValue)
            withUnsafeBytes(of: UInt32(payload.count).littleEndian) { record.append(contentsOf: $0) }
            record.append(payload)
            // One write per record, straight to the file: a crash can cut the
            // last record short but never leaves a hole.
            try handle.write(contentsOf: record)
            return record.count
        }
    }

    /// Lets a closed chunk last until `end`, a moment longer than before: of
    /// two ends the later record counts.
    static func extend(_ url: URL, to end: CMTime) throws {
        let time = encode(end)
        var record = Data([Kind.end.rawValue])
        withUnsafeBytes(of: UInt32(time.count).littleEndian) { record.append(contentsOf: $0) }
        record.append(time)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: record)
    }

    // MARK: Reading

    struct Contents {
        var start: CMTime
        /// Nil if the chunk was never closed, i.e. after a crash.
        var end: CMTime?
        var formats: [FootageTrack: CMFormatDescription] = [:]
        /// The formats as they are in the file. Only these can be compared: one
        /// that was read back does not equal the one it was written from.
        var formatData: [FootageTrack: Data] = [:]
        /// In file order — decode order within each track. The payloads are
        /// slices of the memory-mapped file.
        var samples: [EncodedSample] = []

        /// `end`, or for an unclosed chunk one frame past the last one.
        var effectiveEnd: CMTime {
            if let end { return end }
            let times = samples.filter { $0.track == .video }.map(\.pts).sorted()
            guard let last = times.last else { return start }
            let gap = times.count > 1
                ? CMTimeSubtract(last, times[times.count - 2]) : CMTime(value: 1, timescale: 30)
            return CMTimeAdd(last, gap)
        }
    }

    /// Reads up to the end or the first incomplete record.
    static func read(_ url: URL) throws -> Contents {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        var contents: Contents?
        var offset = 0
        records: while offset + 5 <= data.count {
            guard let kind = Kind(rawValue: data[offset]) else { break }
            let length = Int(UInt32(littleEndian: data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset + 1, as: UInt32.self)
            }))
            let body = offset + 5
            guard body + length <= data.count else { break }
            switch kind {
            case .start:
                guard length == 12 else { break records }
                contents = Contents(start: time(in: data, at: body))
            case .end:
                guard length == 12 else { break records }
                contents?.end = time(in: data, at: body)
            case .format:
                guard length > 1, let track = FootageTrack(rawValue: data[body]) else { break records }
                let stored = data.subdata(in: body + 1..<body + length)
                contents?.formatData[track] = stored
                contents?.formats[track] = format(from: stored, track: track)
            case .sample:
                guard length >= sampleHeaderLength,
                      let track = FootageTrack(rawValue: data[body]) else { break records }
                contents?.samples.append(EncodedSample(
                    track: track,
                    pts: time(in: data, at: body + 2),
                    dts: time(in: data, at: body + 14),
                    duration: time(in: data, at: body + 26),
                    isSync: data[body + 1] == 1,
                    data: data[body + sampleHeaderLength..<body + length]))
            }
            offset = body + length
        }
        guard let contents else {
            throw data.isEmpty ? Failure.empty : Failure.unreadable("no header")
        }
        // Broke off before the encoder returned the first frame: at most a
        // moment of sound, which makes no movie.
        if contents.end == nil, offset == data.count,
           !contents.samples.contains(where: { $0.track == .video }) {
            throw Failure.empty
        }
        guard contents.formats[.video] != nil,
              contents.samples.contains(where: { $0.track == .video })
        else { throw Failure.unreadable("no picture") }
        return contents
    }

    // MARK: Encoding helpers

    fileprivate static func encode(_ time: CMTime) -> Data {
        // Invalid times (an absent DTS or duration) become 0/0.
        let valid = time.isNumeric
        var data = Data(capacity: 12)
        withUnsafeBytes(of: (valid ? time.value : 0).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: (valid ? time.timescale : 0).littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    private static func time(in data: Data, at offset: Int) -> CMTime {
        data.withUnsafeBytes {
            let value = Int64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: Int64.self))
            let scale = Int32(littleEndian: $0.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self))
            return scale > 0 ? CMTime(value: value, timescale: scale) : .invalid
        }
    }

    /// Format descriptions travel as the sample descriptions a movie file
    /// would hold, codec parameters included.
    static func encode(_ format: CMFormatDescription) throws -> Data {
        var block: CMBlockBuffer?
        let status = format.mediaType == .video
            ? CMVideoFormatDescriptionCopyAsBigEndianImageDescriptionBlockBuffer(
                allocator: nil, videoFormatDescription: format,
                stringEncoding: CFStringGetSystemEncoding(), flavor: nil, blockBufferOut: &block)
            : CMAudioFormatDescriptionCopyAsBigEndianSoundDescriptionBlockBuffer(
                allocator: nil, audioFormatDescription: format, flavor: nil, blockBufferOut: &block)
        guard status == noErr, let block else {
            throw ScrecError.writerFailed("format description (\(status))")
        }
        return try block.dataBytes()
    }

    private static func format(from data: Data, track: FootageTrack) -> CMFormatDescription? {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var format: CMFormatDescription?
            if track == .video {
                CMVideoFormatDescriptionCreateFromBigEndianImageDescriptionData(
                    allocator: nil, bigEndianImageDescriptionData: base, size: data.count,
                    stringEncoding: CFStringGetSystemEncoding(), flavor: nil,
                    formatDescriptionOut: &format)
            } else {
                CMAudioFormatDescriptionCreateFromBigEndianSoundDescriptionData(
                    allocator: nil, bigEndianSoundDescriptionData: base, size: data.count,
                    flavor: nil, formatDescriptionOut: &format)
            }
            return format
        }
    }
}
