import SwiftUI
import simd

/// A DXF or DWG drawing to look at and measure: the drawing full-bleed, tools bottom left (Select, Distance,
/// Angle, Fit) and one panel (what is picked, the measurements, layers, unit) on the right, or along
/// the bottom on a narrow screen. Measuring points snap the way the sketcher's do.
struct DrawingView: View {
    let doc: DrawingDocument
    var goHome: () -> Void
    /// The viewer is always dark: a black sheet, like a CAD model space, whatever the app's appearance.
    private let scheme = ColorScheme.dark
    @State private var showPanel = true
    @State private var fitted = false
    /// Counts taps on Fit (the layout that knows the open area does the fitting).
    @State private var fits = 0

    private static let panelWidth: CGFloat = 300
    private static let margin: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 700
            let side = !narrow && showPanel
            ZStack {
                DrawingCanvas.ground.ignoresSafeArea()
                DrawingCanvas(doc: doc, scheme: scheme)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { doc.size = $0 }
                    .ignoresSafeArea()
                DrawingTouchLayer(doc: doc).ignoresSafeArea()
                VStack(alignment: .leading, spacing: Self.margin) {
                    HStack(alignment: .top, spacing: 10) {
                        backButton
                        title
                        Spacer(minLength: 0)
                        if !showPanel { panelButton }
                    }
                    Spacer(minLength: 0)
                    if let hint { Text(hint).font(.footnote.weight(.medium)).padding(.horizontal, 12).frame(height: 30).glassEffect(in: .capsule).allowsHitTesting(false) }
                    toolbar
                    if narrow && showPanel { panel.frame(height: min(340, geo.size.height * 0.42)) }
                }
                .padding(Self.margin)
                .padding(.trailing, side ? Self.panelWidth + Self.margin : 0)
                if side {
                    panel.frame(width: Self.panelWidth).padding(Self.margin)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                // Esc drops a half-made measurement, then the tool, then the pick.
                Button("Cancel") {
                    if !doc.cancelPending() { if doc.tool != .select { doc.tool = .select } else { doc.picked = nil } }
                }
                .keyboardShortcut(.cancelAction).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: doc.size, initial: true) {
                if !fitted, doc.size.width > 0 { fitted = true; doc.fit(in: open(geo, narrow: narrow)) }
            }
            .onChange(of: fits) { withAnimation(.snappy) { doc.fit(in: open(geo, narrow: narrow)) } }
        }
        .statusBarHidden(true)
        .environment(\.colorScheme, .dark)
    }

    /// The part of the canvas (which runs under the safe areas) that the bars and the panel leave open.
    private func open(_ geo: GeometryProxy, narrow: Bool) -> CGRect {
        let i = geo.safeAreaInsets
        var r = CGRect(x: i.leading, y: i.top, width: geo.size.width, height: geo.size.height)
        r = r.inset(by: UIEdgeInsets(top: 64, left: 0, bottom: 76, right: 0))
        if showPanel {
            if narrow { r.size.height -= min(340, geo.size.height * 0.42) + Self.margin } else { r.size.width -= Self.panelWidth + Self.margin }
        }
        return r
    }

    private var hint: String? {
        #if targetEnvironment(macCatalyst)
        let tap = "Click"
        #else
        let tap = "Tap"
        #endif
        switch doc.tool {
        case .select: return nil
        case .distance: return doc.first == nil ? "\(tap) the first point, or drag from one point to the other" : "\(tap) the second point"
        case .angle: return doc.firstLine == nil ? "\(tap) the first line" : "\(tap) the second line"
        }
    }

    private var backButton: some View {
        Button(action: goHome) {
            Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold)).frame(width: 52, height: 52)
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Back")
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(doc.name).font(.headline).lineLimit(1)
            Text("\(doc.url.pathExtension.uppercased()) · \(doc.unitless ? "no unit" : doc.data.unit)").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18).frame(height: 52)
        .glassEffect(in: .capsule)
    }

    private var panelButton: some View {
        Button { withAnimation(.snappy) { showPanel = true } } label: {
            Image(systemName: "sidebar.right").font(.system(size: 17, weight: .medium)).frame(width: 52, height: 52)
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Show panel")
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            tool(.select, "cursorarrow")
            tool(.distance, "ruler")
            tool(.angle, "angle")
            Divider().frame(height: 28).padding(.horizontal, 4)
            Button { fits += 1 } label: { BarLabel(name: "Fit", symbol: "arrow.up.left.and.arrow.down.right") }
                .buttonStyle(OpButtonStyle()).accessibilityLabel("Fit")
        }
        .padding(.horizontal, 10)
        .frame(height: 56)
        .tint(.primary)
        .glassEffect(in: .capsule)
    }

    private func tool(_ t: DrawingDocument.Tool, _ symbol: String) -> some View {
        Button { doc.choose(t) } label: { BarLabel(name: t.rawValue, symbol: symbol, on: doc.tool == t) }
            .buttonStyle(OpButtonStyle()).accessibilityLabel(t.rawValue)
    }

    // MARK: Panel

    private var panel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let (name, layer, rows) = doc.pickedFacts {
                    section("Selected") {
                        HStack {
                            Text(name).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(layer).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(height: 30)
                        ForEach(rows, id: \.0) { row in
                            HStack {
                                Text(row.0).foregroundStyle(.secondary)
                                Spacer()
                                Text(row.1).monospacedDigit().textSelection(.enabled)
                            }
                            .font(.subheadline).frame(height: 26)
                        }
                    }
                }
                section("Measurements", action: doc.measures.count > 1 ? ("Clear", { doc.measures = [] }) : nil) {
                    if doc.measures.isEmpty {
                        Text("Choose Distance and pick two points, or Angle and pick two lines. Red crosses mark the ends, middles and centres nearby; a point catches crossings too. Tap a cross on a selected curve to measure from it.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(doc.measures) { m in
                        HStack(spacing: 8) {
                            Image(systemName: m.kind == .distance ? "ruler" : "angle").foregroundStyle(DrawingCanvas.measure).frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(doc.title(m)).font(.subheadline.weight(.semibold)).monospacedDigit().textSelection(.enabled)
                                Text(doc.detail(m)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button { doc.measures.removeAll { $0.id == m.id } } label: {
                                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 30, height: 30).contentShape(.rect)
                            }
                            .buttonStyle(.plain).accessibilityLabel("Remove")
                        }
                        .frame(minHeight: 40)
                    }
                }
                section("Layers", action: doc.hidden.isEmpty ? nil : ("Show all", { doc.hidden = [] })) {
                    ForEach(doc.data.layers.indices.filter { doc.data.layers[$0].count > 0 }, id: \.self) { i in
                        let layer = doc.data.layers[i], off = doc.hidden.contains(i)
                        Button {
                            if off { doc.hidden.remove(i) } else { doc.hidden.insert(i) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: off ? "eye.slash" : "eye").font(.footnote).foregroundStyle(off ? .tertiary : .secondary).frame(width: 22)
                                Circle().fill(DrawingCanvas.color(layer.color, scheme)).frame(width: 9, height: 9)
                                Text(layer.name).lineLimit(1).foregroundStyle(off ? .secondary : .primary)
                                Spacer(minLength: 0)
                                Text("\(layer.count)").font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                            }
                            .font(.subheadline)
                            .frame(height: UIDevice.current.userInterfaceIdiom == .phone ? 40 : 34)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                section("Unit") {
                    Picker("Unit", selection: Bindable(doc).unit) {
                        Text("mm").tag(DrawingDocument.Unit.mm)
                        Text("in").tag(DrawingDocument.Unit.inch)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    if doc.unitless {
                        Text("This file names no unit, so its numbers are shown as they are.").font(.caption).foregroundStyle(.secondary)
                    }
                    if !doc.data.skipped.isEmpty {
                        Text("Not shown: " + doc.data.skipped.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(18)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Text("Drawing").font(.headline)
                Spacer()
                Button { withAnimation(.snappy) { showPanel = false } } label: { HeaderIcon(symbol: "sidebar.right") }
                    .buttonStyle(.plain).accessibilityLabel("Hide panel")
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 6)
        }
        .glassEffect(in: .rect(cornerRadius: 28, style: .continuous))
        .clipShape(.rect(cornerRadius: 28, style: .continuous))
    }

    private func section(_ name: String, action: (String, () -> Void)? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let action { Button(action.0, action: action.1).font(.caption.weight(.semibold)) }
            }
            .frame(height: 22)
            content()
        }
    }
}

/// Draws the drawing, the measurements and the snap under the pointer.
struct DrawingCanvas: View {
    let doc: DrawingDocument
    let scheme: ColorScheme

    static let snapColor = Color.orange
    /// The crosses on places a measurement can start from.
    static let markColor = Color(hex: 0xFF453A)
    /// The sheet: black.
    static let ground = Color.black
    /// Measurements: a bright cyan-blue that carries on black.
    static let measure = Color(hex: 0x4CC2FF)

    /// A DXF colour on the app's ground: the file's default is the foreground, and colours too close to
    /// the ground (yellow on Day, navy on Nord) are pulled towards it.
    static func color(_ c: UInt32, _ scheme: ColorScheme) -> Color {
        if c == DrawingData.defaultColor { return scheme == .dark ? Color(hex: 0xF2F4F7) : Color(hex: 0x2E3440) }
        var r = Double((c >> 16) & 0xFF) / 255, g = Double((c >> 8) & 0xFF) / 255, b = Double(c & 0xFF) / 255
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        if scheme == .dark, lum < 0.35 {
            let k = (0.35 - lum) / 0.35 * 0.7
            r += (1 - r) * k; g += (1 - g) * k; b += (1 - b) * k
        } else if scheme != .dark, lum > 0.55 {
            let k = 0.55 / lum * 0.85
            r *= k; g *= k; b *= k
        }
        return Color(red: r, green: g, blue: b)
    }

    var body: some View {
        Canvas { ctx, size in
            let data = doc.data, ppm = doc.ppm
            grid(&ctx, size)
            var model = ctx
            model.concatenate(doc.transform)
            for b in data.batches where !doc.hidden.contains(b.layer) {
                model.stroke(b.path, with: .color(Self.color(b.color, scheme)), style: StrokeStyle(lineWidth: 1.1 / ppm, lineCap: .round, lineJoin: .round))
            }
            let view = CGRect(origin: .zero, size: size)
            for i in data.dots {
                let c = data.curves[i], s = doc.screen(c.a)
                guard doc.shows(c), view.contains(s) else { continue }
                var x = Path()
                x.move(to: CGPoint(x: s.x - 3, y: s.y)); x.addLine(to: CGPoint(x: s.x + 3, y: s.y))
                x.move(to: CGPoint(x: s.x, y: s.y - 3)); x.addLine(to: CGPoint(x: s.x, y: s.y + 3))
                ctx.stroke(x, with: .color(Self.color(c.color, scheme)), lineWidth: 1.2)
            }
            // Text that is big enough to read and in view.
            var drawn = 0
            let reach = view.insetBy(dx: -200, dy: -200)
            for t in data.texts where !doc.hidden.contains(Int(t.layer)) {
                let px = t.height * ppm
                guard px >= 3.5, drawn < 1500 else { continue }
                let s = doc.screen(P2(t.x, t.y))
                guard reach.contains(s) else { continue }
                drawn += 1
                var g = ctx
                g.translateBy(x: s.x, y: s.y)
                g.rotate(by: .radians(-t.rotation))
                let anchor = UnitPoint(x: [0, 0.5, 1][Int(min(t.hAlign, 2))], y: [0.86, 0.5, 0.12][Int(min(t.vAlign, 2))])
                g.draw(Text(t.text).font(.system(size: min(px / 0.72, 2000))).foregroundStyle(Self.color(t.color, scheme)), at: .zero, anchor: anchor)
            }

            // The picked entity, and an angle's first line.
            var marked = Path()
            if let p = doc.picked, data.curves.indices.contains(p) {
                for i in data.pieces(of: p) { DrawingData.add(data.curves[i], to: &marked) }
                if data.curves[p].kind == .point {
                    let s = doc.screen(data.curves[p].a)
                    ctx.stroke(Path(ellipseIn: CGRect(x: s.x - 6, y: s.y - 6, width: 12, height: 12)), with: .color(Theme.selectedEdge), lineWidth: 2.5)
                }
            }
            if let l = doc.firstLine { DrawingData.add(data.curves[l], to: &marked) }
            model.stroke(marked, with: .color(Theme.selectedEdge), style: StrokeStyle(lineWidth: 2.5 / ppm, lineCap: .round))

            for m in doc.measures { draw(m, in: &ctx) }

            // A distance being made: from its first point to the pointer.
            if let a = doc.first {
                let s = doc.screen(a.at)
                if let b = doc.pointer, b.at != a.at {
                    var l = Path(); l.move(to: s); l.addLine(to: doc.screen(b.at))
                    ctx.stroke(l, with: .color(Self.measure), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    let e = doc.screen(b.at)
                    pill(&ctx, doc.length(simd_distance(a.at, b.at)), at: CGPoint(x: (s.x + e.x) / 2, y: (s.y + e.y) / 2), color: Self.measure)
                }
                ctx.fill(Path(ellipseIn: CGRect(x: s.x - 4, y: s.y - 4, width: 8, height: 8)), with: .color(Self.measure))
            }
            if doc.holding, let h = doc.pointer {
                let s = doc.screen(h.at)
                var x = Path()
                for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
                    x.move(to: CGPoint(x: s.x + 10 * dx, y: s.y + 10 * dy)); x.addLine(to: CGPoint(x: s.x + 70 * dx, y: s.y + 70 * dy))
                }
                ctx.stroke(x, with: .color(Self.measure.opacity(0.9)), lineWidth: 1.5)
            }
            // Where a measurement can start: small red crosses.
            var crosses = Path()
            for mark in doc.marks {
                let s = doc.screen(mark.at)
                crosses.move(to: CGPoint(x: s.x - 4, y: s.y - 4)); crosses.addLine(to: CGPoint(x: s.x + 4, y: s.y + 4))
                crosses.move(to: CGPoint(x: s.x - 4, y: s.y + 4)); crosses.addLine(to: CGPoint(x: s.x + 4, y: s.y - 4))
            }
            ctx.stroke(crosses, with: .color(Self.markColor), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
            for snap in [doc.first, doc.pointer].compactMap({ $0 }) { marker(&ctx, snap) }
        }
        .allowsHitTesting(false)
    }

    /// A faint grid that keeps to round steps (1, 10, 100… mm) as the view zooms: fine lines at least 14 pt
    /// apart, every tenth a little stronger, and the drawing's origin axes stronger still.
    private func grid(_ ctx: inout GraphicsContext, _ size: CGSize) {
        guard doc.ppm > 0, size.width > 0 else { return }
        let step = pow(10, ceil(log10(14 / doc.ppm)))
        let lo = doc.point(CGPoint(x: 0, y: size.height)), hi = doc.point(CGPoint(x: size.width, y: 0))
        var fine = Path(), strong = Path(), axes = Path()
        func add(_ k: Double, to x: Bool) {
            let v = k * step
            let a = x ? doc.screen(P2(v, lo.y)) : doc.screen(P2(lo.x, v)), b = x ? doc.screen(P2(v, hi.y)) : doc.screen(P2(hi.x, v))
            if k == 0 { axes.move(to: a); axes.addLine(to: b) }
            else if k.truncatingRemainder(dividingBy: 10) == 0 { strong.move(to: a); strong.addLine(to: b) }
            else { fine.move(to: a); fine.addLine(to: b) }
        }
        for k in stride(from: (lo.x / step).rounded(.up), through: (hi.x / step).rounded(.down), by: 1) { add(k, to: true) }
        for k in stride(from: (lo.y / step).rounded(.up), through: (hi.y / step).rounded(.down), by: 1) { add(k, to: false) }
        ctx.stroke(fine, with: .color(.white.opacity(0.045)), lineWidth: 1)
        ctx.stroke(strong, with: .color(.white.opacity(0.1)), lineWidth: 1)
        ctx.stroke(axes, with: .color(.white.opacity(0.2)), lineWidth: 1)
    }

    /// The sketcher's snap marker: a shape for what was caught, its name, dashed guides.
    private func marker(_ ctx: inout GraphicsContext, _ snap: DrawingSnap) {
        let s = doc.screen(snap.at)
        for g in snap.guides {
            var guide = Path()
            guide.move(to: doc.screen(g)); guide.addLine(to: s)
            ctx.stroke(guide, with: .color(Self.snapColor), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        var m = Path()
        switch snap.kind {
        case .end: m.addEllipse(in: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
        case .center:
            m.addEllipse(in: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
            m.move(to: CGPoint(x: s.x - 4, y: s.y)); m.addLine(to: CGPoint(x: s.x + 4, y: s.y))
            m.move(to: CGPoint(x: s.x, y: s.y - 4)); m.addLine(to: CGPoint(x: s.x, y: s.y + 4))
        case .middle:
            m.move(to: CGPoint(x: s.x, y: s.y - 8)); m.addLine(to: CGPoint(x: s.x + 8, y: s.y))
            m.addLine(to: CGPoint(x: s.x, y: s.y + 8)); m.addLine(to: CGPoint(x: s.x - 8, y: s.y)); m.closeSubpath()
        case .intersection:
            m.addRect(CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
            m.move(to: CGPoint(x: s.x - 4, y: s.y - 4)); m.addLine(to: CGPoint(x: s.x + 4, y: s.y + 4))
            m.move(to: CGPoint(x: s.x - 4, y: s.y + 4)); m.addLine(to: CGPoint(x: s.x + 4, y: s.y - 4))
        case .perpendicular:
            m.move(to: CGPoint(x: s.x - 8, y: s.y + 7)); m.addLine(to: CGPoint(x: s.x + 8, y: s.y + 7))
            m.move(to: CGPoint(x: s.x, y: s.y + 7)); m.addLine(to: CGPoint(x: s.x, y: s.y - 8))
        case .onCurve:
            m.move(to: CGPoint(x: s.x - 5, y: s.y - 5)); m.addLine(to: CGPoint(x: s.x + 5, y: s.y + 5))
            m.move(to: CGPoint(x: s.x - 5, y: s.y + 5)); m.addLine(to: CGPoint(x: s.x + 5, y: s.y - 5))
        case .aligned, .free: break
        }
        ctx.stroke(m, with: .color(Self.snapColor), lineWidth: 2)
        if let text = snap.label {
            ctx.draw(Text(text).font(.caption2.weight(.semibold)).foregroundStyle(Self.snapColor), at: CGPoint(x: s.x + 12, y: s.y - 14), anchor: .leading)
        }
    }

    /// A value on a small rounded plate, so it reads over the drawing.
    private func pill(_ ctx: inout GraphicsContext, _ text: String, at p: CGPoint, color: Color) {
        let t = ctx.resolve(Text(text).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(color))
        let sz = t.measure(in: CGSize(width: 400, height: 40))
        let box = CGRect(x: p.x - sz.width / 2 - 7, y: p.y - sz.height / 2 - 3, width: sz.width + 14, height: sz.height + 6)
        ctx.fill(Path(roundedRect: box, cornerRadius: box.height / 2, style: .continuous), with: .color(Self.ground.opacity(0.88)))
        ctx.stroke(Path(roundedRect: box, cornerRadius: box.height / 2, style: .continuous), with: .color(color.opacity(0.55)), lineWidth: 1)
        ctx.draw(t, at: p)
    }

    private func draw(_ m: DrawingMeasure, in ctx: inout GraphicsContext) {
        let blue = Self.measure
        switch m.kind {
        case .distance:
            let a = doc.screen(m.p[0]), b = doc.screen(m.p[1])
            var l = Path(); l.move(to: a); l.addLine(to: b)
            ctx.stroke(l, with: .color(blue), lineWidth: 1.5)
            for e in [a, b] { ctx.fill(Path(ellipseIn: CGRect(x: e.x - 3.5, y: e.y - 3.5, width: 7, height: 7)), with: .color(blue)) }
            if hypot(b.x - a.x, b.y - a.y) > 24 { pill(&ctx, doc.title(m), at: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), color: blue) }
        case .angle:
            guard let (o1, u, o2, v0, cross) = m.lines else { return }
            let q = m.p
            var l = Path()
            l.move(to: doc.screen(q[0])); l.addLine(to: doc.screen(q[1]))
            l.move(to: doc.screen(q[2])); l.addLine(to: doc.screen(q[3]))
            ctx.stroke(l, with: .color(blue), lineWidth: 2)
            guard let cross else {
                let mid = doc.screen((q[0] + q[1] + q[2] + q[3]) / 4)
                return pill(&ctx, doc.title(m), at: mid, color: blue)
            }
            // The lines run on (dashed) to where they meet, and the angle is marked there on the sharp side.
            var ext = Path()
            for (o, e) in [(q[0], q[1]), (q[2], q[3])] {
                let near = simd_distance(o, cross) < simd_distance(e, cross) ? o : e
                ext.move(to: doc.screen(near)); ext.addLine(to: doc.screen(cross))
            }
            ctx.stroke(ext, with: .color(blue.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            // Point each direction towards its line's far end, then turn one round if that opens past 90°.
            func away(_ o: P2, _ d: P2, _ a: P2, _ b: P2) -> P2 { simd_dot((a + b) / 2 - cross, d) < 0 ? -d : d }
            _ = (o1, o2)
            let d1 = away(o1, u, q[0], q[1])
            var d2 = away(o2, v0, q[2], q[3])
            if simd_dot(d1, d2) < 0 { d2 = -d2 }
            let a1 = atan2(d1.y, d1.x)
            var turn = atan2(d2.y, d2.x) - a1
            if turn > .pi { turn -= 2 * .pi }; if turn < -.pi { turn += 2 * .pi }
            let c = doc.screen(cross), r = 30.0
            var arc = Path()
            for i in 0...16 {
                let a = a1 + turn * Double(i) / 16, p = CGPoint(x: c.x + r * cos(a), y: c.y - r * sin(a))
                if i == 0 { arc.move(to: p) } else { arc.addLine(to: p) }
            }
            ctx.stroke(arc, with: .color(blue), lineWidth: 1.5)
            let mid = a1 + turn / 2
            pill(&ctx, doc.title(m), at: CGPoint(x: c.x + (r + 30) * cos(mid), y: c.y - (r + 30) * sin(mid)), color: blue)
        }
    }
}

/// Touches and the pointer on the drawing: tap to pick or place, drag to pan (Select, Angle) or to
/// measure from where the drag starts to where it ends (Distance), two fingers to pan, pinch to
/// zoom. On the Mac a trackpad scroll pans and a mouse wheel zooms about the pointer.
struct DrawingTouchLayer: UIViewRepresentable {
    let doc: DrawingDocument

    func makeCoordinator() -> Coordinator { Coordinator(doc) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let c = context.coordinator
        let drag = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.drag(_:)))
        drag.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.minimumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        let hover = UIHoverGestureRecognizer(target: c, action: #selector(Coordinator.hover(_:)))
        let scroll = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.scroll(_:)))
        scroll.allowedScrollTypesMask = .continuous
        scroll.allowedTouchTypes = []
        let wheel = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.wheel(_:)))
        wheel.allowedScrollTypesMask = .discrete
        wheel.allowedTouchTypes = []
        for g in [drag, pan, pinch] { g.delegate = c }
        c.dragGesture = drag
        [drag, tap, pan, pinch, hover, scroll, wheel].forEach(v.addGestureRecognizer)
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let doc: DrawingDocument
        weak var dragGesture: UIPanGestureRecognizer?
        private var last = CGPoint.zero
        private var lastScroll = CGPoint.zero
        private var lastScale: CGFloat = 1
        /// How much of a pinch reaches the zoom (1 follows the fingers exactly, which felt far too quick):
        /// at 0.5, spreading the fingers to four times their distance zooms in twice.
        private static let pinchGain: CGFloat = 0.5
        private var down: CGPoint?
        private let ticks = UISelectionFeedbackGenerator()
        private var felt = ""

        init(_ doc: DrawingDocument) { self.doc = doc }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if g.numberOfTouches == 0 { down = touch.location(in: g.view) }
            return true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
            let moves = { (r: UIGestureRecognizer) in r is UIPinchGestureRecognizer || r is UIPanGestureRecognizer }
            return moves(g) && moves(o) && (g.numberOfTouches > 1 || o.numberOfTouches > 1)
        }

        /// The snap at `at`, with a tick when it catches something new.
        private func snapFelt(_ at: CGPoint) -> DrawingSnap {
            let p = doc.snap(at, from: doc.first?.at)
            if p.signature != felt, !p.signature.isEmpty { ticks.selectionChanged() }
            felt = p.signature
            return p
        }

        @objc func tap(_ g: UITapGestureRecognizer) {
            let at = g.location(in: g.view)
            switch doc.tool {
            case .select:
                // A cross on the picked entity starts a distance from there.
                if let m = doc.mark(at: at) { ticks.selectionChanged(); doc.measure(from: m) } else { doc.picked = doc.curve(at: at) }
            case .distance:
                doc.place(doc.snap(at, from: doc.first?.at))
                doc.pointer = nil
            case .angle: doc.pickLine(at: at)
            }
        }

        @objc func hover(_ g: UIHoverGestureRecognizer) {
            switch g.state {
            case .began, .changed: doc.pointer = doc.tool == .distance ? doc.snap(g.location(in: g.view), from: doc.first?.at) : nil
            default: if !doc.holding { doc.pointer = nil }
            }
        }

        @objc func drag(_ g: UIPanGestureRecognizer) {
            guard doc.tool == .distance else { return move(g) }
            switch g.state {
            case .began:
                felt = ""; ticks.prepare()
                // The drag starts a measurement where the finger went down, unless a first point is waiting.
                if doc.first == nil { doc.first = doc.snap(down ?? g.location(in: g.view)) }
                doc.holding = true
                doc.pointer = snapFelt(g.location(in: g.view))
            case .changed: doc.pointer = snapFelt(g.location(in: g.view))
            case .ended:
                doc.place(snapFelt(g.location(in: g.view)))
                doc.holding = false; doc.pointer = nil
            default: doc.cancelPending()
            }
        }

        /// A one-finger (or mouse) drag that moves the view.
        private func move(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            if g.state == .began { last = .zero }
            doc.center -= P2((t.x - last.x) / doc.ppm, -(t.y - last.y) / doc.ppm)
            last = t
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            if g.state == .began {
                // A second finger landed: this moves the view, it doesn't measure.
                if let d = dragGesture, d.state == .began || d.state == .changed { d.isEnabled = false; d.isEnabled = true }
            }
            move(g)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            // Measured from the last event rather than by resetting `g.scale`, and from where the pinch was
            // recognised, so it doesn't jump at the start.
            if g.state == .began { lastScale = g.scale }
            guard g.state == .changed, g.scale > 0, lastScale > 0 else { return }
            doc.zoom(by: pow(g.scale / lastScale, Self.pinchGain), about: g.location(in: g.view))
            lastScale = g.scale
        }

        @objc func scroll(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            if g.state == .began { lastScroll = .zero }
            doc.center -= P2((t.x - lastScroll.x) / doc.ppm, -(t.y - lastScroll.y) / doc.ppm)
            lastScroll = t
        }

        @objc func wheel(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            if g.state == .began { lastScroll = .zero }
            doc.zoom(by: exp((t.y - lastScroll.y) * 0.01), about: g.location(in: g.view))
            lastScroll = t
        }
    }
}
