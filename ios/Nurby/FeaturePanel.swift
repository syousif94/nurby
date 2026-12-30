import SwiftUI
import simd

/// One feature's inputs, inside the sidebar's editor panel (which draws the glass). Values are
/// SolidCraft expressions ("12", "plate_t * 2", "5 mm"). Creates a feature, or (with `editing`)
/// changes one.
///
/// - Extrude: everything SolidCraft's extent takes: operation, one side / flipped / symmetric /
///   two sides, end at a distance / through all / to a face (+ offset), start at the sketch
///   plane / an offset / a face, taper, and a thin wall. Faces are picked into their slot by
///   tapping "Pick" and then a face in the viewport, and cleared with ✕.
/// - Fillet / chamfer: edges as points (seeded from the selection, or the stored ones when editing),
///   listed with ✕; tapping an edge adds it. Both preview live; values that don't build turn the field red.
///
/// Live preview: an edit (and a new extrude or revolve) shows its values in the view as they are
/// typed (`DesignModel.preview`, from a checkpoint taken when the panel opened). Cancel goes back
/// to the checkpoint; Apply goes back and applies once, so it is one undo step.
/// - Shell: the selected faces (the open sides), listed the same way.
/// - Sheet metal (`sheetForm`): a base flange turns a sketch into a sheet whose thickness, bend radius
///   and K-factor are its rule's (`sheet.manage_rules`, changed here with it); an edge flange and a hem
///   take edges like a fillet does, with their height / angle / position, or length.
/// - Extrude profiles: the sketch's regions show on its plane in the view (`DesignModel.regionPick`);
///   tapping one there or in the list picks it (`solid.extrude {profiles: [index], exact_regions}`),
///   so overlapping shapes can be extruded piece by piece. None picked: the sketch's default.
struct FeaturePanel: View {
    let kind: FeatureKind
    let design: DesignModel
    var editing: DesignModel.Feature? = nil
    var close: () -> Void

    typealias Options = DesignModel.ExtrudeOptions
    enum Slot { case toFace, fromFace }

    @State private var value = ""
    @State private var operation: DesignModel.Operation = .join
    @State private var axis = "y"
    @State private var ext = Options()
    @State private var original: Options?
    /// Extent / thin field → the parameter (`dN`) its expression lives in, when editing.
    @State private var params: [String: String] = [:]
    @State private var picking: Slot?
    @State private var busy = false
    @State private var failure: String?
    @State private var definition: DesignModel.Definition?
    @State private var values: [String: String] = [:]
    /// A fillet's or chamfer's edges, as points on them (what the engine takes and stores). The
    /// panel holds them, not the selection, since each live preview rebuilds the model and clears it.
    @State private var edgePoints: [SIMD3<Double>] = []
    /// Features there before the panel opened: the one a new fillet's preview adds is the other one.
    @State private var baseIDs: Set<String> = []
    @State private var previewTask: Task<Void, Never>?
    /// The step's name, edited in the title (empty for a new one = SolidCraft's default name).
    @State private var name = ""
    @FocusState private var naming: Bool
    /// A primitive's placement point (x, y, z as numbers or expressions), and as it was stored.
    @State private var place = ["0", "0", "0"]
    @State private var originalPlace: [String]?
    /// A finger is moving the shape: the view follows it; the model is rebuilt when it lets go.
    @State private var draggingShape = false
    /// Sheet metal: bend the other way (or, a base flange, thicken to the other side), where an edge
    /// flange's bend starts and where its height is measured from; and as they were stored.
    @State private var sheet = SheetOptions()
    @State private var originalSheet = SheetOptions()
    /// The sheet's rule as the panel shows it, and as it is in the design.
    @State private var rule: DesignModel.SheetRule?
    @State private var originalRule: DesignModel.SheetRule?

    struct SheetOptions: Equatable {
        var flip = false
        var position = "inside"
        var heightFrom = "outer"
        static let positions = ["inside", "outside", "middle", "material_outside", "tangent"]
        static let heights = ["outer", "inner", "tangent"]
    }

