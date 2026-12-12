import SwiftUI

/// The modelling operations a feature panel edits directly.
enum FeatureKind: String, Identifiable, CaseIterable {
    case extrude = "Extrude", revolve = "Revolve", fillet = "Fillet", chamfer = "Chamfer", shell = "Shell"
    case box = "Box", cylinder = "Cylinder", sphere = "Sphere", cone = "Cone", torus = "Torus"
    var id: String { rawValue }

    /// The primitive solids (`solid.box` …): sized by their inputs, placed by a point, and dragged in the view.
    static let primitives: [FeatureKind] = [.box, .cylinder, .sphere, .cone, .torus]
    var isPrimitive: Bool { Self.primitives.contains(self) }
    var command: String { "solid." + rawValue.lowercased() }
    var symbol: String { DrawerView.symbol(for: rawValue) }
}

/// Icons-only glass capsule of CAD operations. Sketch, shapes and the common features run directly
/// (a feature opens a small panel; sketch and shapes ask what first); the rest start a request to
/// the agent. Touching a tool shows its icon and name above it; slide across to read the others.
struct OperationsBar: View {
    enum Action { case sketch, shape, feature(FeatureKind), agent(String) }
    struct Op: Identifiable { let id: String; let symbol: String; let action: Action }
    static let ops: [Op] = [
        .init(id: "New sketch", symbol: "square.and.pencil", action: .sketch),
        .init(id: "Add shape", symbol: "cylinder", action: .shape),
        .init(id: "Extrude", symbol: "cube", action: .feature(.extrude)),
        .init(id: "Revolve", symbol: "arrow.triangle.2.circlepath", action: .feature(.revolve)),
        .init(id: "Hole", symbol: "circle.circle", action: .agent("Add holes: ")),
        .init(id: "Fillet", symbol: "square.on.square.squareshape.controlhandles", action: .feature(.fillet)),
        .init(id: "Chamfer", symbol: "triangle", action: .feature(.chamfer)),
        .init(id: "Shell", symbol: "shippingbox", action: .feature(.shell)),
        .init(id: "Pattern", symbol: "square.grid.2x2", action: .agent("Pattern ")),
        .init(id: "Mirror", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", action: .agent("Mirror ")),
        .init(id: "Measure", symbol: "ruler", action: .agent("Measure the volume, mass in PLA and bounding box of the part.")),
    ]
    let design: DesignModel
    var feature: (FeatureKind) -> Void
    var agent: (String) -> Void
    @State private var scrub = ToolScrub()
    @State private var choosingPlane = false
    @State private var choosingShape = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Self.ops) { op in
                        Button { scrub.tap(op.id) { run(op) } } label: { icon(op) }
                            .buttonStyle(OpButtonStyle(name: op.id)).accessibilityLabel(op.id)
                            .scrubItem(op.id, name: op.id, symbol: op.symbol, in: scrub)
                            .id(op.id)
                            .popover(isPresented: op.id == "New sketch" ? $choosingPlane : op.id == "Add shape" ? $choosingShape : .constant(false)) {
                                if op.id == "New sketch" { planeChooser } else { shapeChooser }
                            }
                    }
                }
                .padding(.horizontal, 8)
            }
            .onAppear { scrub.reveal = { id, anchor in withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: anchor) } } }
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.width > $0.containerSize.width + 1 } action: { _, s in scrub.scrolls = s }
        }
        .tint(.primary)
        .scrollDisabled(scrub.holding)
        .scrollClipDisabled()
        .frame(maxWidth: CGFloat(Self.ops.count) * 44 + 16)
        .frame(height: 56)
        // Clip the icons to the capsule, but leave room above it for the pressed tool's preview.
        .mask {
            VStack(spacing: 0) {
                Rectangle().frame(height: 120)
                Capsule()
            }
            .padding(.top, -120)
        }
        .glassEffect(in: .capsule)
        .toolScrubber(scrub) { id in if let op = Self.ops.first(where: { $0.id == id }) { run(op) } }
    }

    private func run(_ op: Op) {
        switch op.action {
        case .feature(let k): feature(k)
        case .agent(let prompt): agent(prompt)
        case .sketch: choosingPlane = true
        case .shape: choosingShape = true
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

    private func icon(_ op: Op) -> some View {
        Image(systemName: op.symbol).font(.system(size: 19)).frame(width: 42, height: 44).contentShape(.rect)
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
    init(_ title: String, symbol: String, action: @escaping () -> Void) { self.title = title; self.symbol = symbol; self.action = action }
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).frame(height: 44)
                .contentShape(.rect)
        }
        .tint(.primary)
    }
}

/// A tool button in a bar: pressing it tints it and shows its name in a glass pill above it.
/// `highlight: false` leaves the look to the label (the sketch bar's tools draw their own state)
/// and just dims it while pressed.
struct OpButtonStyle: ButtonStyle {
    let name: String
    var highlight = true
    func makeBody(configuration: Configuration) -> some View { OpButtonBody(configuration: configuration, name: name, highlight: highlight) }

