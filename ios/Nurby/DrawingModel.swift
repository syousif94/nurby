import SwiftUI
import simd

typealias P2 = SIMD2<Double>

/// A DXF or DWG drawing as the viewer keeps it: nurby-core's flat curves (in mm) with their
/// boxes, a grid to find the ones near a point, and one path per layer and colour to draw.
struct DrawingData: Sendable {
    static let defaultColor: UInt32 = 0xFF00_0000

    struct Curve: Sendable {
        var kind: CurveKind
        var source: CurveSource
        var entity: UInt32
        var closed: Bool
        var layer: Int
        var color: UInt32
        /// A line's start, an arc's or circle's centre, a point.
        var a: P2
        /// A line's end.
        var b: P2 = .zero
        var radius = 0.0
        /// An arc runs from angle `start` through `sweep` (signed, + anticlockwise).
        var start = 0.0
        var sweep = 0.0
        /// A sampled path's points.
        var pts: [P2] = []
        var lo: P2 = .zero
        var hi: P2 = .zero

        func arcPoint(_ angle: Double) -> P2 { a + radius * P2(cos(angle), sin(angle)) }
        var arcEnd: P2 { arcPoint(start + sweep) }
        /// The curve's two ends (none for a circle or a closed path).
        var ends: [P2] {
            switch kind {
            case .line: [a, b]
            case .arc: [arcPoint(start), arcEnd]
            case .path: closed ? [] : [pts.first, pts.last].compactMap { $0 }
            case .point: [a]
            case .circle: []
            }
        }
        var middle: P2? {
            switch kind {
            case .line: return (a + b) / 2
            case .arc: return arcPoint(start + sweep / 2)
            case .path:
                // Half way along an open one (a spline, an ellipse's arc).
                if closed || pts.count < 2 { return nil }
                var left = length / 2
                for (p, q) in zip(pts, pts.dropFirst()) {
                    let d = simd_distance(p, q)
                    if d >= left, d > 0 { return p + (q - p) * (left / d) }
                    left -= d
                }
                return pts.last
            default: return nil
            }
        }
        var length: Double {
            switch kind {
            case .line: simd_distance(a, b)
            case .arc: radius * abs(sweep)
            case .circle: 2 * .pi * radius
            case .path: zip(pts, pts.dropFirst()).reduce(0) { $0 + simd_distance($1.0, $1.1) }
            case .point: 0
            }
        }
        /// `angle` is on the arc.
        func holds(_ angle: Double) -> Bool {
            if kind == .circle { return true }
            var d = (angle - start) * (sweep < 0 ? -1 : 1)
            d = d.truncatingRemainder(dividingBy: 2 * .pi)
            if d < -1e-9 { d += 2 * .pi }
            return d <= abs(sweep) + 1e-9
        }
        /// The curve's point nearest `p`.
        func nearest(_ p: P2) -> P2? {
            switch kind {
            case .line: return Self.nearest(p, a, b)
            case .circle, .arc:
                let v = p - a, l = simd_length(v)
                guard l > 1e-12 else { return nil }
                if holds(atan2(v.y, v.x)) { return a + v / l * radius }
                return ends.min { simd_distance_squared($0, p) < simd_distance_squared($1, p) }
            case .path:
                var best: P2?, d = Double.infinity
                for (s, e) in zip(pts, pts.dropFirst()) {
                    let q = Self.nearest(p, s, e), dq = simd_distance_squared(q, p)
                    if dq < d { d = dq; best = q }
                }
                return best
            case .point: return a
            }
        }
        static func nearest(_ p: P2, _ a: P2, _ b: P2) -> P2 {
            let d = b - a, l2 = simd_length_squared(d)
            return l2 == 0 ? a : a + d * max(0, min(1, simd_dot(p - a, d) / l2))
        }
    }

    /// Everything of one layer and colour, in drawing mm (y up).
    struct Batch: Sendable {
        let layer: Int
        let color: UInt32
        var path: Path
    }

    /// Curves by the cells of a square grid their boxes touch.
    struct Grid: Sendable {
        var origin: P2 = .zero
        var cell = 1.0
        var side = 1
        var cells: [[Int32]] = [[]]
        /// Curves whose box covers too many cells to list in each: always looked at.
        var wide: [Int32] = []

