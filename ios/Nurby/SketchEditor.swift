import SwiftUI
import UIKit
import simd

/// The sketch editor's state: the 2D view onto the sketch plane (centre and zoom, which the
/// viewport's orthographic camera follows), the tool, what's being drawn, and what's picked.
@MainActor @Observable
final class SketchController {
    enum Tool: String, CaseIterable, Identifiable {
        case select, line, rectangle, circle, point, project
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
        var symbol: String {
            switch self {
            case .line: "line.diagonal"; case .rectangle: "rectangle"; case .circle: "circle"; case .point: "smallcircle.filled.circle"
            case .select: "hand.point.up.left"; case .project: "cube.transparent"
            }
        }
    }

    var tool: Tool = .select { didSet { chain = []; drag = nil; marker = nil; anchor = nil; pointer = nil } }
    /// New lines, rectangles and circles are construction geometry (dashed; reference only, never
    /// part of a profile).
    var construction = false
    /// Sketch point at the middle of the screen, and screen points per mm.
    var center = SIMD2<Double>(0, 0)
    var ppm = 4.0
    var size = CGSize.zero
    /// Points of a line chain being drawn (committed on Done or when it closes).
    var chain: [Snap] = []
    /// A rectangle or circle being dragged out: start and current point.
    var drag: (Snap, Snap)?
    /// A rectangle's first corner or a circle's centre, placed by a tap or a hold; the next tap
    /// or hold places the other corner or the radius.
    var anchor: Snap?
    /// A finger is held down placing a point (slide to find the spot, lift to place it).
    var holding = false

    /// Undo what is only drawn here and not yet in the sketch: a line chain's last point, or a
    /// placed first corner / centre. False when there is nothing (undo goes to the engine).
    func undoPending() -> Bool {
        if !chain.isEmpty { chain.removeLast(); hover = nil; marker = chain.last; return true }
        if anchor != nil { anchor = nil; drag = nil; marker = nil; return true }
        return false
    }
    /// Where the line being aimed would end.
    var hover: Snap?
    /// A mouse, trackpad or Pencil resting over the sketch with nothing pressed (Mac, iPad): its snap
    /// and guides show, and so does the line / rectangle / circle a click there would finish.
    var pointer: Snap?
    /// The last tapped snap, shown until the next touch (taps have no hover to show it on).
    var marker: Snap?
    /// Picked curves and points (SolidCraft ids: `l1`, `c2`, `p3`, `c1.center`, `origin`), a
    /// line's middle (`mid:l1`) or a sketch axis (`x`, `y`), in the order they were tapped.
    var picked: [String] = []

    /// Tapping a tool picks it; tapping the one already on goes back to Select.
    func choose(_ t: Tool) { tool = (tool == t && t != .select) ? .select : t }

    func togglePick(_ id: String) {
        if let i = picked.firstIndex(of: id) { picked.remove(at: i) } else { picked.append(id) }
    }

    /// Closed regions picked for an extrude, held as the sketch points that were tapped (region
    /// indices change as the sketch is edited; a point stays in the area it picked).
    var regionTaps: [SIMD2<Double>] = []
    /// The picked regions' current indices among `regions`.
    func chosenRegions(_ regions: [RegionPick.Region]) -> Set<Int> {
        Set(regionTaps.compactMap { RegionPick.region(at: $0, in: regions)?.index })
    }
    /// Pick or unpick the region under a sketch point; false when the point is in none.
    func toggleRegion(at p: SIMD2<Double>, in regions: [RegionPick.Region]) -> Bool {
        guard let r = RegionPick.region(at: p, in: regions) else { return false }
        let before = regionTaps.count
        regionTaps.removeAll { RegionPick.region(at: $0, in: regions)?.index == r.index }
        if regionTaps.count == before { regionTaps.append(p) }
        return true
    }

    /// The open sketch, for snapping (set from the design's sketch).
    var sketch: Sketch?

    /// Where a touch lands and what it holds on to. A point snapped to an existing point, a
    /// line's middle or a curve becomes that in SolidCraft (`ref`: a point id, `"mid:<line>"`,
    /// `"on:<curve>:x,y"`), so it stays there when the sketch changes; otherwise it is a plain
    /// position, lined up with other points (`guides`) or on the grid.
    struct Snap {
        enum Kind { case point, midpoint, center, onCurve, aligned, grid }
        /// What it is snapped to, to feel each new snap once (a haptic tick) as the finger moves.
        var signature: String {
            kind == .grid ? "" : "\(kind) \(ref ?? "") " + guides.map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: " ")
        }
        var at: SIMD2<Double>
        var ref: String? = nil
        var kind: Kind
        /// Points this one is lined up with, horizontally or vertically (dotted guides to them).
        var guides: [SIMD2<Double>] = []
        /// Constraints the new point gets once drawn, from what it snapped to without being held
        /// there by `ref`: level / upright with a point (`level`), on a line's extension (`onLine`).
        enum Tie: Equatable { case level(String, vertical: Bool), onLine(String) }
        var ties: [Tie] = []

