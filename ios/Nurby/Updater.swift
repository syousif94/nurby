#if targetEnvironment(macCatalyst)
import Observation
import os
import Security
import UIKit

/// Keeps the Mac app current without a helper (the bundle stays one binary): reads the website's
/// `latest.json` (written by scripts/release-mac.sh), downloads a newer release's zip, checks that it is
/// this app signed with Developer ID by the same team, and keeps it in Application Support/Nurby/Updates.
/// The staged app takes this one's place as the app quits, so the next launch is the new version.
///
/// The app is Mac Catalyst, so there is no AppKit or `Process` here: tools run through `posix_spawn`,
/// alerts are UIKit's and quitting goes through `NSApplication` by name.
///
/// Only a Developer ID copy in a folder it can write to updates itself; a Debug build or a copy run
/// straight from the disk image says why it can't. Launch arguments for testing: `-updateFeed <url>`
/// (another latest.json, whose zip may be anywhere), `-updateBuild <n>` (pretend to be build n) and
/// `-updateRestart` (restart into the update as soon as it is ready).
@Observable @MainActor
final class Updater {
    static let shared = Updater()

    enum State: Equatable {
        /// This copy can't update itself; the text says why.
        case unavailable(String)
        case idle
        case checking
        case downloading(String)
        /// Downloaded and checked; goes in when the app quits.
        case ready(String)
        case failed(String)
    }

    /// Each change is logged (Console, or `log stream --predicate 'subsystem == "com.sammy.nurby"'`).
    private(set) var state: State = .idle {
        didSet { if state != oldValue { Self.log.notice("update: \(String(describing: self.state), privacy: .public)") } }
    }
    private static let log = Logger(subsystem: "com.sammy.nurby", category: "Updater")
    private(set) var lastChecked: Date?
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    let build: String

    private let bundleURL = Bundle.main.bundleURL
    private let bundleID = Bundle.main.bundleIdentifier ?? ""
    private let team: String?
    private let feed: URL
    private let feedOverridden: Bool
    private var staged: URL?
    private var relaunch = false
    private var started = false

