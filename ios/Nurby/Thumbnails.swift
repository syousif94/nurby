import SceneKit
import UIKit

/// Small pictures of saved designs for the start page, rendered offscreen from the display
/// meshes whenever a design is saved. Kept in Application Support/Thumbnails, by file name.
@MainActor
enum Thumbnails {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Thumbnails")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func url(for design: URL) -> URL { dir.appending(path: design.lastPathComponent + ".png") }

    static func image(for design: URL) -> UIImage? { UIImage(contentsOfFile: url(for: design).path) }

    static func remove(for design: URL) { try? FileManager.default.removeItem(at: url(for: design)) }

    /// Bumped when a picture has been written, so the start page redraws its cards.
    @Observable final class Updates { var count = 0 }
    static let updates = Updates()

    /// Render and write the picture off the main thread: the first SceneKit render compiles its
    /// shaders, and every render plus PNG encode would otherwise stall the UI on each save.
    static func save(_ meshes: [BodyMesh], for design: URL) {
        guard !meshes.isEmpty else { remove(for: design); return }
        let target = url(for: design)
        latest[target] = (latest[target] ?? 0) + 1
        let ticket = latest[target]!
        queue.async {
            // A newer save of the same design is already queued: skip this one.
            guard DispatchQueue.main.sync(execute: { latest[target] == ticket }) else { return }
            render(meshes)?.pngData().map { try? $0.write(to: target, options: .atomic) }
            Task { @MainActor in updates.count += 1 }
        }
    }

    /// Newest save per picture, so a burst of edits renders once.
    private static var latest: [URL: Int] = [:]
    private nonisolated static let queue = DispatchQueue(label: "nurby.thumbnails", qos: .utility)
    /// One renderer, kept, so SceneKit compiles its shaders only once. Only touched on `queue`.
    private nonisolated(unsafe) static var renderer: SCNRenderer?

    private nonisolated static func render(_ meshes: [BodyMesh]) -> UIImage? {
        let scene = SCNScene()
        let root = SCNNode()
        root.eulerAngles.x = -.pi / 2
        scene.rootNode.addChildNode(root)
        for m in meshes { root.addChildNode(ViewportView.node(for: m, dark: false)) }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 30
        scene.rootNode.addChildNode(camera)
        ViewportView.frame(camera: camera, meshes: meshes, margin: 0.8)
        let light = SCNNode()
        light.light = SCNLight()
        light.light?.type = .directional
        light.light?.intensity = 900
        light.eulerAngles = SCNVector3(-0.9, 0.6, 0)
        camera.addChildNode(light)
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 350
        scene.rootNode.addChildNode(ambient)

        if renderer == nil { renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil) }
        guard let renderer else { return nil }
        renderer.scene = scene
        renderer.pointOfView = camera
        renderer.autoenablesDefaultLighting = false
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X)
        renderer.scene = nil
        return image
    }
}