    private var isEdit: Bool { editing != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                title
                if (isEdit || roundsEdges) && !kind.isPrimitive && !design.affected.isEmpty {
                    Label("Faces this \(kind.title.lowercased()) makes are tinted blue.", systemImage: "circle.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                        .labelStyle(TintedDotLabel())
                }
                if design.previewing {
                    Label("Live preview: changes show in the view as you type.", systemImage: "eye")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if isEdit && definition == nil && failure == nil {
                    HStack { ProgressView(); Text("Loading…").foregroundStyle(.secondary) }
                } else if kind == .extrude {
                    extrudeForm
                } else if kind.isPrimitive {
                    primitiveForm
                } else if kind.isSheet {
                    sheetForm
                } else {
                    simpleForm
                }

                if kind != .extrude && !kind.isSheet {
                    // Values that don't build turn their fields red (see `invalid`); only a
                    // feature that couldn't be read says so.
                    if isEdit && definition == nil, let failure { ErrorCard(text: .init(title: "Couldn't open this step", detail: ErrorText.clean(failure))) }
                }
                else if let failure { ErrorCard(text: .init(title: "This doesn't build", detail: ErrorText.clean(failure))) }
                else if let e = design.previewError { ErrorCard(text: .init(title: "This doesn't build", detail: ErrorText.clean(e))) }
                else if let editing, design.previewing, let f = design.features.first(where: { $0.id == editing.id }), f.failed {
                    // The edit went in, but the feature doesn't build with these values.
                    ErrorCard(text: .init(title: "These values don't build", detail: ErrorText.clean(f.detail)))
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        // The form scrolls under the header, blurred by the scroll edge effect.
        .safeAreaBar(edge: .top, spacing: 0) { header.dockGrip() }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: design.selection) { old, new in
            takePick(old: old, new: new)
            takeEdges(old: old, new: new)
        }
        .onChange(of: ext) { schedulePreview(); selectSlotFaces() }
        .onChange(of: sheet) { schedulePreview() }
        .onChange(of: rule) { schedulePreview() }
        .onChange(of: design.regionPick?.chosen) { _, chosen in
            if kind == .extrude, let chosen, chosen != ext.profiles { ext.profiles = chosen }
        }
        .onChange(of: picking) { _, slot in design.regionPick?.tappable = slot == nil }
        .onChange(of: design.revision) { selectSlotFaces(); focusNewFeature(); updateMover() }
        .onChange(of: design.evaluations) { updateMover() }
        .modifier(previewTriggers)
        .onDisappear {
            design.mover = nil
            previewTask?.cancel()
            design.regionPick = nil
            Task { await design.endPreview(); await design.focus(nil) }
        }
        .task { await load() }
    }

    /// The panel's values: any change previews again (a moving shape only once it is let go).
    private var previewTriggers: PreviewTriggers {
        PreviewTriggers(operation: operation, values: values, value: value, axis: axis, place: place) { placeMoved in
            // A primitive previews as a see-through shape drawn from the values, not in the model.
            if kind.isPrimitive { updateMover(); return }
            if !(placeMoved && draggingShape) { schedulePreview() }
        }
    }

    private struct PreviewTriggers: ViewModifier {
        let operation: DesignModel.Operation
        let values: [String: String]
        let value: String
        let axis: String
        let place: [String]
        let changed: (_ placeMoved: Bool) -> Void
        func body(content: Content) -> some View {
            content
                .onChange(of: operation) { changed(false) }
                .onChange(of: values) { changed(false) }
                .onChange(of: value) { changed(false) }
                .onChange(of: axis) { changed(false) }
                .onChange(of: place) { changed(true) }
        }
    }

    /// The step's icon and name; the name is a field, so the step is renamed right here (on
    /// Apply / Update, with the change).
    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: DrawerView.symbol(for: kind.rawValue))
                .font(.title3.weight(.semibold)).frame(width: 28)
            // The step's name, in a field like the others (tap to rename).
            TextField(kind.title, text: $name)
                .font(.title3.weight(.semibold))
                .textInputAutocapitalization(.sentences).autocorrectionDisabled()
                .submitLabel(.done)
                .focused($naming)
                .panelField(height: 42)
                .accessibilityLabel("Name")
        }
        .padding(.top, 12)
    }

    /// The name to give the step, if the title was changed.
    private var newName: String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != editing?.name else { return nil }
        return n
    }

    /// Back on the left, Cancel and Apply/Update across from it; pinned above the form.
    private var header: some View {
        HStack(spacing: 12) {
            Button(action: cancel) {
                Label("Features", systemImage: "chevron.left").font(.body.weight(.medium))
            }
            .tint(Theme.accent)
            .accessibilityLabel("Back to features")
            Spacer(minLength: 0)
            Button(action: cancel) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36).background(Color.primary.opacity(0.06), in: .circle)
            }
            .tint(.primary)
            .accessibilityLabel("Cancel")
            Button(action: apply) {
                Image(systemName: "checkmark").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(busy || !ready || needsPick ? Color.secondary.opacity(0.5) : Theme.accent, in: .circle)
            }
            .disabled(busy || !ready || needsPick)
            .accessibilityLabel(isEdit ? "Update" : "Apply")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: Revolve, fillet, chamfer, shell

    @ViewBuilder private var simpleForm: some View {
        if let definition {
            ForEach(definition.inputs) { input in
                field(input.label, text: Binding(get: { values[input.param] ?? "" }, set: { values[input.param] = $0 }),
                      placeholder: input.unit.isEmpty ? "value" : input.unit, invalid: invalid)
            }
        } else {
            field(fieldLabel, text: $value, placeholder: kind == .revolve ? "360 deg" : "mm or expression", invalid: invalid)
        }
        switch kind {
        case .revolve:
            operationPicker
            if !isEdit {
                Picker("Axis", selection: $axis) { Text("Sketch X axis").tag("x"); Text("Sketch Y axis").tag("y") }.pickerStyle(.segmented)
            }
        case .fillet, .chamfer:
            section("Edges")
            VStack(spacing: 4) {
                ForEach(Array(edgePoints.enumerated()), id: \.offset) { i, p in
                    StoredEdgeRow(point: p) {
                        edgePoints.remove(at: i)
                        schedulePreview(now: true)
                    }
                }
            }
            .animation(.easeOut(duration: 0.15), value: edgePoints.count)
            Text(edgePoints.isEmpty ? "Tap the edges to \(kind.rawValue.lowercased()) in the viewport." : "Tap more edges to add them, or ✕ to remove one.")
                .font(.footnote).foregroundStyle(edgePoints.isEmpty ? Theme.conflict : .secondary)
        case .shell:
            if !isEdit {
                section("Open faces")
                PickList(design: design, kind: .face)
                Text(faces == 0 ? "Tap the face(s) to remove (the open side)." : "Walls go inward. Tap more faces, or ✕ to remove one.")
                    .font(.footnote).foregroundStyle(faces == 0 ? Theme.conflict : .secondary)
            }
        case .extrude, .box, .cylinder, .sphere, .cone, .torus, .baseFlange, .edgeFlange, .hem:
            EmptyView()
        }
    }

    // MARK: Sheet metal

    /// A new flange's or hem's sizes, as `sheet.flange` / `sheet.hem` take them.
    private var newSheetInputs: [DesignModel.Definition.Input] {
        switch kind {
        case .edgeFlange: [.init(param: "height", label: "Height", expression: "20 mm", unit: "mm"),
                           .init(param: "angle", label: "Angle", expression: "90 deg", unit: "deg")]
        case .hem: [.init(param: "length", label: "Length", expression: "8 mm", unit: "mm")]
        default: []
        }
    }
    private var sheetInputs: [DesignModel.Definition.Input] { definition?.inputs ?? newSheetInputs }

    @ViewBuilder private var sheetForm: some View {
        if kind == .baseFlange {
            if !isEdit {
                if sketchNames.isEmpty {
                    Text("Draw the sheet's outline in a sketch first (a closed shape), then make it a base flange.")
                        .font(.footnote).foregroundStyle(Theme.conflict)
                } else if sketchNames.count > 1 {
                    menu("Sketch", Binding(get: { ext.sketch ?? sketchNames.last ?? "" }, set: { ext.sketch = $0 }), sketchNames, \.self)
                }
            }
            if rule != nil {
                section("Sheet")
                field("Thickness", text: ruleBinding(\.thickness), invalid: invalid)
                field("Bend radius", text: ruleBinding(\.bendRadius), placeholder: "mm, or Thickness", invalid: invalid)
                field("K-factor", text: ruleBinding(\.kFactor), placeholder: "0 to 1", invalid: invalid)
                Text("These are the sheet's rule (\(rule?.name ?? "")): every bend of this sheet uses them. Ask the shop that bends it for the K-factor.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Thicken to the other side", isOn: $sheet.flip).font(.subheadline)
        } else {
            ForEach(sheetInputs) { input in
                field(input.label, text: Binding(get: { values[input.param] ?? "" }, set: { values[input.param] = $0 }),
                      placeholder: input.unit == "deg" ? "deg" : "mm or expression", invalid: invalid)
            }
            if kind == .edgeFlange {
                menu("Bend starts", $sheet.position, SheetOptions.positions, \.positionLabel)
                menu("Height from", $sheet.heightFrom, SheetOptions.heights, \.heightLabel)
            }
            Toggle("Bend the other way", isOn: $sheet.flip).font(.subheadline)
            section("Edges")
            VStack(spacing: 4) {
                ForEach(Array(edgePoints.enumerated()), id: \.offset) { i, p in
                    StoredEdgeRow(point: p) {
                        edgePoints.remove(at: i)
                        schedulePreview(now: true)
                    }
                }
            }
            .animation(.easeOut(duration: 0.15), value: edgePoints.count)
            Text(!design.hasSheetMetal && !isEdit ? "This needs a sheet: make a base flange from a sketch first."
                 : edgePoints.isEmpty ? "Tap the sheet's edges to \(kind == .hem ? "hem" : "bend up") in the viewport."
                 : "Tap more edges to add them, or ✕ to remove one.")
                .font(.footnote).foregroundStyle(edgePoints.isEmpty ? Theme.conflict : .secondary)
        }
    }

    private func ruleBinding(_ key: WritableKeyPath<DesignModel.SheetRule, String>) -> Binding<String> {
        Binding(get: { rule?[keyPath: key] ?? "" }, set: { rule?[keyPath: key] = $0 })
    }

    /// `sheet.manage_rules` for the rule's values, if the panel changed them.
    private var ruleChange: [(String, [String: Any])] {
        guard kind == .baseFlange, let rule, let originalRule, rule != originalRule else { return [] }
        let k = rule.kFactor.trimmingCharacters(in: .whitespaces)
        return [("sheet.manage_rules", ["name": rule.name, "thickness": rule.thickness, "bend_radius": rule.bendRadius,
                                        "k_factor": Double(k).map { $0 as Any } ?? k])]
    }

    /// The commands that make a new base flange, edge flange or hem from the panel's values.
    private var sheetCommands: [(String, [String: Any])] {
        let edges = edgePoints.map { [$0.x, $0.y, $0.z] }
        func v(_ k: String) -> String { values[k] ?? "" }
        switch kind {
        case .baseFlange:
            var p: [String: Any] = ["type": "base", "flip": sheet.flip]
            if let s = ext.sketch { p["sketch"] = s }
            return ruleChange + [("sheet.flange", p)]
        case .edgeFlange:
            return [("sheet.flange", ["type": "edge", "edges": edges, "height": v("height"), "angle": v("angle"),
                                      "position": sheet.position, "height_from": sheet.heightFrom, "flip": sheet.flip])]
        case .hem:
            return [("sheet.hem", ["edges": edges, "length": v("length"), "flip": sheet.flip])]
        default: return []
        }
    }

    // MARK: Box, cylinder, sphere, cone, torus

    /// A new primitive's sizes, as `solid.<kind>` takes them, with starting values.
    private var newInputs: [DesignModel.Definition.Input] {
        let sizes: [(String, String, String)]
        switch kind {
        case .box: sizes = [("length", "Length", "20"), ("width", "Width", "20"), ("height", "Height", "20")]
        case .cylinder: sizes = [("radius", "Radius", "10"), ("height", "Height", "20")]
        case .sphere: sizes = [("radius", "Radius", "10")]
        case .cone: sizes = [("radius", "Radius", "10"), ("top_radius", "Top radius", "0"), ("height", "Height", "20")]
        case .torus: sizes = [("major", "Major radius", "20"), ("minor", "Minor radius", "5")]
        default: sizes = []
        }
        return sizes.map { .init(param: $0.0, label: $0.1, expression: $0.2, unit: "mm") }
    }

    private var primitiveInputs: [DesignModel.Definition.Input] { definition?.inputs ?? newInputs }

    /// Which point places it: a box by its corner, a cylinder or cone by the centre of its base,
    /// a sphere or torus by its centre.
    private var placeKey: String {
        switch kind { case .box: "corner"; case .cylinder, .cone: "base"; default: "center" }
    }
    private var placeLabel: String {
        switch kind { case .box: "Corner"; case .cylinder, .cone: "Base centre"; default: "Centre" }
    }

    @ViewBuilder private var primitiveForm: some View {
        ForEach(primitiveInputs) { input in
            field(input.label, text: Binding(get: { values[input.param] ?? "" }, set: { values[input.param] = $0 }),
                  placeholder: input.unit.isEmpty ? "value" : input.unit, invalid: invalid)
        }
        operationPicker
        section(placeLabel)
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(["X", "Y", "Z"][i]).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("0", text: $place[i])
                            .font(.body.monospaced())
                            .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                            .onSubmit(apply)
                            .panelField()
                        // Too narrow for the value inside: it goes underneath.
                        ExpressionValue(design: design, text: place[i]).padding(.leading, 4)
                    }
                }
            }
        }
        Label("Drag the shape, or its blue handle, in the view to move it.", systemImage: "hand.draw")
            .font(.footnote).foregroundStyle(.secondary)
    }

    /// The placement as the engine takes it: numbers, or expressions where they aren't numbers.
    private var placeArg: [Any] {
        place.map { v -> Any in
            let t = v.trimmingCharacters(in: .whitespaces)
            return Double(t) ?? (t.isEmpty ? 0 : t)
        }
    }

    private var placePoint: SIMD3<Double>? {
        let d = place.compactMap { design.value(of: $0) }
        return d.count == 3 ? SIMD3(d[0], d[1], d[2]) : nil
    }

    private static func coordinate(_ v: Double) -> String {
        let r = (v * 1000).rounded() / 1000
        return r == r.rounded() ? String(Int(r)) : String(r)
    }

    /// `solid.<kind>` for a new primitive with the panel's values.
    private var primitiveParams: [String: Any] {
        var p: [String: Any] = ["operation": operation.rawValue, placeKey: placeArg]
        for i in newInputs { p[i.param] = values[i.param] ?? i.expression }
        return p
    }

    /// The view shows the primitive see-through at its placement, with a drag handle; dragging
    /// writes the placement back.
    private func updateMover() {
        guard kind.isPrimitive, !draggingShape else { return }
        guard let point = placePoint, let shape = ghostShape else { design.mover = nil; return }
        design.mover = Mover(point: point, shape: shape) { p, ended in
            draggingShape = !ended
            place = [Self.coordinate(p.x), Self.coordinate(p.y), Self.coordinate(p.z)]
        }
    }

    /// The primitive's sizes in mm (numbers, or a parameter's value), or nil while one isn't.
    private var ghostShape: Mover.Shape? {
        // An edit's inputs are `dN` parameters: name each size by its label (or, failing that,
        // by its place in the order a new one lists them).
        let keys = newInputs.map(\.param)
        var sizes: [String: Double] = [:]
        for (n, i) in primitiveInputs.enumerated() {
            guard let v = design.value(of: values[i.param] ?? i.expression) else { return nil }
            let label = i.label.lowercased()
            let key = keys.contains(i.param) ? i.param
                : label.contains("top") ? "top_radius" : label.contains("major") ? "major" : label.contains("minor") ? "minor"
                : ["length", "width", "height", "radius"].first { label.contains($0) } ?? (n < keys.count ? keys[n] : i.param)
            sizes[key] = v
        }
        return Mover.Shape(kind: kind.rawValue.lowercased(), sizes: sizes, cut: operation == .cut)
    }



    // MARK: Extrude

    @ViewBuilder private var extrudeForm: some View {
        operationPicker
        if !isEdit && sketchNames.count > 1 {
            menu("Sketch", Binding(get: { ext.sketch ?? sketchNames.last ?? "" }, set: { chooseSketch($0) }), sketchNames, \.self)
        }
        profilesSection

        // What else is picked in the view (the slot faces below show selected too, in their slots).
        if design.selection.contains(where: { !inSlot($0) }) {
            HStack {
                section("Selected")
                Spacer()
                Button("Clear") { Task { await design.select(design.selection.filter(inSlot)) } }
                    .font(.footnote.weight(.semibold)).tint(Theme.accent)
            }
            PickList(design: design, exclude: inSlot)
        }

        menu("Direction", $ext.sides, Options.Sides.allCases, \.label)
        menu("End", $ext.end, Options.End.allCases, \.label)
        switch ext.end {
        case .distance: field(ext.sides == .symmetric ? "Total" : "Distance", text: $ext.distance)
        case .throughAll: EmptyView()
        case .toFace:
            faceSlot(.toFace, point: ext.toFace, empty: "Face to extrude to")
            field("Offset", text: $ext.toOffset, placeholder: "0 (past the face)")
        }
        if ext.sides == .two {
            field("Side 2", text: $ext.distance2)
        }

        menu("Start", $ext.start, Options.Start.allCases, \.label)
        switch ext.start {
        case .sketch: EmptyView()
        case .offset: field("Offset", text: $ext.startOffset)
        case .fromFace: faceSlot(.fromFace, point: ext.fromFace, empty: "Face to start from")
        }

        section("Shape")
        field("Taper", text: $ext.taper, placeholder: "none, e.g. 5 deg")
        Toggle("Thin wall", isOn: $ext.thin.animation(.snappy))
            .font(.subheadline)
            .disabled(isEdit && original?.thin == false)
        if isEdit && original?.thin == false {
            Text("A thin wall can be chosen when the extrude is made.").font(.caption).foregroundStyle(.secondary)
        }
        if ext.thin {
            field("Thickness", text: $ext.thickness)
            menu("Wall side", $ext.thinSide, Options.ThinSide.allCases, \.label)
            if ext.thinSide == .two_sides { field("Outside", text: $ext.thickness2) }
        }
        if let missing = ext.missing {
            Text(missing).font(.footnote).foregroundStyle(Theme.conflict)
        }
    }

    // MARK: Extrude profiles

    /// Sketches an extrude can use: those built now (before the rollback bar).
    private var sketchNames: [String] { design.features.filter { $0.isSketch && !$0.rolledBack }.map(\.name) }

    private func chooseSketch(_ name: String) {
        guard name != ext.sketch else { return }
        ext.profiles = []
        ext.sketch = name
        Task { await design.loadRegions(sketch: name) }
    }

    /// The sketch's regions: tap to pick (also in the view, where they are drawn on its plane).
    @ViewBuilder private var profilesSection: some View {
        if let pick = design.regionPick, !pick.regions.isEmpty {
            HStack {
                section("Profiles")
                Spacer()
                if !pick.chosen.isEmpty {
                    Button("Use all") { design.regionPick?.chosen = [] }
                        .font(.footnote.weight(.semibold)).tint(Theme.accent)
                }
            }
            VStack(spacing: 4) {
                ForEach(pick.regions.prefix(12)) { r in
                    let on = pick.chosen.contains(r.index)
                    Button { design.toggleRegion(r.index) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16)).foregroundStyle(on ? Color.blue : Color.cyan)
                            Text("Region \(r.index + 1)").font(.subheadline.weight(.medium))
                            Spacer(minLength: 4)
                            Text(String(format: "%.0f mm²", r.area)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8).frame(minHeight: 34).contentShape(.rect)
                        .background(on ? Color.blue.opacity(0.1) : Color.primary.opacity(0.05),
                                    in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
                    }
                    .tint(.primary)
                    .accessibilityValue(on ? "Picked" : "Not picked")
                }
            }
            Text(ext.thin ? "A thin wall follows the sketch's curves, not its regions."
                 : pick.chosen.isEmpty ? "Tap regions in the view or here to extrude only those. None picked: the whole sketch."
                 : pick.regions.count > 12 ? "\(pick.chosen.count) of \(pick.regions.count) regions picked (tap more in the view)."
                 : "\(pick.chosen.count) of \(pick.regions.count) regions picked.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// A face slot: the picked face with ✕, or a button that arms picking it in the viewport.
    @ViewBuilder private func faceSlot(_ slot: Slot, point: SIMD3<Double>?, empty: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "square.fill").font(.system(size: 10, weight: .bold))
                .foregroundStyle(point == nil ? Color.secondary : Theme.selected).frame(width: 16)
            if let p = point {
                Text(String(format: "Face at %.1f, %.1f, %.1f", p.x, p.y, p.z)).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Button { set(slot, nil) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 17)).symbolRenderingMode(.hierarchical)
                        .frame(width: 30, height: 30).contentShape(.rect)
                }
                .tint(.secondary)
                .accessibilityLabel("Remove face")
            } else {
                Text(picking == slot ? "Tap a face in the view…" : empty)
                    .font(.subheadline).foregroundStyle(picking == slot ? Theme.accent : .secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button(picking == slot ? "Cancel" : "Pick") {
                    if picking == slot { picking = nil } else {
                        picking = slot
                        Task { await design.toggle(nil) }
                    }
                }
                .font(.subheadline.weight(.semibold))
                .tint(Theme.accent)
                .padding(.trailing, 6)
            }
        }
        .padding(.leading, 8)
        .frame(minHeight: 34)
        .background((point == nil ? Color.primary.opacity(0.05) : Theme.selected.opacity(0.1)),
                    in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
        .overlay {
            if picking == slot {
                RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous).strokeBorder(Theme.accent, lineWidth: 1.5)
            }
        }
    }

    private func set(_ slot: Slot, _ p: SIMD3<Double>?) {
        switch slot {
        case .toFace: ext.toFace = p
        case .fromFace: ext.fromFace = p
        }
    }

    /// While a slot is armed, the next face tapped goes into it (and out of the selection).
    private func takePick(old: [DesignModel.Pick], new: [DesignModel.Pick]) {
        guard let slot = picking, let face = new.first(where: { $0.kind == .face && !old.contains($0) }) else { return }
        set(slot, SIMD3(Double(face.point.x), Double(face.point.y), Double(face.point.z)))
        picking = nil
    }

    // MARK: Pieces

    private var operationPicker: some View {
        menu("Operation", $operation, DesignModel.Operation.allCases, \.label)
    }

    /// A choice as one row: its name on the left, the current option as a pop-up menu on the right.
    private func menu<T: Hashable>(_ title: String, _ selection: Binding<T>, _ options: [T], _ label: KeyPath<T, String>) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            Picker(title, selection: selection) {
                ForEach(options, id: \.self) { Text($0[keyPath: label]).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(.primary)
            .fixedSize()   // the option on one line
        }
        .padding(.leading, 12).padding(.trailing, 2)
        .frame(minHeight: 40)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase).padding(.top, 2)
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String = "mm or expression", invalid: Bool = false) -> some View {
        let angle = placeholder.contains("deg")
        return HStack {
            Text(label).font(.subheadline).foregroundStyle(invalid ? Theme.conflict : .secondary)
            HStack(spacing: 6) {
                TextField(placeholder, text: text)
                    .font(.body.monospaced())
                    .foregroundStyle(invalid ? Theme.conflict : .primary)
                    .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onSubmit(apply)
                // What an expression comes to, e.g. `bl+2*clr` → = 62 mm.
                ExpressionValue(design: design, text: text.wrappedValue, kind: angle ? "angle" : "length")
            }
            .panelField()
            .overlay {
                if invalid {
                    RoundedRectangle(cornerRadius: PanelField.radius, style: .continuous).strokeBorder(Theme.conflict, lineWidth: 1.5)
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: invalid)
    }

    /// The values don't build (the preview or Apply failed, or the edited feature fails).
    private var invalid: Bool {
        if isEdit && definition == nil { return false }
        if failure != nil || design.previewError != nil { return true }
        if let editing, design.previewing, let f = design.features.first(where: { $0.id == editing.id }) { return f.failed }
        return false
    }

    /// Fillet, chamfer, edge flange or hem: works on edges the panel lists.
    private var roundsEdges: Bool { kind == .fillet || kind == .chamfer || kind == .edgeFlange || kind == .hem }

    private var fieldLabel: String {
        switch kind {
        case .extrude: "Distance"; case .revolve: "Angle"; case .fillet: "Radius"; case .chamfer: "Distance"; case .shell: "Thickness"
        case .box, .cylinder, .sphere, .cone, .torus, .baseFlange, .edgeFlange, .hem: "Size"
        }
    }
    private var faces: Int { design.selection.filter { $0.kind == .face }.count }

    private var ready: Bool {
        if kind == .extrude { return (!isEdit || definition != nil) && ext.missing == nil }
        if kind.isPrimitive {
            return (!isEdit || definition != nil) && primitiveInputs.allSatisfy { !Options.blank(values[$0.param] ?? "") }
                && place.allSatisfy { !Options.blank($0) }
        }
        if kind == .baseFlange {
            let filled = rule.map { ![$0.thickness, $0.bendRadius, $0.kFactor].contains(where: Options.blank) } ?? true
            return (isEdit ? definition != nil : ext.sketch != nil) && filled
        }
        if kind.isSheet { return (!isEdit || definition != nil) && sheetInputs.allSatisfy { !Options.blank(values[$0.param] ?? "") } }
        if isEdit { return definition != nil && values.values.allSatisfy { !Options.blank($0) } }
        return !Options.blank(value)
    }

    private var needsPick: Bool {
        switch kind {
        case .fillet, .chamfer, .edgeFlange, .hem: edgePoints.isEmpty
        case .shell: !isEdit && faces == 0
        default: false
        }
    }

    // MARK: Load / apply

    private func load() async {
        name = editing?.name ?? ""
        if kind == .baseFlange, editing == nil {
            rule = await design.sheetRule()
            originalRule = rule
        }
        guard let editing else {
            switch kind {
            case .extrude: break
            case .revolve: value = "360 deg"
            case .fillet: value = "2"
            case .chamfer: value = "1"
            case .shell: value = "2"
            case .baseFlange: ext.sketch = sketchNames.last
            case .edgeFlange, .hem: for i in newSheetInputs { values[i.param] = i.expression }
            case .box, .cylinder, .sphere, .cone, .torus:
                for i in newInputs { values[i.param] = i.expression }
                operation = .new
                // On the picked face, if there is one; else at the origin.
                if let face = design.selection.first(where: { $0.kind == .face }) {
                    place = [face.point.x, face.point.y, face.point.z].map { Self.coordinate(Double($0)) }
                }
            }
            // A fillet or chamfer starts on the selected edges, held as points (the preview clears
            // the selection); a shell works on the selection, which a rebuilt preview would clear.
            baseIDs = Set(design.features.map(\.id))
            if kind == .extrude, let from = design.pendingExtrude {
                // Opened from the sketcher's Extrude: that sketch, with the regions picked there.
                design.pendingExtrude = nil
                ext.sketch = from.sketch
                ext.profiles = await design.loadRegions(sketch: from.sketch, chosen: from.profiles)?.chosen ?? []
            } else if kind == .extrude, let last = sketchNames.last {
                ext.sketch = last
                await design.loadRegions(sketch: last)
            }
            if roundsEdges {
                edgePoints = design.selection.filter { $0.kind == .edge }.map { SIMD3(Double($0.point.x), Double($0.point.y), Double($0.point.z)) }
            }
            if kind != .shell {
                await design.beginPreview()
                schedulePreview(now: true)
            }
            return
        }
        guard let d = await design.definition(of: editing) else { failure = "Couldn't read \(editing.name)."; return }
        for i in d.inputs { values[i.param] = i.expression }
        operation = .init(stored: d.operation)
        if kind == .extrude {
            var (o, p) = Self.options(from: d)
            o.operation = operation
            if let sketch = d.raw["sketch"] as? Int, let pick = await design.loadRegions(sketch: sketch) {
                o.profiles = pick.indices(stored: d.raw["profiles"])
                design.regionPick?.chosen = o.profiles
            }
            ext = o
            original = o
            params = p
        }
        edgePoints = d.edges
        if kind.isSheet {
            sheet = SheetOptions(flip: d.raw["flip"] as? Bool ?? false, position: (d.raw["position"] as? String ?? "inside").lowercased(),
                                 heightFrom: (d.raw["height_from"] as? String ?? "outer").lowercased())
            if sheet.position == "bend_outside" { sheet.position = "outside" }
            originalSheet = sheet
            if kind == .baseFlange {
                rule = await design.sheetRule(named: d.raw["rule"] as? String)
                originalRule = rule
            }
        }
        if kind.isPrimitive {
            let stored = (d.raw[placeKey] as? [Any] ?? []).map { v -> String in
                if let n = v as? NSNumber { return Self.coordinate(n.doubleValue) }
                return Self.string(v) ?? "0"
            }
            if stored.count == 3 { place = stored; originalPlace = stored }
        }
        definition = d
        if !kind.isPrimitive { await design.focus(editing) }
        await design.beginPreview()
        selectSlotFaces()
        if kind.isPrimitive { schedulePreview(now: true); updateMover() }
    }

    /// An extrude's to / from faces, selected in the view (again after each preview rebuild,
    /// which clears the selection).
    private func selectSlotFaces() {
        guard kind == .extrude else { return }
        let pts = slotFaces
        guard !pts.isEmpty else { return }
        Task { await design.selectFaces(at: pts) }
    }

    private var slotFaces: [SIMD3<Double>] {
        [ext.end == .toFace ? ext.toFace : nil, ext.start == .fromFace ? ext.fromFace : nil].compactMap { $0 }
    }

    /// A pick that is one of the slot faces (shown in its slot, not again under Selected).
    private func inSlot(_ p: DesignModel.Pick) -> Bool {
        p.kind == .face && slotFaces.contains { simd_distance(SIMD3(Float($0.x), Float($0.y), Float($0.z)), p.point) < 1e-3 }
    }

    /// Edges tapped in the view join the fillet's list (the selection is only the way in: it is
    /// cleared again, and every preview rebuild would clear it anyway).
    private func takeEdges(old: [DesignModel.Pick], new: [DesignModel.Pick]) {
        guard roundsEdges, !new.isEmpty else { return }
        var changed = false
        for e in new where e.kind == .edge && !old.contains(e) {
            let p = SIMD3(Double(e.point.x), Double(e.point.y), Double(e.point.z))
            if let i = edgePoints.firstIndex(where: { simd_distance($0, p) < 0.5 }) { edgePoints.remove(at: i) } else { edgePoints.append(p) }
            changed = true
        }
        Task { await design.select([]) }
        if changed { schedulePreview(now: true) }
    }

    /// Tint the faces a new fillet's preview makes (an edit's are tinted from the start).
    private func focusNewFeature() {
        guard roundsEdges, !isEdit, design.previewing else { return }
        let made = design.features.last { !baseIDs.contains($0.id) }
        guard made?.id != design.focusFeature?.id else { return }
        Task { await design.focus(made) }
    }

    /// Show the panel's values in the view, a moment after the last change.
    private func schedulePreview(now: Bool = false) {
        guard design.previewing, !busy else { return }
        if !isEdit || definition != nil { failure = nil }
        previewTask?.cancel()
        previewTask = Task {
            if !now { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            if let change = previewChange() { await design.preview(change) } else { await design.previewOriginal() }
        }
    }

    /// The engine commands that make the panel's current values, or nil while they are incomplete.
    private func previewChange() -> (() async -> String?)? {
        guard ready, !needsPick else { return nil }
        let design = design
        if kind.isPrimitive {
            // The model leaves the shape out while its panel is open (an edited one is suppressed);
            // the view draws it see-through instead.
            guard let editing else { return nil }
            let name = editing.name
            return { await design.previewCommand("timeline.suppress", ["feature": name, "suppressed": true]) }
        }
        if let editing, let definition {
            let (inputs, set) = editChanges(definition)
            let rules = ruleChange
            if inputs.isEmpty && set.isEmpty && rules.isEmpty { return nil }
            return {
                if let e = await design.applyEdit(editing, inputs: inputs, set: set) { return e }
                return await design.previewCommands(rules)
            }
        }
        if kind.isSheet {
            let commands = sheetCommands
            return { await design.previewCommands(commands) }
        }
        var o = ext
        o.operation = operation
        switch kind {
        case .extrude: return { await design.previewCommand("solid.extrude", o.params) }
        case .revolve:
            let p: [String: Any] = ["angle": value, "axis": axis, "operation": operation.rawValue]
            return { await design.previewCommand("solid.revolve", p) }
        case .fillet, .chamfer:
            let (command, p) = roundCommand
            return { await design.previewCommand(command, p) }
        case .box, .cylinder, .sphere, .cone, .torus:
            let (command, p) = (kind.command, primitiveParams)
            return { await design.previewCommand(command, p) }
        default: return nil
        }
    }

    /// What changes an edited feature from its stored definition to the panel's values.
    private func editChanges(_ definition: DesignModel.Definition) -> (inputs: [String: String], set: [String: Any]) {
        if kind == .extrude, let original {
            var o = ext
            o.operation = operation
            return Self.changes(from: original, to: o, params: params, definition: definition)
        }
        let changed = definition.inputs.reduce(into: [String: String]()) { out, i in
            if let v = values[i.param], v != i.expression { out[i.param] = v }
        }
        var set: [String: Any] = [:]
        if kind == .revolve || kind.isPrimitive, operation.stored != definition.operation { set["operation"] = operation.stored }
        if kind.isPrimitive, let originalPlace, place != originalPlace { set[placeKey] = placeArg }
        if kind.isSheet {
            if sheet.flip != originalSheet.flip { set["flip"] = sheet.flip }
            if kind == .edgeFlange {
                if sheet.position != originalSheet.position { set["position"] = sheet.position }
                if sheet.heightFrom != originalSheet.heightFrom { set["height_from"] = sheet.heightFrom }
            }
        }
        if roundsEdges {
            let pts = edgePoints
            if Set(pts.map { [$0.x, $0.y, $0.z] }) != Set(definition.edges.map { [$0.x, $0.y, $0.z] }) {
                set["edges"] = pts.map { [$0.x, $0.y, $0.z] }
            }
        }
        return (changed, set)
    }

    private func cancel() {
        picking = nil
        previewTask?.cancel()
        Task { await design.endPreview() }
        close()
    }

    private func apply() {
        guard ready, !needsPick, !busy else { return }
        busy = true
        previewTask?.cancel()
        let round = roundCommand
        let primitive = (kind.command, primitiveParams)
        let edit = editing.flatMap { f in definition.map { (f, editChanges($0)) } }
        let (sheetCommands, ruleChange) = (sheetCommands, ruleChange)
        var o = ext
        o.operation = operation
        let (kind, value, axis, operation, design, newName, baseIDs) = (kind, value, axis, operation, design, newName, baseIDs)
        Task {
            // Back to the design as the panel found it, then the change once (one undo step).
            let ok = await design.endPreview {
                var ok = true
                if let e = edit {
                    if !(e.1.inputs.isEmpty && e.1.set.isEmpty) { ok = await design.edit(e.0, inputs: e.1.inputs, set: e.1.set) }
                    if ok && !ruleChange.isEmpty { ok = await design.run(ruleChange) }
                } else {
                    switch kind {
                    case .extrude: ok = await design.extrude(o)
                    case .revolve: ok = await design.revolve(angle: value, axis: axis, operation: operation)
                    case .fillet, .chamfer: ok = await design.run(round.0, round.1)
                    case .shell: ok = await design.shell(thickness: value)
                    case .box, .cylinder, .sphere, .cone, .torus: ok = await design.run(primitive.0, primitive.1)
                    case .baseFlange, .edgeFlange, .hem: ok = await design.run(sheetCommands)
                    }
                }
                // Then the new name, on the edited step or the one just made.
                if ok, let newName, let f = edit?.0 ?? design.features.last(where: { !baseIDs.contains($0.id) }) {
                    await design.renameFeature(f, to: newName)
                }
                return ok
            }
            busy = false
            if ok { close() } else { failure = design.error }
        }
    }

    /// A new fillet or chamfer on the panel's edges.
    private var roundCommand: (String, [String: Any]) {
        let edges = edgePoints.map { [$0.x, $0.y, $0.z] }
        return kind == .chamfer ? ("solid.chamfer", ["edges": edges, "distance": value])
                                : ("solid.fillet", ["edges": edges, "radius": value])
    }

    // MARK: Extrude definition ↔ options

    /// The extent and thin fields that hold expressions.
    private static let extentExprs = ["distance", "distance2", "start_offset", "taper", "to_offset"]
    private static let thinExprs = ["thickness", "thickness2"]

    private static func string(_ v: Any?) -> String? {
        switch v {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: nil
        }
    }

    private static func point(_ v: Any?) -> SIMD3<Double>? {
        if let a = v as? [Double], a.count == 3 { return SIMD3(a[0], a[1], a[2]) }
        if let d = v as? [String: Any] {
            if let p = point(d["point"] ?? d["face"]) { return p }
            if let x = d["x"] as? Double, let y = d["y"] as? Double, let z = d["z"] as? Double { return SIMD3(x, y, z) }
        }
        return nil
    }

    /// An extrude's stored definition as panel options, and which parameter each expression
    /// field lives in (`timeline.inspect` puts each one in a `dN` input).
    static func options(from d: DesignModel.Definition) -> (Options, [String: String]) {
        let extent = d.raw["extent"] as? [String: Any] ?? [:]
        let thin = d.raw["thin"] as? [String: Any]
        var params: [String: String] = [:]
        func expr(_ obj: [String: Any]?, _ key: String, label: String) -> String? {
            guard let raw = string(obj?[key]) else { return nil }
            if let input = d.inputs.first(where: { $0.param == raw }) ?? d.inputs.first(where: { $0.label.lowercased() == label }) {
                params[key] = input.param
                return input.expression
            }
            return raw
        }
        var o = Options()
        o.distance = expr(extent, "distance", label: "distance") ?? o.distance
        switch (extent["direction"] as? String)?.lowercased() {
        case "negative", "reverse", "flip": o.sides = .flipped
        case "symmetric": o.sides = .symmetric
        default: o.sides = .one
        }
        if let d2 = expr(extent, "distance2", label: "distance 2") { o.distance2 = d2; if o.sides == .one { o.sides = .two } }
        if extent["through_all"] as? Bool == true { o.end = .throughAll }
        if let to = point(extent["to"]) { o.end = .toFace; o.toFace = to }
        o.toOffset = expr(extent, "to_offset", label: "to offset") ?? ""
        if let s = expr(extent, "start_offset", label: "start offset") { o.start = .offset; o.startOffset = s }
        if let from = point(extent["from"]) { o.start = .fromFace; o.fromFace = from }
        o.taper = expr(extent, "taper", label: "taper angle") ?? ""
        if let thin {
            o.thin = true
            o.thickness = expr(thin, "thickness", label: "thickness") ?? o.thickness
            o.thinSide = Options.ThinSide(rawValue: (thin["side"] as? String) ?? "center") ?? .center
            o.thickness2 = expr(thin, "thickness2", label: "thickness 2") ?? o.thickness2
        }
        return (o, params)
    }

    /// What `DesignModel.edit` needs to turn `a` into `b`: changed expressions that live in a
    /// parameter go through `parameters.change`; the rest (and structure) through `timeline.edit`.
    static func changes(from a: Options, to b: Options, params: [String: String], definition: DesignModel.Definition)
        -> (inputs: [String: String], set: [String: Any]) {
        var inputs: [String: String] = [:]
        var extent: [String: Any] = [:]
        var thin: [String: Any] = [:]
        var set: [String: Any] = [:]

        /// An expression field that is `on` in `b` with value `new` (was `old`, `wasOn`).
        func expr(_ key: String, on: Bool, wasOn: Bool, old: String, new: String, into obj: inout [String: Any], required: Bool = false) {
            let new = new.trimmingCharacters(in: .whitespaces)
            if on && !new.isEmpty {
                guard !wasOn || new != old else { return }
                if wasOn, let param = params[key] { inputs[param] = new } else { obj[key] = new }
            } else if wasOn && !required {
                obj[key] = NSNull()
            }
        }

        if b.operation != a.operation { set["operation"] = b.operation.stored }
        if b.profiles != a.profiles {
            set["profiles"] = b.profiles.isEmpty ? ["type": "all"] as [String: Any] : ["type": "indices", "indices": b.profiles.sorted()]
        }
        if b.sides.direction != a.sides.direction { extent["direction"] = b.sides.direction }
        expr("distance", on: b.end == .distance, wasOn: true, old: a.distance, new: b.distance, into: &extent, required: true)
        expr("distance2", on: b.sides == .two, wasOn: a.sides == .two, old: a.distance2, new: b.distance2, into: &extent)
        if (b.end == .throughAll) != (a.end == .throughAll) { extent["through_all"] = b.end == .throughAll }
        let to = b.end == .toFace ? b.toFace : nil, oldTo = a.end == .toFace ? a.toFace : nil
        if to != oldTo { extent["to"] = to.map { [$0.x, $0.y, $0.z] as Any } ?? NSNull() }
        expr("to_offset", on: b.end == .toFace, wasOn: a.end == .toFace && !Options.blank(a.toOffset), old: a.toOffset, new: b.toOffset, into: &extent)
        expr("start_offset", on: b.start == .offset, wasOn: a.start == .offset, old: a.startOffset, new: b.startOffset, into: &extent)
        let from = b.start == .fromFace ? b.fromFace : nil, oldFrom = a.start == .fromFace ? a.fromFace : nil
        if from != oldFrom { extent["from"] = from.map { [$0.x, $0.y, $0.z] as Any } ?? NSNull() }
        expr("taper", on: true, wasOn: !Options.blank(a.taper), old: a.taper, new: b.taper, into: &extent)

        if a.thin && !b.thin {
            set["thin"] = NSNull()
        } else if b.thin {
            expr("thickness", on: true, wasOn: true, old: a.thickness, new: b.thickness, into: &thin, required: true)
            if b.thinSide != a.thinSide { thin["side"] = b.thinSide.rawValue }
            expr("thickness2", on: b.thinSide == .two_sides, wasOn: a.thinSide == .two_sides, old: a.thickness2, new: b.thickness2, into: &thin)
            if !thin.isEmpty { set["thin"] = thin }
        }
        if !extent.isEmpty { set["extent"] = extent }
        return (inputs, set)
    }
}

/// A small blue dot before the text (the colour of the affected-faces tint).
private struct TintedDotLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(Color.blue.opacity(0.5)).frame(width: 9, height: 9)
            configuration.title
        }
    }
}

