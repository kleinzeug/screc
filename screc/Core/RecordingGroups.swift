import AppKit

/// Sorts recordings by how long ago they were made, in days of the calendar.
enum RecordingGroup: Int, CaseIterable {
    case recent, yesterday, lastWeek, lastMonth, other

    var title: String {
        switch self {
        case .recent: "Recent Recordings"
        case .yesterday: "Yesterday"
        case .lastWeek: "Last Week"
        case .lastMonth: "Last Month"
        case .other: "Other"
        }
    }

    /// Last week: the seven days before yesterday; last month: the thirty before those.
    init(_ date: Date, now: Date = Date(), calendar: Calendar = .current) {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        self = switch days {
        case ..<1: .recent
        case 1: .yesterday
        case ..<9: .lastWeek
        case ..<39: .lastMonth
        default: .other
        }
    }
}

/// "Today 14:32", "Yesterday 09:10", "Mon 22 Dec 18:05", in the order and with the clock of
/// the user's region.
enum RecordingDate {
    static func text(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                     locale: Locale = .autoupdatingCurrent) -> String {
        let time = DateFormatter()
        time.locale = locale
        time.timeZone = calendar.timeZone
        time.dateStyle = .none
        time.timeStyle = .short
        return day(date, now: now, calendar: calendar, locale: locale) + " " + time.string(from: date)
    }

    private static func day(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        switch RecordingGroup(date, now: now, calendar: calendar) {
        case .recent: return "Today"
        case .yesterday: return "Yesterday"
        default:
            let isThisYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            let day = DateFormatter()
            day.locale = locale
            day.timeZone = calendar.timeZone
            day.setLocalizedDateFormatFromTemplate(isThisYear ? "EEEdMMM" : "dMMMyyyy")
            return day.string(from: date)
        }
    }
}

/// Whether the next recording goes on with a ring recording.
enum RingState {
    case continues
    /// It was the last one, but with these settings the next recording is a new one.
    case closed
}

/// Finds the ring recording that is gone on with if the user records now.
@MainActor
struct RingOutlook {
    private var open: String?
    private var closed: String?

    init(config: RecordingConfig = PresetLibrary.currentConfig,
         storage: URL = RecordingStore.directory) {
        // Newest first. Those of agents go on by themselves.
        let parked = ParkedFootage.all(in: [storage]).filter {
            !$0.manifest.kind.byAgent && !$0.manifest.isSpent && $0.manifest.file.isUnchanged
        }
        // As the engine decides: the most recent one of its kind.
        open = parked.first { Self.isNext($0.manifest.kind, config) }.map { Self.path($0.manifest.file.url) }
        if let newest = parked.first.map({ Self.path($0.manifest.file.url) }), newest != open {
            closed = newest
        }
    }

    func state(of url: URL) -> RingState? {
        let path = Self.path(url)
        return path == open ? .continues : path == closed ? .closed : nil
    }

    private static func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    /// Which mode comes next is up to the user, so each is compared with what that mode
    /// recorded last.
    private static func isNext(_ kind: RingKind, _ config: RecordingConfig) -> Bool {
        guard config.ringSeconds > 0, kind.config == config,
              kind.sound == ScreenRecorderEngine.soundTracks(for: config).map(\.rawValue)
        else { return false }
        guard let size = expectedSize(mode: kind.mode, config) else { return true }
        return size == (kind.width, kind.height)
    }

    /// Nil if it depends on what will be recorded.
    private static func expectedSize(mode: String, _ config: RecordingConfig) -> (Int, Int)? {
        let display: CGDirectDisplayID, points: CGSize
        switch mode {
        case "region":
            guard let (id, rect) = ModeMemory.usableRegion() else { return nil }
            (display, points) = (id, rect.size)
        case "display":
            guard let id = ModeMemory.usableDisplay(), let screen = screen(id) else { return nil }
            (display, points) = (id, screen.frame.size)
        default: return nil
        }
        guard let scale = screen(display)?.backingScaleFactor else { return nil }
        return ScreenRecorderEngine.outputPixelSize(
            contentPoints: points, scale: scale, maxWidth: config.maxWidth, maxHeight: config.maxHeight)
    }

    private static func screen(_ id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == id }
    }
}
