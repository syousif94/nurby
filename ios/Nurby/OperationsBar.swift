import SwiftUI

/// The modelling operations a feature panel edits directly.
enum FeatureKind: String, Identifiable, CaseIterable {
    case extrude = "Extrude", revolve = "Revolve", fillet = "Fillet", chamfer = "Chamfer", shell = "Shell"
    case box = "Box", cylinder = "Cylinder", sphere = "Sphere", cone = "Cone", torus = "Torus"
    /// Sheet metal (`sheet.flange` base / edge, `sheet.hem`); the raw values are SolidCraft's feature types.
    case baseFlange = "BaseFlange", edgeFlange = "EdgeFlange", hem = "Hem"
    var id: String { rawValue }
    /// The name people read.
    var title: String {
        switch self { case .baseFlange: "Base flange"; case .edgeFlange: "Edge flange"; default: rawValue }
    }
    static let sheetMetal: [FeatureKind] = [.baseFlange, .edgeFlange, .hem]
    var isSheet: Bool { Self.sheetMetal.contains(self) }

    /// The primitive solids (`solid.box` …): sized by their inputs, placed by a point, and dragged in the view.
    static let primitives: [FeatureKind] = [.box, .cylinder, .sphere, .cone, .torus]
    var isPrimitive: Bool { Self.primitives.contains(self) }
    var command: String { "solid." + rawValue.lowercased() }
    var symbol: String { DrawerView.symbol(for: rawValue) }
}

/// Glass capsule of CAD operations, each an icon over its name. Draw starts draw mode; sketch, shapes and the common features run directly
/// (a feature opens a small panel; a sketch starts on the selected face, or asks for a plane; shapes ask which); the rest start a request to
/// the agent. It scrolls sideways when it doesn't fit.
struct OperationsBar: View {
    enum Action { case draw, sketch, shape, sheet, feature(FeatureKind), agent(String) }
    struct Op: Identifiable { let id: String; let symbol: String; let action: Action }
    static let ops: [Op] = [
        .init(id: "Draw", symbol: "pencil.and.scribble", action: .draw),
        .init(id: "New sketch", symbol: "square.and.pencil", action: .sketch),
        .init(id: "Add shape", symbol: "cylinder", action: .shape),
        .init(id: "Extrude", symbol: "cube", action: .feature(.extrude)),
        .init(id: "Revolve", symbol: "arrow.triangle.2.circlepath", action: .feature(.revolve)),
        .init(id: "Hole", symbol: "circle.circle", action: .agent("Add holes: ")),
        .init(id: "Fillet", symbol: "square.on.square.squareshape.controlhandles", action: .feature(.fillet)),
        .init(id: "Chamfer", symbol: "triangle", action: .feature(.chamfer)),
        .init(id: "Shell", symbol: "shippingbox", action: .feature(.shell)),
        .init(id: "Sheet metal", symbol: "rectangle.on.rectangle.angled", action: .sheet),
        .init(id: "Pattern", symbol: "square.grid.2x2", action: .agent("Pattern ")),
        .init(id: "Mirror", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", action: .agent("Mirror ")),
        .init(id: "Measure", symbol: "ruler", action: .agent("Measure the volume, mass in PLA and bounding box of the part.")),
    ]
    let design: DesignModel
    /// The bar is being dragged up or down (the dock's resize): lifting the finger runs nothing.
    var blocked = false
    var feature: (FeatureKind) -> Void
    /// Draw on the view for the agent (`DrawController`).
    var draw: () -> Void
    /// Open the flat pattern panel.
    var flatPattern: () -> Void = {}
    var agent: (String) -> Void
    /// The width all the tools take, unscrolled.
    @State private var contentWidth: CGFloat?
    @State private var choosingPlane = false
    /// A sketch is being started on the selected face: another tap waits for it.
    @State private var startingSketch = false
    @State private var choosingShape = false
    @State private var choosingSheet = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Self.ops) { op in
                    Button { if !blocked { run(op) } } label: { BarLabel(name: op.id, symbol: op.symbol) }
                        .buttonStyle(OpButtonStyle()).accessibilityLabel(op.id)
                        .popover(isPresented: op.id == "New sketch" ? $choosingPlane : op.id == "Add shape" ? $choosingShape
                                 : op.id == "Sheet metal" ? $choosingSheet : .constant(false)) {
                            if op.id == "New sketch" { planeChooser } else if op.id == "Add shape" { shapeChooser } else { sheetChooser }
                        }
                }
            }
            .padding(.horizontal, 10)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        .tint(.primary)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: contentWidth)
        .frame(height: 56)
        .clipShape(.capsule)
        .glassEffect(in: .capsule)
    }

    private func run(_ op: Op) {
        switch op.action {
        case .feature(let k): feature(k)
        case .agent(let prompt): agent(prompt)
        case .draw: draw()
        case .sketch: newSketch()
        case .shape: choosingShape = true
        case .sheet: choosingSheet = true
        }
    }

    /// With one face selected the sketch starts on it straight away. With none or several, or if the face
    /// can't hold a sketch (a curved one), the chooser asks where.
    private func newSketch() {
        let faces = design.selection.filter { $0.kind == .face }
        guard faces.count == 1 else { choosingPlane = true; return }
        guard !startingSketch else { return }
        startingSketch = true
        Task {
            if await !design.beginSketch(on: faces[0]) { choosingPlane = true }
            startingSketch = false
        }
    }

    /// Where a new sketch goes: the selected face, or a base plane.
    private var planeChooser: some View {
        ChooserList {
            if let face = design.selection.first(where: { $0.kind == .face }) {
                ChooserRow("On selected face", symbol: "square.dashed.inset.filled") { choosingPlane = false; Task { await design.beginSketch(on: face) } }
            }
            ChooserRow("Top (XY)", symbol: "square.bottomhalf.filled") { choosingPlane = false; Task { await design.beginSketch(plane: "XY") } }
            ChooserRow("Front (XZ)", symbol: "square.lefthalf.filled") { choosingPlane = false; Task { await design.beginSketch(plane: "XZ") } }
            ChooserRow("Right (YZ)", symbol: "square.righthalf.filled") { choosingPlane = false; Task { await design.beginSketch(plane: "YZ") } }
        }
    }

    /// The primitive solids; each opens its panel, where it is sized and dragged into place.
    private var shapeChooser: some View {
        ChooserList {
            ForEach(FeatureKind.primitives) { k in
                ChooserRow(k.rawValue, symbol: k.symbol) { choosingShape = false; feature(k) }
            }
        }
    }
}

