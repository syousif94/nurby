import AuthenticationServices
import SwiftUI

/// Where the agent runs: the providers as cards down the page (`ProviderStack`), the one in use marked.
/// A card's model button opens the model picker (`ModelPickerSheet`), its gear the key or Nurby AI
/// account (`ProviderSettingsSheet`). A sheet on iPhone and iPad; on the Mac it fills its own window
/// (`SettingsWindow`).
struct SettingsView: View {
    @Bindable var agent: AgentSession
    /// In the Mac's Settings window: no Done button.
    var inWindow = false
    @Environment(\.dismiss) private var dismiss
    @State private var pickingModel: Provider?
    @State private var configuring: Provider?
    @State private var pickedSignedOut = false

    static let cards = [
        ProviderCardInfo(id: Provider.aiProxy.rawValue, title: "Nurby AI", tagline: "Every model, no API keys", look: .house, note: "Powered by Intelligram",
                         points: ["Choose Nurby AI to support Nurby's development.",
                                  "Intelligram provides a single bill for every model across multiple apps. Log in with your email.",
                                  "Intelligram proxies your AI requests, so you get detailed logs and requests can complete in the background, unlike all the other API providers."]),
        ProviderCardInfo(id: Provider.openRouter.rawValue, title: "OpenRouter", tagline: "Any tool-calling model, on your own key", look: .routes),
        ProviderCardInfo(id: Provider.anthropic.rawValue, title: "Anthropic", tagline: "Claude, straight from Anthropic", look: .clay),
        ProviderCardInfo(id: Provider.openAI.rawValue, title: "OpenAI", tagline: "GPT models, straight from OpenAI", look: .bloom),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ProviderStack(providers: Self.cards, active: agent.provider.rawValue, tint: (Theme.accent, .indigo),
                                  model: modelName, prompt: prompt,
                                  use: { id in if let p = Provider(rawValue: id) { agent.provider = p } },
                                  pickModel: { id in
                                      guard let p = Provider(rawValue: id) else { return }
                                      // Nurby AI lists its models before anyone signs in.
                                      if agent.hasKey(p) || p == .aiProxy { pickingModel = p } else { configuring = p }
                                  },
                                  settings: { id in configuring = Provider(rawValue: id) })
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } header: {
                    Text("Agent")
                } footer: {
                    Text("The agent runs on the one with the green border: tap a card to use it. Each keeps its own model and key.")
                }
                #if targetEnvironment(macCatalyst)
                UpdateSection()
                #endif
            }
            .navigationTitle("Settings")
            .toolbar { if !inWindow { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } } }
            // The model's name on the card in use comes from its list.
            .task(id: "\(agent.provider.rawValue)|\(agent.hasKey)") { await agent.loadModels() }
            // A Nurby AI model picked while signed out: on to the sign-in.
            .sheet(item: $pickingModel, onDismiss: { if pickedSignedOut { pickedSignedOut = false; configuring = .aiProxy } }) { p in
                ModelPickerSheet(agent: agent, provider: p) { if p == .aiProxy, !agent.hasKey(p) { pickedSignedOut = true } }
            }
            .sheet(item: $configuring) { ProviderSettingsSheet(agent: agent, provider: $0) }
        }
    }

    private func modelName(_ id: String) -> String? {
        guard let p = Provider(rawValue: id), agent.hasKey(p) || p == .aiProxy else { return nil }
        let model = agent.model(for: p)
        if model.isEmpty { return nil }
        if p == agent.provider { return agent.displayName(model) }
        return model.split(separator: "/").last.map(String.init) ?? model
    }

    private func prompt(_ id: String) -> String {
        guard let p = Provider(rawValue: id) else { return "" }
        if !agent.hasKey(p) { return p == .aiProxy ? "See models" : "Add a key" }
        return "Choose a model"
    }
}

/// One provider's models, searchable, with prices; a tap picks one and closes.
struct ModelPickerSheet: View {
    @Bindable var agent: AgentSession
    let provider: Provider
    /// Called when a model is picked, before the sheet closes.
    var picked: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    /// The models of a provider the agent isn't running on (its own list is `agent.models`).
    @State private var explored: [ModelInfo] = []
    @State private var exploredError: String?

