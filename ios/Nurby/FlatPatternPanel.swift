import SwiftUI
import simd

/// A sheet metal part laid flat, in the editor panel: its outline, cut-outs and bend lines drawn to
/// scale, the blank's size, one row per bend, and the files a shop cuts and bends from (DXF, bend
/// table). Read from SolidCraft's `sheet.flat_pattern` each time the design changes; nothing here
/// changes the design except Unfold / Refold.
struct FlatPatternPanel: View {
    let design: DesignModel
    var close: () -> Void

    @State private var flat: DesignModel.FlatPattern?
    @State private var loaded = false
    @State private var shareURL: URL?
    @State private var busy = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "square.dashed").font(.title3.weight(.semibold)).frame(width: 28)
                    Text("Flat pattern").font(.title3.weight(.semibold))
                }
                .padding(.top, 12)

                if let flat {
                    FlatPatternDrawing(flat: flat)
                        .frame(height: 220)
                        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
                        .accessibilityLabel("Flat pattern drawing")
                    HStack(spacing: 14) {
                        legend("Bend up", Theme.accent)
                        legend("Bend down", Theme.selectedEdge)
                    }
                    .font(.caption).foregroundStyle(.secondary)

                    row("Blank", "\(Self.mm(flat.size.x)) × \(Self.mm(flat.size.y)) mm")
                    row("Thickness", "\(Self.mm(flat.size.z)) mm")
                    row("Rule", flat.rule.isEmpty ? "K \(Self.mm(flat.kFactor))" : "\(flat.rule) · K \(Self.mm(flat.kFactor))")

                    Text(flat.bends.isEmpty ? "No bends" : flat.bends.count == 1 ? "1 bend" : "\(flat.bends.count) bends")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase).padding(.top, 2)
                    VStack(spacing: 4) {
                        ForEach(flat.bends) { b in
                            HStack(spacing: 8) {
                                Image(systemName: b.up ? "arrow.turn.right.up" : "arrow.turn.right.down")
                                    .font(.system(size: 13, weight: .bold)).foregroundStyle(b.up ? Theme.accent : Theme.selectedEdge).frame(width: 16)
                                Text("\(Self.mm(b.angle))° \(b.up ? "up" : "down")").font(.subheadline.weight(.medium))
                                Spacer(minLength: 4)
                                Text("R \(Self.mm(b.radius)) · \(Self.mm(b.length)) mm").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8).frame(minHeight: 34)
                            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
                        }
                    }

                    VStack(spacing: 8) {
                        action("Export DXF…", "square.and.arrow.up", prominent: true) { await design.exportFlatPattern() }
                        action("Export bend table…", "tablecells") { await design.exportBendTable() }
                        Button {
                            busy = true
                            Task { await design.run(design.unfolded ? "sheet.refold" : "sheet.unfold"); busy = false }
                        } label: {
                            buttonLabel(design.unfolded ? "Refold the part" : "Unfold the part",
                                        DrawerView.symbol(for: design.unfolded ? "Refold" : "Unfold"), prominent: false)
                        }
                        .disabled(busy)
                    }
                    .padding(.top, 4)
                    Text("The DXF has the outline, cuts and bend lines on their own layers. It is saved in Exports.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if loaded {
                    ErrorCard(text: .init(title: "No flat pattern", detail: design.hasSheetMetal
                        ? "This part can't be laid flat as it is. A step that isn't sheet metal (an extrude or fillet after the flanges) stops it."
                        : "Make a base flange from a sketch first: a flat pattern needs a sheet metal part."))
                } else {
                    HStack { ProgressView(); Text("Unfolding…").foregroundStyle(.secondary) }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaBar(edge: .top, spacing: 0) { header }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: design.revision) {
            flat = await design.flatPattern()
            loaded = true
        }
        .sheet(item: $shareURL) { ShareSheet(url: $0) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Label("Features", systemImage: "chevron.left").font(.body.weight(.medium))
            }
            .tint(Theme.accent)
            .accessibilityLabel("Back to features")
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36).background(Color.primary.opacity(0.06), in: .circle)
            }
            .tint(.primary)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func legend(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 14, height: 2)
            Text(text)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.subheadline.monospacedDigit().weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 12).frame(minHeight: 40)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
    }

    private func action(_ title: String, _ symbol: String, prominent: Bool = false, export: @escaping () async -> URL?) -> some View {
        Button {
            busy = true
            Task { shareURL = await export(); busy = false }
        } label: { buttonLabel(title, symbol, prominent: prominent) }
        .disabled(busy)
    }

    private func buttonLabel(_ title: String, _ symbol: String, prominent: Bool) -> some View {
        Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity).frame(height: 40)
            .foregroundStyle(prominent ? Color.white : Theme.accent)
            .background(prominent ? Theme.accent : Theme.accent.opacity(0.12), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
            .contentShape(.rect)
    }

    static func mm(_ v: Double) -> String {
        let r = (v * 100).rounded() / 100
        return r == r.rounded() ? String(Int(r)) : String(r)
    }
}

/// The flat pattern to scale: the blank's outline, its cut-outs, and each bend's centre line
/// (blue up, orange down, dashed), y up as in the DXF.
private struct FlatPatternDrawing: View {
    let flat: DesignModel.FlatPattern

    var body: some View {
        Canvas { ctx, size in
            let pts = flat.outline.flatMap { $0 } + flat.cutouts.flatMap { $0 }
            guard let first = pts.first else { return }
            var lo = first, hi = first
            for p in pts { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let span = simd_max(hi - lo, SIMD2(1e-6, 1e-6))
            let inset = 14.0
            let scale = min((size.width - inset * 2) / span.x, (size.height - inset * 2) / span.y)
            let mid = (lo + hi) / 2
            func at(_ p: SIMD2<Double>) -> CGPoint {
                CGPoint(x: size.width / 2 + (p.x - mid.x) * scale, y: size.height / 2 - (p.y - mid.y) * scale)
            }
            func path(_ loops: [[SIMD2<Double>]]) -> Path {
                var path = Path()
                for loop in loops {
                    path.move(to: at(loop[0]))
                    for p in loop.dropFirst() { path.addLine(to: at(p)) }
                    path.closeSubpath()
                }
                return path
            }
            var sheet = path(flat.outline)
            sheet.addPath(path(flat.cutouts))
            ctx.fill(sheet, with: .color(.primary.opacity(0.08)), style: FillStyle(eoFill: true))
            ctx.stroke(sheet, with: .color(.primary), lineWidth: 1.5)
            for b in flat.bends {
                var line = Path()
                line.move(to: at(b.start))
                line.addLine(to: at(b.end))
                ctx.stroke(line, with: .color(b.up ? Theme.accent : Theme.selectedEdge), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            }
        }
    }
}
