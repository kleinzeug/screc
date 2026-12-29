import AppKit

/// What can be recorded right now. Asks the window server rather than
/// ScreenCaptureKit, which would bring up the permission dialog.
@MainActor
enum AgentTargets {
    static func json() -> AgentJSON {
        ["displays": .array(displays()), "windows": .array(windows().map(\.json)),
         "remembered": remembered()]
    }

    private static func displays() -> [AgentJSON] {
        NSScreen.screens.map { screen in
            ["display_id": .int(Int(screen.displayID)), "name": .string(screen.localizedName),
             "width": .int(Int(screen.frame.width)), "height": .int(Int(screen.frame.height)),
             "main": .bool(screen.displayID == CGMainDisplayID())]
        }
    }

    /// In points.
    static func size(ofDisplay id: CGDirectDisplayID) -> CGSize? {
        NSScreen.screens.first { $0.displayID == id }?.frame.size
    }

    struct Window {
        var id: CGWindowID
        var app: String
        var title: String
        /// Global AppKit coordinates.
        var frame: NSRect

        fileprivate var json: AgentJSON {
            ["window_id": .int(Int(id)), "app": .string(app), "title": .string(title),
             "width": .int(Int(frame.width)), "height": .int(Int(frame.height))]
        }
    }

    /// Front to back: the ordinary windows of other apps, as in the picker.
    static func windows() -> [Window] {
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int, pid != me,
                  let number = info[kCGWindowNumber as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 40, rect.height > 40
            else { return nil }
            return Window(id: CGWindowID(number),
                          app: info[kCGWindowOwnerName as String] as? String ?? "",
                          title: info[kCGWindowName as String] as? String ?? "",
                          frame: FocusedWindowTracker.appKitRect(fromCG: rect))
        }
    }

    /// What `last` and a pick would offer, if it still exists.
    private static func remembered() -> AgentJSON {
        .fields([
            "region": ModeMemory.usableRegion().map { display, rect in
                ["display_id": .int(Int(display)), "x": .rounded(rect.minX),
                 "y": .rounded(rect.minY), "width": .rounded(rect.width),
                 "height": .rounded(rect.height)]
            },
            "window": ModeMemory.usablePinned().map { window in
                ["window_id": .int(Int(window.windowID)), "app": .string(window.ownerName),
                 "title": .string(window.title)]
            },
        ])
    }
}
