import PencilKit
import simd
import SwiftUI

/// Draw mode: an orange pen straight on the 3D view, to show the agent what to make. "Make it" sends
/// the view with the strokes (and where they are in the model, `ViewportHandle.describe`) at once;
/// "Note" puts them in the message box to add words first. The view stays still while drawing.
@Observable @MainActor final class DrawController {
    @ObservationIgnored let canvas = DrawCanvasView()
    var eraser = false
    fileprivate(set) var strokes = 0

    /// The pen's orange, as it is drawn and as it lands in the picture, in light and dark alike.
    static let ink = UIColor(red: 1, green: 0.55, blue: 0, alpha: 1)

    fileprivate var tool: PKTool { eraser ? PKEraserTool(.vector) : PKInkingTool(.pen, color: Self.ink, width: 5) }

    func reset() {
        canvas.drawing = PKDrawing()
        canvas.history.removeAllActions()
        eraser = false
        strokes = 0
    }

    func clear() {
        let old = canvas.drawing
        canvas.history.registerUndo(withTarget: canvas) { c in MainActor.assumeIsolated { c.drawing = old } }
        canvas.drawing = PKDrawing()
        eraser = false
    }

    func undo() { canvas.history.undo() }

    /// The bottom and top of a stroke drawn (nearly) straight up or down the screen.
    nonisolated static func upright(_ s: [CGPoint]) -> (low: CGPoint, high: CGPoint)? {
        guard let low = s.max(by: { $0.y < $1.y }), let high = s.min(by: { $0.y < $1.y }), low.y - high.y > 20 else { return nil }
        let xs = s.map(\.x)
        return (xs.max()! - xs.min()!) < (low.y - high.y) * 0.15 ? (low, high) : nil
    }

    /// Points along each stroke, in the view's coordinates: its ends and up to `count - 2` evenly between.
    nonisolated static func samples(_ drawing: PKDrawing, count: Int = 12) -> [[CGPoint]] {
        drawing.strokes.compactMap { s in
            let dense = s.path.interpolatedPoints(by: .distance(3)).map { $0.location.applying(s.transform) }
            guard let last = dense.last else { return nil }
            guard dense.count > count else { return dense }
            let step = Double(dense.count - 1) / Double(count - 1)
            return (0..<(count - 1)).map { dense[Int(Double($0) * step)] } + [last]
        }
    }
}

/// PencilKit's canvas with an undo history of its own (not the window's), whose strokes stay on the
/// model when the view changes size: the camera's field of view is vertical, so the picture scales
/// with the height about the middle.
final class DrawCanvasView: PKCanvasView {
    let history = UndoManager()
    override var undoManager: UndoManager? { history }
    private var last = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size != last, size.width > 0, size.height > 0 else { return }
        defer { last = size }
        guard last.height > 0, !drawing.strokes.isEmpty else { return }
        drawing = drawing.transformed(using: Self.fit(from: last, to: size))
        history.removeAllActions()   // they hold strokes at the old size
    }

    nonisolated static func fit(from a: CGSize, to b: CGSize) -> CGAffineTransform {
        let k = b.height / a.height
        return CGAffineTransform(translationX: -a.width / 2, y: -a.height / 2)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: b.width / 2, y: b.height / 2))
    }
}

/// The transparent canvas over the viewport (finger, mouse and Apple Pencil all draw).
struct DrawCanvas: UIViewRepresentable {
    let controller: DrawController

    func makeCoordinator() -> Coordinator { Coordinator(controller) }

    func makeUIView(context: Context) -> DrawCanvasView {
        let v = controller.canvas
        v.overrideUserInterfaceStyle = .light   // PencilKit shifts ink colours in dark mode
        v.backgroundColor = .clear
        v.isOpaque = false
        v.drawingPolicy = .anyInput
        v.isScrollEnabled = false
        v.contentInsetAdjustmentBehavior = .never
        v.delegate = context.coordinator
        v.tool = controller.tool
        return v
    }

    func updateUIView(_ view: DrawCanvasView, context: Context) { view.tool = controller.tool }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let controller: DrawController
        init(_ c: DrawController) { controller = c }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            let n = canvasView.drawing.strokes.count, controller = controller
            // It can change during a layout pass (`layoutSubviews`): tell SwiftUI afterwards.
            DispatchQueue.main.async { controller.strokes = n }
        }
    }
}

/// The bar while drawing, in the place of the operations.
struct DrawBar: View {
    @Bindable var controller: DrawController
    /// The bar is being dragged up or down (the dock's resize): lifting the finger runs nothing.
    var blocked = false
    /// Extra room between the bar and its hint (the Mac's chat sits there).
    var hintLift: CGFloat = 0
    var cancel: () -> Void
    var note: () -> Void
    var make: () -> Void

