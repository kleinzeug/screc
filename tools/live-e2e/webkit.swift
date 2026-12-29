// Opens a page in Safari's engine, in a window nobody sees, runs a script in it and prints
// what that returns.  webkit <address> <script file> <picture.png> [width height]
import AppKit
import WebKit

@MainActor final class Runner: NSObject, WKNavigationDelegate {
  let script: String, picture: URL
  init(script: String, picture: URL) { self.script = script; self.picture = picture }

  func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
    view.callAsyncJavaScript(script, in: nil, in: .page) { result in
      switch result {
      case .success(let value): print(value as? String ?? "null")
      case .failure(let error): print("{\"error\":\"\((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error)\"}")
      }
      view.takeSnapshot(with: nil) { image, _ in
        if let data = image?.tiffRepresentation, let map = NSBitmapImageRep(data: data) {
          try? map.representation(using: .png, properties: [:])?.write(to: self.picture)
        }
        exit(0)
      }
    }
  }
}

MainActor.assumeIsolated {
  let arguments = CommandLine.arguments
  let app = NSApplication.shared
  app.setActivationPolicy(.prohibited)
  let configuration = WKWebViewConfiguration()
  configuration.mediaTypesRequiringUserActionForPlayback = []
  configuration.websiteDataStore = .nonPersistent()
  configuration.preferences.inactiveSchedulingPolicy = .none
  // Never let a page store a key: the engine would wrap it with one from the user's keychain,
  // and macOS would ask them for it. Without a store the page keeps its key in memory.
  configuration.userContentController.addUserScript(WKUserScript(source: """
    Object.defineProperty(window, 'indexedDB', { value: { open() { throw new DOMException('no', 'SecurityError'); } } });
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
  let size = NSSize(width: arguments.count > 5 ? Double(arguments[4])! : 1100, height: arguments.count > 5 ? Double(arguments[5])! : 700)
  let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
  window.alphaValue = 0.01
  window.ignoresMouseEvents = true
  window.level = .init(-1000)
  let view = WKWebView(frame: window.contentLayoutRect, configuration: configuration)
  // Nobody sees it, yet it must run as if somebody did.
  let occlusion = Selector(("_setWindowOcclusionDetectionEnabled:"))
  if view.responds(to: occlusion) {
    typealias Set = @convention(c) (NSObject, Selector, Bool) -> Void
    unsafeBitCast(view.method(for: occlusion), to: Set.self)(view, occlusion, false)
  }
  // Nor does anybody hear it. Without this there is no test at all.
  let mute = Selector(("_setPageMuted:"))
  guard view.responds(to: mute) else { print("{\"error\":\"cannot be muted\"}"); exit(1) }
  typealias Mute = @convention(c) (NSObject, Selector, UInt) -> Void
  unsafeBitCast(view.method(for: mute), to: Mute.self)(view, mute, 1)
  let script = try! String(contentsOfFile: arguments[2], encoding: .utf8)
  let runner = Runner(script: script, picture: URL(fileURLWithPath: arguments[3]))
  view.navigationDelegate = runner
  window.contentView = view
  window.orderFrontRegardless()
  view.load(URLRequest(url: URL(string: arguments[1])!))
  DispatchQueue.main.asyncAfter(deadline: .now() + 60) { print("{\"error\":\"timed out\"}"); exit(1) }
  withExtendedLifetime(runner) { app.run() }
}
