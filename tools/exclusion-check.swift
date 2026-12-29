// Is something screc shows during a recording really absent from it?
//
//   swiftc -swift-version 6 -parse-as-library -o /tmp/exclusion-check \
//     tools/exclusion-check.swift screc/UI/CaptureAnchorWindow.swift
//   /tmp/exclusion-check
//
// Needs a lit, unlocked screen and a terminal that may record it. Flashes a
// magenta panel in the middle of the screen for a few seconds, once per capture
// mode, always AFTER the capture has started. The first test excludes nothing
// and has to see the panel; otherwise the rest would prove nothing.
//
// Only the centre pixel of each picture is read. Nothing is stored.
// Exit code: 0 all modes pass, 1 a mode shows the panel, 2 could not be checked.
import AppKit
@preconcurrency import ScreenCaptureKit

private struct Pixel: CustomStringConvertible {
    var red = 0, green = 0, blue = 0
    var isMagenta: Bool { red > 200 && green < 90 && blue > 200 }
    var description: String { "rgb(\(red), \(green), \(blue))" }
}

private final class CentrePixel: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var pixels: [Pixel] = []

    var seen: [Pixel] { lock.withLock { pixels } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard let buffer = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let offset = CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRow(buffer)
            + CVPixelBufferGetWidth(buffer) / 2 * 4
        let bytes = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        let pixel = Pixel(red: Int(bytes[2]), green: Int(bytes[1]), blue: Int(bytes[0]))
        lock.withLock { pixels.append(pixel) }
    }
}

@main
@MainActor
private enum ExclusionCheck {
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        // Before ScreenCaptureKit is touched: asking it without permission
        // brings up the system's dialog.
        guard CGPreflightScreenCaptureAccess() else {
            unverified("this terminal may not record the screen")
        }
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { unverified("the display is off") }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true else {
            unverified("the screen is locked")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        Task {
            do {
                exit(try await run() ? 0 : 1)
            } catch {
                unverified(error.localizedDescription)
            }
        }
        NSApplication.shared.run()
    }

    static func unverified(_ reason: String) -> Never {
        print("UNVERIFIED: \(reason)")
        exit(2)
    }

    static func window(_ color: NSColor, level: NSWindow.Level, on screen: NSScreen) -> NSPanel {
        let size = NSSize(width: 240, height: 120)
        let window = NSPanel(
            contentRect: NSRect(x: screen.frame.midX - size.width / 2,
                                y: screen.frame.midY - size.height / 2,
                                width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.backgroundColor = color
        window.level = level
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        return window
    }

    static func run() async throws -> Bool {
        guard let screen = NSScreen.screens.first else { unverified("no screen") }
        // Stands in for the recorded window.
        let target = window(.darkGray, level: .normal, on: screen)
        defer { target.close() }
        let anchor = CaptureAnchorWindow.show()
        defer { anchor.close() }
        let own = try await CaptureAnchorWindow.ownApplications()
        guard own.isComplete else {
            print("FAIL: this app is missing from ScreenCaptureKit's list despite the anchor")
            return false
        }
        let content = try await SCShareableContent
            .excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              let recorded = content.windows.first(where: {
                  $0.windowID == CGWindowID(target.windowNumber)
              })
        else { unverified("the test window is not listed") }

        func panelShows(_ filter: SCContentFilter, region: Bool = false) async throws
            -> (shows: Bool, detail: String) {
            let config = SCStreamConfiguration()
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.width = 480
            config.height = 240
            config.showsCursor = false
            if region {
                config.sourceRect = CGRect(x: screen.frame.width / 2 - 200,
                                           y: screen.frame.height / 2 - 100,
                                           width: 400, height: 200)
            }
            let output = CentrePixel()
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(output, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "check"))
            try await stream.startCapture()
            try await Task.sleep(for: .milliseconds(500))
            let panel = window(.magenta, level: .statusBar, on: screen)
            defer { panel.close() }
            for step in 0..<6 {
                try await Task.sleep(for: .milliseconds(150))
                panel.alphaValue = step % 2 == 0 ? 0.98 : 1
            }
            // An excluded panel causes no new frames, so take one more picture
            // through the same filter while it is there.
            let image = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: filter, configuration: config)
            output.stream(stream, didOutputSampleBuffer: image, of: .screen)
            try await stream.stopCapture()
            let seen = output.seen
            guard let last = seen.last else { unverified("no pictures arrived") }
            return (seen.contains(where: \.isMagenta),
                    "\(seen.filter(\.isMagenta).count) of \(seen.count) pictures, last \(last)")
        }

        let control = try await panelShows(SCContentFilter(display: display, excludingWindows: []))
        guard control.shows else {
            unverified("the panel does not show without any exclusion either (\(control.detail))")
        }
        print("control: panel visible in \(control.detail)")

        let withoutScrec = SCContentFilter(display: display, excludingApplications: own.apps,
                                           exceptingWindows: [])
        let modes: [(String, SCContentFilter, Bool)] = [
            ("full screen", withoutScrec, false),
            ("region", withoutScrec, true),
            ("focused window", SCContentFilter(desktopIndependentWindow: recorded), false),
            ("selected window", SCContentFilter(display: display, including: [recorded]), true),
        ]
        var passed = true
        for (name, filter, region) in modes {
            let result = try await panelShows(filter, region: region)
            print("\(result.shows ? "FAIL" : "PASS"): \(name) — panel in \(result.detail)")
            if result.shows { passed = false }
        }
        return passed
    }
}