    /// A custom style loses the system's dimming of disabled buttons, so it is done here.
    private struct OpButtonBody: View {
        let configuration: Configuration
        let name: String
        let highlight: Bool
        @Environment(\.isEnabled) private var enabled
        /// The bar is being scrubbed: it shows the name under the finger itself.
        @Environment(\.toolScrubbing) private var scrubbing
        var body: some View {
        configuration.label
            .opacity(enabled ? 1 : 0.35)
            .background(highlight && configuration.isPressed ? Theme.accent.opacity(0.15) : .clear, in: .rect(cornerRadius: 19))
            .foregroundStyle(highlight ? (configuration.isPressed ? Theme.accent : .primary) : .primary)
            .opacity(!highlight && configuration.isPressed ? 0.6 : 1)
            .overlay(alignment: .top) {
                if configuration.isPressed && !scrubbing {
                    Text(name).font(.footnote.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .capsule)
                        .fixedSize()
                        .offset(y: -50)
                }
            }
        }
    }
}

// MARK: Scrubbing a bar

extension EnvironmentValues {
    /// A finger is on a tool bar (`toolScrubber`): the bar shows the tool under it itself.
    @Entry var toolScrubbing = false
}

/// Touch a tool bar to see the icon and name of the tool under the finger right above it, slide
/// across to read the others (a tick as each one comes under the finger; a bar that scrolls follows
/// the finger at its ends), lift to use the one you're on. Lifting off the bar, or moving up or
/// down (the dock's resize), uses nothing. Each tool reports where it is with `scrubItem`; the bar
/// runs it with `perform(id)`.
@MainActor @Observable
final class ToolScrub {
    struct Item { let name: String; let symbol: String?; let frame: CGRect; let usable: Bool }
    var items: [String: Item] = [:]
    /// The tool under the finger.
    var active: String?
    var scrubbing = false
    /// The bar's tools don't all fit, so it scrolls: a quick sideways swipe scrolls it, and
    /// scrubbing across it starts only once the finger has rested a moment (`holding`).
    var scrolls = false
    /// Scrubbing has taken the touch: the bar's scroll view stays still under the finger.
    var holding = false
    /// The bar's frame (global), set by the scrubber.
    var bar: CGRect = .zero
    /// Scroll a tool into view (a bar in a scroll view sets this).
    @ObservationIgnored var reveal: ((String, UnitPoint) -> Void)?
    /// The finger slid along the bar (or up or down off it): lifting runs the tool through the
    /// bar, not the button it started on. Reset when the next touch starts.
    var slid = false
    /// The tool run last and when: a tap reaches both the button and the bar's gesture, and
    /// whichever comes second is skipped.
    @ObservationIgnored private var last: (id: String, at: Date)?

    /// Run `id` unless it just ran from this same touch.
    func run(_ id: String, _ action: () -> Void) {
        if let l = last, l.id == id, Date().timeIntervalSince(l.at) < 0.5 { return }
        last = (id, Date())
        action()
    }

    /// A bar button's own tap: runs unless the finger slid along the bar, which the bar handles.
    func tap(_ id: String, _ action: () -> Void) {
        if slid { return }
        run(id, action)
    }

    /// The tool under `p`: nearest along the bar among those showing, so the gaps between tools and
    /// a finger just above the bar still count.
    func item(at p: CGPoint) -> String? {
        guard p.x >= bar.minX - 4, p.x <= bar.maxX + 4, p.y >= bar.minY - 50, p.y <= bar.maxY + 30 else { return nil }
        return items.filter { $0.value.frame.midX >= bar.minX && $0.value.frame.midX <= bar.maxX }
            .min { abs($0.value.frame.midX - p.x) < abs($1.value.frame.midX - p.x) }?.key
    }

    /// At either end of a bar that scrolls, the next tool past that end.
    func hidden(beyond p: CGPoint) -> (String, UnitPoint)? {
        if p.x > bar.maxX - 30 {
            return items.filter { $0.value.frame.midX > bar.maxX }.min { $0.value.frame.minX < $1.value.frame.minX }.map { ($0.key, .trailing) }
        }
        if p.x < bar.minX + 30 {
            return items.filter { $0.value.frame.midX < bar.minX }.max { $0.value.frame.maxX < $1.value.frame.maxX }.map { ($0.key, .leading) }
        }
        return nil
    }
}

extension View {
    /// A tool in a scrubbable bar. `usable: false` only names it (a menu, which lifting the finger
    /// can't open, or a tool that can't run now).
    func scrubItem(_ id: String, name: String, symbol: String? = nil, in scrub: ToolScrub, usable: Bool = true) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { scrub.items[id] = .init(name: name, symbol: symbol, frame: $0, usable: usable) }
            .onChange(of: name) { _, n in if let i = scrub.items[id] { scrub.items[id] = .init(name: n, symbol: symbol, frame: i.frame, usable: usable) } }
            .onChange(of: usable) { _, u in if let i = scrub.items[id] { scrub.items[id] = .init(name: name, symbol: symbol, frame: i.frame, usable: u) } }
    }

    /// Touch anywhere on the bar to scrub it (see `ToolScrub`).
    func toolScrubber(_ scrub: ToolScrub, perform: @escaping (String) -> Void) -> some View {
        modifier(ToolScrubber(scrub: scrub, perform: perform))
    }
}

