import SwiftUI

/// The modelling operations a feature panel edits directly.
enum FeatureKind: String, Identifiable {
    case extrude = "Extrude", revolve = "Revolve", fillet = "Fillet", chamfer = "Chamfer", shell = "Shell"
    var id: String { rawValue }
}

/// Icons-only glass capsule of CAD operations. Sketch and the common features run directly
/// (a feature opens a small panel); the rest start a request to the agent. Pressing shows the
/// operation's name.
struct OperationsBar: View {
    enum Action { case sketch, feature(FeatureKind), agent(String) }
    struct Op: Identifiable { let id: String; let symbol: String; let action: Action }
    static let ops: [Op] = [
        .init(id: "New sketch", symbol: "square.and.pencil", action: .sketch),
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Self.ops) { op in
                    switch op.action {
                    case .sketch:
                        Menu {
                            if let face = design.selection.first(where: { $0.kind == .face }) {
                                Button("On selected face", systemImage: "square.dashed.inset.filled") { Task { await design.beginSketch(on: face) } }
                                Divider()
                            }
                            Button("Top (XY)") { Task { await design.beginSketch(plane: "XY") } }
                            Button("Front (XZ)") { Task { await design.beginSketch(plane: "XZ") } }
                            Button("Right (YZ)") { Task { await design.beginSketch(plane: "YZ") } }
                        } label: { icon(op) }
                        .accessibilityLabel(op.id)
                        .scrubItem(op.id, name: op.id, in: scrub, usable: false)
                    case .feature, .agent:
                        Button { if !scrub.blocksTaps { run(op) } } label: { icon(op) }
                            .buttonStyle(OpButtonStyle(name: op.id)).accessibilityLabel(op.id)
                            .scrubItem(op.id, name: op.id, in: scrub)
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .tint(.primary)
        .scrollDisabled(scrub.scrubbing)
        .scrollClipDisabled()
        .frame(maxWidth: CGFloat(Self.ops.count) * 44 + 16)
        .frame(height: 56)
        // Clip the icons to the capsule, but leave room above it for a pressed button's name.
        .mask {
            VStack(spacing: 0) {
                Rectangle().frame(height: 60)
                Capsule()
            }
            .padding(.top, -60)
        }
        .glassEffect(in: .capsule)
        .toolScrubber(scrub) { id in if let op = Self.ops.first(where: { $0.id == id }) { run(op) } }
    }

    private func run(_ op: Op) {
        switch op.action {
        case .feature(let k): feature(k)
        case .agent(let prompt): agent(prompt)
        case .sketch: break
        }
    }

    private func icon(_ op: Op) -> some View {
        Image(systemName: op.symbol).font(.system(size: 19)).frame(width: 42, height: 44).contentShape(.rect)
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
    /// A finger is held on a tool bar and slides across it (`toolScrubber`).
    @Entry var toolScrubbing = false
}

/// Hold on a tool bar to see the name of the tool under the finger, slide across to read the
/// others (a tick as each one comes under the finger), lift to use the one you're on. Each tool
/// reports where it is with `scrubItem`; the bar runs it with `perform(id)`.
@MainActor @Observable
final class ToolScrub {
    struct Item { let name: String; let frame: CGRect; let usable: Bool }
    var items: [String: Item] = [:]
    /// The tool under the held finger.
    var active: String?
    var scrubbing = false
    /// The bar's buttons check this: lifting a held finger runs the tool once, through the bar.
    var blocksTaps: Bool { scrubbing }

    func item(at p: CGPoint) -> String? {
        // Nearest along the bar, so the gaps between tools and a finger off the edge still count.
        items.filter { $0.value.frame.insetBy(dx: -6, dy: -40).contains(p) }
            .min { abs($0.value.frame.midX - p.x) < abs($1.value.frame.midX - p.x) }?.key
    }
}

extension View {
    /// A tool in a scrubbable bar. `usable: false` only names it (a menu, which can't be
    /// opened by lifting the finger).
    func scrubItem(_ id: String, name: String, in scrub: ToolScrub, usable: Bool = true) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { scrub.items[id] = .init(name: name, frame: $0, usable: usable) }
    }

    /// Hold anywhere on the bar to scrub it (see `ToolScrub`).
    func toolScrubber(_ scrub: ToolScrub, perform: @escaping (String) -> Void) -> some View {
        modifier(ToolScrubber(scrub: scrub, perform: perform))
    }
}

private struct ToolScrubber: ViewModifier {
    let scrub: ToolScrub
    let perform: (String) -> Void
    @State private var bar: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .environment(\.toolScrubbing, scrub.scrubbing)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bar = $0 }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.35)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                    .onChanged { value in
                        guard case .second(true, let drag) = value else { return }
                        if !scrub.scrubbing {
                            scrub.scrubbing = true
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        guard let drag else { return }
                        let id = scrub.item(at: drag.location)
                        if id != scrub.active, id != nil { UISelectionFeedbackGenerator().selectionChanged() }
                        scrub.active = id
                    }
                    .onEnded { _ in
                        if let id = scrub.active, scrub.items[id]?.usable == true { perform(id) }
                        scrub.active = nil
                        // Still "scrubbing" for a moment, so the button the finger lifted from
                        // doesn't run its tool a second time.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { scrub.scrubbing = false }
                    }
            )
            .overlay(alignment: .topLeading) {
                if let id = scrub.active, let item = scrub.items[id] {
                    Text(item.name).font(.footnote.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .capsule)
                        .fixedSize()
                        .frame(width: 0, height: 0)   // centred on the point below
                        .offset(x: item.frame.midX - bar.minX, y: -22)
                        .allowsHitTesting(false)
                        .animation(.snappy(duration: 0.15), value: id)
                }
            }
    }
}