        /// The point argument for a drawing command. `ids`: the command takes existing point ids
        /// (a rectangle's corners don't, but land exactly on the point, which ties them anyway).
        func arg(ids: Bool = true) -> Any {
            if let ref, ids || ref.hasPrefix("mid:") || ref.hasPrefix("on:") { return ref }
            return [at.x, at.y]
        }
        var label: String? {
            switch kind {
            case .point: "Point"; case .midpoint: "Midpoint"; case .center: "Centre"; case .onCurve: "On curve"
            case .aligned, .grid: nil
            }
        }
        var holds: Bool { ref != nil }
    }

    /// Lines long enough on screen to show (and snap to) their middle.
    func midpointLines(_ sk: Sketch) -> [Sketch.Curve] { sk.curves.filter { $0.kind == .line && $0.length * ppm > 24 } }
    /// The dimension whose value is being changed (tapped label).
    var editingDimension: DimensionMark?

    /// A dimension as drawn: its witness and dimension lines, and its label. `param` is the
    /// parameter that drives it (nil for read-only coordinate dimensions).
    struct DimensionMark: Identifiable {
        let id: String
        let text: String
        let expression: String
        let param: String?
        let path: Path
        let label: CGPoint
        var editable: Bool { param != nil }
    }

    /// Where each dimension of `sketch` goes on screen: lengths beside their line on the side
    /// away from the sketch's middle, diameters and radii on a leader at 45°, expression-placed
    /// points as coordinate dimensions from the axes.
    func dimensionMarks(_ sketch: Sketch) -> [DimensionMark] {
        var out: [DimensionMark] = []
        var lo = SIMD2<Double>(repeating: .infinity), hi = SIMD2<Double>(repeating: -.infinity)
        for c in sketch.curves { for p in [c.start, c.end, c.center] { lo = simd_min(lo, p); hi = simd_max(hi, p) } }
        let mid = lo.x.isFinite ? screen((lo + hi) / 2) : screen(.zero)
        func text(_ d: Sketch.Dimension, prefix: String = "") -> String {
            let angle = d.type == "angle"
            let shown = angle ? d.value * 180 / .pi : d.value   // angles are stored in radians
            let v = String(format: "%g", (shown * 1000).rounded() / 1000) + (angle ? "°" : "")
            let bare = d.expression.replacingOccurrences(of: angle ? "deg" : "mm", with: "").trimmingCharacters(in: .whitespaces)
            let plain = Double(bare) != nil
            return plain ? prefix + v : "\(prefix)\(d.expression) = \(v)"
        }
        for d in sketch.dimensions {
            guard let ci = d.curve, ci < sketch.curves.count else { continue }
            let cv = sketch.curves[ci]
            var path = Path()
            switch cv.kind {
            case .line:
                let a = screen(cv.start), b = screen(cv.end)
                let dx = b.x - a.x, dy = b.y - a.y, len = max(hypot(dx, dy), 0.001)
                let u = CGPoint(x: dx / len, y: dy / len)
                var n = CGPoint(x: -u.y, y: u.x)
                let m = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                if (m.x - mid.x) * n.x + (m.y - mid.y) * n.y < 0 { n = CGPoint(x: -n.x, y: -n.y) }
                let off: CGFloat = 28
                func at(_ p: CGPoint, _ k: CGFloat) -> CGPoint { CGPoint(x: p.x + n.x * k, y: p.y + n.y * k) }
                path.move(to: at(a, 5)); path.addLine(to: at(a, off + 5))
                path.move(to: at(b, 5)); path.addLine(to: at(b, off + 5))
                let da = at(a, off), db = at(b, off)
                path.move(to: da); path.addLine(to: db)
                for (p, s) in [(da, 1.0), (db, -1.0)] {   // arrowheads pointing outwards to the witness lines
                    let back = CGPoint(x: p.x + u.x * 8 * s, y: p.y + u.y * 8 * s)
                    path.move(to: CGPoint(x: back.x + n.x * 3.5, y: back.y + n.y * 3.5)); path.addLine(to: p)
                    path.addLine(to: CGPoint(x: back.x - n.x * 3.5, y: back.y - n.y * 3.5))
                }
                out.append(.init(id: d.id, text: text(d), expression: d.expression, param: d.param, path: path, label: at(m, off)))
            case .circle, .arc:
                let c = screen(cv.center), r = cv.radius * ppm
                let dir = CGPoint(x: cos(-.pi / 4), y: sin(-.pi / 4))
                let edge = CGPoint(x: c.x + dir.x * r, y: c.y + dir.y * r)
                let knee = CGPoint(x: c.x + dir.x * (r + 26), y: c.y + dir.y * (r + 26))
                let tail = CGPoint(x: knee.x + 16, y: knee.y)
                let diameter = d.type.contains("diameter") || (cv.kind == .circle && !d.type.contains("radius"))
                if diameter {
                    path.move(to: CGPoint(x: c.x - dir.x * r, y: c.y - dir.y * r)); path.addLine(to: edge)
                }
                path.move(to: edge); path.addLine(to: knee); path.addLine(to: tail)
                let back = CGPoint(x: edge.x + dir.x * 8, y: edge.y + dir.y * 8)
                let nn = CGPoint(x: -dir.y, y: dir.x)
                path.move(to: CGPoint(x: back.x + nn.x * 3.5, y: back.y + nn.y * 3.5)); path.addLine(to: edge)
                path.addLine(to: CGPoint(x: back.x - nn.x * 3.5, y: back.y - nn.y * 3.5))
                out.append(.init(id: d.id, text: text(d, prefix: diameter ? "⌀" : "R"), expression: d.expression, param: d.param,
                                 path: path, label: CGPoint(x: tail.x + 4, y: tail.y)))
            case .other: continue
            }
        }
        // Dimensions between two things: a dimension line between the two places it measures
        // (dashed past a line's end), the label beside its middle.
        for d in sketch.dimensions where d.curve == nil {
            guard let mark = betweenMark(d, sketch: sketch, label: text(d, prefix: d.type == "angle" ? "∠" : "")) else { continue }
            out.append(mark)
        }
        // Coordinate dimensions for points placed by expressions (read-only here).
        var seen: Set<String> = []   // a placement shared by several points (a hole pattern) is labelled once
        for (i, p) in sketch.placed.enumerated() {
            let s = screen(p.at), o = screen(.zero)
            if let x = p.x, seen.insert("x " + x).inserted {
                var path = Path()
                let y = s.y + 22
                path.move(to: CGPoint(x: o.x, y: y)); path.addLine(to: CGPoint(x: s.x, y: y))
                path.move(to: CGPoint(x: s.x, y: s.y + 4)); path.addLine(to: CGPoint(x: s.x, y: y + 4))
                out.append(.init(id: "px\(i)", text: "x = \(x)", expression: x, param: nil, path: path, label: CGPoint(x: (o.x + s.x) / 2, y: y)))
            }
            if let yv = p.y, seen.insert("y " + yv).inserted {
                var path = Path()
                let x = s.x + 22
                path.move(to: CGPoint(x: x, y: o.y)); path.addLine(to: CGPoint(x: x, y: s.y))
                path.move(to: CGPoint(x: s.x + 4, y: s.y)); path.addLine(to: CGPoint(x: x + 4, y: s.y))
                out.append(.init(id: "py\(i)", text: "y = \(yv)", expression: yv, param: nil, path: path, label: CGPoint(x: x, y: (o.y + s.y) / 2)))
            }
        }
        return out
    }

    /// Where a two-entity dimension is drawn, from the point / curve indices it ties.
    private func betweenMark(_ d: Sketch.Dimension, sketch: Sketch, label: String) -> DimensionMark? {
        func point(_ i: Int?) -> SIMD2<Double>? { i.flatMap { $0 < sketch.points.count ? sketch.points[$0] : nil } }
        func curve(_ i: Int?) -> Sketch.Curve? { i.flatMap { $0 < sketch.curves.count ? sketch.curves[$0] : nil } }
        /// The foot of `p` on the (infinite) line through `cv`.
        func foot(_ p: SIMD2<Double>, _ cv: Sketch.Curve) -> SIMD2<Double> {
            let d = cv.end - cv.start, l2 = simd_length_squared(d)
            return l2 == 0 ? cv.start : cv.start + d * (simd_dot(p - cv.start, d) / l2)
        }
        func edge(_ cv: Sketch.Curve, toward p: SIMD2<Double>) -> SIMD2<Double> {
            let v = p - cv.center, l = simd_length(v)
            return l < 1e-9 ? cv.center + SIMD2(cv.radius, 0) : cv.center + v / l * cv.radius
        }
        var a: SIMD2<Double>, b: SIMD2<Double>
        var extensions: [(SIMD2<Double>, SIMD2<Double>)] = []
        /// A dashed extension from a line's nearer end to the foot when the foot is off the segment.
        func extend(_ cv: Sketch.Curve, to f: SIMD2<Double>) {
            let d = cv.end - cv.start, l2 = simd_length_squared(d)
            guard l2 > 0 else { return }
            let t = simd_dot(f - cv.start, d) / l2
            if t < 0 { extensions.append((cv.start, f)) } else if t > 1 { extensions.append((cv.end, f)) }
        }
        switch d.type {
        case "distance", "distance_x", "distance_y":
            guard let p = point(d.p), let q = point(d.q) else { return nil }
            a = p; b = q
            if d.type == "distance_x" { b = SIMD2(q.x, p.y); extensions.append((q, b)) }
            if d.type == "distance_y" { b = SIMD2(p.x, q.y); extensions.append((q, b)) }
        case "point_line_distance":
            guard let p = point(d.p), let cv = curve(d.l) else { return nil }
            a = p; b = foot(p, cv); extend(cv, to: b)
        case "point_circle_distance":
            guard let p = point(d.p), let cv = curve(d.c) else { return nil }
            a = p; b = edge(cv, toward: p)
        case "line_circle_distance":
            guard let ln = curve(d.l), let cv = curve(d.c) else { return nil }
            let f = foot(cv.center, ln)
            a = f; b = edge(cv, toward: f); extend(ln, to: f)
        case "circle_circle_distance":
            guard let c1 = curve(d.a), let c2 = curve(d.b) else { return nil }
            a = edge(c1, toward: c2.center); b = edge(c2, toward: c1.center)
        case "angle":
            guard let l1 = curve(d.a), let l2 = curve(d.b) else { return nil }
            return angleMark(d, l1, l2, label: label)
        default:
            return nil
        }
        let sa = screen(a), sb = screen(b)
        var path = Path()
        for (from, to) in extensions {
            // Dashes drawn as short segments (one stroke style for every mark).
            let f = screen(from), t = screen(to), len = hypot(t.x - f.x, t.y - f.y)
            var s: CGFloat = 0
            while s < len {
                let e = min(s + 4, len)
                path.move(to: CGPoint(x: f.x + (t.x - f.x) * s / len, y: f.y + (t.y - f.y) * s / len))
                path.addLine(to: CGPoint(x: f.x + (t.x - f.x) * e / len, y: f.y + (t.y - f.y) * e / len))
                s += 7
            }
        }
        let dx = sb.x - sa.x, dy = sb.y - sa.y, len = hypot(dx, dy)
        path.move(to: sa); path.addLine(to: sb)
        let u = len > 0.001 ? CGPoint(x: dx / len, y: dy / len) : CGPoint(x: 1, y: 0)
        let n = CGPoint(x: -u.y, y: u.x)
        if len > 20 {
            for (p, s) in [(sa, 1.0), (sb, -1.0)] {
                let back = CGPoint(x: p.x + u.x * 8 * s, y: p.y + u.y * 8 * s)
                path.move(to: CGPoint(x: back.x + n.x * 3.5, y: back.y + n.y * 3.5)); path.addLine(to: p)
                path.addLine(to: CGPoint(x: back.x - n.x * 3.5, y: back.y - n.y * 3.5))
            }
        }
        let m = CGPoint(x: (sa.x + sb.x) / 2 + n.x * 14, y: (sa.y + sb.y) / 2 + n.y * 14)
        return .init(id: d.id, text: label, expression: d.expression, param: d.param, path: path, label: m)
    }

    /// An arc between two lines about where they cross (or about the first line's middle when parallel).
    private func angleMark(_ d: Sketch.Dimension, _ l1: Sketch.Curve, _ l2: Sketch.Curve, label: String) -> DimensionMark? {
        let d1 = l1.end - l1.start, d2 = l2.end - l2.start
        let cross = d1.x * d2.y - d1.y * d2.x
        guard abs(cross) > 1e-9 else { return nil }
        let t = ((l2.start.x - l1.start.x) * d2.y - (l2.start.y - l1.start.y) * d2.x) / cross
        let o = l1.start + d1 * t
        // Point each ray from the corner toward the far end of its line.
        func ray(_ l: Sketch.Curve) -> SIMD2<Double> {
            let far = simd_distance(l.start, o) > simd_distance(l.end, o) ? l.start : l.end
            let v = far - o, n = simd_length(v)
            return n > 1e-9 ? v / n : SIMD2(1, 0)
        }
        let r1 = ray(l1), r2 = ray(l2)
        let so = screen(o)
        let rad: CGFloat = 36
        let a1 = atan2(-r1.y, r1.x), a2 = atan2(-r2.y, r2.x)   // screen y is down
        var sweep = a2 - a1
        while sweep > .pi { sweep -= 2 * .pi }
        while sweep < -.pi { sweep += 2 * .pi }
        var path = Path()
        for i in 0...24 {
            let a = a1 + sweep * Double(i) / 24
            let q = CGPoint(x: so.x + rad * cos(a), y: so.y + rad * sin(a))
            i == 0 ? path.move(to: q) : path.addLine(to: q)
        }
        let mid = a1 + sweep / 2
        let m = CGPoint(x: so.x + (rad + 18) * cos(mid), y: so.y + (rad + 18) * sin(mid))
        return .init(id: d.id, text: label, expression: d.expression, param: d.param, path: path, label: m)
    }

    /// The editable dimension whose label is under a screen point.
    func dimension(at p: CGPoint, in sketch: Sketch) -> DimensionMark? {
        dimensionMarks(sketch).filter(\.editable).first { m in
            let w = CGFloat(m.text.count) * 7.5 + 24
            return abs(p.x - m.label.x) < w / 2 && abs(p.y - m.label.y) < 18
        }
    }

    func screen(_ p: SIMD2<Double>) -> CGPoint {
        CGPoint(x: size.width / 2 + (p.x - center.x) * ppm, y: size.height / 2 - (p.y - center.y) * ppm)
    }

    func sketchPoint(_ s: CGPoint) -> SIMD2<Double> {
        SIMD2(center.x + (s.x - size.width / 2) / ppm, center.y - (s.y - size.height / 2) / ppm)
    }

    /// Grid spacing in mm that keeps cells at least ~14 pt apart.
    var gridStep: Double {
        for s in [0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000] where s * ppm >= 14 { return s }
        return 1000
    }

    /// A touch in sketch coordinates, snapped: to an existing point (ends, centres, the origin)
    /// within 14 pt, a line's middle within 12 pt, a curve within 9 pt; otherwise lined up
    /// with a nearby point's x and/or y (within 8 pt), the rest on the grid.
    func snap(_ s: CGPoint) -> Snap {
        let raw = sketchPoint(s)
        func px(_ p: SIMD2<Double>) -> Double { simd_distance(p, raw) * ppm }
        // Closing a chain on its first point.
        if chain.count >= 3, let first = chain.first, px(first.at) < 14 { return first }
        var candidates = chain.map(\.at)
        /// The sketch point id (or `"mid:<line>"`) at each candidate; chain points have none yet.
        var candidateIDs: [String?] = chain.map { _ in nil }
        if let sk = sketch {
            let ids = sk.points.indices.filter { $0 < sk.pointIDs.count }
            if let i = ids.filter({ px(sk.points[$0]) < 14 }).min(by: { px(sk.points[$0]) < px(sk.points[$1]) }) {
                let id = sk.pointIDs[i]
                return Snap(at: sk.points[i], ref: id, kind: id.hasSuffix(".center") ? .center : .point)
            }
            let lines = midpointLines(sk)
            if let l = lines.min(by: { px(($0.start + $0.end) / 2) < px(($1.start + $1.end) / 2) }), px((l.start + l.end) / 2) < 12 {
                return Snap(at: (l.start + l.end) / 2, ref: "mid:" + l.id, kind: .midpoint)
            }
            if let (cv, foot) = sk.curves.compactMap({ cv in Self.nearest(raw, on: cv).map { (cv, $0) } })
                .min(by: { px($0.1) < px($1.1) }), px(foot) < 9 {
                let ref = String(format: "on:%@:%.6f,%.6f", cv.id, foot.x, foot.y)
                return Snap(at: foot, ref: ref, kind: .onCurve)
            }
            candidates += sk.points + lines.map { ($0.start + $0.end) / 2 }
            candidateIDs += sk.points.indices.map { $0 < sk.pointIDs.count ? sk.pointIDs[$0] : nil } + lines.map { "mid:" + $0.id }
        }
        // Lined up with other points (every point on that x or y gets a guide) and / or along
        // a line's extension past its ends; else on the grid.
        let g = gridStep
        var at = SIMD2((raw.x / g).rounded() * g, (raw.y / g).rounded() * g)
        var guides: [SIMD2<Double>] = []
        let ax = candidates.filter({ abs($0.x - raw.x) * ppm < 8 }).min(by: { abs($0.x - raw.x) < abs($1.x - raw.x) })?.x
        let ay = candidates.filter({ abs($0.y - raw.y) * ppm < 8 }).min(by: { abs($0.y - raw.y) < abs($1.y - raw.y) })?.y
        var ties: [Snap.Tie] = []
        /// Guides to every point on the snapped x / y, and a tie to the first that has an id
        /// (the same x is upright with it, the same y level).
        func lined(_ p: SIMD2<Double>) {
            var tiedX = false, tiedY = false
            for (q, id) in zip(candidates, candidateIDs) where simd_distance(q, p) > 1e-9 {
                if let ax, abs(q.x - ax) < 1e-9 {
                    if !guides.contains(q) { guides.append(q) }
                    if let id, !tiedX { ties.append(.level(id, vertical: true)); tiedX = true }
                }
                if let ay, abs(q.y - ay) < 1e-9 {
                    if !guides.contains(q) { guides.append(q) }
                    if let id, !tiedY { ties.append(.level(id, vertical: false)); tiedY = true }
                }
            }
        }
        if let ax, let ay {
            at = SIMD2(ax, ay); lined(at)
            return Snap(at: at, kind: .aligned, guides: guides, ties: ties)
        }
        // Lines' extensions near the finger: (line start, direction, the end it runs on from).
        let extensions: [(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>, String)] = (sketch?.curves ?? []).compactMap { cv in
            guard cv.kind == .line else { return nil }
            let d = cv.end - cv.start, l2 = simd_length_squared(d)
            guard l2 > 1e-12 else { return nil }
            let t = simd_dot(raw - cv.start, d) / l2
            guard t < 0 || t > 1 else { return nil }
            let foot = cv.start + d * t
            guard simd_distance(foot, raw) * ppm < 8 else { return nil }
            return (cv.start, d / sqrt(l2), t < 0 ? cv.start : cv.end, cv.id)
        }.sorted { simd_distance(raw, $0.0 + $0.1 * simd_dot(raw - $0.0, $0.1)) < simd_distance(raw, $1.0 + $1.1 * simd_dot(raw - $1.0, $1.1)) }
        /// Where the line through `o` along `u` crosses the line through `o2` along `u2`.
        func cross(_ o: SIMD2<Double>, _ u: SIMD2<Double>, _ o2: SIMD2<Double>, _ u2: SIMD2<Double>) -> SIMD2<Double>? {
            let den = u.x * u2.y - u.y * u2.x
            guard abs(den) > 1e-6 else { return nil }
            let t = ((o2.x - o.x) * u2.y - (o2.y - o.y) * u2.x) / den
            return o + u * t
        }
        if let e = extensions.first {
            var best = e.0 + e.1 * simd_dot(raw - e.0, e.1)
            var ends = [e.2]
            ties.append(.onLine(e.3))
            // Where it meets an alignment, or a second extension, if that is near the finger too.
            if let ax, let p = cross(e.0, e.1, SIMD2(ax, 0), SIMD2(0, 1)), simd_distance(p, raw) * ppm < 12 {
                best = p; lined(p)
            } else if let ay, let p = cross(e.0, e.1, SIMD2(0, ay), SIMD2(1, 0)), simd_distance(p, raw) * ppm < 12 {
                best = p; lined(p)
            } else if extensions.count > 1, let f = extensions.dropFirst().first(where: {
                cross(e.0, e.1, $0.0, $0.1).map { simd_distance($0, raw) * ppm < 12 } ?? false
            }), let p = cross(e.0, e.1, f.0, f.1) {
                best = p; ends.append(f.2); ties.append(.onLine(f.3))
            }
            return Snap(at: best, kind: .aligned, guides: ends + guides, ties: ties)
        }
        if let ax { at.x = ax; lined(at) }
        if let ay { at.y = ay; lined(at) }
        return Snap(at: at, kind: guides.isEmpty ? .grid : .aligned, guides: guides, ties: ties)
    }

    /// The point of a line, circle or arc nearest `p` (nil past an arc's ends).
    static func nearest(_ p: SIMD2<Double>, on cv: Sketch.Curve) -> SIMD2<Double>? {
        switch cv.kind {
        case .line:
            let d = cv.end - cv.start, l2 = simd_length_squared(d)
            guard l2 > 0 else { return nil }
            return cv.start + d * max(0, min(1, simd_dot(p - cv.start, d) / l2))
        case .circle, .arc:
            let v = p - cv.center, l = simd_length(v)
            guard l > 1e-9, cv.radius > 0 else { return nil }
            if cv.kind == .arc {
                let a0 = atan2(cv.start.y - cv.center.y, cv.start.x - cv.center.x)
                var sweep = atan2(cv.end.y - cv.center.y, cv.end.x - cv.center.x) - a0; if sweep <= 0 { sweep += 2 * .pi }
                var a = atan2(v.y, v.x) - a0; while a < 0 { a += 2 * .pi }
                if a > sweep { return nil }
            }
            return cv.center + v / l * cv.radius
        case .other: return nil
        }
    }

    /// Fit the sketch's curves (or a 100 mm area by its origin) into `visible`, the part of
    /// the screen the panels leave uncovered.
    func fit(_ sketch: Sketch?, in visible: CGRect? = nil) {
        let area = visible ?? CGRect(origin: .zero, size: size)
        guard area.width > 0, area.height > 0 else { return }
        var lo = SIMD2<Double>(repeating: .infinity), hi = SIMD2<Double>(repeating: -.infinity)
        for c in sketch?.curves ?? [] {
            for p in c.kind == .circle ? [c.center - c.radius, c.center + c.radius] : [c.start, c.end] { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        }
        if !lo.x.isFinite { lo = SIMD2(-10, -10); hi = SIMD2(90, 60) }
        let span = simd_max(hi - lo, SIMD2(20, 20)) * 1.4
        ppm = min(area.width / span.x, area.height / span.y)
        if !ppm.isFinite || ppm <= 0 { ppm = 4 }
        // Put the middle of the curves at the middle of the visible area.
        let mid = (lo + hi) / 2
        center = mid - SIMD2((area.midX - size.width / 2) / ppm, -(area.midY - size.height / 2) / ppm)
    }
}

