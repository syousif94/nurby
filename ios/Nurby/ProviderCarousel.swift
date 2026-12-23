import SwiftUI

// Settings' provider cards, their moving backdrops and the Mac's update card.
// (Same file in Traces and Nurby; keep the two in step.)

/// One provider's card: what it is called, one line on what it is, and which backdrop it gets.
struct ProviderCardInfo: Identifiable, Equatable {
    enum Look { case house, routes, clay, bloom }
    let id: String
    let title: String
    let tagline: String
    let symbol: String
    let look: Look
}

/// A provider's moving backdrop (ProviderShaders.metal). Stands still with Reduce Motion.
struct ProviderBackdrop: View {
    let look: ProviderCardInfo.Look
    /// The app's own two colours, for its own AI's card.
    var tint: (Color, Color) = (.blue, .indigo)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
            let time = Float(context.date.timeIntervalSince(Self.start))
            GeometryReader { geo in
                Rectangle().fill(.black)
                    .colorEffect(shader(size: geo.size, time: time))
            }
        }
        .accessibilityHidden(true)
    }

    private func shader(size: CGSize, time: Float) -> Shader {
        switch look {
        case .house: ShaderLibrary.providerAurora(.float2(size), .float(time), .color(tint.0), .color(tint.1))
        case .routes: ShaderLibrary.providerRoutes(.float2(size), .float(time))
        case .clay: ShaderLibrary.providerClay(.float2(size), .float(time))
        case .bloom: ShaderLibrary.providerBloom(.float2(size), .float(time))
        }
    }
}

/// The providers as cards in a row that moves one card a swipe (or a click on a neighbour, or a dot).
/// `browsing` is the card in the middle, whose settings show below; `active` is the provider the agent
/// runs on, marked "In use" on its card and by the coloured dot. The other cards have a Use button.
struct ProviderCarousel: View {
    let providers: [ProviderCardInfo]
    @Binding var browsing: String
    let active: String
    var tint: (Color, Color) = (.blue, .indigo)
    var accent: Color = .blue
    let use: (String) -> Void
    @State private var position: String?

    private let peek: CGFloat = 26
    private let gap: CGFloat = 10
    private let radius: CGFloat = 22

    init(providers: [ProviderCardInfo], browsing: Binding<String>, active: String,
         tint: (Color, Color) = (.blue, .indigo), accent: Color = .blue, use: @escaping (String) -> Void) {
        self.providers = providers
        _browsing = browsing
        self.active = active
        self.tint = tint
        self.accent = accent
        self.use = use
        _position = State(initialValue: browsing.wrappedValue)
    }

    var body: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: gap) {
                    ForEach(providers) { p in
                        card(p)
                            .containerRelativeFrame(.horizontal)
                            .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                                content.scaleEffect(phase.isIdentity ? 1 : 0.94).opacity(phase.isIdentity ? 1 : 0.72)
                            }
                            .id(p.id)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, peek, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $position, anchor: .center)
            .scrollIndicators(.hidden)
            .frame(height: 164)

            HStack(spacing: 7) {
                ForEach(providers) { p in
                    Button { show(p.id) } label: {
                        Capsule()
                            .fill(p.id == active ? AnyShapeStyle(accent) : AnyShapeStyle(Color.secondary.opacity(0.35)))
                            .frame(width: p.id == browsing ? 22 : 8, height: 8)
                            .frame(height: 20).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.id == active ? "\(p.title), in use" : p.title)
                }
            }
            .animation(.snappy, value: browsing)

            Text(note)
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, peek)
        }
        .onChange(of: position) { _, p in if let p, p != browsing { browsing = p } }
        .onChange(of: browsing) { _, b in if position != b { withAnimation(.snappy) { position = b } } }
    }

    private var note: String {
        let name = { (id: String) in providers.first { $0.id == id }?.title ?? id }
        return browsing == active ? "\(name(active)) runs the agent. Swipe to look at the others."
                                  : "Looking at \(name(browsing)). \(name(active)) still runs the agent."
    }

    private func show(_ id: String) {
        withAnimation(.snappy) { browsing = id; position = id }
    }

    private func card(_ p: ProviderCardInfo) -> some View {
        let on = p.id == active
        return ZStack(alignment: .bottomLeading) {
            ProviderBackdrop(look: p.look, tint: tint)
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.title).font(.title2.weight(.bold))
                Text(p.tagline).font(.subheadline).opacity(0.86).lineLimit(2)
            }
            .foregroundStyle(.white)
            .padding(16)
        }
        .overlay(alignment: .topLeading) {
            Image(systemName: p.symbol)
                .font(.headline).foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.18), in: .rect(cornerRadius: 10, style: .continuous))
                .padding(14)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .topTrailing) {
            Group {
                if on {
                    Label("In use", systemImage: "checkmark.circle.fill")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.black)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.white, in: .capsule)
                } else {
                    Button { use(p.id); show(p.id) } label: {
                        Text("Use").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .background(.white.opacity(0.22), in: .capsule)
                            .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Use \(p.title)")
                }
            }
            .padding(14)
        }
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(on ? 0.9 : 0.14), lineWidth: on ? 2 : 1)
        }
        .contentShape(.rect(cornerRadius: radius, style: .continuous))
        .onTapGesture { show(p.id) }
        .accessibilityElement(children: .contain)
    }
}

