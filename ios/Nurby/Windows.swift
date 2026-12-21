import Foundation
import Observation

/// What a window shows, by file name: a design in Designs or a drawing in Drawings (names, not paths:
/// the app's container path changes when it's reinstalled). Each window of the main group is presented
/// with one (nil: the start page), so on the Mac asking for a design or drawing that a window already
/// shows brings that window forward instead of opening a second copy, and windows come back as they
/// were after a relaunch.
enum WindowTarget: Codable, Hashable {
    case design(String)
    case drawing(String)

    static func design(_ url: URL) -> WindowTarget { .design(url.lastPathComponent) }
    static func drawing(_ url: URL) -> WindowTarget { .drawing(url.lastPathComponent) }

    @MainActor var url: URL {
        switch self {
        case .design(let name): DesignModel.designsDir.appending(path: name)
        case .drawing(let name): DrawingDocument.dir.appending(path: name)
        }
    }
}

/// What every open window shows, so a window can tell that a design or drawing is open in another one
/// (one SolidCraft session per window: two windows on one file would save over each other).
@MainActor @Observable
final class OpenWindows {
    static let shared = OpenWindows()
    private(set) var shown: [UUID: WindowTarget] = [:]

    func set(_ target: WindowTarget?, for window: UUID) { shown[window] = target }

    /// Whether a window other than `window` shows `target`.
    func elsewhere(_ target: WindowTarget, than window: UUID) -> Bool {
        shown.contains { $0.key != window && $0.value == target }
    }

    /// Whether a window other than `window` shows the design called `name` (no extension).
    func designElsewhere(named name: String, than window: UUID) -> Bool {
        shown.contains { key, value in
            guard key != window, case .design(let file) = value else { return false }
            return URL(filePath: file).deletingPathExtension().lastPathComponent == name
        }
    }
}