        func span(_ lo: P2, _ hi: P2) -> (Int, Int, Int, Int) {
            func c(_ v: Double) -> Int { Int(max(0, min(Double(side - 1), (v / cell).rounded(.down)))) }
            return (c(lo.x - origin.x), c(lo.y - origin.y), c(hi.x - origin.x), c(hi.y - origin.y))
        }
        /// The curves whose box may reach the square of half-width `r` about `p`.
        func near(_ p: P2, _ r: Double) -> [Int] {
            let (x0, y0, x1, y1) = span(p - r, p + r)
            var seen = Set<Int32>(wide)
            for y in y0...y1 { for x in x0...x1 { seen.formUnion(cells[y * side + x]) } }
            return seen.map(Int.init)
        }
    }

    var curves: [Curve] = []
    var batches: [Batch] = []
    /// The POINT entities' indices in `curves` (drawn as small crosses).
    var dots: [Int] = []
    var texts: [DrawingText] = []
    var layers: [DrawingLayer] = []
    /// The file's unit ("mm", "in"…), empty when it names none.
    var unit = ""
    var lo = P2.zero
    var hi = P2.zero
    var skipped: [String] = []
    var grid = Grid()

    /// Read `url` with nurby-core and get it ready to draw and snap to. Slow for a big file: call off the main thread.
    static func read(_ url: URL) throws -> DrawingData {
        let d = try readDrawing(path: url.path)
        var out = DrawingData(texts: d.texts, layers: d.layers, unit: d.unit, lo: P2(d.minX, d.minY), hi: P2(d.maxX, d.maxY), skipped: d.skipped)
        out.curves.reserveCapacity(d.curves.count)
        var batchIndex: [UInt64: Int] = [:]
        for c in d.curves {
            let p = c.points
            guard p.count >= 2 else { continue }
            var cv = Curve(kind: c.kind, source: c.source, entity: c.entity, closed: c.closed, layer: Int(c.layer), color: c.color, a: P2(p[0], p[1]))
            switch c.kind {
            case .line:
                guard p.count >= 4 else { continue }
                cv.b = P2(p[2], p[3]); cv.lo = simd_min(cv.a, cv.b); cv.hi = simd_max(cv.a, cv.b)
            case .circle:
                cv.radius = c.radius; cv.sweep = 2 * .pi; cv.lo = cv.a - c.radius; cv.hi = cv.a + c.radius
            case .arc:
                // The whole circle's box: it also holds the centre, so the centre snaps from near it.
                cv.radius = c.radius; cv.start = c.start; cv.sweep = c.sweep; cv.lo = cv.a - c.radius; cv.hi = cv.a + c.radius
            case .path:
                cv.pts = stride(from: 0, to: p.count - 1, by: 2).map { P2(p[$0], p[$0 + 1]) }
                cv.lo = cv.pts.reduce(cv.a, simd_min); cv.hi = cv.pts.reduce(cv.a, simd_max)
            case .point:
                cv.lo = cv.a; cv.hi = cv.a
            }
            if cv.kind != .point {
                let key = UInt64(c.layer) << 32 | UInt64(c.color)
                let i = batchIndex[key] ?? {
                    out.batches.append(Batch(layer: cv.layer, color: c.color, path: Path()))
                    batchIndex[key] = out.batches.count - 1
                    return out.batches.count - 1
                }()
                add(cv, to: &out.batches[i].path)
            }
            if cv.kind == .point { out.dots.append(out.curves.count) }
            out.curves.append(cv)
        }
        out.grid = grid(out.curves, out.lo, out.hi)
        return out
    }

    /// `cv` as a subpath, in drawing coordinates.
    static func add(_ cv: Curve, to path: inout Path) {
        func pt(_ p: P2) -> CGPoint { CGPoint(x: p.x, y: p.y) }
        switch cv.kind {
        case .line: path.move(to: pt(cv.a)); path.addLine(to: pt(cv.b))
        case .circle: path.addEllipse(in: CGRect(x: cv.a.x - cv.radius, y: cv.a.y - cv.radius, width: 2 * cv.radius, height: 2 * cv.radius))
        case .arc:
            // `clockwise` is about falling angles, whichever way up the axes are.
            path.move(to: pt(cv.arcPoint(cv.start)))
            path.addArc(center: pt(cv.a), radius: cv.radius, startAngle: .radians(cv.start), endAngle: .radians(cv.start + cv.sweep), clockwise: cv.sweep < 0)
        case .path:
            path.addLines(cv.pts.map(pt))
            if cv.closed { path.closeSubpath() }
        case .point: break
        }
    }

