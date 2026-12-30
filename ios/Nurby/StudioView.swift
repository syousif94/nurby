import SwiftUI
import UIKit

/// The part studio: a full-bleed 3D viewport, the CAD operations (or sketch tools) floating at
/// the bottom, and one sidebar on the right: the editor (features / parameters, or a feature's
/// panel) above the agent (transcript + composer), each a fixed 80% of the height (the sidebar
/// scrolls; not resizable); drag the sidebar's left edge sideways to put it away, and pull it back from the right edge. When the window is taller than wide (iPad or iPhone Duo held upright) the
/// editor and agent sit in a row along the bottom instead, under the tools: the gap between them
/// drags to resize them (40–70% of the screen each, 80–95% on a small screen; the row scrolls when they don't fit), and
/// their top edge drags to resize, or down to put them away; the tools above them drag the same
/// way. What is selected shows beside the tools there (top left with the side sidebar). Pen markup freezes the view and draws on it; draw mode (`DrawMode.swift`) draws on the live view.
/// On the Mac (window wider than tall, `split`) the editor is on the left, from the top of the window down to the
/// tools, which sit centred along the bottom; it hides, and its inner edge drags to set its width. The agent is a
/// Chat button in the bottom right corner that grows into the chat (`HoverChat`).
struct StudioView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    let design: DesignModel
    let agent: AgentSession
    var goHome: () -> Void
    var openSettings: () -> Void
    @State private var showSidebar = true
    /// The Mac's chat (`HoverChat`): open, and held open after the pointer leaves.
    @State private var chatOpen = false
    /// The bottom dock's panel it opens on and comes back to: the editor, or the chat for a new design.
    @State private var dockHome = 1
    @State private var chatPinned = false
    /// The Mac's panel widths, set by dragging their edges.
    @AppStorage("macDrawerWidth") private var drawerWidth = 300.0
    @AppStorage("macChatWidth") private var chatWidth = 480.0
    @State private var widthStart: Double?
    @State private var drawerTab: DrawerTab = .features
    @State private var draft = ""
    @State private var sketcher = SketchController()
    @State private var panel: FeatureKind?
    /// The sheet's flat pattern is open in the editor (`FlatPatternPanel`).
    @State private var flatPattern = false
    @State private var editingFeature: DesignModel.Feature?
    @State private var images: [UIImage] = []
    @State private var viewport = ViewportHandle()
    @State private var markupBase: UIImage?
    /// Draw mode (`DrawMode.swift`): the orange pen is on, over the view.
    @State private var drawing = false
    @State private var pen = DrawController()
    /// The layout when drawing began: the view isn't framed again under the strokes when it changes.
    @State private var drawLayout = 0
    /// The side sidebar's scroll: down to the agent once a drawing is sent.
    @State private var sidebarScroll = ScrollPosition(edge: .top)
    /// The pictures among `images` that came from draw mode, and where their strokes are in the model.
    @State private var drawings: [(image: UIImage, note: String)] = []
    /// Leaving a sketch that has changed (✕, back, a tap on the sidebar): save the changes,
    /// discard them or stay. `afterLeaving` runs once it is saved or discarded (e.g. go home).
    @State private var askLeaveSketch = false
    /// When the open sketch opened: the second click of a double-click on its row lands on the sidebar's
    /// sketch lock, which would close the sketch again straight away.
    @State private var sketchOpened = Date.distantPast
    @State private var afterLeaving: (() -> Void)?
    @FocusState private var composerFocused: Bool
    /// Each stacked side panel is a fixed 80% of the sidebar's height (not resizable); together
    /// they are taller than it, so the sidebar scrolls.
    private let sidePanelShare: CGFloat = 0.8
    /// Live sideways drag of the sidebar (points, + = towards the right edge).
    @State private var slide: CGFloat = 0
    /// The studio's size (decides side or bottom panels).
    @State private var screen: CGSize = .zero
    /// The size that decides side or bottom panels. The keyboard shortens `screen` (an upright
    /// iPad drops below its width), which would flip the layout mid-tap and rebuild the field being
    /// typed in, dismissing the keyboard; so a drop in height alone only counts once it isn't the keyboard.
    @State private var layoutSize: CGSize = .zero
    /// The bottom panels' share of the screen height.
    @AppStorage("dockSplit") private var dockShare = 0.42
    @State private var dockStart: Double?
    /// Live downward drag of the bottom panels (points, + = towards the bottom edge).
    @State private var dockDrag: CGFloat = 0
    /// The screen's safe-area insets: a hidden panel slides past them too, fully off screen.
    @State private var insets = EdgeInsets()
    /// Which bottom panel the dock's row is scrolled to (0 selected, 1 editor, 2 agent). Starts on
    /// the editor, centred when the Selected panel comes before it.
    /// Where the bottom panels' row is scrolled to (set through `showDock`).
    @State private var dockScroll = ScrollPosition(idType: Int.self)
    /// The axis a drag on the tools locked to (only up/down resizes the bottom panels).
    @State private var toolsAxis: Axis?
    /// A drag on the tools is under way; resets by itself if the system takes the touch away.
    @GestureState private var toolsDragging = false
    /// The bottom panels are paging sideways: a pill above the tools shows they drag up and down.
    @State private var keyboardUp = false
    /// Where the keyboard last said it would be (screen coordinates).
    @State private var keyboardFrame: CGRect = .zero
    /// The selection beside the tools (panels along the bottom) is open to its list; it opens
    /// again for each new selection.
    @State private var selectionExpanded = true

    private var compact: Bool { hSize == .compact }
    /// Too narrow for the sidebar button beside the tools: it sits above them instead.
    private var narrow: Bool { compact || (screen.width > 0 && screen.width < 700) }
    /// The sidebar is put away, so its button shows.
    private var sidebarAway: Bool { docked ? dockOffset > 0 : split ? !showSidebar : sidebarOffset > 0 }
    /// The agent shrinks to its composer while editing, but only in the side sidebar, where it is
    /// stacked under the editor and the two share the height. Along the bottom the panels sit side
    /// by side (or on their own pages), so the chat keeps its full height.
    private var agentCollapsed: Bool { editing && !docked && !split }
    #if targetEnvironment(macCatalyst)
    private let mac = true
    #else
    private let mac = false
    #endif
    /// The Mac's layout: editor left (above the bar), the chat growing out of a button bottom right.
    private var split: Bool { mac && !docked && layoutSize.width >= 760 }
    /// The editor's width on the Mac as shown: what was dragged, held to what the window has room for.
    private var drawerW: CGFloat { min(max(drawerWidth, Self.panelWidths.lowerBound), max(screen.width * 0.36, Self.panelWidths.lowerBound)) }
    private static var panelWidths: ClosedRange<Double> { 240...560 }
    /// The width the editor covers in the Mac's layout (0 when put away).
    private var drawerCover: CGFloat { split && showSidebar ? drawerW + margin * 2 : 0 }
    /// The Mac's chat: half the window's height, held to what is above the bar.
    private var chatHeight: CGFloat { min(max((screen.height * 0.5).rounded(), 320), max(screen.height - 14 - 56 - gap - margin, 200)) }
    /// The room right of the editor.
    private var chatRoom: CGFloat { screen.width - max(drawerCover, margin) - margin }
    /// How far what shows just above the middle of the bar moves up: over the open chat, when it reaches that far in.
    private var chatLift: CGFloat {
        let left = screen.width - margin - HoverChat<EmptyView>.shown(chatWidth, max: chatRoom)
        return split && chatOpen && left < screen.width / 2 + 220 ? chatHeight + gap : 0
    }
    /// The window's buttons (close, minimise, zoom) sit over the top left corner on the Mac.
    private let windowButtons: CGFloat = 26
    /// How much of the 3D view's width is open, for framing the part.
    private var viewShare: CGFloat {
        guard split, screen.width > 0 else { return 0.9 }
        return max(0.9 * (screen.width - drawerCover) / (screen.width + drawerCover), 0.2)
    }
    /// A sketch or a feature panel is open: the agent shrinks to its composer.
    private var editing: Bool { design.sketch != nil || panel != nil }
    /// Panels along the bottom, side by side: the window is taller than it is wide.
    private var docked: Bool { layoutSize.height > layoutSize.width }
    /// How far the canvas slides up while typing, so its middle is the middle of what the keyboard
    /// (and the panels along the bottom) leave open. It moves rather than resizes: the 3D view would zoom.
    private var keyboardLift: CGFloat {
        keyboardUp ? max((insets.bottom - (dockVisible > 0 ? toolsBand : 0)) / 2, 0) : 0
    }
    /// Narrowest and widest either bottom panel can be dragged to, as shares of the screen width.
    /// The space between the bottom panels.
    private let dockGap: CGFloat = 16
    /// On a small screen the dock's row starts with a Selected panel that is always there; on a
    /// larger one the selection sits beside the tools instead.
    private var dockSelected: Bool { narrow }
    /// The whole width, past the side insets (the dock ignores them).
    private var fullWidth: CGFloat { screen.width + insets.leading + insets.trailing }
    /// A bottom panel's width in points. On a small screen each takes nearly the whole width, with
    /// just a sliver of its neighbours showing (`dockPeek`); on a larger one the editor and agent
    /// share the width, side by side. Not resizable.
    private func dockWidth(_ i: Int) -> CGFloat {
        narrow ? max((fullWidth - (dockPeek + dockGap) * 2).rounded(), 200) : max(((fullWidth - margin * 2 - dockGap) / 2).rounded(.down), 200)
    }
    private let dockPeek: CGFloat = 10
    /// Scrolls the bottom panels' row to a panel (0 Selected, 1 editor, 2 agent), where `DockPaging` rests it.
    private func showDock(_ panel: Int) {
        let frames = dockFrames
        guard docked, let last = frames.last, frames.indices.contains(dockSelected ? panel : panel - 1) else { return }
        let f = frames[dockSelected ? panel : panel - 1]
        let limit = max(last.maxX + margin - fullWidth, 0)
        dockScroll.scrollTo(x: min(max(narrow ? f.midX - fullWidth / 2 : f.minX - margin, 0), limit))
    }
    /// Where each bottom panel sits in the row (it starts `margin` in), for `DockPaging`.
    private var dockFrames: [CGRect] {
        var x = margin
        return (dockSelected ? [0, 1, 2] : [1, 2]).map { i in
            defer { x += dockWidth(i) + dockGap }
            return CGRect(x: x, y: 0, width: dockWidth(i), height: 1)
        }
    }
    private var dockHeight: CGFloat { (screen.height * dockShare).rounded() }
    /// How far down the bottom panels sit: 0 shown, `dockHeight + margin * 2` fully off screen.
    private var dockOffset: CGFloat {
        let off = dockOff
        return min(max((showSidebar ? 0 : off) + dockDrag, 0), off)
    }
    /// How much of the screen's height the bottom panels cover (0 unless docked).
    private var dockVisible: CGFloat { docked ? max(dockHeight + margin - dockOffset, 0) : 0 }
    /// How far the bottom panels move to be wholly off screen (past the safe area and their shadow).
    private var dockOff: CGFloat { dockHeight + margin * 2 + insets.bottom + 16 }
    /// The same for the sidebar, past the right edge (it runs under the right safe area).
    private var sidebarOff: CGFloat { sidebarWidth + margin * 2 + 16 }
    /// The camera's strip down the right side (the closed iPhone Duo held with the camera on the
    /// right; it stays with the status bar hidden). The sidebar runs under it to the screen edge;
    /// only its bottom, the composer, keeps clear of the camera there.
    private var cameraStrip: CGFloat { docked ? 0 : insets.trailing }
    /// The tools' band above the bottom panels.
    private let toolsBand: CGFloat = 70
    private let sidebarWidth: CGFloat = 380
    private let margin: CGFloat = 12
    private let gap: CGFloat = 12
    /// How far right the sidebar sits: 0 shown, `sidebarOff` fully off screen.
    private var sidebarOffset: CGFloat {
        let off = sidebarOff
        return min(max((showSidebar ? 0 : off) + slide, 0), off)
    }

    var body: some View {
        ZStack {
            Theme.ground(scheme).ignoresSafeArea()
                .onAppear(perform: openOnChat)
                .onChange(of: agent.opensOnChat) { openOnChat() }
            ViewportView(meshes: design.meshes, revision: design.revision, selection: design.selection, affected: design.affected,
                         sketch: design.sketch, sketchCenter: sketcher.center, sketchPPM: sketcher.ppm,
                         visibleWidth: viewShare, offscreen: split ? 0 : reserved, offscreenBottom: reservedBottom, layoutKey: drawing ? drawLayout : viewLayout,
                         handle: viewport, onResize: { sketcher.size = $0 },
                         regions: design.sketch == nil ? design.regionPick : nil,
                         onRegion: { design.toggleRegion($0) }, sketches: design.sketches,
                         mover: design.sketch == nil ? design.mover : nil) { pick in
                Task { await design.toggle(pick) }
            }
            .padding(.leading, -reserved)
            .padding(.trailing, -reservedTrailing)
            .padding(.top, -reservedBottom)
            .offset(y: -keyboardLift)   // inside ignoresSafeArea, so the view keeps its full size
            .animation(.easeOut(duration: 0.25), value: keyboardLift)
            .ignoresSafeArea()

            if let sketch = design.sketch {
                ZStack {
                    let references = sketch.references(from: design.sketches)
                    SketchCanvas(sketch: sketch, controller: sketcher, references: references, regions: design.sketchRegions)
                    SketchTouchLayer(controller: sketcher, sketch: sketch, references: references, regions: design.sketchRegions,
                                     commitChain: { pts, closed in
                                         let cons = sketcher.construction
                                         Task { await design.drawTied(pts) { await design.addPolyline(pts.map { $0.arg() }, closed: closed, construction: cons) } }
                                     },
                                     commitRect: { a, b in
                                         let cons = sketcher.construction
                                         Task { await design.drawTied([a, b]) { await design.addRectangle(a.arg(ids: false), b.arg(ids: false), construction: cons) } }
                                     },
                                     commitCircle: { c, r in
                                         let cons = sketcher.construction
                                         Task { await design.drawTied([c]) { await design.addCircle(center: c.arg(), radius: r, construction: cons) } }
                                     },
                                     commitPoint: { p in Task { await design.drawTied([p]) { await design.addPoint(p.arg()) } } },
                                     project: { at, view in
                                         if let pick = viewport.pick(at: at, in: view) { Task { await design.project(pick) } }
                                     },
                                     projectReference: { r in Task { await design.projectSketchCurve(sketch: r.sketchName, curve: r.curve) } })
                }
                .padding(.leading, -reserved)
            .padding(.trailing, -reservedTrailing)
                .padding(.top, -reservedBottom)
                .offset(y: -keyboardLift)   // inside ignoresSafeArea, so the view keeps its full size
                .animation(.easeOut(duration: 0.25), value: keyboardLift)
                .ignoresSafeArea()
            }

            if drawing {
                DrawCanvas(controller: pen)
                    .padding(.leading, -reserved)
                    .padding(.trailing, -reservedTrailing)
                    .padding(.top, -reservedBottom)
                    .offset(y: -keyboardLift)
                    .animation(.easeOut(duration: 0.25), value: keyboardLift)
                    .ignoresSafeArea()
            }

            // The tools, centred in the part of the screen the sidebar leaves (on the Mac, in the
            // middle of the window: the editor and the chat end above them).
            HStack(spacing: 0) {
                VStack {
                    Spacer()
                    // A feature panel shows its own errors.
                    if panel == nil {
                        ErrorToast(design: design, ask: design.sketch == nil ? { askAgent($0) } : nil)
                            .padding(.horizontal, margin)
                            .padding(.bottom, docked ? 14 : 4)   // over the grip above the tools
                            .offset(y: -chatLift)
                    }
                    VStack(alignment: .trailing, spacing: 10) {
                        if narrow && sidebarAway && !split { sidebarButton }
                        HStack(alignment: .bottom, spacing: 10) {
                            tools
                            if !narrow && sidebarAway && !split { sidebarButton }
                        }
                        .animation(.snappy(duration: 0.3), value: showSelectionPill)
                    }
                    .padding(.horizontal, margin)
                    .padding(.bottom, 14 + dockVisible)
                    .simultaneousGesture(toolsDrag, isEnabled: docked)
                    .onChange(of: toolsDragging) { _, on in if !on { releaseTools() } }
                    // While typing to the agent the tools step aside.
                    .opacity(keyboardUp ? 0 : 1)
                    .allowsHitTesting(!keyboardUp)
                    .animation(.easeOut(duration: 0.2), value: keyboardUp)
                }
                .frame(maxWidth: .infinity)
                if !docked && !split { Color.clear.frame(width: max(sidebarWidth + margin * 2 - sidebarOffset - insets.trailing, 0)) }
            }
            // Docked (upright), the side insets are only the camera's strip up top: the tools run
            // along the bottom under it, edge to edge. Beside the sidebar they sit right at the
            // bottom of the screen, in the home indicator's strip, and run to the left edge: a
            // left inset there is the Duo's strip for a camera that sits at its top (or on the
            // other side), never down by the tools.
            .ignoresSafeArea(.container, edges: docked ? .horizontal : [.leading, .bottom])

            if docked { toolsGrip }

            selectionOverlay

            if docked {
                // The whole dock ignores the side insets: on the closed iPhone Duo the camera's
                // strip down the right is a safe-area inset even upright, and a scroll view inside
                // a safe-area-bound parent can't reach past it (it would clip and centre short).
                dock.ignoresSafeArea(.container, edges: .horizontal)
            } else if split {
                // The Mac: the editor down the left side, from the top of the window to the tools (its inner
                // edge drags to set its width; far enough in, to put it away), and the chat bottom right.
                HStack(spacing: 0) {
                    editor
                        .frame(width: drawerW)
                        .overlay(alignment: .trailing) { widthHandle.offset(x: margin + 4) }
                        .padding(EdgeInsets(top: margin, leading: margin, bottom: 14 + 56 + gap, trailing: margin))
                        .offset(x: showSidebar ? 0 : -(drawerW + margin * 2 + 16))
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(.container, edges: [.horizontal, .top])
                hoverChat
            } else {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    sidebar
                        .frame(width: sidebarWidth)
                        .overlay(alignment: .leading) { slideHandle().offset(x: -margin - 6) }
                        .padding(margin)
                        .offset(x: sidebarOffset)
                }
                .ignoresSafeArea(.container, edges: .trailing)   // to the screen edge, past `cameraStrip`
                .overlay(alignment: .trailing) {
                    if sidebarOffset > 0 { slideHandle() }   // pull it back from the right edge
                }
            }

            if let base = markupBase {
                MarkupView(base: base, crop: visibleArea.insetBy(dx: -20, dy: -20)) { marked in
                    if let marked { images.append(marked); revealAgent(); withAnimation { showDock(2) }; composerFocused = true }
                    withAnimation(.easeOut(duration: 0.2)) { markupBase = nil }
                }
                .padding(.leading, -reserved)
            .padding(.trailing, -reservedTrailing)
                .padding(.top, -reservedBottom)
                .transition(.opacity)
            }
        }
        .onChange(of: design.sketch.map { "\($0.id) \($0.name)" }) { _, key in
            sketcher.picked = []; sketcher.regionTaps = []; sketcher.chain = []; sketcher.drag = nil; sketcher.marker = nil; sketcher.anchor = nil
            if key != nil { sketcher.tool = .select; sketchOpened = .now }
            if key != nil { sketcher.fit(design.sketch, in: visibleArea); closePanel() }
        }
        .onChange(of: design.sketch == nil) { _, none in if !none { endDrawing() } }
        // Typing to the agent with something drawn: it goes along with the message.
        .onChange(of: composerFocused) { _, on in if on && drawing && pen.strokes > 0 { attachDrawing() } }
        .onChange(of: images) { _, now in drawings.removeAll { d in !now.contains { $0 === d.image } } }
        .onChange(of: design.selection.isEmpty) { _, empty in if empty { selectionExpanded = true } }
        .onChange(of: design.originIDs) { _, ids in if !ids.isEmpty && panel == nil { drawerTab = .features } }
        .onChange(of: design.sketch, initial: true) { _, sk in sketcher.sketch = sk }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            screen = size
            if size.width != layoutSize.width || size.height >= layoutSize.height {
                layoutSize = size
            } else {
                // Only shorter: the keyboard, unless it is still down a moment later.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if !keyboardUp && screen.height < layoutSize.height { layoutSize = screen }
                }
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
        // Up only while a keyboard really covers part of the screen (a hardware keyboard's small bar
        // or a keyboard left over from before a rotation doesn't count), so the tools never stay hidden.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { keyboardMoved($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { keyboardMoved($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in keyboardUp = false }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // After a rotation the keyboard announces itself again if it is still up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { checkKeyboard() }
        }
        // Over the keyboard: Done puts it away (the panels sit above it).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if keyboardUp { keyboardDone.transition(.opacity.combined(with: .move(edge: .bottom))) }
        }
        .animation(.easeOut(duration: 0.2), value: keyboardUp)
        .alert("Save changes to the sketch?", isPresented: $askLeaveSketch) {
            Button("Save Changes") {
                let then = afterLeaving; afterLeaving = nil
                Task {
                    await design.finishSketch()
                    // Still open: the save was refused (its error shows above the bar).
                    if design.sketch == nil { then?() }
                }
            }
            Button("Discard Changes", role: .destructive) {
                let then = afterLeaving; afterLeaving = nil
                Task { await design.cancelSketch(); if design.sketch == nil { then?() } }
            }
            Button("Cancel", role: .cancel) { afterLeaving = nil }
        } message: {
            Text("This sketch has changes that haven't been saved.")
        }
        // The status bar would take a strip down the side in landscape on some devices (the
        // system decides where it goes; an app can't move it), so the studio hides it and the
        // sidebar runs to the screen edge.
        .statusBarHidden(true)
    }

    /// The strip over the keyboard: a Done button on a light blur of what is behind it.
    private var keyboardDone: some View {
        HStack {
            Button(action: dismissKeyboard) {
                Label("Done", systemImage: "keyboard.chevron.compact.down")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).frame(height: 40)
            }
            .tint(.primary)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel("Hide keyboard")
            Spacer()   // on the left, clear of the agent's send button
        }
        .padding(.horizontal, margin + cameraStrip)
        .padding(.vertical, 6)
        .background {
            Rectangle().fill(.ultraThinMaterial)
                .mask(LinearGradient(colors: [.clear, .black.opacity(0.8), .black], startPoint: .top, endPoint: .bottom))
                .opacity(0.7)
                .allowsHitTesting(false)
        }
    }

    private func dismissKeyboard() {
        composerFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        keyboardUp = false
    }

    private func keyboardMoved(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboardFrame = end
        checkKeyboard()
    }

    /// Whether the last keyboard frame covers a real part of the screen as it is now.
    private func checkKeyboard() {
        let bounds = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds ?? .zero
        let covered = keyboardFrame.intersection(bounds)
        keyboardUp = !covered.isNull && covered.height > 120 && covered.width > bounds.width * 0.4
    }

    /// The operations (or, in a sketch, the sketch tools), with the selection beside them along the bottom.
    @ViewBuilder private var tools: some View {
        if let sketch = design.sketch {
            SketchBar(design: design, sketch: sketch, controller: sketcher, blocked: toolsAxis == .vertical,
                      cancel: { leaveSketch() }, extrude: extrudeFromSketch, hintLift: chatLift)
        } else if drawing {
            DrawBar(controller: pen, blocked: toolsAxis == .vertical, hintLift: chatLift,
                    cancel: endDrawing, note: noteDrawing, make: makeDrawing)
        } else {
            // A resize that starts on a tool doesn't run it when the finger lifts.
            OperationsBar(design: design, blocked: toolsAxis == .vertical, feature: { open($0, editing: nil) }, draw: startDrawing, flatPattern: openFlatPattern) { askAgent($0) }
            // Never squeezed out by the selection beside it.
            .frame(minWidth: 140)
            .layoutPriority(1)
            if showSelectionPill {
                SelectionPill(design: design, expanded: $selectionExpanded)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    /// Puts a request in the agent's message box, ready to finish or send.
    private func askAgent(_ prompt: String) {
        draft = prompt
        showAgent()
        composerFocused = true
    }

    private var sidebarButton: some View {
        panelButton(docked ? "rectangle.bottomhalf.inset.filled" : "sidebar.right", "Show sidebar") { reveal() }
    }

    /// A glass circle that brings a panel back.
    private func panelButton(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18))
                .frame(width: 52, height: 52)
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(name)
    }

    /// Back to the start page; with a sketch open, asks to save or discard it first.
    private func leave() {
        if design.sketch != nil { leaveSketch(then: goHome) } else { goHome() }
    }

    /// Close the open sketch: one that has changed asks to save or discard the changes (or
    /// cancel and keep editing); an unchanged one just closes. `then` runs once it is closed.
    private func leaveSketch(then: (() -> Void)? = nil) {
        guard design.sketch != nil else { then?(); return }
        if design.sketchEdited {
            afterLeaving = then
            askLeaveSketch = true
        } else {
            Task { await design.cancelSketch(); if design.sketch == nil { then?() } }
        }
    }

    /// The sketcher's Extrude: save the sketch, then open a new extrude on the regions picked in it.
    private func extrudeFromSketch() {
        guard let sk = design.sketch else { return }
        let profiles = sketcher.chosenRegions(design.sketchRegions)
        design.pendingExtrude = (sk.name, profiles)
        Task {
            await design.finishSketch()
            if design.sketch == nil { open(.extrude, editing: nil) } else { design.pendingExtrude = nil }
        }
    }

    /// The drawer's own back button: along the bottom and on the Mac (the iPad's side layout has `backButton`).
    private var drawerBack: (() -> Void)? { docked || split ? { leave() } : nil }
    /// While a sketch is open, a tap on the drawer (but undo / redo) asks to save or discard it.
    private var sketchLock: (() -> Void)? { design.sketch != nil ? { sidebarLeave() } : nil }
    /// A tap on the sidebar while a sketch is open leaves the sketch, but not in the moment after it
    /// opened: that is the rest of the double-click (or double-tap) on the row that opened it.
    private func sidebarLeave() {
        if Date.now.timeIntervalSince(sketchOpened) > 0.7 { leaveSketch() }
    }
    private func undoPending() -> Bool { design.sketch != nil && sketcher.undoPending() }

    /// Back to the start page: its own glass button at the top left (side-sidebar layout only;
    /// along the bottom it stays in the drawer's header).
    private var backButton: some View {
        Button(action: leave) {
            Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                .frame(width: 52, height: 52)
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Back")
    }

    /// What is selected, top left of the open area, while nothing else lists it (no sketch or
    /// feature panel open).
    private var selectionOverlay: some View {
        HStack(spacing: 0) {
            if split { Color.clear.frame(width: drawerCover).allowsHitTesting(false) }
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    // On the Mac the editor's header has it, unless the editor is away: then it and
                    // the button that brings the editor back sit under the window's buttons.
                    if !docked && markupBase == nil && (!split || sidebarAway) { backButton.padding(.top, split ? windowButtons : 0) }
                    if split && sidebarAway && markupBase == nil {
                        panelButton("sidebar.left", "Show editor") { reveal() }.padding(.top, windowButtons)
                    }
                    if !docked && design.sketch == nil && panel == nil && markupBase == nil && !design.selection.isEmpty {
                        SelectionPanel(design: design)
                            .transition(.scale(scale: 0.92, anchor: .topLeading).combined(with: .opacity))
                    }
                    Spacer(minLength: 0)
                    if design.sketch == nil && markupBase == nil && !drawing {
                        NavigationGizmo(handle: viewport).transition(.opacity)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(margin)
            .frame(maxWidth: .infinity)
            if !docked && !split { Color.clear.frame(width: max(sidebarWidth + margin * 2 - sidebarOffset, 0)).allowsHitTesting(false) }
        }
        .ignoresSafeArea(.container, edges: split ? .top : [])
        .animation(.snappy(duration: 0.25), value: design.selection.isEmpty)
    }

    /// Along the bottom on a larger screen (a small one has its Selected panel), the selection shows beside the tools while something is picked and nothing
    /// else lists it (a sketch or a feature panel lists its own picks); at the side, top left.
    private var showSelectionPill: Bool {
        docked && !dockSelected && design.sketch == nil && panel == nil && markupBase == nil && !drawing && !design.selection.isEmpty
    }

    // MARK: Sidebar

    /// Editor above, agent below, each a fixed 80% of the sidebar's height; together they are
    /// taller than it, so the sidebar scrolls.
    private var sidebar: some View {
        GeometryReader { geo in
            let h = max(geo.size.height, 1)
            Group {
                if editing {
                    VStack(spacing: 0) {
                        editor.frame(maxHeight: .infinity)
                        Color.clear.frame(height: gap)
                        agentPanel.fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            editor.frame(height: (h * sidePanelShare).rounded())
                            Color.clear.frame(height: gap)
                            agentPanel.frame(height: (h * sidePanelShare).rounded())
                        }
                    }
                    .scrollPosition($sidebarScroll)
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()   // keep the glass shadows
                }
            }
            .animation(.spring(duration: 0.35), value: editing)
        }
    }

    /// While a sketch is open, a tap anywhere on a sidebar panel asks whether to save or
    /// discard the sketch first, instead of reaching what is underneath.
    private func sketchGuard(_ content: some View) -> some View {
        content.overlay {
            if design.sketch != nil {
                Color.clear.contentShape(.rect)
                    .onTapGesture { sidebarLeave() }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Leave the sketch")
            }
        }
    }

    /// One glass panel that stays put; only what is inside it (the drawer, or a feature's
    /// panel) slides when a feature is opened or closed.
    /// The drawer guards itself (its undo and redo stay usable while sketching).
    private var editor: some View { editorPanel }

    private var editorPanel: some View {
        ZStack(alignment: .top) {
            if let panel, design.sketch == nil {
                FeaturePanel(kind: panel, design: design, editing: editingFeature, close: closePanel)
                    .id("\(panel.rawValue) \(editingFeature?.id ?? "new")")
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if flatPattern, design.sketch == nil {
                FlatPatternPanel(design: design) { withAnimation(.spring(duration: 0.3)) { flatPattern = false } }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                DrawerView(design: design, tab: $drawerTab, hide: hide,
                       hideSymbol: docked ? "rectangle.bottomhalf.inset.filled" : split ? "sidebar.left" : "sidebar.right",
                       goHome: drawerBack, locked: sketchLock, undoPending: undoPending,
                           editFeature: { f in if let kind = DrawerView.editable(f) { open(kind, editing: f) } })
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .padding(.top, split ? windowButtons : 0)   // the window's buttons sit over the panel's top left corner
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
        .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var agentPanel: some View {
        sketchGuard(AgentPanel(agent: agent, design: design, hide: agentHide, openSettings: settings,
                               draft: $draft, focus: { composerFocused = true }, collapsed: agentCollapsed,
                               cameraClearance: max(cameraStrip - margin, 0), bare: split) { composer })
    }

    /// The Mac's chat, in the bottom right corner, level with the bottom of the panel on the left.
    private var hoverChat: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HoverChat(open: $chatOpen, pinned: $chatPinned, width: $chatWidth, maxWidth: chatRoom, height: chatHeight,
                      busy: agent.busy, drafting: !draft.isEmpty || !images.isEmpty) { agentPanel }
        }
        .padding(.bottom, 14 + 56 + gap)
        .padding(.trailing, margin)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .ignoresSafeArea(.container, edges: [.horizontal, .top])
    }

    // MARK: Bottom panels

    /// The editor and the agent in a row along the bottom, under the tools. The gap between them
    /// drags to resize them (each 40–70% of the screen, 80–95% on a small one); when they don't fit across, the row scrolls.
    private var dock: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: dockGap) {
                    // A horizontal scroll view doesn't bound its pages' height: a page taller
                    // than the dock (e.g. a long chat) would stretch them all and spill over
                    // the tools, so each is pinned to the dock's height. The gaps' drag handles
                    // hang off the next panel rather than sitting in the row, so only panels
                    // are scroll targets and the row never settles on a gap's edge.
                    if dockSelected {
                        selectedCard.frame(width: dockWidth(0), height: dockHeight).id(0)
                    }
                    editor.frame(width: dockWidth(1), height: dockHeight).id(1)
                    dockAgent.frame(width: dockWidth(2), height: dockHeight).id(2)
                }
                .scrollTargetLayout()
                .padding(.horizontal, margin)
                .background(FastDeceleration())   // settle on a panel quickly
            }
            // Settle on a panel, not part-way: in the middle on a small screen, except the first and
            // last, which go to the row's ends.
            .scrollTargetBehavior(DockPaging(frames: dockFrames, centred: narrow, inset: margin))
            .scrollPosition($dockScroll)
            .scrollClipDisabled()   // keep the glass shadows
            // …but only above and below: panels scrolled off the sides stay clipped. Glass drawn
            // past a scroll view's sides doesn't follow the studio's slide in and out (it stays
            // put over the start page until the slide ends).
            .clipShape(SidesClip())
            .padding(.horizontal, -margin)   // run to the screen edges (the dock ignores the side insets)
            .animation(.spring(duration: 0.35), value: editing)
            // Open on the editor. The panels' width follows the screen's (known a moment after the
            // dock appears, and new after a turn): put the editor back where it rests.
            .onAppear { showDock(dockHome) }
            .onChange(of: dockWidth(1)) { showDock(dockHome) }
            .frame(height: dockHeight)
            // The panels' headers drag up and down like the top edge and the tools (`dockGrip()`).
            .environment(\.dockGrip, DockGrip(changed: { dockResize($0) }, ended: { dockSettle($0, predicted: $1) }, cancelled: {
                dockStart = nil
                if dockDrag != 0 { withAnimation(.spring(duration: 0.35)) { dockDrag = 0 } }
            }))
            .overlay(alignment: .top) { dockHandle.offset(y: -13) }
            .padding(margin)
            .offset(y: dockOffset)
        }
        .overlay(alignment: .bottom) {
            if dockOffset > 0 { dockHandle }   // pull them back up from the bottom edge
        }
    }

    /// On a small screen, the first bottom panel, always there: what is selected in the view,
    /// with ✕ / Clear, or how to select.
    private var selectedCard: some View {
        let faces = design.selection.filter { $0.kind == .face }.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Selected").font(.headline)
                if !design.selection.isEmpty {
                    Text(SelectionPill.summary(faces: faces, edges: design.selection.count - faces))
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if !design.selection.isEmpty {
                    Button("Clear") { Task { await design.toggle(nil) } }
                        .font(.subheadline.weight(.medium)).tint(Theme.accent)
                }
            }
            .frame(minHeight: 36)
            .padding(.top, 16).dockGrip().padding(.top, -16)
            if design.selection.isEmpty {
                Spacer(minLength: 0)
                Label("Tap faces or edges in the view to select them.", systemImage: "hand.tap")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            } else {
                ScrollView { PickList(design: design) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var dockAgent: some View {
        agentPanel
            .fixedSize(horizontal: false, vertical: agentCollapsed)
            .frame(maxHeight: .infinity, alignment: .bottom)
    }

    /// A thin pill just above the tools (and moving with them) says the tools drag up and down
    /// to resize the panels. It inverts what is behind it,
    /// so it reads over any part colour; its own layer, so the blend reaches the viewport.
    private var toolsGrip: some View {
        VStack {
            Spacer()
            Capsule()
                .fill(.white.opacity(!keyboardUp && dockVisible > 0 ? 0.55 : 0))
                .frame(width: 36, height: 3)
                .animation(.easeOut(duration: 0.2), value: keyboardUp)
                .blendMode(.difference)
                .padding(.bottom, 14 + dockVisible + 56 + 8)   // the tools are 56 tall
        }
        .frame(maxWidth: .infinity)
        // Centred on the screen like the bar it sits on, past the side insets (the Duo's camera strip).
        .ignoresSafeArea(.container, edges: .horizontal)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A thin invisible strip along the panels' top edge: drag to resize them, or down past
    /// their smallest height to put them away (and up from the bottom edge to bring them back).
    private var dockHandle: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 14)
            .contentShape(.rect)
            .gesture(dockDragGesture)
    }

    /// Dragging the tools up or down does what the panels' top edge does (sideways drags are left
    /// to the tools' own scrolling, and taps to their buttons).
    private var toolsDrag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($toolsDragging) { _, on, _ in on = true }
            .onChanged { v in
                if toolsAxis == nil { toolsAxis = abs(v.translation.height) > abs(v.translation.width) ? .vertical : .horizontal }
                if toolsAxis == .vertical { dockResize(v) }
            }
            .onEnded { v in
                if toolsAxis == .vertical { dockSettle(v) }
            }
    }

    /// The drag on the tools ended, or the system took it away without `onEnded`: let go after the
    /// tool under the finger has seen the lift (and stayed blocked).
    private func releaseTools() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard !toolsDragging else { return }
            toolsAxis = nil
            dockStart = nil
            if dockDrag != 0 { withAnimation(.spring(duration: 0.35)) { dockDrag = 0 } }
        }
    }

    private var dockDragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged(dockResize)
            .onEnded(dockSettle)
    }

    private func dockResize(_ v: DragGesture.Value) { dockResize(v.translation.height) }
    private func dockSettle(_ v: DragGesture.Value) { dockSettle(v.translation.height, predicted: v.predictedEndTranslation.height) }

    /// `moved`: how far down the drag has gone.
    private func dockResize(_ moved: CGFloat) {
        guard showSidebar, screen.height > 0 else { dockDrag = moved; return }
        if dockStart == nil { Haptics.grab() }
        let start = dockStart ?? dockShare
        dockStart = start
        let want = start - moved / screen.height
        let lo = 0.22, hi = 0.75
        if want < lo {
            dockShare = lo
            dockDrag = (lo - want) * screen.height
        } else {
            dockShare = Haptics.clamp(want, lo, hi, was: dockShare)
            dockDrag = 0
        }
    }

    private func dockSettle(_ moved: CGFloat, predicted: CGFloat) {
        let off = dockOff
        withAnimation(.spring(duration: 0.35)) {
            if showSidebar {
                if dockDrag > 80 || (dockDrag > 0 && predicted - moved > 150) { showSidebar = false }
            } else {
                showSidebar = off + predicted < off * 0.6
            }
            dockDrag = 0
        }
        dockStart = nil
    }

    /// A thin invisible strip that slides the sidebar on or off screen.
    /// `towards` is the way the panel goes away: 1 to the right, -1 (the Mac's editor) to the left.
    private func slideHandle(_ towards: CGFloat = 1) -> some View {
        Color.clear
            .frame(width: 22)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .onChanged { slide = $0.translation.width * towards }
                .onEnded { settleSlide($0, towards) })
    }

    private func settleSlide(_ v: DragGesture.Value, _ towards: CGFloat) {
        let off = sidebarOff
        let end = (showSidebar ? 0 : off) + v.predictedEndTranslation.width * towards
        withAnimation(.spring(duration: 0.35)) {
            showSidebar = end < off / 2
            slide = 0
        }
    }

    private func settings() { openSettings() }

    private func hide() { composerFocused = false; withAnimation(.spring) { showSidebar = false } }
    private func reveal() { withAnimation(.spring) { showSidebar = true } }
    /// The Mac's chat opens and closes on its own; elsewhere it is part of the sidebar.
    private var agentHide: (() -> Void)? { split ? { hideAgent() } : nil }
    private func hideAgent() { composerFocused = false; chatPinned = false; chatOpen = false }
    private func revealAgent() { if split { chatPinned = true; chatOpen = true } else { reveal() } }

    /// The Mac: a strip over a panel's inner edge that drags to set its width, or far past its
    /// narrowest to put it away.
    private var widthHandle: some View {
        let lo = Self.panelWidths.lowerBound, hi = Self.panelWidths.upperBound
        func want(_ v: DragGesture.Value) -> Double {
            let start = widthStart ?? Double(drawerW)
            widthStart = start
            return start + v.translation.width
        }
        return Color.clear
            .frame(width: 14)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { v in
                    drawerWidth = min(max(want(v), lo), hi)
                }
                .onEnded { v in
                    if want(v) < lo - 90 { hide() }
                    widthStart = nil
                })
    }

    private func open(_ kind: FeatureKind, editing f: DesignModel.Feature?) {
        reveal()
        withAnimation(.spring(duration: 0.3)) { editingFeature = f; panel = kind; flatPattern = false; showDock(1) }
    }

    private func openFlatPattern() {
        reveal()
        withAnimation(.spring(duration: 0.3)) { panel = nil; editingFeature = nil; flatPattern = true; showDock(1) }
    }

    private func closePanel() {
        if panel != nil { design.error = nil }   // the panel showed it
        withAnimation(.spring(duration: 0.3)) { panel = nil; editingFeature = nil }
    }

    // MARK: Agent composer

    /// The 3D view runs under the sidebar but also extends this far past the screen's left edge,
    /// so its centre (where the camera looks) is the middle of the area the sidebar leaves open.
    private var reserved: CGFloat {
        if docked || split { return 0 }
        return max(sidebarWidth + margin - sidebarOffset, 0)
    }
    /// The Mac, where the editor is on the left: the same past the right edge.
    private var reservedTrailing: CGFloat { split ? drawerCover : 0 }
    /// With the panels along the bottom, the 3D view runs this far past the screen's top edge so
    /// its centre is the middle of the area above the panels and tools.
    private var reservedBottom: CGFloat { dockVisible > 0 ? dockVisible + toolsBand : 0 }

    /// The part of the viewport on screen and clear of the sidebar and tools (viewport coordinates).
    private var visibleArea: CGRect {
        let s = sketcher.size
        // The Mac: right of the editor, above the tools (the view runs as far past the right edge).
        if split {
            let side = drawerCover
            return CGRect(x: side + 20, y: 60, width: max(s.width - side * 2 - 40, 100), height: max(s.height - 150, 100))
        }
        let below = reservedBottom > 0 ? reservedBottom * 2 + 10 : 90
        return CGRect(x: reserved + 20, y: reservedBottom + 60, width: max(s.width - reserved * 2 - 40, 100), height: max(s.height - 60 - below, 100))
    }

    private var composer: some View {
        AgentComposer(agent: agent, design: design, draft: $draft, images: $images, drawings: drawings.map(\.note), focused: $composerFocused,
                      snapshot: {
                          if let img = shot() {
                              let keep = visibleArea.insetBy(dx: -20, dy: -20).intersection(CGRect(origin: .zero, size: img.size))
                              images.append(MarkupView.crop(composite: [img], size: img.size, scale: img.scale, to: keep.isEmpty ? CGRect(origin: .zero, size: img.size) : keep))
                          }
                      },
                      markup: {
                          composerFocused = false
                          guard let img = shot() else { return }
                          withAnimation(.easeOut(duration: 0.2)) { markupBase = img }
                      },
                      openSettings: settings)
    }

    // MARK: Draw mode

    /// Where the panels are, for `ViewportView.layoutKey`.
    private var viewLayout: Int { docked ? 1 : split ? 2 : 0 }

    private func startDrawing() {
        composerFocused = false
        pen.reset()
        drawLayout = viewLayout
        withAnimation(.snappy(duration: 0.25)) { drawing = true }
    }

    private func endDrawing() {
        guard drawing else { return }
        withAnimation(.snappy(duration: 0.25)) { drawing = false }
    }

    /// Puts the view with the strokes in the message box, and leaves draw mode.
    private func attachDrawing() {
        guard drawing else { return }
        let ink = pen.canvas.drawing
        if !ink.strokes.isEmpty, let base = shot() {
            var image = base
            // Light, like the canvas: PencilKit shifts the ink's colour in dark mode.
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                image = MarkupView.composite(base, ink, crop: visibleArea.insetBy(dx: -20, dy: -20))
            }
            images.append(image)
            drawings.append((image, viewport.describe(DrawController.samples(ink))))
        }
        endDrawing()
    }

    /// A new design opens on the chat (`AgentSession.opensOnChat`, set by the start page).
    private func openOnChat() {
        guard agent.opensOnChat else { return }
        agent.opensOnChat = false
        dockHome = 2
        showAgent()
    }

    private func showAgent() {
        revealAgent()
        withAnimation { showDock(2); if !docked && !split { sidebarScroll.scrollTo(edge: .bottom) } }
    }

    private func noteDrawing() {
        attachDrawing()
        showAgent()
        composerFocused = true
    }

    /// Sends the drawing, with whatever is typed already. It waits in the message box instead when it
    /// can't go now (a turn is running, no key, or a model that can't see pictures).
    private func makeDrawing() {
        attachDrawing()
        showAgent()
        guard !images.isEmpty, agent.modelSeesImages,
              agent.send(draft, images: images, drawings: drawings.map(\.note), design: design) else { return }
        draft = ""
        images = []
    }

    private func shot() -> UIImage? {
        viewport.snapshot(background: UIColor(Theme.ground(scheme)))
    }
}

