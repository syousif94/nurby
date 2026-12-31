import Foundation
import Observation
import SwiftUI

/// Which documents on the home screen iCloud Drive hasn't finished with: ones still in iCloud (another
/// device made or changed them), ones coming down, and ones this device hasn't sent up yet. Read from the
/// files themselves (their iCloud resource values, and the `.name.icloud` stand-ins some systems leave
/// for files not downloaded), so it is the same on the Mac, whose app has no iCloud entitlement. `watch` runs
/// while the home screen shows; every file found missing is asked for, so documents come down by themselves.
@MainActor @Observable
final class CloudSync {
    static let shared = CloudSync()

    enum State: Equatable, Sendable {
        /// Not on this device, and not coming down yet.
        case waiting
        /// Coming down. For a folder, the share of its files that are here; nil for a single file.
        case downloading(Double?)
        /// Here, and not in iCloud yet.
        case uploading

        /// The document can be opened.
        var isLocal: Bool { self == .uploading }
    }

    /// By a document's path; a document that is in step with iCloud (or not in iCloud at all) has none.
    private(set) var states: [String: State] = [:]
    /// The missing files iCloud was asked for.
    private var requested: Set<String> = []
    private var scanning = false

    func state(of url: URL) -> State? { states[url.standardizedFileURL.path] }
    func isLocal(_ url: URL) -> Bool { state(of: url)?.isLocal ?? true }

    /// Look again at the documents in `folders` (each child is one: a file, or a folder with all it holds).
    func refresh(_ folders: [URL]) async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let asked = requested
        let found = await Task.detached(priority: .utility) { Self.scan(folders, asked: asked) }.value
        requested = found.asked
        if states != found.states { states = found.states }
    }

    /// Keep looking until the task is cancelled: every second while something is coming down, else every few.
    func watch(_ folders: @escaping @MainActor () -> [URL]) async {
        while !Task.isCancelled {
            await refresh(folders())
            try? await Task.sleep(for: states.values.contains { !$0.isLocal } ? .seconds(1) : .seconds(4))
        }
    }

    /// Ask iCloud again for a document and wait for it. False when the task was cancelled first.
    func bringDown(_ url: URL, in folders: [URL]) async -> Bool {
        let path = url.standardizedFileURL.path
        requested = requested.filter { $0 != path && !$0.hasPrefix(path + "/") }
        while !Task.isCancelled {
            await refresh(folders)
            if isLocal(url) { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    // MARK: Stand-ins

    /// `.name.icloud`: what stands in a folder for a file that is only in iCloud.
    nonisolated static func isStandIn(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".") && name.hasSuffix(".icloud") && name.count > 8
    }

    /// The file a stand-in is for (any other URL comes back as it is).
    nonisolated static func real(_ url: URL) -> URL {
        guard isStandIn(url) else { return url }
        return url.deletingLastPathComponent().appendingPathComponent(String(url.lastPathComponent.dropFirst().dropLast(7)))
    }

    /// Whether `name` is in `folder`, on this device or as a stand-in.
    nonisolated static func has(_ name: String, in folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent(name).path) || fm.fileExists(atPath: folder.appendingPathComponent(".\(name).icloud").path)
    }

    // MARK: Scan

    private nonisolated static let keys: [URLResourceKey] = [.isDirectoryKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemIsUploadedKey]

    private nonisolated static func scan(_ folders: [URL], asked: Set<String>) -> (states: [String: State], asked: Set<String>) {
        let fm = FileManager.default
        var states: [String: State] = [:]
        var missing: Set<String> = []
        var total = 0, absent = 0, coming = false, unsent = false

        func ask(for file: URL) {
            let path = file.standardizedFileURL.path
            if !asked.contains(path) { try? fm.startDownloadingUbiquitousItem(at: file) }
            missing.insert(path)
        }
        func count(_ file: URL) {
            if isStandIn(file) {
                let real = real(file)
                total += 1; absent += 1
                if (try? real.resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey]).ubiquitousItemIsDownloading) == true { coming = true }
                ask(for: real)
                return
            }
            guard file.lastPathComponent != ".DS_Store", let v = try? file.resourceValues(forKeys: Set(keys)), v.isDirectory != true else { return }
            total += 1
            guard v.isUbiquitousItem == true else { return }
            if v.ubiquitousItemDownloadingStatus == .notDownloaded {
                absent += 1
                if v.ubiquitousItemIsDownloading == true { coming = true }
                ask(for: file)
            } else if v.ubiquitousItemIsUploaded == false {
                unsent = true
            }
        }

        for folder in folders {
            for child in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [] {
                let standIn = isStandIn(child)
                if child.lastPathComponent.hasPrefix("."), !standIn { continue }
                (total, absent, coming, unsent) = (0, 0, false, false)
                if !standIn, (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    if let all = fm.enumerator(at: child, includingPropertiesForKeys: keys) {
                        for case let file as URL in all { count(file) }
                    }
                } else {
                    count(child)
                }
                let path = real(child).standardizedFileURL.path
                if absent > 0 {
                    states[path] = coming ? .downloading(total > 1 ? Double(total - absent) / Double(total) : nil) : .waiting
                } else if unsent {
                    states[path] = .uploading
                }
            }
        }
        return (states, missing)
    }
}

/// On a document's card: a cloud while it is only in iCloud, a spinner beside it while it comes down (a
/// ring that fills, for a folder), a cloud with an up arrow until this device's copy is in iCloud.
struct CloudBadge: View {
    let state: CloudSync.State

    var body: some View {
        HStack(spacing: 5) {
            switch state {
            case .waiting:
                Image(systemName: "icloud.and.arrow.down")
            case .downloading(let share):
                if let share {
                    ZStack {
                        Circle().stroke(.tertiary, lineWidth: 2)
                        Circle().trim(from: 0, to: max(0.04, share)).stroke(.secondary, style: .init(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                    }
                    .frame(width: 13, height: 13)
                    .animation(.snappy, value: share)
                } else {
                    ProgressView().controlSize(.mini)
                }
                Image(systemName: "icloud")
            case .uploading:
                Image(systemName: "icloud.and.arrow.up")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(.regularMaterial, in: .capsule)
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    private var label: String {
        switch state {
        case .waiting: "In iCloud, not downloaded"
        case .downloading(let share): share.map { "Downloading from iCloud, \(Int($0 * 100)) percent" } ?? "Downloading from iCloud"
        case .uploading: "Not in iCloud yet"
        }
    }
}