    private static func grid(_ curves: [Curve], _ lo: P2, _ hi: P2) -> Grid {
        let extent = max(hi.x - lo.x, hi.y - lo.y, 1e-9)
        let side = max(4, min(256, Int(Double(curves.count).squareRoot() / 2)))
        var g = Grid(origin: lo, cell: extent / Double(side), side: side, cells: Array(repeating: [], count: side * side))
        for (i, c) in curves.enumerated() {
            let (x0, y0, x1, y1) = g.span(c.lo, c.hi)
            if (x1 - x0 + 1) * (y1 - y0 + 1) > 1024 { g.wide.append(Int32(i)); continue }
            for y in y0...y1 { for x in x0...x1 { g.cells[y * side + x].append(Int32(i)) } }
        }
        return g
    }

    /// The indices of every piece of the entity curve `i` belongs to (they sit together).
    func pieces(of i: Int) -> Range<Int> {
        var lo = i, hi = i
        while lo > 0, curves[lo - 1].entity == curves[i].entity { lo -= 1 }
        while hi + 1 < curves.count, curves[hi + 1].entity == curves[i].entity { hi += 1 }
        return lo..<(hi + 1)
    }

    /// The area a closed entity's pieces enclose: the polygon through their ends plus each arc's segment.
    func area(of range: Range<Int>) -> Double? {
        let cs = curves[range]
        guard let first = cs.first, first.closed else { return nil }
        if first.kind == .circle { return .pi * first.radius * first.radius }
        var twice = 0.0
        func edge(_ p: P2, _ q: P2) { twice += p.x * q.y - q.x * p.y }
        for c in cs {
            switch c.kind {
            case .line: edge(c.a, c.b)
            case .arc:
                edge(c.arcPoint(c.start), c.arcEnd)
                twice += c.radius * c.radius * (c.sweep - sin(c.sweep))
            case .path:
                for (p, q) in zip(c.pts, c.pts.dropFirst()) { edge(p, q) }
                if let l = c.pts.last, let f = c.pts.first { edge(l, f) }
            default: break
            }
        }
        return abs(twice) / 2
    }
}

/// What the pointer caught in a drawing: where, and what kind of place it is.
struct DrawingSnap: Equatable {
    enum Kind: String { case end = "Endpoint", intersection = "Intersection", center = "Centre", middle = "Midpoint", perpendicular = "Perpendicular", onCurve = "On curve", aligned, free }
    var at: P2
    var kind: Kind
    /// Points it is lined up with (dashed guides to them).
    var guides: [P2] = []
    var label: String? { kind == .aligned || kind == .free ? nil : kind.rawValue }
    /// To feel each new catch once.
    var signature: String { kind == .free ? "" : "\(kind) \(Int((at.x * 1e4).rounded())) \(Int((at.y * 1e4).rounded())) \(guides.count)" }
}

/// One thing measured on a drawing; kept with the drawing.
struct DrawingMeasure: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case distance, angle }
    var id = UUID()
    var kind: Kind
    /// Distance: its two points. Angle: the first line's ends, then the second's.
    var points: [[Double]]

    var p: [P2] { points.map { P2($0[0], $0[1]) } }
    static func distance(_ a: P2, _ b: P2) -> Self { .init(kind: .distance, points: [[a.x, a.y], [b.x, b.y]]) }
    static func angle(_ l: (P2, P2), _ m: (P2, P2)) -> Self { .init(kind: .angle, points: [l.0, l.1, m.0, m.1].map { [$0.x, $0.y] }) }

    /// An angle measure's two lines as (point, unit direction), and where they cross (nil when parallel).
    var lines: (P2, P2, P2, P2, P2?)? {
        guard kind == .angle, points.count == 4 else { return nil }
        let q = p, u = simd_normalize(q[1] - q[0]), v = simd_normalize(q[3] - q[2])
        let den = u.x * v.y - u.y * v.x
        let cross: P2? = abs(den) < 1e-9 ? nil : q[0] + u * (((q[2].x - q[0].x) * v.y - (q[2].y - q[0].y) * v.x) / den)
        return (q[0], u, q[2], v, cross)
    }
    /// Degrees between the two lines, 0…90.
    var degrees: Double {
        guard let (_, u, _, v, _) = lines else { return 0 }
        return acos(min(1, abs(simd_dot(u, v)))) * 180 / .pi
    }
}