    private var models: [ModelInfo] { provider == agent.provider ? agent.models : explored }
    private var modelError: String? { provider == agent.provider ? agent.modelError : exploredError }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if models.isEmpty && modelError == nil {
                        HStack { ProgressView(); Text("Loading models…").foregroundStyle(.secondary) }
                    }
                    if let e = modelError { ErrorCard(text: ErrorText(e)).listRowInsets(EdgeInsets()) }
                    ForEach(filtered) { m in
                        Button { agent.setModel(m.id, for: provider); picked(); dismiss() } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(m.name).foregroundStyle(.primary)
                                    Text(m.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    if let price = m.price { PriceTag(price: price).padding(.top, 1) }
                                }
                                Spacer(minLength: 8)
                                if agent.model(for: provider) == m.id { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                            .padding(.vertical, 2)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    switch provider {
                    case .openRouter: Text("Only models that can call tools are listed; the agent needs tools to build geometry. Prices are dollars per million input / output tokens, from OpenRouter.")
                    case .aiProxy: Text("Only models that can call tools are listed; Claude models are the anthropic/… ones. Prices are dollars per million input / output tokens, from Nurby AI."
                                        + (agent.hasKey(.aiProxy) ? "" : " Pick one, then sign in to use it."))
                    case .openAI: Text("OpenAI's list has no prices, so chats on these models show tokens, not dollars.")
                    case .anthropic: Text("Prices are dollars per million input / output tokens, at Anthropic's list rates.")
                    }
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models")
            .navigationTitle("\(provider.title) model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await load() }
        }
    }

    private func load() async {
        if provider == agent.provider { await agent.loadModels(); return }
        do {
            explored = try await agent.listModels(for: provider)
        } catch {
            exploredError = "Couldn't load models: \(error.localizedDescription)"
        }
    }

    private var filtered: [ModelInfo] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let chosen = agent.model(for: provider)
        let list = q.isEmpty ? models : models.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
        let sorted = list.filter { $0.id == chosen } + list.filter { $0.id != chosen }
        return Array(sorted.prefix(200))
    }
}

/// One provider's settings: its API key (Keychain), or for Nurby AI the sign-in and account.
struct ProviderSettingsSheet: View {
    @Bindable var agent: AgentSession
    let provider: Provider
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var signingIn = false
    @State private var signInError: String?
    @State private var managing = false
    @State private var key = ""
    @State private var status: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                if provider == .aiProxy {
                    proxyAccount
                } else {
                    Section {
                        SecureField(provider.keyPlaceholder, text: $key)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onSubmit(save)
                        HStack {
                            Button("Save key", action: save).disabled(key.isEmpty || checking)
                            Spacer()
                            if checking { ProgressView() } else if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                        }
                        if agent.hasKey(provider) {
                            Button("Remove key", role: .destructive) { agent.setKey(nil, for: provider); key = ""; status = nil }
                        }
                    } header: {
                        Text(provider.keyName)
                    } footer: {
                        Text("Stored in this device's Keychain and sent only to \(provider.host). Get one at [\(provider.keysLabel)](\(provider.keysURL.absoluteString)).")
                    }
                }
            }
            .navigationTitle(provider.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                status = agent.hasKey(provider) ? "Key saved" : nil
                // What is left on a saved OpenRouter key (a key typed meanwhile has its own answer).
                if provider == .openRouter, let saved = agent.key(for: provider), !saved.isEmpty,
                   let left = await OpenRouter.balance(saved), status == "Key saved" {
                    status = String(format: "Key saved · $%.2f left", left)
                }
                if provider == .aiProxy { await agent.refreshProxyStatus() }
            }
            .sheet(isPresented: $managing, onDismiss: { Task { await agent.refreshProxyStatus() } }) {
                if let key = agent.proxyAccount?.key { AIProxyManageView(server: agent.proxyServer, key: key) }
            }
        }
    }

    /// Nurby AI: what it is and Sign in, or the account with today's spend against the limit, Manage account
    /// and Sign out.
    @ViewBuilder private var proxyAccount: some View {
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Nurby AI").font(.title3.weight(.semibold))
                        if agent.proxyServer == .test { AIProxyTestBadge() }   // only with the `-aiproxyTest` launch argument
                    }
                    Text("Powered by Intelligram").font(.caption).foregroundStyle(.secondary)
                    Text(agent.proxyAccount.map { agent.proxyStatus?.email ?? $0.email } ?? "Every model, no API keys")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if agent.proxyAccount != nil {
                    Image(systemName: "checkmark.seal.fill").font(.title3).foregroundStyle(Theme.accent)
                        .accessibilityLabel("Signed in")
                }
            }
            .padding(.vertical, 4)
            if agent.proxyAccount != nil {
                if let s = agent.proxyStatus {
                    AIProxySpendMeter(spent: s.usage_today ?? 0, limit: s.limit)
                    if s.billing_status == "none" {
                        Label("Add a card in Manage account to use the agent.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    } else if s.billing_status == "past_due" {
                        Label("A payment failed. Update your card in Manage account.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                } else if let e = agent.proxyStatusError {
                    ErrorCard(text: .init(title: "Couldn't check your account", detail: ErrorText.clean(e)))
                } else {
                    HStack { ProgressView(); Text("Checking account…").foregroundStyle(.secondary) }
                }
                HStack {
                    Button { managing = true } label: { Label("Manage account", systemImage: "creditcard") }
                        .buttonStyle(.borderedProminent)
                    Spacer()
                    Button("Sign out", role: .destructive) { agent.proxySignOut() }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    AIProxyPerk(symbol: "square.stack.3d.up.fill", text: "Claude, GPT, Gemini and the rest, on one bill")
                    AIProxyPerk(symbol: "creditcard.fill", text: "Pay for what you use, up to a daily limit you set")
                    AIProxyPerk(symbol: "bell.badge.fill", text: "Keeps working when you leave, and tells you when it is done")
                    AIProxyPerk(symbol: "globe", text: "Searches the web")
                }
                .padding(.vertical, 4)
                Button(action: signIn) {
                    HStack(spacing: 8) {
                        if signingIn { ProgressView() } else { Image(systemName: "envelope.fill") }
                        Text("Sign in with email").fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(signingIn)
                if let signInError { ErrorCard(text: .init(title: "Couldn't sign in", detail: ErrorText.clean(signInError))) }
            }
        } footer: {
            Text(agent.proxyAccount == nil
                 ? "Sign in by email and add a card; you're billed daily for what the agent uses. The key is stored in this device's Keychain."
                 : "Card, receipts, daily limit and usage are in Manage account. Sign out forgets this device's key.")
        }
    }

    private func signIn() {
        let server = agent.proxyServer
        let state = AIProxy.newState()
        signingIn = true
        signInError = nil
        Task {
            defer { signingIn = false }
            do {
                let url = try await webAuth.authenticate(using: AIProxy.connectURL(server, state: state),
                                                         callbackURLScheme: AIProxy.scheme, preferredBrowserSession: .shared)
                let account = try AIProxy.parseCallback(url, state: state, server: server)
                guard server == agent.proxyServer else { return }
                agent.proxySignedIn(account)
                await agent.chooseDefaultModel(for: .aiProxy)
            } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                // Closed by the user: nothing to say.
            } catch {
                signInError = error.localizedDescription
            }
        }
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        checking = true
        Task {
            do {
                status = provider == .anthropic ? try await Anthropic.checkKey(k) : provider == .openAI ? try await OpenRouter.checkOpenAIKey(k) : try await OpenRouter.checkKey(k)
                agent.setKey(k, for: provider)
                key = ""
                await agent.chooseDefaultModel(for: provider)
            } catch {
                status = error.localizedDescription
            }
            checking = false
        }
    }
}

/// One thing Nurby AI gives you, in the signed-out card.
struct AIProxyPerk: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.footnote).foregroundStyle(Theme.accent).frame(width: 20)
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Today's spend, with a bar against the daily limit when there is one (orange from 90%).
struct AIProxySpendMeter: View {
    let spent: Double
    let limit: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("Today")
                Spacer()
                Text(Usage.dollars(spent)).fontWeight(.semibold)
                if let limit { Text("of \(Usage.dollars(limit))").foregroundStyle(.secondary) }
            }
            .monospacedDigit()
            if let limit, limit > 0 {
                ProgressView(value: min(max(spent, 0), limit), total: limit)
                    .tint(spent >= limit * 0.9 ? Color.orange : Theme.accent)
                    .accessibilityLabel("Today's spend against the daily limit")
            }
        }
        .padding(.vertical, 2)
    }
}