/// Draws the sketch plane's grid, the sketch's curves, and what's being drawn.
struct SketchCanvas: View {
    let sketch: Sketch
    let controller: SketchController
    /// Other sketches' curves flattened onto this plane: shown (dashed purple) with Project, to tap.
    var references: [Sketch.Reference] = []
    /// The sketch's closed regions; the picked ones are filled.
    var regions: [RegionPick.Region] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, size in
            let c = controller
            let ink = Color.cyan
            let ground = Theme.ground(scheme)
            // Grid
            let step = c.gridStep
            let lo = c.sketchPoint(.zero), hi = c.sketchPoint(CGPoint(x: size.width, y: size.height))
            var grid = Path()
            var x = (lo.x / step).rounded(.down) * step
            while x <= hi.x { grid.move(to: c.screen(SIMD2(x, lo.y))); grid.addLine(to: c.screen(SIMD2(x, hi.y))); x += step }
            var y = (hi.y / step).rounded(.down) * step
            while y <= lo.y { grid.move(to: c.screen(SIMD2(lo.x, y))); grid.addLine(to: c.screen(SIMD2(hi.x, y))); y += step }
            ctx.stroke(grid, with: .color(.primary.opacity(0.06)), lineWidth: 0.5)
            var axes = Path()
            axes.move(to: c.screen(SIMD2(lo.x, 0))); axes.addLine(to: c.screen(SIMD2(hi.x, 0)))
            let px = c.picked.contains("x"), py = c.picked.contains("y")
            ctx.stroke(axes, with: .color(px ? Theme.selected : .red.opacity(0.45)), lineWidth: px ? 3 : 1)
            axes = Path()
            axes.move(to: c.screen(SIMD2(0, lo.y))); axes.addLine(to: c.screen(SIMD2(0, hi.y)))
            ctx.stroke(axes, with: .color(py ? Theme.selected : .green.opacity(0.45)), lineWidth: py ? 3 : 1)

