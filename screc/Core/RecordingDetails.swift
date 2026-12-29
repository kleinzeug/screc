import AVFoundation
import ImageIO

/// What a recording is, beyond its file: for the menu, where a file name alone
/// says little.
struct RecordingDetails: Codable, Equatable, Sendable {
    var seconds: Double?
    var width: Int?
    var height: Int?
    /// "Region", "Display", or the name of the recorded app.
    var source: String?
    /// Set if only the last stretch was kept.
    var ringSeconds: Int?

    /// Whether everything is known that the file itself can tell.
    var isMeasured: Bool { seconds != nil && width != nil && height != nil }

    /// "2:31 · Region 1280 × 720 · 54.8 MB"
    func summary(isGIF: Bool, bytes: Int64, isRecovered: Bool = false, date: String? = nil) -> String {
        var parts: [String] = []
        if let date { parts.append(date) }
        if let seconds { parts.append(Self.length(seconds)) }
        if isGIF { parts.append("GIF") }
        let size = if let width, let height { "\(width) × \(height)" } else { "" }
        let picture = [source ?? "", size].filter { !$0.isEmpty }.joined(separator: " ")
        if !picture.isEmpty { parts.append(picture) }
        if let ringSeconds { parts.append("last \(RecordingConfig.ringLabel(ringSeconds))") }
        parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        if isRecovered { parts.append("recovered") }
        return parts.joined(separator: " · ")
    }

    /// "0:07", "2:31", "1:02:03"
    static func length(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded()), 0)
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// Fills in what the file can tell. Not on the main actor.
    func measured(_ url: URL) async -> RecordingDetails {
        var copy = self
        if url.pathExtension.lowercased() == "gif" {
            copy.measureGIF(url)
            return copy
        }
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            copy.seconds = duration.seconds
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            copy.width = Int(size.width)
            copy.height = Int(size.height)
        }
        return copy
    }

    private mutating func measureGIF(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
        var total = 0.0
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
                as? [CFString: Any]
            if index == 0 {
                width = properties?[kCGImagePropertyPixelWidth] as? Int
                height = properties?[kCGImagePropertyPixelHeight] as? Int
            }
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            total += gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
        }
        if width != nil { seconds = total }
    }
}