private struct ToolScrubber: ViewModifier {
    let scrub: ToolScrub
    let perform: (String) -> Void
    /// Down on the bar; resets by itself if the touch is taken away (the system ends it without `onEnded`).
    @GestureState private var down = false
    /// Up/down movement: the dock is being resized, so nothing runs.
    @State private var cancelled = false
    @State private var lastReveal: String?
    /// The touch that started the current scrub, to tell a hold from a swipe on a scrolling bar.
    @State private var touch = 0
    /// How far the finger has gone: a touch the scroll view takes away before it moves is still a tap.
    @State private var moved: CGFloat = 0
    /// Where the current touch started, to tell a new touch from the last one.
    @State private var start: CGPoint?

    func body(content: Content) -> some View {
        content
            .environment(\.toolScrubbing, scrub.scrubbing)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { scrub.bar = $0 }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($down) { _, state, _ in state = true }
                    .onChanged { v in
                        // A new touch, even if the last one never ended (taken away before the view saw it).
                        if v.startLocation != start { start = v.startLocation; scrub.scrubbing = false }
                        if !scrub.scrubbing {
                            scrub.slid = false
                            scrub.active = nil
                            moved = 0
                            scrub.scrubbing = true
                            cancelled = false
                            scrub.holding = !scrub.scrolls
                            touch += 1
                            let mine = touch
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
                            // On a scrolling bar, resting the finger a moment takes the touch for scrubbing.
                            if scrub.scrolls {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                    if touch == mine && scrub.scrubbing && !cancelled { scrub.holding = true }
                                }
                            }
                        }
                        if cancelled { return }
                        let t = v.translation
                        moved = max(moved, hypot(t.width, t.height))
                        // A quick sideways swipe on a scrolling bar scrolls it instead.
                        if !scrub.holding && abs(t.width) > 8 {
                            cancelled = true
                            scrub.slid = true
                            scrub.active = nil
                            return
                        }
                        if abs(t.height) > 28 && abs(t.height) > abs(t.width) {
                            cancelled = true
                            scrub.slid = true
                            scrub.active = nil
                            return
                        }
                        let id = scrub.item(at: v.location)
                        if moved > 10 || scrub.active.map({ $0 != id }) == true { scrub.slid = true }
                        if id != scrub.active, id != nil, scrub.active != nil { UISelectionFeedbackGenerator().selectionChanged() }
                        scrub.active = id
                        if let (next, anchor) = scrub.hidden(beyond: v.location), next != lastReveal {
                            lastReveal = next
                            scrub.reveal?(next, anchor)
                        }
                    }
                    .onEnded { _ in
                        if !cancelled, let id = scrub.active, scrub.items[id]?.usable == true { scrub.run(id) { perform(id) } }
                        finish()
                    }
            )
            .onChange(of: down) { _, d in
                guard !d, scrub.scrubbing else { return }
                // Taken away without `onEnded` (the bar's scroll view claimed a quick tap): run it if the finger hardly moved.
                if !cancelled, moved < 10, let id = scrub.active, scrub.items[id]?.usable == true { scrub.run(id) { perform(id) } }
                finish()
            }
            // A mouse or trackpad pointer resting on a tool shows its name the same way (Mac, iPad).
            .onContinuousHover(coordinateSpace: .global) { phase in
                guard !scrub.scrubbing else { return }
                switch phase {
                case .active(let p): scrub.active = scrub.items.first { $0.value.frame.insetBy(dx: -2, dy: -2).contains(p) }?.key
                case .ended: scrub.active = nil
                }
            }
            .overlay(alignment: .topLeading) {
                if let id = scrub.active, let item = scrub.items[id] {
                    ToolPreview(item: item)
                        .frame(width: 0, height: 0, alignment: .bottom)   // its bottom centre on the point below
                        .offset(x: item.frame.midX - scrub.bar.minX, y: -6)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
                        .animation(.snappy(duration: 0.12), value: id)
                }
            }
            .animation(.snappy(duration: 0.15), value: scrub.active == nil)
    }

    private func finish() {
        scrub.active = nil
        lastReveal = nil
        moved = 0
        touch += 1
        // Still "scrubbing" for a moment, so the button the finger lifted from doesn't run its
        // tool a second time.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { scrub.scrubbing = false; scrub.holding = false }
    }
}

/// The pressed tool, enlarged above the bar: its icon over its name.
private struct ToolPreview: View {
    let item: ToolScrub.Item
    var body: some View {
        VStack(spacing: 4) {
            if let symbol = item.symbol {
                Image(systemName: symbol).font(.system(size: 26, weight: .medium))
                    .frame(height: 32)
            }
            Text(item.name).font(.footnote.weight(.semibold)).multilineTextAlignment(.center)
        }
        .foregroundStyle(item.usable ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minWidth: 64)
        .glassEffect(in: .rect(cornerRadius: 18))
        .fixedSize()
    }
}
