import SwiftUI

@main
struct NurbyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        #if targetEnvironment(macCatalyst)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await Updater.shared.checkFromMenu() } }
            }
        }
        #endif
    }
}

/// The start page, or the studio for the open design. One SolidCraft session and one agent
/// serve both.
struct RootView: View {
    @State private var design = DesignModel()
    @State private var agent = AgentSession()
    @State private var inStudio = false
    /// The DXF drawing being looked at, over the start page.
    @State private var drawing: DrawingDocument?
    @State private var drawingError: String?
    @State private var showSettings = false
    @State private var push = AIProxyPush.shared
    @Environment(\.scenePhase) private var scenePhase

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
                           openSettings: { showSettings = true })
                    // Slide as one piece: without it the dock's panels land in place a few frames
                    // ahead of the rest as the studio slides in.
                    .geometryGroup()
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            } else {
                StartView(design: design, agent: agent, open: { withAnimation(.push) { inStudio = true } },
                          openDrawing: { d in withAnimation(.push) { drawing = d } },
                          openSettings: { showSettings = true })
                    .transition(.pushedAside)
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(agent: agent) }
        // A DXF opened from Finder or Files ("Open With Nurby").
        .onOpenURL { url in
            guard url.isFileURL, url.pathExtension.lowercased() == "dxf" else { return }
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
