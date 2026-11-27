import SwiftUI

@main
struct NurbyApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// The start page, or the studio for the open design. One SolidCraft session and one agent
/// serve both.
struct RootView: View {
    @State private var design = DesignModel()
    @State private var agent = AgentSession()
    @State private var inStudio = false
    @State private var showSettings = false

    var body: some View {
        // The studio slides in over the start page like a navigation push (and back out),
        // without a navigation stack: a pushed screen keeps the hidden status bar's safe area
        // (a strip down the side on the iPhone Duo), so the studio would stop short of the edge.
        ZStack {
            if inStudio {
                StudioView(design: design, agent: agent, goHome: { withAnimation(.push) { inStudio = false } },
                           openSettings: { showSettings = true })
                    // Slide as one piece: without it the dock's panels land in place a few frames
                    // ahead of the rest as the studio slides in.
                    .geometryGroup()
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            } else {
                StartView(design: design, agent: agent, open: { withAnimation(.push) { inStudio = true } },
                          openSettings: { showSettings = true })
                    .transition(.pushedAside)
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(agent: agent) }
        .task {
            if ProcessInfo.processInfo.arguments.contains("-NurbyDemo") {
                await design.newDesign()
                await design.buildDemo()
                inStudio = true
            } else if ProcessInfo.processInfo.arguments.contains("-NurbyStudio") {
                await design.restore()
                inStudio = true
            }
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
