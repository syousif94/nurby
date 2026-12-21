import SwiftUI

@main
struct NurbyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    // One SolidCraft session and one agent for the app: the Mac's Settings window shares the agent.
    @State private var design = DesignModel()
    @State private var agent = AgentSession()

    var body: some Scene {
        WindowGroup {
            RootView(design: design, agent: agent)
                #if targetEnvironment(macCatalyst)
                .background(HiddenTitleBar())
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
            SettingsWindow(agent: agent)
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
        // One studio window: a second would be a second view of the same design.
        CommandGroup(replacing: .newItem) {}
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

/// The start page, or the studio for the open design. One SolidCraft session and one agent
/// serve both.
struct RootView: View {
    var design: DesignModel
    var agent: AgentSession
    @State private var inStudio = false
    /// The DXF or DWG drawing being looked at, over the start page.
    @State private var drawing: DrawingDocument?
    @State private var drawingError: String?
    @State private var showSettings = false
    @State private var push = AIProxyPush.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow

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
                          openSettings: openSettings)
                    .transition(.pushedAside)
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(agent: agent) }
        // A DXF or DWG opened from Finder or Files ("Open With Nurby").
        .onOpenURL { url in
            guard url.isFileURL, DrawingDocument.isDrawing(url) else { return }
            Task {
                do {
                    let d = try await DrawingDocument.open(url)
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
            push.agent = agent
            design.onDelete = { [agent] name in agent.designDeleted(name) }
            design.onRename = { [agent] old, new in agent.designRenamed(from: old, to: new) }
            if ProcessInfo.processInfo.arguments.contains("-NurbyDemo") {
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
        }
        // AI Proxy finishes a model call without the app: pick the reply up when the app is back.
        .onChange(of: scenePhase) { if scenePhase == .active { Task { await resume() } } }
        .onChange(of: push.arrivals) { Task { await resume() } }
        .onChange(of: push.opened) { Task { await resume() } }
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
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ view: UIView, context: Context) {}

    final class Probe: UIView, NSToolbarDelegate {
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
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