/// The Mac's chat: a button in the bottom right corner that grows up and left into the chat (half the window's
/// height) while the pointer is over it, and shrinks back when it leaves. Sending a message (or
/// opening it on purpose) pins it open until its hide button is used. The chat stays loaded inside the
/// button, so its scroll position, sheets and draft survive. (Same in Nurby and Traces.)
struct HoverChat<Panel: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var open: Bool
    @Binding var pinned: Bool
    /// The panel's width, set by dragging its left side.
    @Binding var width: Double
    /// The most the window has room for.
    var maxWidth: CGFloat
    var height: CGFloat
    /// A turn is running: opens and pins the chat when it starts, and shows on the button if it is hidden.
    var busy: Bool
    /// Something is typed: the chat doesn't close under it.
    var drafting: Bool
    @ViewBuilder var panel: Panel
    @State private var hovering = false
    @State private var inMenu = false
    @State private var dragStart: Double?
    @State private var closing: Task<Void, Never>?

    static var buttonSize: CGSize { CGSize(width: 116, height: 44) }
    static var widths: ClosedRange<Double> { 360...760 }
    static func shown(_ width: Double, max limit: CGFloat) -> CGFloat {
        min(min(Swift.max(width, widths.lowerBound), widths.upperBound), Swift.max(limit, 280))
    }

    private var shape: some Shape { .rect(cornerRadius: open ? Theme.panelRadius : Self.buttonSize.height / 2, style: .continuous) }

    var body: some View {
        let w = Self.shown(width, max: maxWidth)
        panel
            .frame(width: w, height: height)
            .opacity(open ? 1 : 0)
            .allowsHitTesting(open)
            .accessibilityHidden(!open)
            .frame(width: open ? w : Self.buttonSize.width, height: open ? height : Self.buttonSize.height, alignment: .bottomTrailing)
            .overlay(alignment: .bottomTrailing) {
                // Gone before the panel has grown past it, back once it has nearly shrunk.
                button.opacity(open ? 0 : 1)
                    .animation(open ? .easeOut(duration: 0.08) : .easeIn(duration: 0.15).delay(0.15), value: open)
                    .allowsHitTesting(!open).accessibilityHidden(open)
            }
            .overlay(alignment: .leading) { if open { edge } }
            .clipShape(shape)
            .glassEffect(in: shape)
            .contentShape(shape)
            .onHover { hovering = $0; if $0 { open = true }; settle() }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.12), value: open)
            .onChange(of: busy, initial: true) { _, on in if on { pinned = true; open = true } }
            // Typing reaches the message box even while it is hidden: show it.
            .onChange(of: drafting) { _, on in if on { open = true }; settle() }
            .onChange(of: pinned) { settle() }
            // The chat's own menus reach outside it: the pointer going into one isn't leaving.
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSMenuDidBeginTrackingNotification"))) { _ in inMenu = true }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSMenuDidEndTrackingNotification"))) { _ in inMenu = false; settle() }
    }

    private var button: some View {
        Button { pinned = true; open = true } label: {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: "bubble.left.and.text.bubble.right") }
                Text(busy ? "Working…" : "Chat").lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .frame(width: Self.buttonSize.width, height: Self.buttonSize.height)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(busy ? "Show chat, working" : "Show chat")
    }

    /// Closes the chat shortly after the pointer has left, unless something keeps it open.
    private func settle() {
        closing?.cancel()
        guard open, !kept else { return }
        closing = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled, !kept { open = false }
        }
    }
    private var kept: Bool { hovering || pinned || drafting || inMenu || dragStart != nil }

    /// A strip along the left side that drags to set the width.
    private var edge: some View {
        Color.clear
            .frame(width: 7).frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { v in
                    let start = dragStart ?? Double(Self.shown(width, max: maxWidth))
                    dragStart = start
                    width = min(max(start - v.translation.width, Self.widths.lowerBound), Self.widths.upperBound)
                }
                .onEnded { _ in dragStart = nil; settle() })
    }
}