/// An open drawing: the file's geometry, which layers show, what was measured, and the view onto it
/// (pan, zoom, tool, the snap under the pointer).
@MainActor @Observable final class DrawingDocument: Identifiable {
    enum Tool: String { case select = "Select", distance = "Distance", angle = "Angle" }
    enum Unit: String, Codable, CaseIterable { case mm, inch = "in" }

    let url: URL
    let data: DrawingData
    var name: String { url.deletingPathExtension().lastPathComponent }

    var hidden: Set<Int> { didSet { if hidden != oldValue { save() } } }
    var measures: [DrawingMeasure] { didSet { if measures != oldValue { save() } } }
    var unit: Unit { didSet { if unit != oldValue { save() } } }

    // The view.
    var tool = Tool.select
    /// The drawing point at the middle of the canvas, and points per mm.
    var center = P2.zero
    var ppm = 1.0
    var size = CGSize.zero
    /// The snap under the pointer or finger, while a measuring tool is on.
    var pointer: DrawingSnap?
    /// A finger is down placing a point: draw a crosshair that reaches out past it.
    var holding = false
    /// A distance's first point, waiting for its second.
    var first: DrawingSnap?
    /// An angle's first line (a curve index), waiting for the second.
    var firstLine: Int?
    /// The curve picked with Select (any piece of its entity).
    var picked: Int?

    /// Drawings, beside Designs in `DesignModel.filesDir` (worked out again here: this is used off the main actor).
    nonisolated static let dir: URL = {
        #if targetEnvironment(macCatalyst)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "Nurby/Drawings", directoryHint: .isDirectory)
        #else
        return FilesFolder.url.appending(path: "Drawings", directoryHint: .isDirectory)
        #endif
    }()

    private struct Saved: Codable {
        var measures: [DrawingMeasure] = []
        var hiddenLayers: [String] = []
        var unit: Unit?
    }
    private var notes: URL { url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).measures.json") }

    init(url: URL, data: DrawingData) {
        self.url = url
        self.data = data
        let notes = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).measures.json")
        let saved = (try? Data(contentsOf: notes)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        measures = saved?.measures ?? []
        if let saved {
            hidden = Set(data.layers.indices.filter { saved.hiddenLayers.contains(data.layers[$0].name) })
        } else {
            hidden = Set(data.layers.indices.filter { !data.layers[$0].visible })
        }
        unit = saved?.unit ?? (["in", "ft", "yd", "mi", "mil", "µin"].contains(data.unit) ? .inch : .mm)
    }

    /// Measurements, hidden layers and the unit are kept beside the file as they change.
    private func save() {
        let s = Saved(measures: measures, hiddenLayers: hidden.sorted().map { data.layers[$0].name }, unit: unit)
        try? JSONEncoder().encode(s).write(to: notes, options: .atomic)
    }