            // Regions picked for an extrude (holes left open).
            let chosen = c.chosenRegions(regions)
            for r in regions where chosen.contains(r.index) {
                var p = Path()
                for loop in [r.outer] + r.holes {
                    guard let first = loop.first else { continue }
                    p.move(to: c.screen(first))
                    for q in loop.dropFirst() { p.addLine(to: c.screen(q)) }
                    p.closeSubpath()
                }
                ctx.fill(p, with: .color(Theme.accent.opacity(0.28)), style: FillStyle(eoFill: true))
            }

            // With Project, other sketches' curves as they'd come in: tap one to bring it in.
            if c.tool == .project {
                for r in references where r.points.count > 1 {
                    var p = Path()
                    p.move(to: c.screen(r.points[0]))
                    for q in r.points.dropFirst() { p.addLine(to: c.screen(q)) }
                    ctx.stroke(p, with: .color(Self.projected.opacity(0.45)), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                }
            }

            // Curves
            for cv in sketch.curves {
                var p = Path()
                switch cv.kind {
                case .circle:
                    let r = cv.radius * c.ppm, o = c.screen(cv.center)
                    p.addEllipse(in: CGRect(x: o.x - r, y: o.y - r, width: 2 * r, height: 2 * r))
                case .arc:
                    // Through start and end about the centre, counter-clockwise in sketch space.
                    let a0 = atan2(cv.start.y - cv.center.y, cv.start.x - cv.center.x)
                    let a1 = atan2(cv.end.y - cv.center.y, cv.end.x - cv.center.x)
                    var sweep = a1 - a0; if sweep <= 0 { sweep += 2 * .pi }
                    for i in 0...32 {
                        let a = a0 + sweep * Double(i) / 32
                        let q = c.screen(cv.center + cv.radius * SIMD2(cos(a), sin(a)))
                        i == 0 ? p.move(to: q) : p.addLine(to: q)
                    }
                default:
                    p.move(to: c.screen(cv.start)); p.addLine(to: c.screen(cv.end))
                }
                let picked = c.picked.contains(cv.id)
                // Projected model geometry is purple: it follows the model and can't be dragged.
                ctx.stroke(p, with: .color(picked ? Theme.selected : cv.projected ? Self.projected : ink),
                           style: StrokeStyle(lineWidth: picked ? 3.5 : cv.construction ? 1.5 : 2, dash: cv.construction ? [6, 4] : []))
            }
            // Line middles: pickable with Select, snapped to by the drawing tools.
            if c.tool != .project {
                for cv in c.midpointLines(sketch) {
                    let m = c.screen((cv.start + cv.end) / 2), r: CGFloat = c.picked.contains("mid:" + cv.id) ? 6 : 3.5
                    var d = Path()
                    d.move(to: CGPoint(x: m.x, y: m.y - r)); d.addLine(to: CGPoint(x: m.x + r, y: m.y))
                    d.addLine(to: CGPoint(x: m.x, y: m.y + r)); d.addLine(to: CGPoint(x: m.x - r, y: m.y)); d.closeSubpath()
                    if c.picked.contains("mid:" + cv.id) { ctx.fill(d, with: .color(Theme.selected)) }
                    else { ctx.stroke(d, with: .color((cv.projected ? Self.projected : ink).opacity(0.8)), lineWidth: 1.2) }
                }
            }
            for (i, pt) in sketch.points.enumerated() {
                let s = c.screen(pt)
                if i < sketch.pointIDs.count, c.picked.contains(sketch.pointIDs[i]) {
                    ctx.fill(Path(ellipseIn: CGRect(x: s.x - 6, y: s.y - 6, width: 12, height: 12)), with: .color(Theme.selected))
                } else {
                    ctx.fill(Path(ellipseIn: CGRect(x: s.x - 2.5, y: s.y - 2.5, width: 5, height: 5)), with: .color(ink))
                }
            }

            // Horizontal / vertical constraints: a small glyph beside the line.
            for (i, vertical) in sketch.alignments where i < sketch.curves.count {
                let cv = sketch.curves[i]
                guard cv.kind == .line, cv.length * c.ppm > 60 else { continue }
                let m = c.screen((cv.start + cv.end) / 2)
                let at = vertical ? CGPoint(x: m.x - 12, y: m.y) : CGPoint(x: m.x, y: m.y - 11)
                ctx.draw(Text(vertical ? "V" : "H").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary), at: at)
            }