/// The bottom panels' resize, handed down to the panels so their headers drag like the dock's top edge.
struct DockGrip {
    /// How far the drag has gone down (points; up is negative).
    var changed: (CGFloat) -> Void
    /// Where it ended, and where it was heading.
    var ended: (_ moved: CGFloat, _ predicted: CGFloat) -> Void
    /// The system took the drag away without ending it.
    var cancelled: () -> Void
}

extension EnvironmentValues {
    /// Set on the bottom dock's panels only: nil anywhere else, where headers don't drag.
    @Entry var dockGrip: DockGrip? = nil
}

/// A panel header in the bottom dock: a drag up or down on it resizes the panels (down far enough puts them
/// away), as the tools above do. Sideways drags are left to the row's paging and taps to the header's buttons;
/// a drag that started on a button doesn't run it.
private struct DockGripModifier: ViewModifier {
    @Environment(\.dockGrip) private var grip
    @State private var dragging = false

    func body(content: Content) -> some View {
        content
            .disabled(dragging)
            .contentShape(.rect)
            .gesture(VerticalPan(grip: grip, dragging: $dragging))
    }
}

/// A pan that only begins when it moves up or down, so a sideways swipe on a header still pages the dock's row
/// (a SwiftUI drag there would take the touch from the scroll view).
private struct VerticalPan: UIGestureRecognizerRepresentable {
    let grip: DockGrip?
    @Binding var dragging: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.y) > abs(v.x)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = grip != nil
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // The window's space, as the dock's own handle measures: the header moves with the drag.
        let dy = pan.translation(in: nil).y
        switch pan.state {
        case .began, .changed:
            dragging = true
            grip?.changed(dy)
        case .ended:
            dragging = false
            grip?.ended(dy, dy + pan.velocity(in: nil).y * 0.25)
        case .cancelled, .failed:
            if dragging { dragging = false; grip?.cancelled() }
        default: break
        }
    }
}

