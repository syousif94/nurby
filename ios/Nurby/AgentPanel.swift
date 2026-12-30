import SwiftUI

/// The agent chat: your messages in bubbles, the agent's replies as plain text, each tool call
/// as a compact row; the composer (`footer`) sits at the bottom.
struct AgentPanel<Footer: View>: View {
    @Bindable var agent: AgentSession
    let design: DesignModel
    /// Puts the panel away (the Mac's `HoverChat`): a button at the header's end.
    var hide: (() -> Void)?
    var openSettings: () -> Void
    @Binding var draft: String
    var focus: () -> Void
    /// While a sketch or feature panel is open: just the composer (or a connect button), no
    /// header or transcript, so the editor gets the height.
    var collapsed = false
    /// Room kept on the right for a camera that the panel runs past (`StudioView.cameraStrip`),
    /// so the composer and the intro stay out from under it.
    var cameraClearance: CGFloat = 0
    /// No glass of its own: the Mac's `HoverChat` draws it.
    var bare = false
    @ViewBuilder var footer: Footer
    /// Tool rows opened to show their arguments and result.
    @State private var expanded: Set<UUID> = []
    /// Intelligram's Manage account, opened from a 402 / 429 error row.
    @State private var managing = false

    var body: some View {
        Group {
            if collapsed {
                Group {
                    if agent.hasKey {
                        footer
                    } else {
                        Button(action: openSettings) {
                            Label(agent.provider == .aiProxy ? "Sign in to Nurby AI for the agent" : "Add an API key for the agent", systemImage: "key.horizontal")
                                .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .tint(Theme.agent)
                    }
                }
                .padding(.trailing, cameraClearance)
                .padding(12)
            } else if !agent.hasKey {
                // The intro scrolls under the header, from the panel's top edge down.
                connect.padding(.trailing, cameraClearance).overlay(alignment: .top) { header.padding(12).dockGrip() }
            } else {
                // The list of chats and a chat are two pages: opening one pushes it in from the right, back
                // slides the list in again from the left. Both fill the panel: the header's buttons and the
                // message box float over them on glass, and what is said scrolls under both to the panel's edges.
                ZStack {
                    if agent.entries.isEmpty {
                        chatList.transition(.move(edge: .leading).combined(with: .opacity))
                    } else {
                        transcript.transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.snappy(duration: 0.3), value: agent.entries.isEmpty)
                // Docked along the bottom, the header and the margin around it drag up and down to resize the panels.
                .safeAreaInset(edge: .top, spacing: 0) { header.padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4).dockGrip() }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    footer.padding(.trailing, cameraClearance).padding(.horizontal, 12).padding(.bottom, 12).padding(.top, 4)
                }
            }
        }
        .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
        .glassEffect(bare ? .identity : .regular, in: .rect(cornerRadius: Theme.panelRadius))
        .sheet(isPresented: $managing, onDismiss: { Task { await agent.refreshProxyStatus() } }) {
            if agent.proxyAccount != nil { AIProxyAccountView(agent: agent) }
        }
    }