            // Other constraints: glyphs along each curve, after any H/V one.
            var placed: [Int: Int] = [:]
            for (i, _) in sketch.alignments { placed[i, default: 0] += 1 }
            for (i, text) in sketch.glyphs where i < sketch.curves.count {
                let cv = sketch.curves[i]
                let k = placed[i, default: 0]; placed[i] = k + 1
                let base: CGPoint
                switch cv.kind {
                case .line:
                    guard cv.length * c.ppm > 40 else { continue }
                    let m = c.screen((cv.start + cv.end) / 2); base = CGPoint(x: m.x + 12, y: m.y + 11)
                case .circle, .arc:
                    let o = c.screen(cv.center); base = CGPoint(x: o.x, y: o.y - cv.radius * c.ppm - 10)
                case .other: continue
                }
                ctx.draw(Text(text).font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary),
                         at: CGPoint(x: base.x + CGFloat(k) * 11, y: base.y))
            }

            // Dimensions
            let dim = Theme.accent
            for m in c.dimensionMarks(sketch) {
                let color = m.editable ? dim : Color.secondary
                ctx.stroke(m.path, with: .color(color.opacity(0.85)), lineWidth: 1)
                let t = ctx.resolve(Text(m.text).font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(color))
                let sz = t.measure(in: CGSize(width: 400, height: 40))
                let box = CGRect(x: m.label.x - sz.width / 2 - 6, y: m.label.y - sz.height / 2 - 3, width: sz.width + 12, height: sz.height + 6)
                ctx.fill(Path(roundedRect: box, cornerRadius: box.height / 2), with: .color(ground))
                ctx.stroke(Path(roundedRect: box, cornerRadius: box.height / 2), with: .color(color.opacity(m.editable ? 0.5 : 0.25)), lineWidth: 1)
                ctx.draw(t, at: m.label)
            }

            // In progress
            let pending = Color.accentColor
            if !c.chain.isEmpty {
                var p = Path()
                p.move(to: c.screen(c.chain[0].at))
                for q in c.chain.dropFirst() { p.addLine(to: c.screen(q.at)) }
                if let h = c.hover ?? c.pointer { p.addLine(to: c.screen(h.at)) }
                ctx.stroke(p, with: .color(pending), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                for q in c.chain { let s = c.screen(q.at); ctx.fill(Path(ellipseIn: CGRect(x: s.x - 4, y: s.y - 4, width: 8, height: 8)), with: .color(pending)) }
                if let h = c.hover ?? c.pointer, let last = c.chain.last {
                    let d = h.at - last.at
                    let axis = abs(d.y) < 1e-9 && abs(d.x) > 1e-9 ? "  H" : abs(d.x) < 1e-9 && abs(d.y) > 1e-9 ? "  V" : ""
                    label(&ctx, String(format: "%.1f mm", simd_length(d)) + axis, at: c.screen(h.at))
                }
            }
            if let (a, b) = c.drag ?? c.anchor.flatMap({ a in c.pointer.map { (a, $0) } }) {
                var p = Path()
                if c.tool == .circle {
                    let r = simd_distance(a.at, b.at) * c.ppm, o = c.screen(a.at)
                    p.addEllipse(in: CGRect(x: o.x - r, y: o.y - r, width: 2 * r, height: 2 * r))
                    label(&ctx, String(format: "⌀ %.1f mm", 2 * simd_distance(a.at, b.at)), at: c.screen(b.at))
                } else {
                    let sa = c.screen(a.at), sb = c.screen(b.at)
                    p.addRect(CGRect(x: min(sa.x, sb.x), y: min(sa.y, sb.y), width: abs(sb.x - sa.x), height: abs(sb.y - sa.y)))
                    label(&ctx, String(format: "%.1f × %.1f mm", abs(b.at.x - a.at.x), abs(b.at.y - a.at.y)), at: sb)
                }
                ctx.stroke(p, with: .color(pending), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            }

            // What the finger is snapped to: a marker for the kind, its name, and dotted guides
            // to the points it lines up with.
            var shown: [CGPoint: SketchController.Snap] = [:]
            for snap in [c.marker, c.anchor, c.pointer, c.hover, c.drag?.0, c.drag?.1].compactMap({ $0 }) { shown[c.screen(snap.at)] = snap }
            // A placed first corner / centre waiting for its second point.
            if let a = c.anchor {
                let s = c.screen(a.at)
                ctx.fill(Path(ellipseIn: CGRect(x: s.x - 4, y: s.y - 4, width: 8, height: 8)), with: .color(pending))
            }
            // A held finger hides the spot: long crosshair lines through it reach out past the finger.
            if c.holding, let h = c.hover ?? c.drag?.1 {
                let s = c.screen(h.at)
                var x = Path()
                for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
                    x.move(to: CGPoint(x: s.x + 10 * dx, y: s.y + 10 * dy)); x.addLine(to: CGPoint(x: s.x + 70 * dx, y: s.y + 70 * dy))
                }
                ctx.stroke(x, with: .color(pending.opacity(0.9)), lineWidth: 1.5)
                ctx.fill(Path(ellipseIn: CGRect(x: s.x - 3, y: s.y - 3, width: 6, height: 6)), with: .color(pending))
            }
            for (s, snap) in shown {
                for g in snap.guides {
                    var guide = Path()
                    guide.move(to: c.screen(g)); guide.addLine(to: s)
                    ctx.stroke(guide, with: .color(Self.snapColor), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
                var m = Path()
                switch snap.kind {
                case .point: m.addEllipse(in: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
                case .center:
                    m.addEllipse(in: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14))
                    m.move(to: CGPoint(x: s.x - 4, y: s.y)); m.addLine(to: CGPoint(x: s.x + 4, y: s.y))
                    m.move(to: CGPoint(x: s.x, y: s.y - 4)); m.addLine(to: CGPoint(x: s.x, y: s.y + 4))
                case .midpoint:
                    m.move(to: CGPoint(x: s.x, y: s.y - 8)); m.addLine(to: CGPoint(x: s.x + 8, y: s.y))
                    m.addLine(to: CGPoint(x: s.x, y: s.y + 8)); m.addLine(to: CGPoint(x: s.x - 8, y: s.y)); m.closeSubpath()
                case .onCurve:
                    m.move(to: CGPoint(x: s.x - 5, y: s.y - 5)); m.addLine(to: CGPoint(x: s.x + 5, y: s.y + 5))
                    m.move(to: CGPoint(x: s.x - 5, y: s.y + 5)); m.addLine(to: CGPoint(x: s.x + 5, y: s.y - 5))
                case .aligned, .grid: break
                }
                ctx.stroke(m, with: .color(Self.snapColor), lineWidth: 2)
                if let text = snap.label {
                    ctx.draw(Text(text).font(.caption2.weight(.semibold)).foregroundStyle(Self.snapColor),
                             at: CGPoint(x: s.x + 12, y: s.y - 14), anchor: .leading)
                }
            }
        }
        .allowsHitTesting(false)
    }

    static let projected = Color.purple
    /// Snap markers and alignment guides.
    static let snapColor = Color.orange

    private func label(_ ctx: inout GraphicsContext, _ text: String, at p: CGPoint) {
        ctx.draw(Text(text).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.primary), at: CGPoint(x: p.x + 14, y: p.y - 16), anchor: .leading)
    }
}