extension View {
    /// Makes a panel's header a handle for the bottom dock's height (no effect outside the dock).
    func dockGrip() -> some View { modifier(DockGripModifier()) }
}

/// Haptics for resizing panels: a tap when a drag takes hold of an edge, and a firmer one when
/// a panel reaches its smallest or largest size.
@MainActor
enum Haptics {
    private static let grabber = UIImpactFeedbackGenerator(style: .medium)
    private static let stop = UIImpactFeedbackGenerator(style: .rigid)

    static func grab() { grabber.impactOccurred() }

    /// Holding the selection pill cleared what was selected.
    static func clear() { stop.impactOccurred() }

    /// `value` held between `lo` and `hi`; ticks once as it reaches either end.
    static func clamp(_ value: Double, _ lo: Double, _ hi: Double, was: Double) -> Double {
        let out = min(max(value, lo), hi)
        if out != value && was != out { stop.impactOccurred(intensity: 0.7) }
        return out
    }
}

/// Clips the sides only, leaving room above and below for shadows.
private struct SidesClip: Shape {
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -60)) }
}

/// Put in a scroll view's content: gives the scroll view UIKit's fast deceleration, so a flick
/// settles on its target (a panel, with `.viewAligned`) in a short glide instead of a long one.
private struct FastDeceleration: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ view: UIView, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
            var view = superview
            while let v = view {
                if let scroll = v as? UIScrollView { scroll.decelerationRate = .fast; return }
                view = v.superview
            }
        }
    }
}

/// Paging for the bottom panels: each settles in the middle of the screen (`centred`; else with its
/// left edge `inset` in), but the row never scrolls past its ends, so the first panel rests against
/// the left edge of the screen and the last against the right. (Same in Nurby and Traces.)
struct DockPaging: ScrollTargetBehavior {
    /// Each panel's left edge and width in the row.
    var frames: [CGRect]
    var centred = true
    var inset: CGFloat = 0

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let width = context.containerSize.width
        let limit = max(context.contentSize.width - width, 0)
        let stops = frames.map { f in min(max(centred ? f.midX - width / 2 : f.minX - inset, 0), limit) }
        guard !stops.isEmpty else { return }
        // One panel a swipe: from the one it started on, a push of 40 pt or more goes to the next.
        let from = context.originalTarget.rect.minX, aim = target.rect.minX
        var i = stops.indices.min(by: { abs(stops[$0] - from) < abs(stops[$1] - from) }) ?? 0
        if aim > stops[i] + 40 { i += 1 } else if aim < stops[i] - 40 { i -= 1 }
        target.rect.origin.x = stops[min(max(i, 0), stops.count - 1)]
    }
}