    /// This design's saved chats, newest first; while something is typed on the list, the ones that say it.
    private var chats: [AgentSession.Chat] { agent.chats(for: design.name).filter { $0.matches(draft) } }
    private var searching: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// An empty chat: what to do, and this design's chats to pick up. Bottom-anchored, so the chats sit
    /// just above the input and a short panel scrolls them instead of overflowing.
    private var chatList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                recents.padding(.top, 6)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 0, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(agent.entries) { e in row(e).id(e.id) }
                    if agent.busy, agent.entries.last?.live != true {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Working…").font(.caption).foregroundStyle(.secondary) }
                            .id("busy")
                    }
                    ForEach(agent.queued) { q in queuedRow(q).id(q.id) }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 0, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            // A tap on the messages puts the keyboard away (taps on rows still work).
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            .onChange(of: agent.queued.count) {
                if let id = agent.queued.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
            }
            .onChange(of: agent.entries.count) {
                withAnimation { proxy.scrollTo(agent.busy && agent.entries.last?.live != true ? AnyHashable("busy") : AnyHashable(agent.entries.last?.id), anchor: .bottom) }
            }
            // Streaming thinking grows the last row: keep it in view.
            .onChange(of: agent.entries.last?.live == true ? agent.entries.last?.text.count : nil) {
                if let id = agent.entries.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    /// One glass bar: "Chat", with a back chevron to the design's list of chats while one is open; the cost, new
    /// chat and settings on the right. An empty chat is the list, so it has neither button.
    private var header: some View {
        let inChat = agent.hasKey && !agent.entries.isEmpty
        return HStack(spacing: 6) {
            if inChat {
                // A chat that is running carries on behind the list.
                Button(action: agent.anotherChat) { HeaderIcon(symbol: "chevron.left") }
                    .accessibilityLabel("All chats")
            }
            Text("Chat").font(.headline).padding(.leading, inChat ? 4 : 12)
            Spacer(minLength: 4)
            if agent.total.promptTokens > 0 { chatCost }
            if inChat {
                Button(action: agent.anotherChat) { HeaderIcon(symbol: "square.and.pencil") }
                    .accessibilityLabel("New chat")
            }
            Button(action: openSettings) { HeaderIcon(symbol: "gearshape") }.accessibilityLabel("Settings")
            if let hide {
                Button(action: hide) { HeaderIcon(symbol: "chevron.down") }.accessibilityLabel("Hide chat")
            }
        }
        .frame(minHeight: 34)
        .padding(4)
        .glassEffect(in: .capsule)   // one bar across the top, floating over the chat
        .tint(.primary)
    }

    /// The running cost of this chat; tap for the token breakdown.
    private var chatCost: some View {
        let t = agent.total
        return Menu {
            Text("This chat: \(t.cost.map(Usage.dollars) ?? "cost unknown")")
            Text("\(Usage.tokens(t.input)) input · \(Usage.tokens(t.output)) output")
            Text("\(Usage.tokens(t.cacheRead)) cache read · \(Usage.tokens(t.cacheWrite)) cache write")
        } label: {
            Label(t.cost.map(Usage.dollars) ?? "\(Usage.tokens(t.promptTokens + t.output)) tokens", systemImage: "dollarsign.circle")
                .font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
                .padding(.horizontal, 10).frame(height: 28)
                .background(.quaternary.opacity(0.6), in: .capsule)
        }
        .accessibilityLabel("Chat cost")
    }

    /// No key yet: what the agent is and how to connect it.
    private var connect: some View {
        // Scrolls when the panel is shorter than it (a low dock), instead of growing the panel
        // over the tools; centred when there is room.
        GeometryReader { g in
            ScrollView {
                connectContent.frame(maxWidth: .infinity, minHeight: g.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var connectContent: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            ZStack {
                Circle().fill(Theme.agent.opacity(0.12))
                Image(systemName: "key.horizontal.fill").font(.system(size: 26)).foregroundStyle(Theme.agent)
            }
            .frame(width: 64, height: 64)
            VStack(spacing: 6) {
                Text("Design by describing it").font(.title3.weight(.semibold))
                Text("The agent builds and edits this design with the same tools you use. It runs on Claude and other models through Nurby AI (sign in by email), or with your own OpenRouter, Anthropic or OpenAI key.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button(action: openSettings) {
                Label(agent.provider == .aiProxy ? "Sign in to Nurby AI" : "Add an API key", systemImage: agent.provider == .aiProxy ? "person.crop.circle" : "plus")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 18).frame(height: 40)
                    .background(Theme.agent, in: .capsule)
            }
            .buttonStyle(.plain)   // else the Mac draws its own grey button behind the capsule
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 56)   // clear of the header at the top, even at the panel's corners below
    }

    /// Above the input on an empty chat: this design's chats to pick up, or example prompts.
    @ViewBuilder private var recents: some View {
        VStack(alignment: .leading, spacing: 2) {
            if searching {
                // Typing on the list searches it; sending starts a new chat as always.
                if !chats.isEmpty {
                    Text("Chats saying that").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 2)
                    chatRows
                }
            } else if chats.isEmpty {
                Text("Try").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 2)
                ForEach(Self.examples, id: \.self) { ex in
                    Button { draft = ex; focus() } label: {
                        Text(ex).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 14, style: .continuous))
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Text("Chats").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 2)
                chatRows
            }
        }
        .tint(.primary)
    }

    @ViewBuilder private var chatRows: some View {
        ForEach(chats) { c in
            Button { agent.show(c) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.title).font(.subheadline).lineLimit(1)
                        Text(subtitle(c)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    // A chat whose turn is still running behind this list.
                    if agent.runningChats.contains(c.id) { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8).frame(height: 46)
                .contentShape(.rect)
            }
            .contextMenu {
                Button("Delete", systemImage: "trash", role: .destructive) { agent.delete(c) }
            }
        }
    }