/// Touch handling for the sketch editor: one finger draws with the current tool, two fingers
/// pan, pinch zooms. Holding a finger still places one point at a time: it slides to find the
/// spot (snaps tick with a haptic and show their guides) and lifting places it.
struct SketchTouchLayer: UIViewRepresentable {
    let controller: SketchController
    let sketch: Sketch
    var references: [Sketch.Reference] = []
    /// The sketch's closed regions: Select taps one (away from any curve or point) to pick it for an extrude.
    var regions: [RegionPick.Region] = []
    var commitChain: (_ points: [SketchController.Snap], _ closed: Bool) -> Void
    var commitRect: (SketchController.Snap, SketchController.Snap) -> Void
    var commitCircle: (_ center: SketchController.Snap, _ radius: Double) -> Void
    /// Point tool: a lone sketch point (held on a line's middle or a curve when snapped there).
    var commitPoint: (SketchController.Snap) -> Void = { _ in }
    /// Project tool: the model edge or face under a point of this view goes into the sketch.
    var project: (CGPoint, UIView) -> Void = { _, _ in }
    /// Project tool on another sketch's curve: bring that curve in.
    var projectReference: (Sketch.Reference) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let c = context.coordinator
        let draw = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.draw(_:)))
        draw.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.minimumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        let hold = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.3
        pan.delegate = c; pinch.delegate = c; draw.delegate = c; hold.delegate = c
        c.drawGesture = draw; c.holdGesture = hold
        let hover = UIHoverGestureRecognizer(target: c, action: #selector(Coordinator.hover(_:)))
        [draw, tap, pan, pinch, hold, hover].forEach(v.addGestureRecognizer)
        return v
    }

    func updateUIView(_ v: UIView, context: Context) { context.coordinator.parent = self }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: SketchTouchLayer
        private var lastPan = CGPoint.zero
        weak var drawGesture: UIPanGestureRecognizer?
        weak var holdGesture: UILongPressGestureRecognizer?
        private let ticks = UISelectionFeedbackGenerator()
        private let thud = UIImpactFeedbackGenerator(style: .light)
        /// What the finger was last snapped to (a tick each time it catches something new).
        private var felt = ""

        /// The snap under the finger, with a haptic tick when it catches a new point, middle,
        /// curve, alignment or line extension.
        private func snapFelt(_ at: CGPoint) -> SketchController.Snap {
            let p = c.snap(at)
            let sig = p.signature
            if sig != felt, !sig.isEmpty { ticks.selectionChanged() }
            felt = sig
            return p
        }
        /// The current one-finger stroke started a new line chain (undone if it turns into a pan).
        private var strokeStartedChain = false
        /// Where the latest finger went down (a pan only begins after it has moved a little).
        private var down: CGPoint?

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if g.numberOfTouches == 0 { down = touch.location(in: g.view) }
            return true
        }
        init(_ p: SketchTouchLayer) { parent = p }
        var c: SketchController { parent.controller }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
            // A second finger pans / zooms even while one is drawing or held (which it then cancels).
            let moves = { (r: UIGestureRecognizer) in r is UIPinchGestureRecognizer || r is UIPanGestureRecognizer || r is UILongPressGestureRecognizer }
            return moves(g) && moves(o) && (g.numberOfTouches > 1 || o.numberOfTouches > 1)
        }

        @objc func tap(_ g: UITapGestureRecognizer) {
            let at = g.location(in: g.view)
            if c.chain.isEmpty, let m = c.dimension(at: at, in: parent.sketch) {
                c.editingDimension = m
                return
            }
            c.marker = nil
            switch c.tool {
            case .line:
                let p = c.snap(at)
                if c.chain.count >= 3, simd_distance(p.at, c.chain[0].at) * c.ppm < 14 {
                    parent.commitChain(c.chain, true); c.chain = []; c.hover = nil
                } else if c.chain.last?.at != p.at {
                    c.chain.append(p); c.hover = nil; c.marker = p
                }
            case .point:
                let p = c.snap(at)
                // An existing point is already there.
                if p.kind != .point && p.kind != .center { parent.commitPoint(p) }
                c.marker = p
            case .rectangle, .circle:
                place(c.snap(at))
            case .select:
                // Points (ends, centres, the origin) win over line middles, which win over the
                // curves through them; the sketch's axes come last.
                let raw = c.sketchPoint(at), sk = parent.sketch
                let point = sk.points.indices.filter { $0 < sk.pointIDs.count }
                    .map { (sk.pointIDs[$0], simd_distance(raw, sk.points[$0]) * c.ppm) }
                    .filter { $0.1 < 14 }.min { $0.1 < $1.1 }
                let mid = sk.curves.filter { $0.kind == .line && $0.length * c.ppm > 30 }
                    .map { ("mid:" + $0.id, simd_distance(raw, ($0.start + $0.end) / 2) * c.ppm) }
                    .filter { $0.1 < 12 }.min { $0.1 < $1.1 }
                let curve = sk.curves.map { ($0.id, distance(raw, $0) * c.ppm) }.filter { $0.1 < 16 }.min { $0.1 < $1.1 }
                let axis = [("x", abs(raw.y) * c.ppm), ("y", abs(raw.x) * c.ppm)].filter { $0.1 < 12 }.min { $0.1 < $1.1 }
                if let id = point?.0 ?? mid?.0 ?? curve?.0 ?? axis?.0 {
                    c.togglePick(id)
                } else if c.toggleRegion(at: raw, in: parent.regions) {
                    ticks.selectionChanged()
                } else {
                    // Outside everything: clear the picks.
                    c.picked = []; c.regionTaps = []
                }
            case .project:
                // Another sketch's curve within reach wins over the model behind it.
                let raw = c.sketchPoint(at)
                let near = parent.references.map { r in
                    (r, zip(r.points, r.points.dropFirst()).map { segment(raw, $0, $1) }.min() ?? .infinity)
                }.filter { $0.1 * c.ppm < 14 }.min { $0.1 < $1.1 }
                if let r = near?.0 { parent.projectReference(r) } else if let v = g.view { parent.project(at, v) }
            default: break
            }
        }

        /// A pointer moving over the sketch with nothing pressed: show what the drawing tools would
        /// snap to there (marker, label, guides) and the shape a click would finish.
        @objc func hover(_ g: UIHoverGestureRecognizer) {
            switch g.state {
            case .began, .changed:
                switch c.tool {
                case .line, .rectangle, .circle, .point: c.pointer = c.snap(g.location(in: g.view))
                default: c.pointer = nil
                }
            default: c.pointer = nil
            }
        }

        @objc func draw(_ g: UIPanGestureRecognizer) {
            // A pan is recognised after the finger has moved a little; start where it went down.
            let at = g.state == .began ? (down ?? g.location(in: g.view)) : g.location(in: g.view)
            if g.state == .began { felt = ""; ticks.prepare() }
            let p = snapFelt(at)
            c.marker = nil
            switch c.tool {
            case .rectangle, .circle:
                switch g.state {
                case .began: c.drag = (c.anchor ?? p, p)
                case .changed: if let d = c.drag { c.drag = (d.0, p) }
                case .ended:
                    if let (a, b) = c.drag { commitShape(a, b) }
                    c.drag = nil; c.anchor = nil
                default: c.drag = c.anchor.map { ($0, $0) }
                }
            case .line:
                // Drag to aim the next segment; lift to place its end.
                switch g.state {
                case .began, .changed:
                    if c.chain.isEmpty, g.state == .began { c.chain = [p]; strokeStartedChain = true } else { c.hover = p }
                case .ended:
                    if let h = c.hover, c.chain.last?.at != h.at {
                        if c.chain.count >= 3, simd_distance(h.at, c.chain[0].at) * c.ppm < 14 {
                            parent.commitChain(c.chain, true); c.chain = []
                        } else { c.chain.append(h) }
                    }
                    c.hover = nil
                    strokeStartedChain = false
                default:
                    c.hover = nil
                    if strokeStartedChain { c.chain = [] }
                    strokeStartedChain = false
                }
            case .point:
                // Drag to find the spot (the marker follows), lift to place the point.
                switch g.state {
                case .began, .changed: c.hover = p
                case .ended:
                    if p.kind != .point && p.kind != .center { parent.commitPoint(p) }
                    c.hover = nil
                default: c.hover = nil
                }
            case .select, .project: break
            }
        }

        /// A held finger: slide to find the spot, lift to place it as the next point of what the
        /// tool draws (a line's next end, a rectangle's corner, a circle's centre or rim, a point).
        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard [.line, .rectangle, .circle, .point].contains(c.tool) else { return }
            if g.state == .began { felt = ""; thud.impactOccurred(); ticks.prepare() }
            let p = snapFelt(g.location(in: g.view))
            switch g.state {
            case .began, .changed:
                c.holding = true; c.marker = nil
                if let a = c.anchor { c.drag = (a, p) } else { c.hover = p }
            case .ended:
                c.holding = false; c.hover = nil
                switch c.tool {
                case .line:
                    if c.chain.count >= 3, simd_distance(p.at, c.chain[0].at) * c.ppm < 14 {
                        parent.commitChain(c.chain, true); c.chain = []
                    } else if c.chain.last?.at != p.at { c.chain.append(p); c.marker = p }
                case .point:
                    if p.kind != .point && p.kind != .center { parent.commitPoint(p) }
                    c.marker = p
                default:
                    place(p)
                }
                thud.impactOccurred(intensity: 0.6)
            default:
                c.holding = false; c.hover = nil
                c.drag = c.anchor.map { ($0, $0) }
            }
        }

        /// A rectangle's or circle's next point from a tap or hold: the first corner / centre,
        /// then the second, which draws it.
        private func place(_ p: SketchController.Snap) {
            if let a = c.anchor {
                commitShape(a, p)
                c.anchor = nil; c.drag = nil
            } else {
                c.anchor = p; c.drag = (p, p)
            }
        }

        private func commitShape(_ a: SketchController.Snap, _ b: SketchController.Snap) {
            if c.tool == .rectangle, abs(b.at.x - a.at.x) > 1e-6, abs(b.at.y - a.at.y) > 1e-6 { parent.commitRect(a, b) }
            if c.tool == .circle, simd_distance(a.at, b.at) > 1e-6 { parent.commitCircle(a, simd_distance(a.at, b.at)) }
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            if g.state == .began {
                lastPan = .zero
                // A second finger landed: this is a pan, not a stroke with the tool.
                for d in [drawGesture, holdGesture] as [UIGestureRecognizer?] {
                    if let d, d.state == .began || d.state == .changed { d.isEnabled = false; d.isEnabled = true }
                }
            }
            let d = CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y)
            lastPan = t
            c.center -= SIMD2(d.x / c.ppm, -d.y / c.ppm)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            guard g.state == .changed || g.state == .began else { return }
            let at = g.location(in: g.view)
            let before = c.sketchPoint(at)
            c.ppm = min(max(c.ppm * g.scale, 0.02), 400)
            g.scale = 1
            let after = c.sketchPoint(at)
            c.center += before - after
        }

        private func segment(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
            let d = b - a, l2 = simd_length_squared(d)
            let t = l2 == 0 ? 0 : max(0, min(1, simd_dot(p - a, d) / l2))
            return simd_distance(p, a + d * t)
        }

        private func distance(_ p: SIMD2<Double>, _ cv: Sketch.Curve) -> Double {
            switch cv.kind {
            case .circle, .arc: return abs(simd_distance(p, cv.center) - cv.radius)
            default:
                let d = cv.end - cv.start, l2 = simd_length_squared(d)
                let t = l2 == 0 ? 0 : max(0, min(1, simd_dot(p - cv.start, d) / l2))
                return simd_distance(p, cv.start + d * t)
            }
        }
    }
}

/// The sketch editor's toolbar (in place of the operations bar while a sketch is open).
struct SketchBar: View {
    let design: DesignModel
    let sketch: Sketch
    @Bindable var controller: SketchController
    /// ✕: leave the sketch (asks to save or discard it when it has changed).
    var cancel: () -> Void = {}
    /// Save the sketch and open an extrude of the picked regions.
    var extrude: () -> Void = {}
    /// What the Dimension alert sets: the picked entities and the alert's title.
    @State private var dimensioning: (entities: [String], title: String)?
    @State private var dimText = ""
    @State private var editText = ""
    @State private var scrub = ToolScrub()
    /// The hint's height, to sit it just above the bar.
    @State private var hintHeight: CGFloat = 0

