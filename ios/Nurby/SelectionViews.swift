import SwiftUI

/// One picked face or edge as a row: colour dot (green face / orange edge), its name and the
/// feature that made it, and an ✕ that drops it from the selection.
struct PickRow: View {
    let pick: DesignModel.Pick
    var origin: String?
    var remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: pick.kind == .edge ? "line.diagonal" : "square.fill")
                .font(.system(size: pick.kind == .edge ? 13 : 10, weight: .bold))
                .foregroundStyle(Theme.selection(pick.kind))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(pick.label).font(.subheadline.weight(.medium)).lineLimit(1)
                if let origin { Text(origin).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 4)
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 17)).symbolRenderingMode(.hierarchical)
                    .frame(width: 30, height: 30).contentShape(.rect)
            }
            .tint(.secondary)
            .accessibilityLabel("Remove \(pick.label)")
        }
        .padding(.leading, 8)
        .frame(minHeight: 34)
        .background(Theme.selection(pick.kind).opacity(0.1), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
    }
}

/// The picks of one kind (or all) as removable rows, for a feature panel.
struct PickList: View {
    let design: DesignModel
    var kind: DesignModel.Pick.Kind?
    /// Picks shown elsewhere (left out here).
    var exclude: (DesignModel.Pick) -> Bool = { _ in false }

    var body: some View {
        let picks = design.selection.filter { (kind == nil || $0.kind == kind) && !exclude($0) }
        VStack(spacing: 4) {
            ForEach(picks) { p in
                PickRow(pick: p, origin: design.pickOrigins[p.id]?.first?.name) { Task { await design.deselect(p) } }
            }
        }
        .animation(.easeOut(duration: 0.15), value: picks)
    }
}

/// What is selected, beside the CAD tools when the panels are along the bottom: open, a card
/// listing each pick with ✕ (and Clear, and a chevron to fold it), growing up from the tools' row
/// so the tools bar narrows to make room; folded, a glass pill as tall and round as the tools bar
/// with the kinds picked (green face / orange edge) and how many. Tap the pill to open it; hold it
/// to clear the selection. Open by default.
struct SelectionPill: View {
    let design: DesignModel
    @Binding var expanded: Bool
    /// The tools bar's height; the pill matches it.
    static let height: CGFloat = 56

    var body: some View {
        let faces = design.selection.filter { $0.kind == .face }.count
        let edges = design.selection.count - faces
        Group {
            if expanded {
                card(faces: faces, edges: edges)
                    .transition(.scale(scale: 0.5, anchor: .bottomTrailing).combined(with: .opacity))
            } else {
                pill(faces: faces, edges: edges)
                    .transition(.scale(scale: 0.5, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: design.selection.count)
    }

    private func pill(faces: Int, edges: Int) -> some View {
        HStack(spacing: 7) {
            if faces > 0 { kindIcon(.face) }
            if edges > 0 { kindIcon(.edge) }
            Text("\(design.selection.count)")
                .font(.headline.monospacedDigit())
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 20)
        .frame(height: Self.height)
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .onTapGesture { withAnimation(.snappy) { expanded = true } }
        .onLongPressGesture(minimumDuration: 0.45) {
            Haptics.clear()
            Task { await design.toggle(nil) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Selected: \(Self.summary(faces: faces, edges: edges))")
        .accessibilityHint("Tap to list, hold to clear")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { withAnimation(.snappy) { expanded = true } }
        .accessibilityAction(named: "Clear selection") { Task { await design.toggle(nil) } }
    }

    private func kindIcon(_ kind: DesignModel.Pick.Kind) -> some View {
        Image(systemName: kind == .edge ? "line.diagonal" : "square.fill")
            .font(.system(size: kind == .edge ? 14 : 11, weight: .bold))
            .foregroundStyle(Theme.selection(kind))
    }

    private func card(faces: Int, edges: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if design.selection.count > 5 {
                ScrollView { PickList(design: design) }.frame(height: 200)
            } else {
                PickList(design: design)
            }
            HStack(spacing: 6) {
                Text(Self.summary(faces: faces, edges: edges)).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Button("Clear") { Task { await design.toggle(nil) } }
                    .font(.subheadline.weight(.medium))
                    .tint(Theme.accent)
                    .accessibilityLabel("Clear selection")
                Button { withAnimation(.snappy) { expanded = false } } label: {
                    Image(systemName: "chevron.down").font(.subheadline.weight(.bold))
                        .frame(width: 36, height: 36).contentShape(.rect)
                }
                .tint(.secondary)
                .accessibilityLabel("Fold selection")
            }
            .padding(.leading, 8)
            .frame(height: Self.height - 20)
        }
        .padding(10)
        .frame(width: 260)
        .glassEffect(in: .rect(cornerRadius: Self.height / 2, style: .continuous))
    }

    static func summary(faces: Int, edges: Int) -> String {
        var parts: [String] = []
        if faces > 0 { parts.append("\(faces) face\(faces == 1 ? "" : "s")") }
        if edges > 0 { parts.append("\(edges) edge\(edges == 1 ? "" : "s")") }
        return parts.isEmpty ? "Nothing selected" : parts.joined(separator: " · ")
    }
}

/// A small floating glass card listing what is selected, so any of it (or all of it) can be
/// dropped quickly. Shown top left over the viewport while something is selected and the
/// sidebar is at the side (along the bottom, `SelectionPill` beside the tools does this).
struct SelectionPanel: View {
    let design: DesignModel
    @State private var expanded = true

    var body: some View {
        let faces = design.selection.filter { $0.kind == .face }.count
        let edges = design.selection.count - faces
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    HStack(spacing: 5) {
                        Text(SelectionPill.summary(faces: faces, edges: edges)).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 0 : -90))
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
                .accessibilityLabel(expanded ? "Collapse selection" : "Expand selection")
                Spacer(minLength: 8)
                Button("Clear") { Task { await design.toggle(nil) } }
                    .font(.subheadline.weight(.medium))
                    .tint(Theme.accent)
                    .accessibilityLabel("Clear selection")
            }
            .padding(.horizontal, 6)
            if expanded {
                if design.selection.count > 5 {
                    ScrollView { PickList(design: design) }.frame(height: 200)
                } else {
                    PickList(design: design)
                }
            }
        }
        .padding(10)
        .frame(width: 260)
        .glassEffect(in: .rect(cornerRadius: 22))
    }
}