/// A model's price on its own line: "$3 in · $15 out  per M tokens", or a green Free.
/// (Same view in Traces' and Nurby's SettingsView; keep the two in step.)
struct PriceTag: View {
    let price: Price

    var body: some View {
        if price.input == 0 && price.output == 0 {
            Text("Free").font(.caption2.weight(.semibold)).foregroundStyle(.green)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(.green.opacity(0.15), in: .capsule)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { amounts; Text("per M tokens").foregroundStyle(.tertiary) }
                amounts
            }
            .font(.caption.monospacedDigit())
            .lineLimit(1)
        }
    }

    private var amounts: some View {
        HStack(spacing: 6) {
            part(price.input, "in")
            Text("·").foregroundStyle(.tertiary)
            part(price.output, "out")
        }
    }

    private func part(_ v: Double, _ what: String) -> some View {
        HStack(spacing: 3) {
            Text(Price.money(v)).fontWeight(.semibold).foregroundStyle(.primary.opacity(0.75))
            Text(what).foregroundStyle(.secondary)
        }
    }
}

#if targetEnvironment(macCatalyst)
/// Mac: how this copy stands against the newest release, and whether it keeps itself current (`UpdateCard`).
private struct UpdateSection: View {
    @State private var automatic = Updater.automatic

    var body: some View {
        Section {
            UpdateCard(app: "Nurby", automatic: $automatic, accent: Theme.accent)
                .onChange(of: automatic) { _, on in
                    Updater.automatic = on
                    if on { Task { await Updater.shared.check() } }
                }
        } header: { Text("Updates") } footer: {
            Text("New versions come from Nurby's releases on GitHub, are checked against its developer's signature and go in when you quit.")
        }
    }
}
#endif
