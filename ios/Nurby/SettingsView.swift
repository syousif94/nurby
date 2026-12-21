import AuthenticationServices
import SwiftUI

/// Where the agent runs (AI Proxy, OpenRouter or the Claude API), that provider's key (Keychain) or AI Proxy
/// sign-in, and its model.
struct SettingsView: View {
    @Bindable var agent: AgentSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var signingIn = false
    @State private var signInError: String?
    @State private var managing = false
    @State private var key = ""
    @State private var status: String?
    @State private var checking = false
    @State private var search = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $agent.provider) {
                        ForEach(Provider.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Agent")
                } footer: {
                    switch agent.provider {
                    case .aiProxy: Text("Nurby AI is the easy way: sign in with your email, no API keys. Claude, GPT, Gemini and the rest on one bill, paid by card with a daily limit you set. The agent keeps working when you leave the app and a notification tells you when it is done. It can search the web.")
                    case .openRouter: Text("Your own OpenRouter key: any model that can call tools, billed to your OpenRouter account. It can search the web (about $0.007 a search, on the same bill).")
                    case .anthropic: Text("Your own Anthropic key: Claude models, straight from Anthropic, billed to your Claude Console account.")
                    case .openAI: Text("Your own OpenAI key: GPT models, straight from OpenAI, billed to your OpenAI account.")
                    }
                }

                if agent.provider == .aiProxy {
                    proxyAccount
                } else {
                Section {
                    SecureField(agent.provider.keyPlaceholder, text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit(save)
                    HStack {
                        Button("Save key", action: save).disabled(key.isEmpty || checking)
                        Spacer()
                        if checking { ProgressView() } else if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                    }
                    if agent.hasKey {
                        Button("Remove key", role: .destructive) { agent.apiKey = nil; key = ""; status = nil }
                    }
                } header: {
                    Text(agent.provider.keyName)
                } footer: {
                    Text("Stored in this device's Keychain and sent only to \(agent.provider.host). Get one at [\(agent.provider.keysLabel)](\(agent.provider.keysURL.absoluteString)).")
                }
                }

                Section {
                    if agent.provider == .aiProxy && !agent.hasKey {
                        Text("Sign in to see the models Nurby AI offers.").foregroundStyle(.secondary).font(.footnote)
                    } else if (agent.provider == .anthropic || agent.provider == .openAI) && !agent.hasKey {
                        Text("Add a key to see the models it can use.").foregroundStyle(.secondary).font(.footnote)
                    } else if agent.models.isEmpty && agent.modelError == nil {
                        HStack { ProgressView(); Text("Loading models…").foregroundStyle(.secondary) }
                    }
                    if let e = agent.modelError { Text(e).foregroundStyle(.red).font(.footnote) }
                    ForEach(filtered) { m in
                        Button { agent.model = m.id } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(m.name).foregroundStyle(.primary)
                                    Text(m.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    if let price = m.price { PriceTag(price: price).padding(.top, 1) }
                                }
                                Spacer(minLength: 8)
                                if agent.model == m.id { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                            .padding(.vertical, 2)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(agent.model.isEmpty ? "Model" : "Model · \(agent.model)")
                } footer: {
                    if agent.provider == .openRouter {
                        Text("Only models that can call tools are listed; the agent needs tools to build geometry. Prices are dollars per million input / output tokens, from OpenRouter.")
                    } else if agent.provider == .aiProxy {
                        Text("Only models that can call tools are listed; Claude models are the anthropic/… ones. Prices are dollars per million input / output tokens, from Nurby AI.")
                    } else if agent.provider == .openAI {
                        Text("OpenAI's list has no prices, so chats on these models show tokens, not dollars.")
                    } else {
                        Text("Prices are dollars per million input / output tokens, at Anthropic's list rates.")
                    }
                }
                #if targetEnvironment(macCatalyst)
                UpdateSection()
                #endif
            }
            .searchable(text: $search, prompt: "Search models")
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: agent.provider) {
                key = ""
                status = agent.hasKey ? "Key saved" : nil
            }
            // Again when the AI Proxy server or sign-in changes (they reset the model list).
            .task(id: "\(agent.provider.rawValue)|\(agent.proxyServer.rawValue)|\(agent.proxyAccount?.email ?? "-")|\(agent.hasKey)") {
                await agent.loadModels()
                if agent.provider == .aiProxy { await agent.refreshProxyStatus() }
            }
            .sheet(isPresented: $managing, onDismiss: { Task { await agent.refreshProxyStatus() } }) {
                if let key = agent.proxyAccount?.key { AIProxyManageView(server: agent.proxyServer, key: key) }
            }
        }
    }

    /// AI Proxy: Sign in, or who is signed in, today's spend and limit, Manage account and Sign out.
    @ViewBuilder private var proxyAccount: some View {
        Section {
            if let account = agent.proxyAccount {
                LabeledContent("Signed in as", value: agent.proxyStatus?.email ?? account.email)
                if let s = agent.proxyStatus {
                    LabeledContent("Today") {
                        Text("\(Usage.dollars(s.usage_today ?? 0))" + (s.limit.map { " of \(Usage.dollars($0)) limit" } ?? ""))
                            .monospacedDigit()
                    }
                    if s.billing_status == "none" {
                        Text("Add a card in Manage account to use the agent.").font(.footnote).foregroundStyle(.orange)
                    } else if s.billing_status == "past_due" {
                        Text("A payment failed. Update your card in Manage account.").font(.footnote).foregroundStyle(.orange)
                    }
                } else if let e = agent.proxyStatusError {
                    Text(e).font(.footnote).foregroundStyle(.red)
                } else {
                    HStack { ProgressView(); Text("Checking account…").foregroundStyle(.secondary) }
                }
                Button("Manage account") { managing = true }
                Button("Sign out", role: .destructive) { agent.proxySignOut() }
            } else {
                HStack {
                    Button("Sign in with email", action: signIn).disabled(signingIn)
                    Spacer()
                    if signingIn { ProgressView() }
                }
                if let signInError { Text(signInError).font(.footnote).foregroundStyle(.red) }
            }
        } header: {
            HStack(spacing: 6) {
                Text("Nurby AI account")
                if agent.proxyServer == .test { AIProxyTestBadge() }   // only with the `-aiproxyTest` launch argument
            }
        } footer: {
            Text(agent.proxyAccount == nil
                 ? "Sign in by email and add a card; you're billed daily for what the agent uses, up to a daily limit you set."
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
            } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                // Closed by the user: nothing to say.
            } catch {
                signInError = error.localizedDescription
            }
        }
    }

    private var filtered: [ModelInfo] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? agent.models : agent.models.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
        let sorted = list.filter { $0.id == agent.model } + list.filter { $0.id != agent.model }
        return Array(sorted.prefix(200))
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        let provider = agent.provider
        checking = true
        Task {
            do {
                let result = provider == .anthropic ? try await Anthropic.checkKey(k) : provider == .openAI ? try await OpenRouter.checkOpenAIKey(k) : try await OpenRouter.checkKey(k)
                guard provider == agent.provider else { checking = false; return }
                status = result
                agent.apiKey = k
                key = ""
                await agent.loadModels(force: true)
            } catch {
                status = error.localizedDescription
            }
            checking = false
        }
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
/// Mac: this copy's version, whether it keeps itself current, and what the last check found (`Updater`).
private struct UpdateSection: View {
    @State private var automatic = Updater.automatic
    private let updater = Updater.shared

    var body: some View {
        Section {
            LabeledContent("Version", value: updater.label)
            if case .unavailable(let why) = updater.state {
                Text(why).font(.footnote).foregroundStyle(.secondary)
            } else {
                Toggle("Update automatically", isOn: $automatic)
                    .onChange(of: automatic) { _, on in
                        Updater.automatic = on
                        if on { Task { await updater.check() } }
                    }
                HStack {
                    Group {
                        switch updater.state {
                        case .checking: Text("Checking…")
                        case .downloading(let name): Text("Downloading \(name)…")
                        case .ready(let name): Text("\(name) is ready.")
                        case .failed(let why): Text(why).foregroundStyle(.red)
                        default: Text(updater.lastChecked == nil ? "Not checked yet." : "Nurby is up to date.")
                        }
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if case .ready = updater.state {
                        Button("Restart to Update") { updater.restartToUpdate() }
                    } else {
                        Button("Check Now") { Task { await updater.check() } }.disabled(!updater.canCheck)
                    }
                }
            }
        } header: { Text("Updates") } footer: {
            Text("New versions come from Nurby's releases on GitHub, are checked against its developer's signature and go in when you quit.")
        }
    }
}
#endif