    var body: some View {
        let blank = controller.strokes == 0
        HStack(spacing: 2) {
            button("Cancel", "xmark", hint: "Stop drawing", run: cancel).keyboardShortcut(.cancelAction)
            Divider().frame(height: 28)
            button("Erase", "eraser", on: controller.eraser, hint: "Eraser") { controller.eraser.toggle() }
                .disabled(blank && !controller.eraser)
            button("Undo", "arrow.uturn.backward", hint: "Undo stroke") { controller.undo() }
            button("Clear", "trash", hint: "Clear drawing") { controller.clear() }.disabled(blank)
            Divider().frame(height: 28)
            button("Note", "text.bubble", hint: "Add a note before sending", run: note).disabled(blank)
            button("Make it", "sparkles", on: true, hint: "Send the drawing to the agent", run: make).disabled(blank)
        }
        .tint(.primary)
        .padding(.horizontal, 8)
        .frame(height: 56)
        .glassEffect(in: .capsule)
        .overlay(alignment: .top) {
            if blank {
                Text("Draw what you want on the view, then Make it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).frame(height: 28)
                    .glassEffect(in: .capsule)
                    .fixedSize()
                    .offset(y: -48 - hintLift)
                    .allowsHitTesting(false)
            }
        }
    }

    private func button(_ name: String, _ symbol: String, on: Bool = false, hint: String, run: @escaping () -> Void) -> some View {
        Button { if !blocked { run() } } label: { BarLabel(name: name, symbol: symbol, on: on) }
            .buttonStyle(OpButtonStyle())
            .accessibilityLabel(hint)
    }
}

extension ViewportHandle {
    /// Where strokes drawn over the view (`DrawController.samples`) are in the model, in words for the
    /// agent: the picture alone has no scale. Points over the part are on its surface; the others are put on
    /// the ground, or, looking from the side, on the upright plane through the middle of the view.
    func describe(_ strokes: [[CGPoint]]) -> String {
        guard let c = coordinator, let view, let mid = c.ray(CGPoint(x: view.bounds.midX, y: view.bounds.midY)) else { return "" }
        let dir = simd_normalize(mid.1)
        let ground = abs(dir.z) > 0.3
        let normal = ground ? SIMD3<Double>(0, 0, 1) : -dir
        let origin = ground ? SIMD3<Double>(0, 0, 0) : c.modelTarget
        var out = "The view looks along \(Self.text(dir, digits: 2)) (model axes, Z up). Approximate model coordinates in mm along each stroke; "
            + "* = on the part's surface, the rest on \(ground ? "the ground plane Z = 0" : "the plane through \(Self.text(origin)) facing the viewer"), which is a guess at the depth:"
        for (i, s) in strokes.prefix(30).enumerated() {
            let points = s.compactMap { p -> String? in
                if let on = c.surface(at: p) { return Self.text(on) + "*" }
                guard let r = c.ray(p), let h = DrawnPoint.onPlane(r, origin, normal) else { return nil }
                return Self.text(h)
            }
            guard !points.isEmpty else { continue }
            out += "\nStroke \(i + 1): " + points.joined(separator: " ")
            // Drawn straight up the screen in a slanted view, it more likely shows a height than a line lying flat.
            if ground, let (low, high) = DrawController.upright(s), let foot = c.surface(at: low) ?? c.ray(low).flatMap({ DrawnPoint.onPlane($0, origin, normal) }),
               let r = c.ray(high), simd_length(SIMD2(dir.x, dir.y)) > 0.2,
               let top = DrawnPoint.onPlane(r, foot, simd_normalize(SIMD3(-dir.x, -dir.y, 0))) {
                out += "; drawn upright, so it probably stands up instead, from \(Self.text(foot)) to \(Self.text(top)), \(String(format: "%.1f", top.z - foot.z)) mm tall"
            }
        }
        if strokes.count > 30 { out += "\n(\(strokes.count - 30) more strokes, only in the picture)" }
        return out
    }

    private static func text(_ v: SIMD3<Double>, digits: Int = 1) -> String {
        "(" + [v.x, v.y, v.z].map { String(format: "%.\(digits)f", $0 + 0.0) }.joined(separator: ", ") + ")"
    }
}

private enum DrawnPoint {
    /// Where a ray meets a plane, unless that is far off towards the horizon.
    @MainActor static func onPlane(_ r: (SIMD3<Double>, SIMD3<Double>), _ o: SIMD3<Double>, _ n: SIMD3<Double>) -> SIMD3<Double>? {
        guard let h = ViewportView.Coordinator.hit(r, plane: o, n), simd_length(h) < 100_000 else { return nil }
        return h
    }
}
