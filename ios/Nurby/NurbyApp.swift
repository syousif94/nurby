import SwiftUI

@main
struct NurbyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #if targetEnvironment(macCatalyst)
    /// The Settings window's agent: only its settings are used, and every window's agent follows them.
    @State private var settingsAgent = AgentSession()
    #endif

    var body: some Scene {
        // Each window has its own SolidCraft session and agent, and shows one design or drawing (or the
        // start page). On the Mac asking for one a window already shows brings that window forward.
        WindowGroup(id: WindowRoot.id, for: WindowTarget.self) { $target in
            WindowRoot(target: $target)
                #if targetEnvironment(macCatalyst)
                .buttonStyle(FlatButtonStyle())
                #endif
        }
        #if targetEnvironment(macCatalyst)
        .commands { NurbyCommands() }
        #endif
        #if targetEnvironment(macCatalyst)
        // Settings is a window of its own on the Mac (⌘,). Opened with a value, so asking again brings
        // the one that is open forward instead of making another.
        WindowGroup("Settings", id: SettingsWindow.id, for: String.self) { _ in
            SettingsWindow(agent: settingsAgent)
        }
        .defaultSize(width: 580, height: 760)
        #endif
    }
}

#if targetEnvironment(macCatalyst)
struct NurbyCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await Updater.shared.checkFromMenu() } }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: SettingsWindow.id, value: SettingsWindow.id) }.keyboardShortcut(",")
        }
        // A new window opens on the start page (the default item would offer a second Settings window too).
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: WindowRoot.id) }.keyboardShortcut("n")
        }
    }
}

/// The Mac's Settings window.
struct SettingsWindow: View {
    static let id = "settings"
    var agent: AgentSession

    var body: some View {
        SettingsView(agent: agent, inWindow: true)
            .background(WindowSizing())
    }

    /// Keeps the window to a settings window's size and names it.
    private struct WindowSizing: UIViewRepresentable {
        func makeUIView(context: Context) -> UIView { Probe() }
        func updateUIView(_ view: UIView, context: Context) {}

        final class Probe: UIView {
            override func didMoveToWindow() {
                super.didMoveToWindow()
                guard let scene = window?.windowScene else { return }
                scene.title = "Settings"
                scene.sizeRestrictions?.minimumSize = CGSize(width: 520, height: 560)
                scene.sizeRestrictions?.maximumSize = CGSize(width: 640, height: 1600)
            }
        }
    }
}
#endif

/// One window: its own design (a SolidCraft session) and agent, made once for the window's life.
struct WindowRoot: View {
    static let id = "main"
    @Binding var target: WindowTarget?
    @State private var models: Models?

    @MainActor @Observable final class Models {
        let design = DesignModel()
        /// The chat on screen. Another chat started while one runs gets a session of its own
        /// (`AgentSession.anotherChat`), which takes this place.
        var agent = AgentSession()

        init() {
            agent.group.show = { [weak self] next in
                guard let self else { return }
                let push = AIProxyPush.shared
                if push.agent === self.agent { push.agent = next }
                self.agent = next
            }
        }
    }

    var body: some View {
        if let models {
            RootView(design: models.design, agent: models.agent, target: $target)
        } else {
            Color.clear.onAppear { models = Models() }
        }
    }
}

/// The start page, or the studio for the open design. One SolidCraft session and one agent
/// serve both.
struct RootView: View {
    var design: DesignModel
    var agent: AgentSession
    /// What the window shows, kept up to date as designs and drawings open and close (and as a design is renamed).
    @Binding var target: WindowTarget?
    @State private var windowID = UUID()
    @State private var inStudio = false
    /// The DXF or DWG drawing being looked at, over the start page.
    @State private var drawing: DrawingDocument?
    @State private var drawingError: String?
    @State private var showSettings = false
    @State private var push = AIProxyPush.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    /// What this window shows now.
    private var shown: WindowTarget? {
        if let drawing { return .drawing(drawing.url) }
        if inStudio, let path = design.workspacePath { return .design(URL(filePath: path)) }
        return nil
    }

