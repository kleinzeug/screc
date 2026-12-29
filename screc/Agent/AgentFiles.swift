import AVFoundation
import ImageIO

/// A finished file as agents get it. Everything about the content is read from
/// the file when asked, so it is also right for files edited since.
enum AgentFiles {
    struct Entry: Sendable {
        var fileID: String
        var recordingID: String?
        var url: URL
        var created: Date
        var recovered = false
    }

    static func json(_ entry: Entry, downloadURL: String) async -> AgentJSON {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: entry.url.path))?[.size]
            as? NSNumber
        let details = await details(of: entry.url)
        return .fields([
            "file_id": .string(entry.fileID),
            "recording_id": entry.recordingID.map { .string($0) },
            "name": .string(entry.url.lastPathComponent),
            "path": .string(entry.url.path),
            "download_url": .string(downloadURL),
            "format": .string(details.format),
            "bytes": .int(bytes?.intValue ?? 0),
            "duration_s": details.duration.map { .rounded($0, digits: 2) },
            "width": details.size.map { .int(Int($0.width)) },
            "height": details.size.map { .int(Int($0.height)) },
            "created_at": .string(entry.created.formatted(.iso8601)),
            "recovered": .bool(entry.recovered),
        ])
    }

    private struct Details {
        var format: String
        var duration: Double?
        var size: CGSize?
    }

    private static func details(of url: URL) async -> Details {
        if url.pathExtension.lowercased() == "gif" { return gifDetails(of: url) }
        var details = Details(format: RecordingConfig.Format.mp4.rawValue)
        let asset = AVURLAsset(url: url)
        details.duration = try? await asset.load(.duration).seconds
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, formats) = try? await track.load(.naturalSize, .formatDescriptions)
        else { return details }
        details.size = size
        if formats.first?.mediaSubType == .hevc {
            details.format = RecordingConfig.Format.hevc.rawValue
        }
        return details
    }

    private static func gifDetails(of url: URL) -> Details {
        var details = Details(format: RecordingConfig.Format.gif.rawValue)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return details }
        var duration = 0.0
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
                as? [CFString: Any]
            if index == 0, let width = properties?[kCGImagePropertyPixelWidth] as? Double,
               let height = properties?[kCGImagePropertyPixelHeight] as? Double {
                details.size = CGSize(width: width, height: height)
            }
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            duration += gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
        }
        details.duration = duration
        return details
    }
}
