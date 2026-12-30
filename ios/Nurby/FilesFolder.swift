import Foundation

/// Where designs, drawings, exports and imports live on iPhone and iPad: the Documents folder of the
/// app's iCloud container (iCloud Drive ▸ Nurby, which the Mac shows too), or the app's own Documents
/// folder (in Files under On My iPhone, not synced) with iCloud Drive off or in a build signed without
/// the container. The Mac app keeps ~/Documents/Nurby (`DesignModel.filesDir`).
enum FilesFolder {
    static let iCloudContainer = "iCloud.com.sammy.nurby"

    /// Worked out once, by whichever thread asks first: every folder the app uses hangs off it, so
    /// nothing can be opened before iCloud has answered. The first time iCloud answers, what the app's
    /// own folder holds moves across.
    static let url: URL = {
        let fm = FileManager.default
        let local = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #if targetEnvironment(macCatalyst)
        return local
        #else
        guard let cloud = fm.url(forUbiquityContainerIdentifier: iCloudContainer)?.appending(path: "Documents", directoryHint: .isDirectory) else { return local }
        do { try fm.createDirectory(at: cloud, withIntermediateDirectories: true) } catch { return local }
        moveLocalFiles(from: local, to: cloud)
        return cloud
        #endif
    }()

    /// Designs (with their hidden version folders), drawings, exports and imports made before the app had
    /// an iCloud folder. A file whose name is taken there stays where it is.
    private static func moveLocalFiles(from local: URL, to cloud: URL) {
        let fm = FileManager.default
        for folder in ["Designs", "Drawings", "Exports", "Imports"] {
            let from = local.appending(path: folder, directoryHint: .isDirectory)
            guard let items = try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil), !items.isEmpty else { continue }
            let to = cloud.appending(path: folder, directoryHint: .isDirectory)
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for item in items {
                let dest = to.appending(path: item.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) { try? fm.moveItem(at: item, to: dest) }
            }
        }
    }
}