#if os(macOS) || targetEnvironment(macCatalyst)
/// The Mac's updates, as one card: a tile that says how things stand at a glance, the version, when it
/// last looked, and the one thing to do next (`Updater`).
struct UpdateCard: View {
    let app: String
    @Binding var automatic: Bool
    var accent: Color = .blue
    private let updater = Updater.shared

    private enum Mood { case current, busy, ready, trouble, off }

    private var mood: Mood {
        switch updater.state {
        case .unavailable: .off
        case .checking, .downloading: .busy
        case .ready: .ready
        case .failed: .trouble
        case .idle: .current
        }
    }

    private var symbol: String {
        switch updater.state {
        case .unavailable: "lock.fill"
        case .checking: "arrow.triangle.2.circlepath"
        case .downloading: "arrow.down"
        case .ready: "arrow.up"
        case .failed: "exclamationmark"
        case .idle: updater.lastChecked == nil ? "clock" : "checkmark"
        }
    }

    private var colors: [Color] {
        switch mood {
        case .current: updater.lastChecked == nil ? [.gray, .gray.opacity(0.7)] : [.green, .mint]
        case .busy: [accent, accent.opacity(0.65)]
        case .ready: [accent, .purple]
        case .trouble: [.orange, .red]
        case .off: [.gray, .gray.opacity(0.7)]
        }
    }

    private var title: String {
        switch updater.state {
        case .unavailable: "Updates are off for this copy"
        case .checking: "Checking for updates…"
        case .downloading(let name): "Downloading \(name)…"
        case .ready(let name): "\(app) \(name) is ready"
        case .failed: "\(app) couldn't update"
        case .idle: updater.lastChecked == nil ? "Not checked yet" : "\(app) is up to date"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: updater.state == .checking)
                    .symbolEffect(.bounce, value: mood == .ready)
                    .frame(width: 48, height: 48)
                    .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: .rect(cornerRadius: 13, style: .continuous))
                    .shadow(color: colors[0].opacity(0.35), radius: 8, y: 3)
                    .animation(.smooth, value: mood)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).contentTransition(.opacity)
                    detail.font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                action
            }
            if case .downloading = updater.state {
                ProgressView().progressViewStyle(.linear).tint(accent)
            }
        }
        .padding(.vertical, 6)
        .animation(.smooth, value: updater.state)
        if mood != .off {
            Toggle("Update automatically", isOn: $automatic)
        }
    }

    @ViewBuilder private var detail: some View {
        switch updater.state {
        case .unavailable(let why), .failed(let why):
            Text(why)
        case .ready:
            Text("You have \(updater.label). The new version goes in when you quit.")
        default:
            if let checked = updater.lastChecked {
                Text("Version \(updater.label) · checked \(checked, format: .relative(presentation: .named))")
            } else {
                Text("Version \(updater.label)")
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch updater.state {
        case .unavailable:
            EmptyView()
        case .ready:
            Button("Restart to Update") { updater.restartToUpdate() }
                .buttonStyle(.borderedProminent).tint(accent)
        default:
            Button("Check Now") { Task { await updater.check() } }
                .buttonStyle(.bordered)
                .disabled(!updater.canCheck)
        }
    }
}
#endif
