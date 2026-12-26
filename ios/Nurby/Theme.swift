import SwiftUI

/// Design tokens from the spec: Day (light grey) and Nord (dark), Apple system signal colors.
enum Theme {
    static func ground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x2E3440) : Color(hex: 0xE5E9F0)
    }
    static let accent = Color.blue                       // system blue: actions + agent
    static let agent = Color.blue
    static let free = Color.cyan                         // free geometry, visible sketches
    static let selected = Color.green                    // selected faces
    static let selectedEdge = Color.orange               // selected edges (read better than green on a face)
    static func selection(_ kind: DesignModel.Pick.Kind) -> Color { kind == .edge ? selectedEdge : selected }
    static let conflict = Color.red
    static func selectedRow(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.09) : .black.opacity(0.055)
    }
    /// The studio's floating glass panels; on the Mac, the corner radius of its windows (macOS 27).
    #if targetEnvironment(macCatalyst)
    static let panelRadius: CGFloat = 16
    static let composerRadius: CGFloat = 14
    #else
    static let panelRadius: CGFloat = 40
    static let composerRadius: CGFloat = 26
    #endif
    static let rowRadius: CGFloat = 11
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// A round header button: one symbol on a faint disc, 34 pt.
struct HeaderIcon: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .frame(width: 34, height: 34)
            .background(.primary.opacity(0.07), in: .circle)
            .contentShape(.circle)
    }
}

/// A panel's sections: one glass capsule across the panel, each tab the same width, the one in
/// view tinted like a tool in use. Same as Traces'.
struct GlassTabs<Tab: Hashable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    let title: (Tab) -> String
    @Namespace private var marker

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs, id: \.self) { t in
                let on = t == selection
                Button { withAnimation(.snappy(duration: 0.25)) { selection = t } } label: {
                    Text(title(t))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity).frame(height: 34)
                        .foregroundStyle(on ? Theme.accent : Color.secondary)
                        .background {
                            if on { Capsule().fill(Theme.accent.opacity(0.16)).matchedGeometryEffect(id: "on", in: marker) }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity)
        .glassEffect(in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Section")
    }
}

/// A round glass search button floating at the bottom of a list; a tap opens it into a glass search field.
/// (Same view in Traces' and Nurby's Theme.swift; keep the two in step.)
struct FloatingSearch: View {
    @Binding var text: String
    var prompt = "Search"
    @State private var open = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if open {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.body.weight(.medium)).foregroundStyle(.secondary)
                    TextField(prompt, text: $text)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        #endif
                        .onSubmit { focused = false }
                    Button { text = ""; set(false) } label: {
                        Image(systemName: "xmark.circle.fill").font(.body).foregroundStyle(.secondary)
                            .frame(width: 32, height: 48).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close search")
                }
                .padding(.leading, 16).padding(.trailing, 8)
                .frame(maxWidth: 520)
            } else {
                Button { set(true) } label: {
                    Image(systemName: "magnifyingglass").font(.body.weight(.medium)).foregroundStyle(Color.primary)
                        .frame(width: 48, height: 48).contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(prompt)
            }
        }
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: .capsule)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 16).padding(.bottom, 12)
        // Left empty, the field folds back into the button.
        .onChange(of: focused) { _, on in if !on, open, text.isEmpty { set(false) } }
    }

    private func set(_ on: Bool) {
        withAnimation(.snappy(duration: 0.3)) { open = on }
        if on { Task { focused = true } } else { focused = false }   // the field has to exist before it can take focus
    }
}