extension OperationsBar {
    /// Sheet metal: a base flange from a sketch, flanges and hems on its edges, then unfold it or
    /// look at its flat pattern (those two need a sheet metal body).
    var sheetChooser: some View {
        ChooserList {
            ForEach(FeatureKind.sheetMetal) { k in
                ChooserRow(k.title, symbol: k.symbol) { choosingSheet = false; feature(k) }
                    .disabled(k != .baseFlange && !design.hasSheetMetal)
            }
            Divider().padding(.horizontal, 12)
            ChooserRow(design.unfolded ? "Refold" : "Unfold", symbol: DrawerView.symbol(for: design.unfolded ? "Refold" : "Unfold")) {
                choosingSheet = false
                Task { await design.run(design.unfolded ? "sheet.refold" : "sheet.unfold") }
            }
            .disabled(!design.hasSheetMetal)
            ChooserRow("Flat pattern", symbol: "square.dashed") { choosingSheet = false; flatPattern() }
                .disabled(!design.hasSheetMetal)
        }
    }
}

/// A short list of choices in a popover (kept a popover on iPhone too).
struct ChooserList<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 2) { content }
            .padding(8)
            .frame(minWidth: 220)
            .presentationCompactAdaptation(.popover)
    }
}

struct ChooserRow: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, symbol: String, action: @escaping () -> Void) { self.title = title; self.symbol = symbol; self.action = action }
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).frame(height: 44)
                .contentShape(.rect)
                .opacity(enabled ? 1 : 0.6)   // on top of the system's own dimming
        }
        .tint(.primary)
    }
}

/// A control in a bar: its icon over its name. `on` tints it and puts a circle
/// behind the icon (the tool in use, or the main action); pressing it does the same.
struct BarLabel: View {
    let name: String
    let symbol: String
    var on = false
    var color: Color = .primary
    @Environment(\.barPressed) private var pressed
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol).font(.system(size: 17)).frame(width: 33, height: 33)
                .background(on || pressed ? Theme.accent.opacity(0.18) : .clear, in: .circle)
            Text(name).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(minWidth: 44).frame(height: 48)
        .foregroundStyle(on ? Theme.accent : color)
        .contentShape(.rect)
    }
}

extension EnvironmentValues {
    /// The bar button this label is in is pressed (`OpButtonStyle`).
    @Entry var barPressed = false
}

/// A tool button in a bar: circled while pressed, dimmed while disabled (a custom style loses the
/// system's dimming, so it is done here).
struct OpButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { OpButtonBody(configuration: configuration) }

    private struct OpButtonBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .opacity(enabled ? 1 : 0.35)
                .environment(\.barPressed, configuration.isPressed)
        }
    }
}
