// Only in copies built from source: Config/signing.xcconfig sets SELF_UPDATE, the App
// Store's configuration does not. There the App Store does this.
#if SELF_UPDATE
import AppKit
import CryptoKit
import Security

/// Finds a newer version on GitHub, builds it on this Mac and puts it in place of this one.
///
/// Everything is in Caches/<bundle id>/update.noindex (so Spotlight finds no second screc):
/// `source`, a clone without the files' old contents; `build`, only while building; `staged`
/// and `previous`, the new and the old app during the swap; `build.log`.
@MainActor
final class Updater {
    struct Release: Equatable {
        var version: String
        var commit: String
        var changes: [String] = []
    }

    enum State: Equatable {
        case idle, checking, building(String)
        /// Built, and waits for a recording or an open window.
        case waiting(String)
    }

    private(set) var state = State.idle
    /// Nothing is being recorded, chosen or saved.
    var isIdle: () -> Bool = { true }
    /// A window that may hold something unsaved: the settings, the GIF editor.
    private var hasWindow: Bool { NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) } }

    /// Found earlier and still newer than this copy.
    var available: Release? {
        guard let found = UserDefaults.standard.dictionary(forKey: Self.foundKey) as? [String: String],
              let version = found["version"], let commit = found["commit"],
              Self.isNewer(version, than: BuildFlavor.version) else { return nil }
        return Release(version: version, commit: commit)
    }

    nonisolated private static let foundKey = "updateFound", checkedKey = "updateChecked", failedKey = "updateFailed"
    private let folder: URL
    private var source: URL { folder.appending(path: "source") }
    private var build: URL { folder.appending(path: "build") }
    private var staged: URL { folder.appending(path: "staged/screc.app") }
    private var log: URL { folder.appending(path: "build.log") }
    /// There while a new copy starts. It removes it, and that is how the script knows.
    private var starting: URL { folder.appending(path: "starting") }
    private var failure: URL { folder.appending(path: "failure") }
    private var command: Command?
    private var timer: Timer?

    init() {
        folder = URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "app.screc")
            .appending(path: "update.noindex")
    }

    /// After the app has started. A check a day, unless this is a test.
    func start() {
        try? FileManager.default.removeItem(at: starting)
        // Left by a quit in the middle of building.
        try? FileManager.default.removeItem(at: build)
        if let text = try? String(contentsOf: failure, encoding: .utf8) {
            try? FileManager.default.removeItem(at: failure)
            let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
            UserDefaults.standard.set(lines.first, forKey: Self.failedKey)
            UserDefaults.standard.removeObject(forKey: Self.foundKey)
            Task { tell("The update to version \(lines.first ?? "") did not work", lines.last ?? "") }
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SCREC_UPDATE_TEST"] != nil {
            Task {
                await check(asked: true)
                if let available { await update(to: available) }
            }
        }
        #else
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkDaily() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Task {
            try? await Task.sleep(for: .seconds(20))
            checkDaily()
        }
        #endif
    }

    func quit() { command?.stop() }

    private func checkDaily() {
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        guard state == .idle, abs(Date().timeIntervalSince1970 - last) > 86400 else { return }
        Task { await check(asked: false) }
    }

    // MARK: - Looking for one

    /// `asked`: somebody waits for the answer. Otherwise it only shows in the menu.
    func check(asked: Bool) async {
        guard state == .idle else { return }
        state = .checking
        do {
            let release = try await newest()
            state = .idle
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
            guard Self.isNewer(release.version, than: BuildFlavor.version) else {
                UserDefaults.standard.removeObject(forKey: Self.foundKey)
                if asked { tell("screc is up to date", "You have version \(BuildFlavor.version).") }
                return
            }
            // One that did not start is not offered again, but can be asked for.
            if !asked, release.version == UserDefaults.standard.string(forKey: Self.failedKey) { return }
            UserDefaults.standard.set(["version": release.version, "commit": release.commit], forKey: Self.foundKey)
            if asked, ask(release) { Task { await update(to: release) } }
        } catch {
            state = .idle
            Log.app.error("update check: \(error.localizedDescription)")
            // Not again within the hour's tick when there is no network: the next one does.
            if asked { tell("screc could not look for an update", error.localizedDescription) }
        }
    }

    /// The last change to the app on main. Those to the website alone do not count.
    private func newest() async throws -> Release {
        let git = try await gitCommand()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: source.appending(path: ".git").path) {
            try? FileManager.default.removeItem(at: source)
            // Without the contents of old files: those of a version come when it is built.
            try await run(git + ["clone", "--quiet", "--filter=blob:none", "--no-checkout",
                                 Self.repository, source.path], minutes: 10)
        } else {
            try await run(git + ["-C", source.path, "fetch", "--quiet", "--force", "--tags", "origin",
                                 "+refs/heads/main:refs/remotes/origin/main"], minutes: 5)
        }
        let paths = ["--", "screc", "Packages", "Config", "project.yml"]
        let commit = try await run(git + ["-C", source.path, "log", "-1", "--first-parent", "--format=%H",
                                          "origin/main"] + paths)
        let described = try await run(git + ["-C", source.path, "describe", "--tags", "--long",
                                             "--match", "v[0-9]*.[0-9]*.[0-9]*", commit])
        guard let version = Self.version(described: described) else { throw Failure("No version in “\(described)”.") }
        var release = Release(version: version, commit: commit)
        // As many commits as the numbers are apart. Without them it is only the list that is missing.
        let (new, old) = (Self.numbers(version), Self.numbers(BuildFlavor.version))
        if new.prefix(2) == old.prefix(2), new.count == 3, old.count == 3, new[2] > old[2],
           let text = try? await run(git + ["-C", source.path, "log", "--first-parent", "--format=%s",
                                            "\(commit)~\(new[2] - old[2])..\(commit)"] + paths) {
            release.changes = text.split(separator: "\n").map {
                $0.replacingOccurrences(of: " [skip ci]", with: "")
            }
        }
        return release
    }

    private static var repository: String {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["SCREC_UPDATE_TEST"] { return test }
        #endif
        return BuildFlavor.repositoryURL.absoluteString + ".git"
    }

    /// `v1.1.0-113-g1234abc` is 1.1.113, as in tools/version.sh.
    nonisolated static func version(described: String) -> String? {
        guard let match = described.wholeMatch(of: /v(\d+)\.(\d+)\.(\d+)-(\d+)-g[0-9a-f]+/),
              let patch = Int(match.3), let commits = Int(match.4) else { return nil }
        return "\(match.1).\(match.2).\(patch + commits)"
    }

    nonisolated static func numbers(_ version: String) -> [Int] { version.split(separator: ".").compactMap { Int($0) } }

    nonisolated static func isNewer(_ version: String, than other: String) -> Bool {
        numbers(other).lexicographicallyPrecedes(numbers(version))
    }

    // MARK: - Building it

    func update(to release: Release) async {
        guard state == .idle else { return }
        state = .building(release.version)
        do {
            let signature = Signature.own()
            try await buildApp(release, signature)
            state = .waiting(release.version)
            while !isIdle() || hasWindow { try await Task.sleep(for: .seconds(1)) }
            try swap(for: release)
        } catch {
            state = .idle
            try? FileManager.default.removeItem(at: build)
            Log.app.error("update to \(release.version): \(error.localizedDescription)")
            // Not in the middle of a recording, which would show it.
            while !isIdle() { try? await Task.sleep(for: .seconds(1)) }
            tell("The update to version \(release.version) did not work",
                 error.localizedDescription + "\n\nNothing was changed.", showsLog: true)
        }
    }

    private func buildApp(_ release: Release, _ signature: Signature?) async throws {
        let files = FileManager.default
        let app = Bundle.main.bundleURL
        guard files.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw Failure("You may not replace apps in \(app.deletingLastPathComponent().path).")
        }
        let git = try await gitCommand()
        guard (try? await run(["/usr/bin/xcodebuild", "-version"])) != nil else {
            throw Failure("This needs Xcode. If it is installed, open it once, and choose it in "
                          + "Settings › Locations › Command Line Tools.")
        }
        try? files.removeItem(at: log)
        try? files.removeItem(at: build)
        try await run(git + ["-C", source.path, "checkout", "--quiet", "--force", "--detach", release.commit], minutes: 10)
        try await run(git + ["-C", source.path, "clean", "-ffdxq"])
        // The same signature, or macOS takes it for another app and asks for every permission again.
        if let signature {
            let identities = try await run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
                                           isLogged: false)
            guard identities.contains(signature.certificate) else {
                throw Failure("The certificate this copy is signed with is no longer in your keychain.")
            }
            try """
                CODE_SIGN_STYLE = Manual
                CODE_SIGN_IDENTITY = \(signature.certificate)
                DEVELOPMENT_TEAM = \(signature.team)
                """.write(to: source.appending(path: "Config/local.xcconfig"), atomically: true, encoding: .utf8)
        }
        let script = source.appending(path: "tools/build-app.sh").path
        guard files.fileExists(atPath: script) else { throw Failure("That version cannot be built by this one.") }
        try await run(["/bin/sh", script, build.path], minutes: 60)

        let built = build.appending(path: "Build/Products/Release/screc.app")
        try await run(["/usr/bin/codesign", "--verify", "--deep", "--strict"]
                      + (signature.map { ["-R=\($0.requirement)"] } ?? []) + [built.path])
        guard let info = NSDictionary(contentsOf: built.appending(path: "Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == release.version else {
            throw Failure("The new app is not version \(release.version) of this one.")
        }
        try? files.removeItem(at: staged.deletingLastPathComponent())
        try files.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: built, to: staged)
        // More than a gigabyte.
        try? files.removeItem(at: build)
        _ = try? await run([Self.register, "-u", built.path])
    }

    nonisolated private static let register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
        + "LaunchServices.framework/Support/lsregister"

    // MARK: - Taking its place

    /// Two copies must never run at once (hotkeys, the port, unfinished footage). So a script
    /// waits until this one has quit, swaps them, and swaps back if the new one does not start.
    private func swap(for release: Release) throws {
        let script = folder.appending(path: "swap.sh")
        try Self.swapScript.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path, String(getpid()), Bundle.main.bundleURL.path, folder.path, release.version]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApp.terminate(nil)
    }

    nonisolated static let swapScript = """
        #!/bin/sh
        # swap.sh PID APP FOLDER VERSION
        app=$2 staged=$3/staged/screc.app previous=$3/previous/screc.app starting=$3/starting
        register=\(register)
        failed() { printf '%s\\n%s' "$version" "$1" > "$folder/failure"; rm -f "$starting"; }
        folder=$3 version=$4
        n=0
        while kill -0 "$1" 2>/dev/null; do
          n=$((n + 1)); [ $n -lt 240 ] || { failed "screc did not quit."; exit 1; }
          sleep 0.25
        done
        rm -rf "$folder/previous"; mkdir -p "$folder/previous"
        mv "$app" "$previous" || { failed "macOS did not let screc replace itself."; open "$app"; exit 1; }
        if mv "$staged" "$app"; then
          "$register" -u "$previous"; "$register" -f "$app"
          : > "$starting"
          open "$app"
          n=0
          while [ -e "$starting" ] && [ $n -lt 160 ]; do
            n=$((n + 1)); sleep 0.25
            # Crashed.
            [ $n -lt 20 ] || pgrep -f "^$app/Contents/MacOS/" >/dev/null || break
          done
          [ -e "$starting" ] || { rm -rf "$folder/previous" "$folder/staged"; exit 0; }
          failed "It did not start, so the version before is back."
          pkill -9 -f "^$app/Contents/MacOS/"
          rm -rf "$app"
        else
          failed "The new version could not be put in place."
        fi
        mv "$previous" "$app"
        "$register" -f "$app"
        open "$app"
        """

    // MARK: - Telling

    private func ask(_ release: Release) -> Bool {
        var text = "You have \(BuildFlavor.version). screc builds the new version on this Mac, which takes some "
            + "minutes, and then restarts. One-time links stop working then."
        if Signature.own() == nil {
            text += " This copy has no certificate, so macOS will ask for screen recording again."
        }
        if !release.changes.isEmpty {
            text += "\n\n" + release.changes.prefix(8).map { "• \($0)" }.joined(separator: "\n")
            if release.changes.count > 8 { text += "\n… and \(release.changes.count - 8) more" }
        }
        return show("Version \(release.version) is available", text, buttons: ["Update", "Later"]) == .alertFirstButtonReturn
    }

    private func tell(_ title: String, _ text: String, showsLog: Bool = false) {
        let hasLog = showsLog && FileManager.default.fileExists(atPath: log.path)
        if show(title, text, buttons: hasLog ? ["OK", "Show Log"] : ["OK"]) == .alertSecondButtonReturn {
            NSWorkspace.shared.open(log)
        }
    }

    private func show(_ title: String, _ text: String, buttons: [String]) -> NSApplication.ModalResponse {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SCREC_UPDATE_TEST"] != nil {
            let file = folder.appending(path: "told")
            let told = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? (told + title + "\n" + text + "\n--\n").write(to: file, atomically: true, encoding: .utf8)
            return .cancel
        }
        #endif
        NSApp.activate()
        let alert = NSAlert.screc()
        alert.messageText = title
        alert.informativeText = text
        for button in buttons { alert.addButton(withTitle: button) }
        return alert.runModal()
    }

    // MARK: - Commands

    /// Asks first where the tools are: without them /usr/bin/git makes macOS offer to install some.
    private func gitCommand() async throws -> [String] {
        guard let tools = try? await run(["/usr/bin/xcode-select", "-p"]),
              FileManager.default.fileExists(atPath: tools) else {
            throw Failure("This needs Xcode, which is not on this Mac.")
        }
        return ["/usr/bin/xcrun", "git"]
    }

    @discardableResult
    private func run(_ words: [String], minutes: Double = 2, isLogged: Bool = true) async throws -> String {
        let command = Command(words, log: isLogged ? log : URL(filePath: "/dev/null"))
        self.command = command
        defer { self.command = nil }
        return try await command.run(minutes: minutes)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private final class Command: Sendable {
        private let process: Process
        private let log: URL

        init(_ words: [String], log: URL) {
            self.log = log
            process = Process()
            process.executableURL = URL(filePath: words[0])
            process.arguments = Array(words.dropFirst())
            process.qualityOfService = .utility
            // An app gets hardly any PATH, and XcodeGen is where Homebrew puts it.
            var environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                               "GIT_TERMINAL_PROMPT": "0", "LANG": "en_US.UTF-8"]
            for name in ["HOME", "USER", "LOGNAME", "TMPDIR"] {
                environment[name] = ProcessInfo.processInfo.environment[name]
            }
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
        }

        func stop() { if process.isRunning { process.terminate() } }

        func run(minutes: Double) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async { [self] in
                    continuation.resume(with: Result { try wait(minutes: minutes) })
                }
            }
        }

        private func wait(minutes: Double) throws -> String {
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let limit = DispatchWorkItem { [self] in stop() }
            DispatchQueue.global().asyncAfter(deadline: .now() + minutes * 60, execute: limit)
            defer { limit.cancel() }
            // Both at once: a full pipe would stop the command.
            nonisolated(unsafe) var complaints = Data()
            let read = DispatchGroup()
            DispatchQueue.global().async(group: read) {
                complaints = errors.fileHandleForReading.readDataToEndOfFile()
            }
            let said = output.fileHandleForReading.readDataToEndOfFile()
            read.wait()
            process.waitUntilExit()
            if let file = try? FileHandle(forWritingTo: log) {
                _ = try? file.seekToEnd()
                try? file.write(contentsOf: said + complaints)
                try? file.close()
            } else {
                try? (said + complaints).write(to: log)
            }
            let text = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                if process.terminationReason == .uncaughtSignal { throw Failure("It took too long and was stopped.") }
                let lines = (text + "\n" + String(decoding: complaints, as: UTF8.self)).split(separator: "\n")
                let errors = lines.filter { $0.contains("error:") || $0.contains("fatal:") }
                throw Failure((errors.isEmpty ? lines.suffix(3) : errors.prefix(3)).joined(separator: "\n"))
            }
            return text
        }
    }
}

/// Who signed this copy; none when it is ad hoc.
private struct Signature {
    var certificate, team, requirement: String

    static func own() -> Signature? {
        var code: SecCode?, file: SecStaticCode?, information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [String: Any],
              let leaf = (information[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
              let team = information[kSecCodeInfoTeamIdentifier as String] as? String else { return nil }
        var requirement: SecRequirement?, text: CFString?
        guard SecCodeCopyDesignatedRequirement(file, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        return Signature(certificate: hash.map { String(format: "%02X", $0) }.joined(), team: team,
                         requirement: text as String)
    }
}
#endif