    #if targetEnvironment(macCatalyst)
    private var windowTitle: String {
        if let drawing { return drawing.url.deletingPathExtension().lastPathComponent }
        return inStudio ? design.name : "Nurby"
    }

    /// Opens a design or drawing in a window of its own, or brings forward the window that shows it.
    private func openInWindow(_ t: WindowTarget) { openWindow(value: t) }
    #endif

    private func shownElsewhere(_ t: WindowTarget) -> Bool { OpenWindows.shared.elsewhere(t, than: windowID) }

    /// Settings: a sheet on iPhone and iPad, its own window on the Mac.
    private func openSettings() {
        #if targetEnvironment(macCatalyst)
        openWindow(id: SettingsWindow.id, value: SettingsWindow.id)
        #else
        showSettings = true
        #endif
    }

    var body: some View {
        // The studio slides in over the start page like a navigation push (and back out),
        // without a navigation stack: a pushed screen keeps the hidden status bar's safe area
        // (a strip down the side on the iPhone Duo), so the studio would stop short of the edge.
        ZStack {
            if let drawing {
                DrawingView(doc: drawing, goHome: { withAnimation(.push) { self.drawing = nil } })
                    .geometryGroup()
                    .transition(.move(edge: .trailing))
                    .zIndex(2)
            } else if inStudio {
                StudioView(design: design, agent: agent, goHome: { withAnimation(.push) { inStudio = false } },
                           openSettings: openSettings)
                    // Slide as one piece: without it the dock's panels land in place a few frames
                    // ahead of the rest as the studio slides in.
                    .geometryGroup()
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            } else {
                StartView(design: design, agent: agent, open: { withAnimation(.push) { inStudio = true } },
                          openDrawing: { d in withAnimation(.push) { drawing = d } },
                          openSettings: openSettings,
                          openInWindow: openInWindowAction, shownElsewhere: shownElsewhere,
                          closeWindow: { dismissWindow() })
                    .transition(.pushedAside)
            }
        }
        #if targetEnvironment(macCatalyst)
        .background(HiddenTitleBar(title: windowTitle))
        #endif
        .sheet(isPresented: $showSettings) { SettingsView(agent: agent) }
        .onChange(of: shown) {
            target = shown
            OpenWindows.shared.set(shown, for: windowID)
        }
        .onDisappear { OpenWindows.shared.set(nil, for: windowID) }
        // A DXF or DWG opened from Finder or Files ("Open With Nurby").
        .onOpenURL { url in
            // "Open Nurby" in the sign-in email: the code goes on the clipboard for the sign-in sheet.
            if AIProxy.receiveSignInCode(url) { return }
            guard url.isFileURL, DrawingDocument.isDrawing(url) else { return }
            Task {
                do {
                    let d = try await DrawingDocument.open(url)
                    #if targetEnvironment(macCatalyst)
                    // This window is busy with something else, or another shows the drawing: a window of its own.
                    if shown != nil || shownElsewhere(.drawing(d.url)) { openInWindow(.drawing(d.url)); return }
                    #endif
                    showSettings = false
                    withAnimation(.push) { drawing = d }
                } catch { drawingError = error.localizedDescription }
            }
        }
        .alert("Couldn't open the drawing", isPresented: Binding(get: { drawingError != nil }, set: { if !$0 { drawingError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(drawingError ?? "") }
        .task {
            agent.askNotifications = { AIProxyPush.shared.askPermission() }
            agent.windowID = windowID
            push.agent = agent
            // Whichever chat is on screen by then (they share the window's `group`).
            design.onDelete = { [agent] name in agent.designDeleted(name) }
            design.onRename = { [agent] old, new in agent.designRenamed(from: old, to: new) }
            if let target {
                // A window opened on a design or drawing (or brought back after a relaunch).
                await show(target)
            } else if ProcessInfo.processInfo.arguments.contains("-NurbyDemo") {
                await design.newDesign()
                await design.buildDemo()
                inStudio = true
            } else if ProcessInfo.processInfo.arguments.contains("-NurbyStudio") {
                await design.restore()
                inStudio = true
            }
            // Demo hook: Settings at launch (its own window on the Mac).
            if ProcessInfo.processInfo.arguments.contains("-NurbySettings") { openSettings() }
            await resume()
            // Who is signed in, what they spent, and which device the server has for this key (reported when it differs).
            await agent.refreshProxyStatus()
        }
        // Intelligram finishes a model call without the app: pick the reply up when the app is back.
        .onChange(of: scenePhase) {
            guard scenePhase == .active else { return }
            push.agent = agent   // notifications go to the window in front
            Task { await resume() }
        }
        .onChange(of: push.arrivals) { Task { await resume() } }
        .onChange(of: push.opened) { Task { await resume() } }
    }

    /// Opens what the window was asked to show; one that is gone (deleted, renamed) leaves the start page.
    private func show(_ t: WindowTarget) async {
        let url = t.url
        guard FileManager.default.fileExists(atPath: url.path) else { target = nil; return }
        switch t {
        case .design:
            agent.leaveDesign()
            if await design.open(url) { inStudio = true } else { target = nil }
        case .drawing:
            if let d = try? await DrawingDocument.open(url) { drawing = d } else { target = nil }
        }
    }

    private var openInWindowAction: ((WindowTarget) -> Void)? {
        #if targetEnvironment(macCatalyst)
        return openInWindow
        #else
        return nil
        #endif
    }

    /// Opens the chat of a tapped notification, or carries on a turn whose model call finished on the server
    /// while the app was away.
    private func resume() async {
        if let target = push.opened {
            push.opened = nil
            if await agent.openChat(ref: target.ref, job: target.job, design: design) {
                showSettings = false
                withAnimation(.push) { inStudio = true }
            }
        } else if await agent.resumePending(design: design) {
            withAnimation(.push) { inStudio = true }
        }
    }
}

extension Animation {
    /// The timing of a navigation push.
    static let push = Animation.spring(duration: 0.4, bounce: 0)
}

extension AnyTransition {
    /// The page underneath a push: it slides a third of its width the other way.
    static var pushedAside: AnyTransition { .modifier(active: PushedAside(fraction: -0.3), identity: PushedAside(fraction: 0)) }
}

private struct PushedAside: ViewModifier {
    let fraction: CGFloat
    func body(content: Content) -> some View {
        content.visualEffect { effect, proxy in effect.offset(x: proxy.size.width * fraction) }
    }
}

#if targetEnvironment(macCatalyst)
/// The main window has no title bar on the Mac: the studio's panels run up to the top of the
/// window, with its close, minimise and zoom buttons over the editor's corner (as in Traces).
private struct HiddenTitleBar: UIViewRepresentable {
    /// The window's name in the Window menu and Mission Control (the title itself isn't drawn).
    var title: String

    func makeUIView(context: Context) -> UIView { let p = Probe(); p.title = title; return p }
    func updateUIView(_ view: UIView, context: Context) {
        guard let p = view as? Probe else { return }
        p.title = title
        p.window?.windowScene?.title = title
    }

    final class Probe: UIView, NSToolbarDelegate {
        var title = ""

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
            window?.windowScene?.title = title
            guard let titlebar = window?.windowScene?.titlebar else { return }
            titlebar.titleVisibility = .hidden
            // An empty unified toolbar: it only makes the bar taller, which puts the window's
            // buttons further in from the corner, inside the editor's rounded panel.
            let toolbar = NSToolbar(identifier: "studio")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            titlebar.toolbar = toolbar
            titlebar.toolbarStyle = .unified
            titlebar.separatorStyle = .none
        }
    }
}
#endif

#if targetEnvironment(macCatalyst)
/// The Mac draws its own grey button behind every plain `Button`, under the app's glass and
/// capsules (and wider than them). This is the look buttons have on iPhone and iPad instead: just
/// the label, tinted unless it sets its own colour, dimmed while pressed or disabled.
struct FlatButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.tint)
            .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.55 : 1)
            .contentShape(.rect)
    }
}
#endif
