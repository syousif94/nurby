import SwiftUI
import UniformTypeIdentifiers

/// Nurby's home: describe a part to start a new design with the agent, start an empty one,
/// import a CAD file, or pick up a recent design.
struct StartView: View {
    let design: DesignModel
    @Bindable var agent: AgentSession
    var open: () -> Void
    var openDrawing: (DrawingDocument) -> Void
    var openSettings: () -> Void
    /// The Mac: opens a design or drawing in a window of its own (or brings forward the one showing it).
    var openInWindow: ((WindowTarget) -> Void)? = nil
    /// Whether another window shows a design or drawing (it opens there, and isn't renamed or deleted from here).
    var shownElsewhere: (WindowTarget) -> Bool = { _ in false }
    /// Mac: closes this window, once the window that already shows what was picked has come forward.
    var closeWindow: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var designs: [DesignModel.SavedDesign] = []
    @State private var prompt = ""
    @State private var importing = false
    /// The file picker is up for a DXF or DWG drawing (else for a CAD file to import as a design).
    @State private var pickingDrawing = false
    @State private var drawings: [DrawingDocument.SavedDrawing] = []
    @State private var deletingDrawing: DrawingDocument.SavedDrawing?
    @State private var drawingError: String?
    @State private var deleting: DesignModel.SavedDesign?
    @State private var busy = false
    @State private var renaming: DesignModel.SavedDesign?
    @State private var newName = ""
    /// A design or drawing still in iCloud was tapped: it opens when it is here.
    @State private var fetching: Task<Void, Never>?
    @FocusState private var promptFocused: Bool