/// A fillet's or chamfer's stored edge, shown like a picked edge but without ✕ (they change
/// through "Change edges").
private struct StoredEdgeRow: View {
    let point: SIMD3<Double>
    var remove: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.diagonal").font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.selection(.edge)).frame(width: 16)
            Text(String(format: "Edge at %.1f, %.1f, %.1f", point.x, point.y, point.z))
                .font(.subheadline.weight(.medium)).lineLimit(1)
            Spacer(minLength: 0)
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 17)).symbolRenderingMode(.hierarchical)
                        .frame(width: 30, height: 30).contentShape(.rect)
                }
                .tint(.secondary)
                .accessibilityLabel("Remove edge")
            }
        }
        .padding(.leading, 8).padding(.trailing, remove == nil ? 8 : 0)
        .frame(minHeight: 34)
        .background(Theme.selection(.edge).opacity(0.1), in: .rect(cornerRadius: Theme.rowRadius, style: .continuous))
    }
}


/// The rounded input box the panels use: semi-transparent black on dark glass, white on light.
struct PanelField: ViewModifier {
    static let radius: CGFloat = 10
    var height: CGFloat = 36
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .frame(minHeight: height)
            .background(scheme == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.8),
                        in: .rect(cornerRadius: Self.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(.primary.opacity(0.08)))
    }
}

