import SwiftUI

// Settings' provider cards, their moving backdrops and the Mac's update card.
// (Same file in Traces and Nurby; keep the two in step.)

/// One provider's card: what it is called, one line on what it is, and which backdrop it gets.
struct ProviderCardInfo: Identifiable, Equatable {
    enum Look { case house, routes, clay, bloom }
    let id: String
    let title: String
    let tagline: String
    let look: Look
    /// A small line under the title, such as who runs the service behind the app's own AI.
    var note: String? = nil
    /// What the provider gives: short bullet points, a line each. A card with points is twice as tall as the others (the app's own AI).
    var points: [String] = []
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

/// The providers as cards down the page, each on its own moving backdrop. The one the agent runs on has a
/// bright blue ring around it; a tap on another card makes it the one. Every card names its model on a button
/// (bottom right) that opens the model picker, and has a gear (top right) for its key or account. A provider
/// that is signed in to in the browser has a Sign In button there instead, until someone is signed in.
struct ProviderStack: View {
    let providers: [ProviderCardInfo]
    let active: String
    var tint: (Color, Color) = (.blue, .indigo)
    /// The provider's model by name, or nil while it has none to show.
    let model: (String) -> String?
    /// What the model button says then ("See models", "Add a key", "Choose a model").
    let prompt: (String) -> String
    let use: (String) -> Void
    let pickModel: (String) -> Void
    let settings: (String) -> Void
    /// Whether the provider is one to sign in to and nobody is signed in: Sign In takes the gear's place.
    var needsSignIn: (String) -> Bool = { _ in false }
    /// Opens the sign-in in the browser.
    var signIn: (String) -> Void = { _ in }
    /// While the browser is open on a sign-in.
    var signingIn = false

    private let radius: CGFloat = 22
    /// The ring around the card in use: a bright blue.
    private static let inUse = Color(red: 0.1, green: 0.55, blue: 1)
    /// How far out from the card the ring's outer edge sits (a 3 pt line and a 3 pt gap).
    private let ring: CGFloat = 6
    /// A card's height; one with points is twice this.
    private let height: CGFloat = 136

    var body: some View {
        VStack(spacing: 14) {
            ForEach(providers) { card($0) }
        }
        .padding(ring)   // room for the ring around the card in use
    }

    private func card(_ p: ProviderCardInfo) -> some View {
        let on = p.id == active
        let signedOut = needsSignIn(p.id)
        // Room kept at the top right for the gear, or for Sign In.
        let corner: CGFloat = signedOut ? 112 : 58
        return ZStack {
            ProviderBackdrop(look: p.look, tint: tint)
            LinearGradient(colors: [.black.opacity(0.28), .black.opacity(0.05), .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
        }
        .frame(height: p.points.isEmpty ? height : height * 2)
        // A tap anywhere on the card (but its buttons) makes it the provider in use.
        .contentShape(.rect)
        .onTapGesture { if !on { use(p.id) } }
        .accessibilityElement()
        .accessibilityLabel(p.title)
        .accessibilityValue(on ? "In use" : "")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(on ? "" : "Uses \(p.title)")
        .accessibilityAction { if !on { use(p.id) } }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(.title3.weight(.bold))
                if let note = p.note { Text(note).font(.caption2.weight(.semibold)).opacity(0.8).padding(.bottom, 2) }
                Text(p.tagline).font(.footnote).opacity(0.88).lineLimit(2)
                if !p.points.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(p.points, id: \.self) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Text("•").accessibilityHidden(true)
                                Text(point).fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.footnote.weight(.medium))
                        }
                    }
                    .padding(.top, 12)
                    .padding(.trailing, 16 - corner)   // under the corner's buttons, the lines run the card's width
                }
            }
            .foregroundStyle(.white)
            .padding(.leading, 16).padding(.top, 14).padding(.trailing, corner)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) {
            Group {
                if signedOut {
                    Button { signIn(p.id) } label: {
                        HStack(spacing: 6) {
                            if signingIn { ProgressView().controlSize(.small).tint(.black) }
                            Text("Sign In")
                        }
                        .font(.subheadline.weight(.bold)).foregroundStyle(.black)
                        .padding(.horizontal, 14).frame(height: 34)
                        .background(.white, in: .capsule)
                        .contentShape(.capsule)
                    }
                    .disabled(signingIn)
                    .accessibilityLabel("Sign in to \(p.title)")
                } else {
                    Button { settings(p.id) } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.black.opacity(0.28), in: .circle)
                            .overlay(Circle().strokeBorder(.white.opacity(0.3)))
                            .contentShape(.circle)
                    }
                    .accessibilityLabel("\(p.title) settings")
                }
            }
            .buttonStyle(.plain)
            .padding(12)
        }
        .overlay(alignment: .bottomTrailing) {
            Button { pickModel(p.id) } label: {
                HStack(spacing: 6) {
                    Text(model(p.id) ?? prompt(p.id)).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold)).opacity(0.8)
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 34)
                .background(.black.opacity(0.28), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.3)))
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(p.title) model")
            .accessibilityValue(model(p.id) ?? prompt(p.id))
            .padding(12)
        }
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
        }
        // In use: a bright blue ring around the card, a small gap out from it.
        .overlay {
            RoundedRectangle(cornerRadius: radius + ring, style: .continuous)
                .strokeBorder(Self.inUse, lineWidth: 3)
                .padding(-ring)
                .opacity(on ? 1 : 0)
                .allowsHitTesting(false)
        }
        .animation(.snappy, value: on)
    }
}

#if os(macOS) || targetEnvironment(macCatalyst)
/// The Mac's updates, as one card: a plain symbol for how things stand, the version, when it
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
        case .unavailable: "lock.circle"
        case .checking: "arrow.triangle.2.circlepath.circle"
        case .downloading: "arrow.down.circle"
        case .ready: "arrow.up.circle"
        case .failed: "exclamationmark.circle"
        case .idle: updater.lastChecked == nil ? "clock" : "checkmark.circle"
        }
    }

    private var color: Color {
        switch mood {
        case .current: updater.lastChecked == nil ? .secondary : .green
        case .busy, .ready: accent
        case .trouble: .orange
        case .off: .secondary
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
                    .font(.system(size: 28))
                    .foregroundStyle(color)
                    .frame(width: 32)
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