    private func subtitle(_ c: AgentSession.Chat) -> String {
        let when = c.updated.formatted(.relative(presentation: .named))
        return when + (c.cost.map { " · " + Usage.dollars($0) } ?? "")
    }

    static var examples: [String] { [
        "A 90 × 60 mm mounting plate, 4 mm thick, with an M3 clearance hole 5 mm in from each corner. Make the sizes parameters.",
        "A cylindrical cup, 70 mm across and 90 mm tall, with 2 mm walls and a filleted rim.",
        "A phone stand: a 80 mm wide base and a back rest leaning at 65°.",
    ] }

    /// A message sent while the agent works: it waits here, faint, until the agent takes it with its next
    /// step. The cross takes it back; after a turn that was stopped or failed, Send sends it.
    private func queuedRow(_ q: AgentSession.Queued) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button { agent.unqueue(q.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
                        .frame(width: 28, height: 28).contentShape(.rect)
                }
                .accessibilityLabel("Don't send")
                Text(q.text).font(.subheadline)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 20))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(q.images.isEmpty ? "Queued" : "Queued, with \(q.images.count == 1 ? "a picture" : "\(q.images.count) pictures")")
                    .font(.caption2).foregroundStyle(.secondary)
                if !agent.busy, q.id == agent.queued.first?.id {
                    Button("Send") { agent.sendQueued(design: design) }.font(.caption2.weight(.semibold))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }

    @ViewBuilder private func row(_ e: AgentSession.Entry) -> some View {
        switch e.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 4) {
                if !e.images.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(e.images.indices, id: \.self) { i in
                            Image(uiImage: e.images[i]).resizable().scaledToFill()
                                .frame(width: e.images.count == 1 ? 180 : 88, height: e.images.count == 1 ? 120 : 88)
                                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
                Text(e.text).font(.subheadline)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(.quaternary, in: .rect(cornerRadius: 20))
                    .contentShape(.contextMenuPreview, .rect(cornerRadius: 20))
                    .contextMenu { copyButton(e.text) }
                if let c = e.context { Text(c).font(.caption2).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        case .agent:
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(e.text)).font(.subheadline)
                if let u = e.usage { usageLine(u) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .contextMenu { copyButton(e.text) }
        case .thinking:
            thinkingRow(e)
        case .tool(let ok):
            toolRow(e, ok: ok)
        case .error:
            errorRow(e)
        case .question:
            questionRow(e)
        }
    }

    /// Something the agent asked: the question on a card, with its answers as buttons while it is the one being
    /// waited on (typing in the message box answers it too).
    private func questionRow(_ e: AgentSession.Entry) -> some View {
        let current = agent.awaitingAnswer && agent.entries.last?.id == e.id
        return VStack(alignment: .leading, spacing: 8) {
            Label("Question", systemImage: "questionmark.bubble.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(Theme.agent)
            Text(LocalizedStringKey(e.text)).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if current {
                ForEach(e.options, id: \.self) { option in
                    Button { agent.send(option, design: design) } label: {
                        Text(option).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(Theme.agent.opacity(0.14), in: .rect(cornerRadius: 12, style: .continuous))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                Text(e.options.isEmpty ? "Type your answer below." : "Or type your own answer below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let u = e.usage { usageLine(u) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.agent.opacity(0.08), in: .rect(cornerRadius: 16, style: .continuous))
        .contextMenu { copyButton(e.text) }
    }

    /// What stopped the agent, with the way on: only the last one offers to try again or go on.
    @ViewBuilder private func errorRow(_ e: AgentSession.Entry) -> some View {
        let detail = ErrorText.clean(e.text)
        let current = !agent.busy && agent.entries.last?.id == e.id
        switch e.action {
        case .signIn:
            ErrorCard(text: .init(title: "Sign in to continue", detail: detail), tone: .setup, symbol: "person.crop.circle",
                      action: .init(title: "Sign in to Nurby AI", symbol: "envelope.fill", run: openSettings))
        case .settings:
            ErrorCard(text: .init(title: "One thing first", detail: detail), tone: .setup, symbol: "key.horizontal.fill",
                      action: .init(title: "Open Settings", symbol: "gearshape", run: openSettings))
        case .manageAccount:
            ErrorCard(text: .init(title: "Check your account", detail: detail), tone: .setup, symbol: "creditcard.fill",
                      action: agent.proxyAccount == nil ? nil : .init(title: "Manage account", symbol: "creditcard") { managing = true })
        case .carryOn:
            ErrorCard(text: .init(title: "Paused", detail: detail), tone: .setup, symbol: "pause.fill",
                      action: current ? .init(title: "Continue", symbol: "play.fill") { agent.send("continue", design: design) } : nil)
        case .retry:
            ErrorCard(text: .init(title: "The model didn't answer", detail: detail),
                      action: current ? .init(title: "Try again", symbol: "arrow.clockwise") { agent.retry(design: design) } : nil)
        case nil:
            ErrorCard(text: .init(title: "The agent stopped", detail: detail))
        }
    }

    /// The model's thinking, as a row like a tool call: while it streams, its last four lines show and
    /// scroll up as more arrives; tap to read all of it.
    private func thinkingRow(_ e: AgentSession.Entry) -> some View {
        let open = expanded.contains(e.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.25)) {
                    if open { expanded.remove(e.id) } else { expanded.insert(e.id) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(e.live ? "Thinking…" : "Thought", systemImage: "brain")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .symbolEffect(.pulse, isActive: e.live)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu { if !e.text.isEmpty { copyButton(e.text, "Copy Thinking") } }
            if open {
                Text(e.text)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 20)
            } else if e.live, !e.text.isEmpty {
                // The tail, bottom-aligned in a four-line window that fades out at the top.
                Text(Self.tail(e.text))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(4, reservesSpace: false)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .bottomLeading)
                    .mask(LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0), .init(color: .black, location: 0.45)],
                                         startPoint: .top, endPoint: .bottom))
                    .padding(.leading, 20)
                    .animation(.easeOut(duration: 0.15), value: e.text.count)
            }
        }
    }

    /// The end of some text: about the last few lines' worth, so `.head` truncation keeps the newest words.
    private static func tail(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(4).joined(separator: "\n")
        return lines.count > 600 ? "…" + lines.suffix(600) : lines
    }

    /// A tool call: one line that taps open to its arguments and result (and any picture it returned).
    private func toolRow(_ e: AgentSession.Entry, ok: Bool) -> some View {
        let open = expanded.contains(e.id)
        let hasDetail = e.arguments != nil || e.result != nil || !e.images.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.25)) {
                    if open { expanded.remove(e.id) } else { expanded.insert(e.id) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(e.text, systemImage: ok ? "gearshape" : "exclamationmark.triangle")
                        .font(.caption.monospaced())
                        .foregroundStyle(ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.conflict))
                        .lineLimit(open ? nil : 3)
                        .multilineTextAlignment(.leading)
                    if hasDetail {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    Spacer(minLength: 4)
                    if let u = e.usage { usageLine(u) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!hasDetail)
            .contextMenu {
                copyButton(e.text, "Copy Call")
                if let a = e.arguments, a != "{}", !a.isEmpty { copyButton(a, "Copy Arguments") }
                if let r = e.result, !r.isEmpty { copyButton(r, ok ? "Copy Result" : "Copy Error") }
            }
            if !e.images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(e.images.indices, id: \.self) { i in
                        Image(uiImage: e.images[i]).resizable().scaledToFit()
                            .frame(maxWidth: open ? .infinity : 160, maxHeight: open ? 260 : 100, alignment: .leading)
                            .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    }
                }
            }
            if open {
                if let a = e.arguments, a != "{}", !a.isEmpty { detailBlock("Arguments", a) }
                if let r = e.result, !r.isEmpty { detailBlock(ok ? "Result" : "Error", r) }
            }
        }
    }

    private func detailBlock(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Text(text.count > 6000 ? String(text.prefix(6000)) + "\n…" : text)
                    .font(.caption2.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(8)
            }
            .frame(maxHeight: 220)
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10, style: .continuous))
        }
        .padding(.leading, 20)
    }

    /// A context-menu item that puts `text` on the clipboard.
    private func copyButton(_ text: String, _ title: String = "Copy") -> some View {
        Button(title, systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
    }

    /// What one model call cost: "$0.012 · 18.2k in · 640 out".
    private func usageLine(_ u: Usage) -> some View {
        Text(u.label).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
    }
}