    private static let defaultFeed = URL(string: "https://nurby.sammyy.dev/latest.json")!
    private static let zipPrefix = "https://github.com/syousif94/nurby/releases/download/"
    private static let errorKey = "updateInstallError"
    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nurby/Updates", isDirectory: true)
    }

    private struct Feed: Decodable { let version: String; let build: String; let zip: String }
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    private init() {
        let args = CommandLine.arguments
        func arg(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        build = arg("-updateBuild") ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let other = arg("-updateFeed").flatMap(URL.init(string:))
        feed = other ?? Self.defaultFeed
        feedOverridden = other != nil
        team = Self.ownTeam()
    }

    /// Look for new releases and install them on quit (Settings ▸ Updates). On unless turned off.
    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoUpdate") }
    }

    var label: String { build.isEmpty ? version : "\(version) (\(build))" }
    var canCheck: Bool {
        switch state { case .unavailable, .checking, .downloading: false; default: true }
    }

    /// Called once at launch: clears out what an earlier update left, picks up one that was downloaded
    /// but never went in, and starts checking (now and every six hours) when updates are on.
    func start() {
        guard !started else { return }
        started = true
        if let why = unavailableReason() { state = .unavailable(why); return }
        // AppKit posts its own notification under Catalyst too; whichever comes first installs.
        for name in [UIApplication.willTerminateNotification, Notification.Name("NSApplicationWillTerminateNotification")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Updater.shared.installOnQuit() }
            }
        }
        let d = UserDefaults.standard
        let failedLastTime = d.string(forKey: Self.errorKey)
        if let failedLastTime {
            d.removeObject(forKey: Self.errorKey)
            state = .failed(failedLastTime)
        }
        Task {
            await adoptStaged()
            // An update that was ready but didn't go in at the last quit (a crash, a forced quit, no quit
            // notification) goes in now, before any work is open.
            if staged != nil, failedLastTime == nil, Self.automatic { restartToUpdate() }
            while true {
                if Updater.automatic { await check() }
                if staged != nil, CommandLine.arguments.contains("-updateRestart") { restartToUpdate() }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    /// Looks for a newer release and downloads it. Returns once it is ready, or there is none.
    func check() async {
        guard canCheck else { return }
        let was = state
        state = .checking
        do {
            var request = URLRequest(url: feed)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode ?? 200 == 200 else { throw Failure(message: "The update server didn't answer.") }
            let latest = try JSONDecoder().decode(Feed.self, from: data)
            lastChecked = Date()
            guard Self.newer(latest.build, than: build) else {
                if case .ready = was { state = was } else { state = .idle }
                return
            }
            let name = "\(latest.version) (\(latest.build))"
            if let staged, Self.buildOf(staged) == latest.build { state = .ready(name); return }
            guard let zip = URL(string: latest.zip), feedOverridden || latest.zip.hasPrefix(Self.zipPrefix) else {
                throw Failure(message: "The update's download link isn't one of Nurby's releases.")
            }
            state = .downloading(name)
            let (file, _) = try await URLSession.shared.download(from: zip)
            let (team, bundleID, build) = (team ?? "", bundleID, build)
            let app = try await Task.detached {
                defer { try? FileManager.default.removeItem(at: file) }
                return try Self.stage(zip: file, build: latest.build, current: build, team: team, bundleID: bundleID)
            }.value
            staged = app
            state = .ready(name)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Quits; the update goes in on the way out and the new version opens.
    func restartToUpdate() {
        guard staged != nil else { return }
        relaunch = true
        // Swap now rather than in a quit notification: Catalyst doesn't always deliver one on the way out.
        installOnQuit()
        // A normal quit (NSApplication.shared.terminate(nil), reached by name).
        if let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject {
            app.perform(NSSelectorFromString("terminate:"), with: nil)
        } else {
            exit(0)
        }
    }

    /// The menu's Check for Updates: checks, then says what it found.
    func checkFromMenu() async {
        await check()
        let alert: UIAlertController
        switch state {
        case .ready(let name):
            alert = UIAlertController(title: "Nurby \(name) is ready", message: "It will be installed when you quit Nurby.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Later", style: .cancel))
            let restart = UIAlertAction(title: "Restart Now", style: .default) { _ in
                MainActor.assumeIsolated { Updater.shared.restartToUpdate() }
            }
            alert.addAction(restart)
            alert.preferredAction = restart
        case .unavailable(let why), .failed(let why):
            alert = UIAlertController(title: "Nurby couldn't update", message: why, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        default:
            alert = UIAlertController(title: "Nurby is up to date", message: "You have \(label).", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(alert, animated: true)
    }

    // MARK: Installing

    /// Swaps the staged app in as this one quits. The running copy is moved aside first (a running
    /// app's bundle can be renamed), and put back if the new one can't take its place.
    func installOnQuit() {
        guard let staged, FileManager.default.fileExists(atPath: staged.path) else { return }
        self.staged = nil
        let fm = FileManager.default
        do {
            let holding = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundleURL, create: true)
            let old = holding.appendingPathComponent("previous.app")
            try fm.moveItem(at: bundleURL, to: old)
            do { try fm.moveItem(at: staged, to: bundleURL) } catch {
                try? fm.moveItem(at: old, to: bundleURL)
                throw error
            }
            try? fm.removeItem(at: holding)
            try? fm.removeItem(at: Self.folder)
        } catch {
            UserDefaults.standard.set("The downloaded update couldn't be installed: \(error.localizedDescription)", forKey: Self.errorKey)
        }
        guard relaunch else { return }
        // Opens the app again once this process is gone.
        Self.spawn("/bin/sh", ["-c", #"while kill -0 "$0" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open "$1""#,
                              String(ProcessInfo.processInfo.processIdentifier), bundleURL.path], wait: false)
    }

    /// An update downloaded earlier that never went in (the app crashed, the Mac restarted) is used
    /// again after the same checks; anything else in the folder is left over and removed.
    private func adoptStaged() async {
        let (team, bundleID, build) = (team ?? "", bundleID, build)
        let found = await Task.detached { () -> URL? in
            let fm = FileManager.default
            for dir in (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [] {
                if Self.newer(dir.lastPathComponent, than: build), let app = Self.app(in: dir),
                   (try? Self.verify(app, build: dir.lastPathComponent, team: team, bundleID: bundleID)) != nil {
                    return app
                }
            }
            try? fm.removeItem(at: Self.folder)
            return nil
        }.value
        guard let found, let info = NSDictionary(contentsOf: found.appendingPathComponent("Contents/Info.plist")) else { return }
        staged = found
        if case .failed = state { return }
        state = .ready("\(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? ""))")
    }

    private func unavailableReason() -> String? {
        if team == nil { return "This copy of Nurby isn't a signed release, so it doesn't update itself." }
        let folder = bundleURL.deletingLastPathComponent().path
        if bundleURL.path.contains("/AppTranslocation/") || !FileManager.default.isWritableFile(atPath: folder) {
            return "Move Nurby to the Applications folder and open it from there to get updates."
        }
        return nil
    }

    // MARK: Checks (off the main actor)

    /// Unpacks the zip into Updates/<build>/ and returns the app in it, checked.
    nonisolated private static func stage(zip: URL, build: String, current: String, team: String, bundleID: String) throws -> URL {
        guard newer(build, than: current) else { throw Failure(message: "The download isn't newer than this version.") }
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        let dir = folder.appendingPathComponent(build, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            guard spawn("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path]) == 0, let app = app(in: dir) else {
                throw Failure(message: "The update couldn't be unpacked.")
            }
            try verify(app, build: build, team: team, bundleID: bundleID)
            return app
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Runs a tool with its input and output closed (Catalyst has no `Process`). Returns its exit status,
    /// or 0 right away without `wait`; -1 when it couldn't start.
    @discardableResult
    nonisolated private static func spawn(_ path: String, _ arguments: [String], wait: Bool = true) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
        }
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, nil, &argv, nil) == 0 else { return -1 }
        guard wait else { return 0 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 { if errno != EINTR { return -1 } }
        return (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
    }

    nonisolated private static func app(in dir: URL) -> URL? {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "app" }
    }

    nonisolated private static func buildOf(_ app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String
    }

    /// The app must be the build the website named, and this app (same bundle ID) signed with a
    /// Developer ID certificate of the team that signed the running copy, with nothing altered.
    nonisolated private static func verify(_ app: URL, build: String, team: String, bundleID: String) throws {
        guard buildOf(app) == build else { throw Failure(message: "The update isn't the version the website named.") }
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !team.isEmpty, !bundleID.isEmpty, (team + bundleID).unicodeScalars.allSatisfy(safe.contains) else {
            throw Failure(message: "This copy of Nurby isn't a signed release.")
        }
        let text = "anchor apple generic and identifier \"\(bundleID)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure(message: "The update's signature couldn't be read.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            let why = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            throw Failure(message: "The update isn't signed by Nurby's developer (\(why)).")
        }
    }

    /// The team that signed the running app; nil for ad hoc and unsigned (Debug) builds.
    nonisolated private static func ownTeam() -> String? {
        var me: SecCode?
        var mine: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopySigningInformation(mine, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        return team?.isEmpty == false ? team : nil
    }

    /// Build numbers are UTC timestamps (yyyyMMddHHmm); anything that isn't a number never counts as newer.
    nonisolated private static func newer(_ a: String, than b: String) -> Bool {
        guard let a = Int(a) else { return false }
        return a > (Int(b) ?? 0)
    }
}
#endif