    /// The folders whose files the page lists.
    private static var cloudFolders: [URL] { [DesignModel.designsDir, DrawingDocument.dir] }

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 16)]

    var body: some View {
        ZStack {
            Theme.ground(scheme).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    promptCard
                    actions
                    recents
                    if !drawings.isEmpty { recentDrawings }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            ErrorToast(design: design).padding(20).frame(maxHeight: .infinity, alignment: .bottom)
            if busy { ProgressView().controlSize(.large).padding(24).glassEffect(in: .rect(cornerRadius: 20)) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: pickingDrawing ? DrawingDocument.extensions.map { UTType(filenameExtension: $0) ?? .data } : [.item]) { result in
            guard case .success(let url) = result else { return }
            // A DXF or DWG is a drawing to look at and measure, not a design.
            if DrawingDocument.isDrawing(url) { showDrawing(url) } else { run { await design.importFile(url) } }
        }
        .confirmationDialog("Delete \(deletingDrawing?.name ?? "")?", isPresented: Binding(get: { deletingDrawing != nil }, set: { if !$0 { deletingDrawing = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let d = deletingDrawing { DrawingDocument.delete(d); reload() }
                deletingDrawing = nil
            }
        } message: {
            Text("Nurby's copy of the drawing and its measurements are removed. This can't be undone.")
        }
        .alert("Couldn't open the drawing", isPresented: Binding(get: { drawingError != nil }, set: { if !$0 { drawingError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(drawingError ?? "") }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let d = deleting { Task { await design.delete(d.url); reload() } }
                deleting = nil
            }
        } message: {
            Text("The design file is removed from this device. This can't be undone.")
        }
        .alert("Rename design", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let d = renaming { let name = newName; Task { await design.rename(d, to: name); reload() } }
                renaming = nil
            }
        }
        .onAppear(perform: reload)
        // Other windows save, rename and open designs: catch up when this one comes to the front.
        .onChange(of: scenePhase) { if scenePhase == .active { reload() } }
        .onChange(of: OpenWindows.shared.shown) { reload() }
        .task { await design.seedDemoIfNeeded(); reload() }
        // Which files iCloud is still bringing down or sending up; one another device made shows up.
        .task { await CloudSync.shared.watch { Self.cloudFolders } }
        .onChange(of: CloudSync.shared.states) { reload() }
        .onDisappear { fetching?.cancel() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Nurby").font(.largeTitle.weight(.bold))
                Text("Parametric CAD you can talk to").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            .tint(.primary)
            .accessibilityLabel("Settings")
        }
    }

    private var promptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Start with the agent", systemImage: "sparkles").font(.headline).foregroundStyle(Theme.agent)
            TextField("Describe a part — “a 90 × 60 mm plate, 4 mm thick, with M3 holes in the corners”", text: $prompt, axis: .vertical)
                .lineLimit(2...5)
                .focused($promptFocused)
                .onSubmit(startWithPrompt)
            HStack {
                if !agent.hasKey {
                    Button(agent.provider == .aiProxy ? "Sign in" : "Add a key", action: openSettings).font(.footnote)
                } else {
                    // The model new designs start on; a tap opens Settings, where it is chosen.
                    Button(action: openSettings) {
                        HStack(spacing: 4) {
                            Text(agent.model.isEmpty ? "Choose model" : agent.displayName(agent.model))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 34)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Model")
                    .accessibilityValue(agent.model.isEmpty ? "None" : agent.displayName(agent.model))
                    .accessibilityHint("Opens Settings")
                }
                Spacer()
                Button(action: startWithPrompt) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(prompt.isEmpty ? Color.gray : Theme.accent, in: .circle)
                }
                .disabled(prompt.isEmpty)
                .accessibilityLabel("Start design")
            }
        }
        .padding(16)
        .glassEffect(in: .rect(cornerRadius: 26))
    }

    /// Scrolls sideways when the buttons don't fit, running to the screen edges (the page's
    /// side padding becomes the scroll's content margin, so they still line up at rest).
    private var actions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                actionButton("New design", "plus") { run { await design.newDesign(); agent.opensOnChat = true } }
                actionButton("Import file", "square.and.arrow.down") { pickingDrawing = false; importing = true }
                actionButton("Open drawing", "ruler") { pickingDrawing = true; importing = true }
                if let last = designs.first {
                    actionButton("Continue \(last.name)", "arrow.uturn.right") { openDesign(last) }
                }
            }
            .padding(.vertical, 8)   // room for the glass shadows
        }
        .contentMargins(.horizontal, 24, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.horizontal, -24)
        .padding(.vertical, -8)
    }

    private func actionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 16).frame(height: 44)
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .tint(.primary)
    }

    @ViewBuilder private var recents: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent designs").font(.title3.weight(.semibold))
            if designs.isEmpty {
                Text("Your designs appear here. Each one saves itself as you work, and you can find them in the Files app under Nurby › Designs.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(designs) { d in
                    Button { openDesign(d) } label: { DesignCard(design: d) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            let elsewhere = shownElsewhere(.design(d.url))
                            Button("Open", systemImage: "arrow.up.forward.app") { openDesign(d) }
                            if let openInWindow {
                                Button("Open in New Window", systemImage: "macwindow.badge.plus") { openInWindow(.design(d.url)) }
                            }
                            Button("Rename…", systemImage: "pencil") { newName = d.name; renaming = d }.disabled(elsewhere)
                            ShareLink(item: d.url) { Label("Share…", systemImage: "square.and.arrow.up") }
                            Divider()
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = d }.disabled(elsewhere)
                        }
                }
            }
        }
    }

    private var recentDrawings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Drawings").font(.title3.weight(.semibold))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(drawings) { d in
                    Button { showDrawing(d.url) } label: { DrawingCard(drawing: d) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open", systemImage: "arrow.up.forward.app") { showDrawing(d.url) }
                            if let openInWindow {
                                Button("Open in New Window", systemImage: "macwindow.badge.plus") { openInWindow(.drawing(d.url)) }
                            }
                            ShareLink(item: d.url) { Label("Share…", systemImage: "square.and.arrow.up") }
                            Divider()
                            Button("Delete", systemImage: "trash", role: .destructive) { deletingDrawing = d }.disabled(shownElsewhere(.drawing(d.url)))
                        }
                }
            }
        }
    }

    private func reload() { designs = DesignModel.savedDesigns(); drawings = DrawingDocument.saved() }

    /// Read a DXF or DWG (a picked file is copied into Drawings first) and show it.
    private func showDrawing(_ url: URL) {
        guard here(url, then: { showDrawing(url) }) else { return }
        if let openInWindow, shownElsewhere(.drawing(url)) { openInWindow(.drawing(url)); closeWindow(); return }
        busy = true
        Task {
            do { openDrawing(try await DrawingDocument.open(url)) } catch { drawingError = error.localizedDescription }
            busy = false
            reload()
        }
    }

    /// Whether a file is on this device. One still in iCloud is asked for instead (its card shows it
    /// coming down), and `then` runs when it is here.
    private func here(_ url: URL, then: @escaping () -> Void) -> Bool {
        fetching?.cancel()
        guard !CloudSync.shared.isLocal(url) else { return true }
        fetching = Task {
            if await CloudSync.shared.bringDown(url, in: Self.cloudFolders) { reload(); then() }
        }
        return false
    }

    private func openDesign(_ d: DesignModel.SavedDesign) {
        guard here(d.url, then: { openDesign(d) }) else { return }
        // Open in another window: that window comes forward (two sessions on one file would save over each other).
        if let openInWindow, shownElsewhere(.design(d.url)) { openInWindow(.design(d.url)); closeWindow(); return }
        if d.url.path == design.path { open(); return }
        run { await design.open(d.url) }
    }

    private func startWithPrompt() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard agent.hasKey else { openSettings(); return }
        prompt = ""
        run {
            await design.newDesign()
            // The device's own model names the design from the request (else it is "Design", "Design 2"…).
            design.suggestedName = await OnDeviceAI.projectName(for: text, what: "a part")
            agent.opensOnChat = true
            agent.send(text, design: design)
        }
    }

    /// Do some design work, then go to the studio with a fresh chat.
    private func run(_ work: @escaping () async -> Void) {
        busy = true
        Task {
            agent.leaveDesign()
            await work()
            busy = false
            open()
        }
    }
}

private struct DesignCard: View {
    let design: DesignModel.SavedDesign
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.background.opacity(scheme == .dark ? 0.25 : 0.6))
                let _ = Thumbnails.updates.count   // redraw when a picture is written
                let cloud = CloudSync.shared.state(of: design.url)
                Group {
                    if let img = Thumbnails.image(for: design.url) {
                        Image(uiImage: img).resizable().scaledToFit().padding(8)
                    } else {
                        Image(systemName: "cube.transparent").font(.system(size: 36, weight: .light)).foregroundStyle(.tertiary)
                    }
                }
                .opacity(cloud?.isLocal == false ? 0.45 : 1)
                if let cloud { CloudBadge(state: cloud).padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing) }
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(design.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(design.modified, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
        .padding(8)
        .glassEffect(in: .rect(cornerRadius: 24))
        .contentShape(.rect)
    }
}

private struct DrawingCard: View {
    let drawing: DrawingDocument.SavedDrawing

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "ruler").font(.system(size: 20, weight: .light)).foregroundStyle(.secondary)
                .frame(width: 44, height: 44).background(.primary.opacity(0.06), in: .rect(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(drawing.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(drawing.modified, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let cloud = CloudSync.shared.state(of: drawing.url) { CloudBadge(state: cloud) }
        }
        .padding(10)
        .glassEffect(in: .rect(cornerRadius: 22))
        .contentShape(.rect)
    }
}