extension View {
    func panelField(height: CGFloat = 36) -> some View { modifier(PanelField(height: height)) }
}

/// What a field's expression comes to (`= 62 mm`), shown only when it isn't a plain number.
struct ExpressionValue: View {
    let design: DesignModel
    let text: String
    var kind = "length"
    @State private var value: Double?

    private var isExpression: Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && Double(t) == nil
    }

    var body: some View {
        // Always a view (an empty Text when there's nothing to show), so the task runs.
        let shown = isExpression ? value : nil
        Text(shown.map { "= \(Self.format($0)) \(kind == "angle" ? "°" : "mm")" } ?? "")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            .fixedSize()
            .task(id: "\(text)|\(design.parametersVersion)") {
            guard isExpression else { value = nil; return }
            try? await Task.sleep(for: .milliseconds(200))   // while typing, only the last one
            guard !Task.isCancelled else { return }
            value = await design.evaluate(text, kind: kind)
        }
    }

    static func format(_ v: Double) -> String {
        let r = (v * 100).rounded() / 100
        return r == r.rounded() ? String(Int(r)) : String(r)
    }
}

private extension String {
    /// An edge flange's `position` in words (where the bend starts, relative to the picked edge).
    var positionLabel: String {
        switch self {
        case "inside": "Inside the edge"; case "outside": "Bend outside"; case "middle": "Half-way"
        case "material_outside": "Material outside"; default: "Tangent to the edge"
        }
    }
    /// An edge flange's `height_from` in words.
    var heightLabel: String {
        switch self { case "outer": "Outer corner"; case "inner": "Inner corner"; default: "Tangent to the bend" }
    }
}