    /// The files that open as a drawing.
    nonisolated static let extensions = ["dxf", "dwg"]
    nonisolated static func isDrawing(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// Copy a picked DXF or DWG into Drawings (unless it is there already) and read it.
    nonisolated static func open(_ picked: URL) async throws -> DrawingDocument {
        let url = try await Task.detached { () throws -> URL in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if picked.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path { return picked }
            let scoped = picked.startAccessingSecurityScopedResource()
            defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
            // The same file opened again replaces its copy (measurements stay, they go by name).
            let dest = dir.appending(path: picked.lastPathComponent)
            let incoming = try Data(contentsOf: picked)
            if (try? Data(contentsOf: dest)) != incoming { try incoming.write(to: dest, options: .atomic) }
            return dest
        }.value
        let data = try await Task.detached { try DrawingData.read(url) }.value
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return await DrawingDocument(url: url, data: data)
    }

    struct SavedDrawing: Identifiable, Hashable { var id: URL { url }; let url: URL; let modified: Date; var name: String { url.deletingPathExtension().lastPathComponent } }

    /// Every drawing in Drawings, the last opened first.
    nonisolated static func saved() -> [SavedDrawing] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // (One still in iCloud is listed under its own name: `CloudSync`.)
        return urls.filter { isDrawing(CloudSync.real($0)) }
            .map { SavedDrawing(url: CloudSync.real($0), modified: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.modified > $1.modified }
    }

    nonisolated static func delete(_ d: SavedDrawing) {
        try? FileManager.default.removeItem(at: d.url)
        try? FileManager.default.removeItem(at: d.url.deletingLastPathComponent().appending(path: ".\(d.url.lastPathComponent).measures.json"))
    }

    // MARK: View

    func screen(_ p: P2) -> CGPoint {
        CGPoint(x: size.width / 2 + (p.x - center.x) * ppm, y: size.height / 2 - (p.y - center.y) * ppm)
    }
    func point(_ s: CGPoint) -> P2 {
        P2(center.x + (s.x - size.width / 2) / ppm, center.y - (s.y - size.height / 2) / ppm)
    }
    /// Drawing mm (y up) to canvas points.
    var transform: CGAffineTransform {
        CGAffineTransform(a: ppm, b: 0, c: 0, d: -ppm, tx: size.width / 2 - center.x * ppm, ty: size.height / 2 + center.y * ppm)
    }

    /// Show the whole drawing inside `visible`, the part of the canvas the panels leave open.
    func fit(in visible: CGRect? = nil) {
        let area = (visible ?? CGRect(origin: .zero, size: size)).insetBy(dx: 28, dy: 28)
        guard area.width > 0, area.height > 0, size.width > 0 else { return }
        let span = simd_max(data.hi - data.lo, P2(repeating: 1e-6))
        ppm = min(max(min(area.width / span.x, area.height / span.y), Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let mid = (data.lo + data.hi) / 2
        center = P2(mid.x - (area.midX - size.width / 2) / ppm, mid.y + (area.midY - size.height / 2) / ppm)
    }
    static let zoomRange = 1e-6...1e6

    func zoom(by factor: Double, about s: CGPoint) {
        let before = point(s)
        ppm = min(max(ppm * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        center += before - point(s)
    }

    func choose(_ t: Tool) {
        tool = tool == t ? .select : t
        cancelPending()
        if tool != .select { picked = nil }
    }

    /// Drop a half-made measurement. False when there was none.
    @discardableResult func cancelPending() -> Bool {
        let had = first != nil || firstLine != nil
        first = nil; firstLine = nil; pointer = nil; holding = false
        return had
    }

    func shows(_ c: DrawingData.Curve) -> Bool { !hidden.contains(c.layer) }

    /// The shown curves whose box reaches within `px` screen points of `p`.
    private func candidates(_ p: P2, px: Double) -> [Int] {
        data.grid.near(p, px / ppm).filter { shows(data.curves[$0]) }
    }

    /// The curve under a tap, if one is within reach; `lines` keeps to straight lines.
    func curve(at s: CGPoint, lines: Bool = false) -> Int? {
        let raw = point(s)
        return candidates(raw, px: 14)
            .compactMap { i -> (Int, Double)? in
                let c = data.curves[i]
                guard !lines || c.kind == .line, let q = c.nearest(raw) else { return nil }
                return (i, simd_distance(q, raw) * ppm)
            }
            .filter { $0.1 < 14 }.min { $0.1 < $1.1 }?.0
    }

    // MARK: Snapping

    /// What a point placed at `s` catches, like the sketcher: an end, centre, middle or crossing (the nearest),
    /// then the foot of a perpendicular from `from`, the nearest point of a curve, then level or upright with `from`.
    func snap(_ s: CGPoint, from: P2? = nil) -> DrawingSnap {
        let raw = point(s)
        func px(_ p: P2) -> Double { simd_distance(p, raw) * ppm }
        func nearest(_ ps: [P2], within r: Double) -> P2? { ps.filter { px($0) < r }.min { px($0) < px($1) } }
        let near = candidates(raw, px: 16).map { data.curves[$0] }

        // Exact places: the nearest one wins, and of two about as near, an end before a centre before a
        // middle before a crossing (a middle among hatching or other lines isn't lost to what crosses there).
        let reach: [DrawingSnap.Kind: (within: Double, handicap: Double)] = [.end: (14, 0), .center: (14, 1), .middle: (12, 2), .intersection: (10, 6)]
        let exact = places(near: raw, reach: 16).compactMap { p -> (P2, DrawingSnap.Kind, Double)? in
            guard let r = reach[p.kind], px(p.at) < r.within else { return nil }
            return (p.at, p.kind, px(p.at) + r.handicap)
        }
        if let best = exact.min(by: { $0.2 < $1.2 }) { return DrawingSnap(at: best.0, kind: best.1) }

        if let from {
            let feet: [P2] = near.compactMap { c in
                switch c.kind {
                case .line:
                    let d = c.b - c.a, t = simd_dot(from - c.a, d) / simd_length_squared(d)
                    return (0...1).contains(t) ? c.a + d * t : nil
                case .arc, .circle:
                    // Square to a circle is along the line through its centre.
                    let v = raw - c.a, l = simd_length(v)
                    guard l > 1e-12, simd_distance(from, c.a) > 1e-9 else { return nil }
                    let u = simd_normalize(from - c.a)
                    let q = c.a + u * c.radius * (simd_dot(v, u) < 0 ? -1 : 1)
                    return c.holds(atan2(q.y - c.a.y, q.x - c.a.x)) ? q : nil
                default: return nil
                }
            }
            if let p = nearest(feet.filter { simd_distance($0, from) * ppm > 4 }, within: 10) { return DrawingSnap(at: p, kind: .perpendicular, guides: [from]) }
        }

        if let p = nearest(near.compactMap { $0.nearest(raw) }, within: 9) { return DrawingSnap(at: p, kind: .onCurve) }

        if let from {
            let level = abs(raw.y - from.y) * ppm < 8, upright = abs(raw.x - from.x) * ppm < 8
            if level != upright { return DrawingSnap(at: level ? P2(raw.x, from.y) : P2(from.x, raw.y), kind: .aligned, guides: [from]) }
        }
        return DrawingSnap(at: raw, kind: .free)
    }

    /// Every exact place within `px` screen points of `raw`: ends (a polyline's corners), centres, middles and,
    /// unless `crossings` is off, where curves cross.
    func places(near raw: P2, reach px: Double, crossings: Bool = true) -> [(at: P2, kind: DrawingSnap.Kind)] {
        let near = candidates(raw, px: px).map { data.curves[$0] }
        var out: [(at: P2, kind: DrawingSnap.Kind)] = near.flatMap(\.ends).map { ($0, .end) }
        out += near.filter { $0.kind == .arc || $0.kind == .circle }.map { ($0.a, .center) }
        // Short curves keep their ends reachable: a middle only counts where it is clear of them.
        out += near.filter { $0.length * ppm > 30 }.compactMap(\.middle).map { ($0, .middle) }
        if crossings { out += self.crossings(of: near, near: raw, reach: px).map { ($0, .intersection) } }
        return out.filter { simd_distance($0.at, raw) * ppm < px }
    }

    /// Where the curves in `near` cross each other, close to `raw`.
    private func crossings(of near: [DrawingData.Curve], near raw: P2, reach px: Double) -> [P2] {
        // The pieces close to the point (a sampled path gives only its segments nearby), nearest first.
        let reach = px / ppm
        var pieces: [(Piece, Double)] = []
        for c in near {
            switch c.kind {
            case .line: pieces.append((.segment(c.a, c.b), simd_distance(DrawingData.Curve.nearest(raw, c.a, c.b), raw)))
            case .arc, .circle:
                if let q = c.nearest(raw) { pieces.append((.arc(c), simd_distance(q, raw))) }
            case .path:
                for (a, b) in zip(c.pts, c.pts.dropFirst()) {
                    let d = simd_distance(DrawingData.Curve.nearest(raw, a, b), raw)
                    if d < reach { pieces.append((.segment(a, b), d)) }
                }
            case .point: break
            }
        }
        let close = pieces.filter { $0.1 < reach }.sorted { $0.1 < $1.1 }.prefix(16).map(\.0)
        var found: [P2] = []
        for i in close.indices { for j in close.indices where j > i { found += close[i].crossings(close[j]) } }
        return found
    }

    /// The places a measurement can start from, shown as red crosses: the few nearest the pointer with Distance
    /// (ends, centres and middles; a crossing still catches, but only shows once it is caught), on the picked
    /// entity with Select (where a tap on one starts a distance from it).
    var marks: [DrawingSnap] {
        var found: [(at: P2, kind: DrawingSnap.Kind)] = []
        switch tool {
        case .distance:
            guard let p = pointer else { break }
            // Nearest first, none crowding another.
            var shown: [DrawingSnap] = []
            for f in places(near: p.at, reach: 70, crossings: false).sorted(by: { simd_distance($0.at, p.at) < simd_distance($1.at, p.at) }) {
                if shown.allSatisfy({ simd_distance($0.at, f.at) * ppm > 18 }) { shown.append(DrawingSnap(at: f.at, kind: f.kind)) }
                if shown.count == 6 { break }
            }
            return shown
        case .select:
            guard let p = picked, data.curves.indices.contains(p) else { break }
            for c in data.curves[data.pieces(of: p)].prefix(400) {
                found += c.ends.map { ($0, .end) }
                if c.kind == .arc || c.kind == .circle { found.append((c.a, .center)) }
                if let mid = c.middle { found.append((mid, .middle)) }
            }
        case .angle: break
        }
        // One cross a spot (a polyline's pieces share their corners).
        var seen = Set<SIMD2<Int>>()
        return found.compactMap { f in
            let s = screen(f.at)
            return seen.insert(SIMD2(Int((s.x / 3).rounded()), Int((s.y / 3).rounded()))).inserted ? DrawingSnap(at: f.at, kind: f.kind) : nil
        }
    }

    /// The red cross under a tap, if one is within reach.
    func mark(at s: CGPoint) -> DrawingSnap? {
        let raw = point(s)
        return marks.filter { simd_distance($0.at, raw) * ppm < 12 }.min { simd_distance($0.at, raw) < simd_distance($1.at, raw) }
    }

    /// Start a distance from `snap` (a picked entity's cross tapped with Select).
    func measure(from snap: DrawingSnap) {
        tool = .distance
        cancelPending()
        picked = nil
        first = snap
    }

    /// A straight piece or an arc, to cross with another.
    private enum Piece {
        case segment(P2, P2)
        case arc(DrawingData.Curve)

        func crossings(_ o: Piece) -> [P2] {
            switch (self, o) {
            case let (.segment(a, b), .segment(c, d)):
                let r = b - a, s = d - c, den = r.x * s.y - r.y * s.x
                // Pieces that join end to end (a sampled curve's steps, a polyline's sides) don't cross there.
                let same = 1e-9 * (simd_length(r) + simd_length(s))
                guard [(a, c), (a, d), (b, c), (b, d)].allSatisfy({ simd_distance($0.0, $0.1) > same }) else { return [] }
                guard abs(den) > 1e-12 * simd_length(r) * simd_length(s) else { return [] }
                let t = ((c.x - a.x) * s.y - (c.y - a.y) * s.x) / den, u = ((c.x - a.x) * r.y - (c.y - a.y) * r.x) / den
                return (-1e-9...1 + 1e-9).contains(t) && (-1e-9...1 + 1e-9).contains(u) ? [a + r * t] : []
            case let (.segment(a, b), .arc(c)), let (.arc(c), .segment(a, b)):
                let d = b - a, f = a - c.a
                let qa = simd_length_squared(d), qb = 2 * simd_dot(f, d), qc = simd_length_squared(f) - c.radius * c.radius
                let disc = qb * qb - 4 * qa * qc
                guard qa > 0, disc >= 0 else { return [] }
                return [(-qb - disc.squareRoot()) / (2 * qa), (-qb + disc.squareRoot()) / (2 * qa)]
                    .filter { (-1e-9...1 + 1e-9).contains($0) }.map { a + d * $0 }
                    .filter { c.holds(atan2($0.y - c.a.y, $0.x - c.a.x)) }
            case let (.arc(c), .arc(e)):
                let v = e.a - c.a, d = simd_length(v)
                guard d > 1e-12, d <= c.radius + e.radius, d >= abs(c.radius - e.radius) else { return [] }
                let along = (d * d + c.radius * c.radius - e.radius * e.radius) / (2 * d)
                let h = max(0, c.radius * c.radius - along * along).squareRoot()
                let m = c.a + v / d * along, n = P2(-v.y, v.x) / d * h
                return [m + n, m - n].filter { p in [c, e].allSatisfy { $0.holds(atan2(p.y - $0.a.y, p.x - $0.a.x)) } }
            }
        }
    }

    // MARK: Measuring

    /// A measuring tool's point placed at `snap`: a distance's first point, then its second.
    func place(_ snap: DrawingSnap) {
        guard tool == .distance else { return }
        if let a = first {
            if simd_distance(a.at, snap.at) * ppm > 2 { measures.append(.distance(a.at, snap.at)) }
            first = nil
        } else {
            first = snap
        }
    }

    /// The Angle tool's tap: a first line, then a second.
    func pickLine(at s: CGPoint) {
        guard let i = curve(at: s, lines: true) else { return }
        if let f = firstLine {
            let l = data.curves[f], m = data.curves[i]
            if f != i { measures.append(.angle((l.a, l.b), (m.a, m.b))) }
            firstLine = nil
        } else {
            firstLine = i
        }
    }

    // MARK: Numbers

    /// The file names no unit: its numbers are shown as they are, labelled with the chosen unit.
    var unitless: Bool { data.unit.isEmpty }

    func value(_ mm: Double) -> Double { unitless || unit == .mm ? mm : mm / 25.4 }

    /// A length in the shown unit: "42.5 mm".
    func length(_ mm: Double, unit shown: Bool = true) -> String {
        let n = value(mm).formatted(.number.precision(.fractionLength(0...(unit == .mm ? 3 : 4))))
        return shown ? "\(n) \(unit.rawValue)" : n
    }
    func area(_ mm2: Double) -> String {
        let f = unitless || unit == .mm ? 1 : 25.4 * 25.4
        return (mm2 / f).formatted(.number.precision(.fractionLength(0...(unit == .mm ? 2 : 4)))) + " \(unit.rawValue)²"
    }
    static func degrees(_ d: Double) -> String { d.formatted(.number.precision(.fractionLength(0...2))) + "°" }

    func title(_ m: DrawingMeasure) -> String {
        switch m.kind {
        case .distance: length(simd_distance(m.p[0], m.p[1]))
        case .angle: Self.degrees(m.degrees)
        }
    }
    func detail(_ m: DrawingMeasure) -> String {
        switch m.kind {
        case .distance:
            let d = m.p[1] - m.p[0]
            return "Δx \(length(abs(d.x), unit: false))   Δy \(length(abs(d.y), unit: false))"
        case .angle: return "or \(Self.degrees(180 - m.degrees))"
        }
    }

    /// What the picked entity is and measures: (name, layer, rows of label and value).
    var pickedFacts: (String, String, [(String, String)])? {
        guard let picked, data.curves.indices.contains(picked) else { return nil }
        let c = data.curves[picked], range = data.pieces(of: picked)
        let layer = data.layers.indices.contains(c.layer) ? data.layers[c.layer].name : ""
        var rows: [(String, String)] = []
        let total = data.curves[range].reduce(0) { $0 + $1.length }
        let name: String
        switch c.source {
        case .line:
            name = "Line"
            let d = c.b - c.a
            var a = atan2(d.y, d.x) * 180 / .pi; if a < 0 { a += 180 }; if a >= 180 { a -= 180 }
            rows = [("Length", length(c.length)), ("Δx", length(abs(d.x))), ("Δy", length(abs(d.y))), ("Angle", Self.degrees(a))]
        case .circle:
            name = "Circle"
            rows = [("Diameter", length(2 * c.radius)), ("Radius", length(c.radius)), ("Around", length(c.length)),
                    ("Centre", "\(length(c.a.x, unit: false)), \(length(c.a.y, unit: false))")]
        case .arc:
            name = "Arc"
            rows = [("Radius", length(c.radius)), ("Angle", Self.degrees(abs(c.sweep) * 180 / .pi)), ("Length", length(c.length)),
                    ("Centre", "\(length(c.a.x, unit: false)), \(length(c.a.y, unit: false))")]
        case .point:
            name = "Point"
            rows = [("At", "\(length(c.a.x, unit: false)), \(length(c.a.y, unit: false))")]
        default:
            name = switch c.source { case .polyline: "Polyline"; case .ellipse: "Ellipse"; case .spline: "Spline"; case .solid: "Solid"; case .leader: "Leader"; default: "Curve" }
            rows = [(c.closed ? "Around" : "Length", length(total))]
            // The piece under the tap, when the entity has several.
            if range.count > 1 {
                switch c.kind {
                case .line: rows.append(("This side", length(c.length)))
                case .arc: rows.append(("This arc", "R \(length(c.radius))"))
                default: break
                }
            }
        }
        if let area = data.area(of: range) { rows.append(("Area", self.area(area))) }
        return (name, layer, rows)
    }
}