    var body: some View {
        HStack(spacing: 4) {
            // Cancel and Finish at opposite ends, the tools between them.
            Button(action: cancel) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36).background(Color.primary.opacity(0.06), in: .circle)
            }
            .buttonStyle(OpButtonStyle(name: "Cancel sketch", highlight: false))
            .accessibilityLabel("Cancel sketch")
            // Named while scrubbing, but lifting on it doesn't throw the sketch away.
            .scrubItem("cancel", name: "Cancel sketch", symbol: "xmark", in: scrub, usable: false)
            Divider().frame(height: 28)
            // The tools scroll sideways when the bar is narrower than they are.
            ViewThatFits(in: .horizontal) {
                tools
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) { tools }
                        .scrollDisabled(scrub.holding)
                        .onScrollGeometryChange(for: Bool.self) { $0.contentSize.width > $0.containerSize.width + 1 } action: { _, s in scrub.scrolls = s }
                        .onDisappear { scrub.scrolls = false }
                        .scrollIndicators(.hidden)
                        .scrollEdgeEffectStyle(.soft, for: .horizontal)
                        .onAppear { scrub.reveal = { id, anchor in withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: anchor) } } }
                }
            }
            // Ends the line being drawn (pinned, so it is never scrolled out of sight).
            if controller.tool == .line && controller.chain.count >= 2 {
                Button("Done") { scrub.tap("done") { endChain() } }
                    .font(.subheadline.weight(.semibold))
                    .scrubItem("done", name: "Done", symbol: "checkmark.circle", in: scrub)
            }
            // Something picked: delete it (pinned, so it is always in reach).
            if !deletable.isEmpty {
                Button { scrub.tap("delete") { deletePicked() } } label: {
                    Image(systemName: "trash").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.conflict)
                        .frame(width: 36, height: 36).background(Theme.conflict.opacity(0.12), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(deletable.count == 1 ? "Delete" : "Delete \(deletable.count)")
                .scrubItem("delete", name: deletable.count == 1 ? "Delete" : "Delete \(deletable.count)", symbol: "trash", in: scrub)
            }
            // Picked regions: save the sketch and extrude them (pinned, like Done).
            if regionCount > 0 {
                Button { scrub.tap("extrude") { extrude() } } label: {
                    Label("Extrude", systemImage: "square.stack.3d.up.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(Theme.accent.opacity(0.14), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(regionCount == 1 ? "Extrude the picked region" : "Extrude \(regionCount) picked regions")
                .scrubItem("extrude", name: regionCount == 1 ? "Extrude region" : "Extrude \(regionCount) regions", symbol: "square.stack.3d.up.fill", in: scrub)
            }
            Divider().frame(height: 28)
            Button { scrub.tap("finish") { Task { await design.finishSketch() } } } label: {
                Image(systemName: "checkmark").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(Theme.accent, in: .circle)
            }
            .buttonStyle(OpButtonStyle(name: "Finish sketch", highlight: false))
            .accessibilityLabel("Finish sketch")
            .scrubItem("finish", name: "Finish sketch", symbol: "checkmark", in: scrub)
        }
        .tint(.primary)
        .padding(.horizontal, 10)
        .frame(height: 56)
        .glassEffect(in: .capsule)
        .toolScrubber(scrub, perform: perform)
        .overlay(alignment: .topLeading) {
            // Above the bar (never over it), and hidden while a bar is scrubbed for names.
            Group {
                if let e = design.error {
                    // Why the last sketch change was refused (an over-constraint, a conflict…): tap to dismiss.
                    Text(e).font(.caption).foregroundStyle(Theme.conflict).lineLimit(3)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .rect(cornerRadius: 14))
                        .onTapGesture { design.error = nil }
                } else if controller.tool == .select && regionCount == 0 && controller.picked.isEmpty && !design.sketchRegions.isEmpty {
                    Text("Tap inside a closed area to pick it, then Extrude.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .rect(cornerRadius: 14))
                        .allowsHitTesting(false)
                } else if controller.tool == .select && controller.picked.count == 1, case .line? = item(controller.picked[0]) {
                    Text("To mirror, pick what to copy across this line, then Mirror.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .rect(cornerRadius: 14))
                        .allowsHitTesting(false)
                } else if controller.tool == .project {
                    Text("Tap a model edge or face, or a dashed sketch curve, to bring it in.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .rect(cornerRadius: 14))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: 420, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { hintHeight = $0 }
            .offset(y: -hintHeight - 8)
            .opacity(scrub.scrubbing ? 0 : 1)
        }
        .alert(dimensioning?.title ?? "Dimension", isPresented: Binding(get: { dimensioning != nil }, set: { if !$0 { dimensioning = nil } })) {
            TextField("e.g. 40, plate_w / 2, or width = 40", text: $dimText)
            Button("Cancel", role: .cancel) { dimensioning = nil }
            Button("Set") {
                if let d = dimensioning {
                    let v = dimText
                    controller.picked = []
                    Task { await design.dimension(entities: d.entities, value: v) }
                }
                dimensioning = nil
            }
        } message: {
            Text(dimensioning?.title == "Angle"
                 ? "Degrees, an expression, or name = value to make a parameter."
                 : "A number in mm, an expression, or name = value to make a parameter.")
        }
        .alert("Change dimension", isPresented: Binding(get: { controller.editingDimension != nil }, set: { if !$0 { controller.editingDimension = nil } })) {
            TextField("e.g. 40 or plate_w / 2", text: $editText)
            Button("Cancel", role: .cancel) { controller.editingDimension = nil }
            Button("Set") {
                if let m = controller.editingDimension, let param = m.param {
                    let v = editText
                    Task { await design.setDimension(param, to: v) }
                }
                controller.editingDimension = nil
            }
        } message: {
            Text("A number in mm, or an expression using parameters.")
        }
        .onChange(of: controller.editingDimension?.id) { _, id in
            if id != nil { editText = controller.editingDimension?.expression ?? "" }
        }
    }

    /// How many closed regions are picked for an extrude.
    private var regionCount: Int { controller.chosenRegions(design.sketchRegions).count }

    /// Drawing tools, construction toggle, dimension, constrain and mirror.
    private var tools: some View {
        HStack(spacing: 4) {
            ForEach(SketchController.Tool.allCases) { t in
                Button { scrub.tap(t.rawValue) { controller.choose(t) } } label: {
                    Image(systemName: t.symbol).font(.system(size: 18)).frame(width: 38, height: 44)
                        .background(controller.tool == t ? Theme.accent.opacity(0.18) : .clear, in: .rect(cornerRadius: 16))
                        .foregroundStyle(controller.tool == t ? Theme.accent : .primary)
                }
                .buttonStyle(OpButtonStyle(name: t.label, highlight: false))
                .accessibilityLabel(t.label)
                .scrubItem(t.rawValue, name: t.label, symbol: t.symbol, in: scrub)
                .id(t.rawValue)
            }
            // Construction mode: what's drawn next is reference geometry.
            Button { scrub.tap("construction") { controller.construction.toggle() } } label: {
                Image(systemName: "square.dashed").font(.system(size: 18)).frame(width: 38, height: 44)
                    .background(controller.construction ? Theme.accent.opacity(0.18) : .clear, in: .rect(cornerRadius: 16))
                    .foregroundStyle(controller.construction ? Theme.accent : .primary)
            }
            .buttonStyle(OpButtonStyle(name: "Construction", highlight: false))
            .accessibilityLabel("Construction geometry")
            .accessibilityValue(controller.construction ? "On" : "Off")
            .scrubItem("construction", name: "Construction", symbol: "square.dashed", in: scrub)
            .id("construction")
            Divider().frame(height: 28)
            Button { scrub.tap("dimension") { startDimension() } } label: { Image(systemName: "ruler").frame(width: 36, height: 44) }
                .buttonStyle(OpButtonStyle(name: "Dimension", highlight: false))
                .disabled(!canDimension).accessibilityLabel("Dimension")
                .scrubItem("dimension", name: "Dimension", symbol: "ruler", in: scrub, usable: canDimension)
                .id("dimension")
            Menu {
                let rules = self.rules
                if rules.isEmpty {
                    Text(controller.picked.isEmpty ? "Pick points, line middles, curves or axes with Select." : "Nothing to constrain between these.")
                }
                ForEach(rules) { r in
                    Button(r.title, systemImage: r.symbol) {
                        controller.picked = []
                        Task { await design.sketchCommand(r.command, r.params) }
                    }
                }
            } label: { Image(systemName: "link").frame(width: 36, height: 44) }
                .accessibilityLabel("Constrain")
                .scrubItem("constrain", name: "Constrain", symbol: "link", in: scrub, usable: false)
                .id("constrain")
            Button { scrub.tap("mirror") { mirrorPicked() } } label: {
                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right").frame(width: 40, height: 44)
            }
                .buttonStyle(OpButtonStyle(name: "Mirror", highlight: false))
                .disabled(mirror == nil).accessibilityLabel("Mirror")
                .scrubItem("mirror", name: "Mirror", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", in: scrub, usable: mirror != nil)
                .id("mirror")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// A tool chosen by lifting a held finger on it (`toolScrubber`).
    private func perform(_ id: String) {
        if let t = SketchController.Tool(rawValue: id) { controller.choose(t); return }
        switch id {
        case "construction": controller.construction.toggle()
        case "dimension": if canDimension { startDimension() }
        case "delete": if !deletable.isEmpty { deletePicked() }
        case "mirror": if mirror != nil { mirrorPicked() }
        case "done": endChain()
        case "extrude": if regionCount > 0 { extrude() }
        case "finish": Task { await design.finishSketch() }
        default: break
        }
    }

    /// Put the line chain being drawn into the sketch, open.
    private func endChain() {
        let pts = controller.chain
        controller.chain = []; controller.marker = nil
        let construction = controller.construction
        Task { await design.drawTied(pts) { await design.addPolyline(pts.map { $0.arg() }, closed: false, construction: construction) } }
    }

    private func deletePicked() {
        let ids = deletable; controller.picked = []
        Task { await design.deleteSketchCurves(ids) }
    }

    /// Mirror: the first pick is the mirror line (a line or a sketch axis), the rest are copied
    /// across it (`sketch.mirror`, which also ties each copy to its original with symmetry).
    private var mirror: (line: String, entities: [String])? {
        guard let first = controller.picked.first, case .line? = item(first) else { return nil }
        let rest = controller.picked.dropFirst().filter { !$0.hasPrefix("mid:") && $0 != "x" && $0 != "y" && $0 != "origin" }
        return rest.isEmpty ? nil : (first, Array(rest))
    }

    private func mirrorPicked() {
        guard let m = mirror else { return }
        controller.picked = []
        Task { await design.sketchCommand("sketch.mirror", ["line": m.line, "entities": m.entities]) }
    }

    private var pickedCurves: [Sketch.Curve] { controller.picked.compactMap { id in sketch.curves.first { $0.id == id } } }

    /// Picked curves and points that `sketch.delete` takes (not line middles or axes).
    private var deletable: [String] {
        controller.picked.filter { id in !id.hasPrefix("mid:") && id != "x" && id != "y" && id != "origin" }
    }

    /// One line or circle (its length or diameter), or any two picked things (between them).
    private var canDimension: Bool {
        if controller.picked.count == 2 { return !controller.picked.allSatisfy { $0 == "x" || $0 == "y" } }
        guard controller.picked.count == 1, let cv = pickedCurves.first else { return false }
        return cv.kind == .line || cv.kind == .circle || cv.kind == .arc
    }

    private enum Item { case point(SIMD2<Double>), line(Sketch.Curve), circle(Sketch.Curve) }

    /// What a pick is: a point (a line's middle too), a line (a sketch axis too) or a circle/arc.
    private func item(_ id: String) -> Item? {
        if id.hasPrefix("mid:"), let cv = sketch.curves.first(where: { "mid:" + $0.id == id }) { return .point((cv.start + cv.end) / 2) }
        if id == "x" || id == "y" {
            var axis = Sketch.Curve(id: id, kind: .line)
            axis.end = id == "x" ? SIMD2(1, 0) : SIMD2(0, 1)
            return .line(axis)
        }
        if let cv = sketch.curves.first(where: { $0.id == id }) {
            switch cv.kind {
            case .line: return .line(cv)
            case .circle, .arc: return .circle(cv)
            case .other: return nil
            }
        }
        return sketch.pointIDs.firstIndex(of: id).flatMap { $0 < sketch.points.count ? .point(sketch.points[$0]) : nil }
    }

    // MARK: Constraints

    struct Rule: Identifiable {
        let title: String, symbol: String, command: String, params: [String: Any]
        var id: String { title }
    }

    /// A pick as a constraint operand: a line's middle is `{midpoint: line}` (SolidCraft ties a
    /// point there), everything else its id.
    private func operand(_ id: String) -> Any { id.hasPrefix("mid:") ? ["midpoint": String(id.dropFirst(4))] as [String: Any] : id }

    /// The constraints that apply to what's picked (two points, a point and a curve, two curves,
    /// two things and a line to mirror them about…), plus construction and fix for curves.
    private var rules: [Rule] {
        let ids = controller.picked
        let items = ids.compactMap(item)
        guard !ids.isEmpty, items.count == ids.count else { return [] }
        let axis = { (id: String) in id == "x" || id == "y" }
        let mid = { (id: String) in id.hasPrefix("mid:") }
        var out: [Rule] = []
        func add(_ t: String, _ s: String, _ c: String, _ p: [String: Any]) { out.append(.init(title: t, symbol: s, command: c, params: p)) }
        let pair = "sketch.constraint."
        switch ids.count {
        case 1:
            if case .line = items[0], !axis(ids[0]) {
                add("Horizontal", "arrow.left.and.right", pair + "horizontal_vertical", ["line": ids[0], "mode": "horizontal"])
                add("Vertical", "arrow.up.and.down", pair + "horizontal_vertical", ["line": ids[0], "mode": "vertical"])
            }
        case 2:
            let (a, b) = (ids[0], ids[1])
            switch (items[0], items[1]) {
            case (.point, .point):
                add("Coincident", "smallcircle.filled.circle", pair + "coincident", ["a": operand(a), "b": operand(b)])
                add("Horizontal (level)", "arrow.left.and.right", pair + "horizontal_vertical", ["points": [operand(a), operand(b)], "mode": "horizontal"])
                add("Vertical (in line)", "arrow.up.and.down", pair + "horizontal_vertical", ["points": [operand(a), operand(b)], "mode": "vertical"])
            case (.point, .line), (.line, .point):
                let (p, l) = { if case .point = items[0] { return (a, b) } else { return (b, a) } }()
                add("On line", "point.topleft.down.to.point.bottomright.curvepath", pair + "coincident", ["a": operand(p), "b": l])
                if !axis(l) && !mid(p) { add("At middle of line", "circle.and.line.horizontal", pair + "midpoint", ["a": p, "b": l]) }
            case (.point, .circle), (.circle, .point):
                let (p, cv) = { if case .point = items[0] { return (a, b) } else { return (b, a) } }()
                add("On circle", "circle.dashed", pair + "coincident", ["a": operand(p), "b": cv])
                if !mid(p) { add("At centre", "smallcircle.circle", pair + "concentric", ["a": cv, "b": p]) }
            case (.line, .line):
                add("Parallel", "equal", pair + "parallel", ["a": a, "b": b])
                add("Perpendicular", "angle", pair + "perpendicular", ["a": a, "b": b])
                add("Collinear", "line.diagonal", pair + "collinear", ["a": a, "b": b])
                if !axis(a) && !axis(b) { add("Equal length", "equal.square", pair + "equal", ["a": a, "b": b]) }
            case (.line, .circle), (.circle, .line):
                add("Tangent", "circle.bottomhalf.filled", pair + "tangent", ["a": a, "b": b])
            case (.circle, .circle):
                add("Tangent", "circle.bottomhalf.filled", pair + "tangent", ["a": a, "b": b])
                add("Concentric", "smallcircle.circle", pair + "concentric", ["a": a, "b": b])
                add("Equal radius", "equal.square", pair + "equal", ["a": a, "b": b])
            }
        case 3:
            // Two things mirrored about a line (the third pick).
            if case .line = items[2], !mid(ids[0]), !mid(ids[1]) {
                add("Symmetric about line", "arrow.left.and.right.righttriangle.left.righttriangle.right", pair + "symmetry",
                    ["a": ids[0], "b": ids[1], "line": ids[2]])
            }
        default: break
        }
        let curves = pickedCurves
        if !curves.isEmpty && curves.count == ids.count {
            let all = curves.allSatisfy(\.construction)
            add(all ? "Make normal geometry" : "Make construction", "square.dashed", "sketch.construction",
                ["curves": curves.map(\.id), "value": !all])
        }
        let fixable = ids.filter { !mid($0) && !axis($0) && $0 != "origin" }
        if fixable.count == ids.count {
            add("Fix / unfix in place", "pin", pair + "fix", ["entities": fixable])
        }
        return out
    }

    private func startDimension() {
        let ids = controller.picked
        guard canDimension else { return }
        func fmt(_ v: Double) -> String { String(format: "%g", (v * 1000).rounded() / 1000) }
        if ids.count == 1, let cv = pickedCurves.first {
            dimText = fmt(cv.kind == .line ? cv.length : cv.radius * 2)
            dimensioning = (ids, cv.kind == .line ? "Length" : "Diameter")
            return
        }
        // Two things: prefill what SolidCraft will measure between them.
        func lineDist(_ p: SIMD2<Double>, _ l: Sketch.Curve) -> Double {
            let d = l.end - l.start, n = simd_length(d)
            return n == 0 ? simd_distance(p, l.start) : abs(d.x * (p.y - l.start.y) - d.y * (p.x - l.start.x)) / n
        }
        var title = "Distance", value: Double?
        switch (item(ids[0]), item(ids[1])) {
        case let (.point(a)?, .point(b)?): value = simd_distance(a, b)
        case let (.point(p)?, .line(l)?), let (.line(l)?, .point(p)?): value = lineDist(p, l)
        case let (.point(p)?, .circle(c)?), let (.circle(c)?, .point(p)?): value = abs(simd_distance(p, c.center) - c.radius)
        case let (.line(l)?, .circle(c)?), let (.circle(c)?, .line(l)?): value = max(lineDist(c.center, l) - c.radius, 0)
        case let (.circle(a)?, .circle(b)?): value = max(simd_distance(a.center, b.center) - a.radius - b.radius, 0)
        case let (.line(a)?, .line(b)?):
            let u = simd_normalize(a.end - a.start), v = simd_normalize(b.end - b.start)
            let cross = abs(u.x * v.y - u.y * v.x)
            if cross < 1e-6 {
                value = lineDist(b.start, a)
            } else {
                title = "Angle"
                var deg = acos(min(max(abs(simd_dot(u, v)), 0), 1)) * 180 / .pi
                if deg < 1e-6 { deg = 90 }
                value = deg
            }
        default: value = nil
        }
        dimText = value.map(fmt) ?? ""
        dimensioning = (ids, title)
    }
}
