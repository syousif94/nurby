import SwiftUI

/// What the account screen shows, read from `GET /account` and `GET /account/charges` with one sign-in.
/// A server from before those (404) puts it in `.web`: the screen is the management web view instead.
@MainActor @Observable
final class AIProxyAccountModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
        /// The server has no native account yet: the web dashboard does it all.
        case web
    }

    let account: AIProxy.Account
    private let session: URLSession

    private(set) var phase = Phase.loading
    private(set) var info: AIProxy.AccountInfo?
    /// The key was revoked or the app disconnected (401): whoever shows this signs out.
    private(set) var signedOut = false

    private(set) var charges: [AIProxy.Charge] = []
    private(set) var hasMore = false
    /// Nil until the first page came (or failed).
    private(set) var chargesLoaded = false
    private(set) var chargesError: String?
    private(set) var loadingCharges = false

    private(set) var savingLimit = false
    private(set) var limitError: String?

    init(account: AIProxy.Account, session: URLSession = .shared) {
        self.account = account
        self.session = session
    }

    /// The account, then the first page of charges. What is already shown stays while it reloads.
    func load() async {
        if info == nil { phase = .loading }
        do {
            info = try await AIProxy.accountInfo(account, session: session)
            phase = .loaded
        } catch {
            if !handle(error), info == nil { phase = .failed(AIProxy.message(error)) }
            return
        }
        await loadCharges(reset: true)
    }

    /// The first page again, or (`reset` false) the page after the last charge shown.
    func loadCharges(reset: Bool = false) async {
        guard !loadingCharges else { return }
        loadingCharges = true
        defer { loadingCharges = false }
        do {
            let page = try await AIProxy.charges(account, before: reset ? nil : charges.last?.created_at, session: session)
            let known = reset ? [] : Set(charges.map(\.id))
            charges = (reset ? [] : charges) + page.data.filter { !known.contains($0.id) }
            hasMore = page.has_more == true && !page.data.isEmpty
            chargesError = nil
            chargesLoaded = true
        } catch {
            if !handle(error) { chargesError = error is AIProxy.Unavailable ? "This server has no billing history yet." : AIProxy.message(error) }
        }
    }

    /// Sets the daily limit; false (with `limitError`, the server's own words on a 400) when it wasn't taken.
    @discardableResult
    func setLimit(_ limit: Double) async -> Bool {
        guard !savingLimit else { return false }
        savingLimit = true
        limitError = nil
        defer { savingLimit = false }
        do {
            info = try await AIProxy.setLimit(limit, account: account, session: session)
            return true
        } catch {
            if !handle(error) { limitError = error is AIProxy.Unavailable ? "This server can't change the limit here yet." : AIProxy.message(error) }
            return false
        }
    }

    func clearLimitError() { limitError = nil }

    /// Signed out (401), or no native account on this server (404 on the account itself). True when it was one of those.
    private func handle(_ error: Error) -> Bool {
        if AIProxy.Failure(error) == .signedOut { signedOut = true; return true }
        if error is AIProxy.Unavailable, info == nil { phase = .web; return true }
        return false
    }

    /// The dollars in what was typed ("25", "$25", "12,5"), nil when it isn't a number.
    static func amount(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: ".")
        guard let v = Double(t), v.isFinite else { return nil }
        return v
    }

    /// "$20" or "$12.50": a limit, or a charge's amounts.
    static func money(_ v: Double, cents: Bool = false) -> String {
        !cents && v == v.rounded() ? String(format: "$%.0f", v) : String(format: "$%.2f", v)
    }
}

/// Nurby AI's account, drawn by the app: status, card (managed on the web), daily limit, usage, billing
/// history and connected apps. On a server without `GET /account` it is the web dashboard, as before.
struct AIProxyAccountView: View {
    @Bindable var agent: AgentSession
    @Environment(\.dismiss) private var dismiss
    @State private var model: AIProxyAccountModel?
    @State private var managingCard = false
    @State private var limitText = ""
    @FocusState private var editingLimit: Bool

    var body: some View {
        Group {
            if let model {
                if model.phase == .web {
                    AIProxyManageView(server: agent.proxyServer, key: model.account.key)
                } else {
                    native(model)
                }
            } else {
                Color.clear
            }
        }
        .task {
            guard model == nil, let account = agent.proxyAccount else { return }
            let m = AIProxyAccountModel(account: account)
            model = m
            await m.load()
            resetLimit()
        }
        // The key was revoked, or signed out elsewhere: the same as everywhere else, and nothing left to show.
        .onChange(of: model?.signedOut == true) { _, out in
            if out, agent.proxyAccount == model?.account { agent.proxySignOut() }
        }
        .onChange(of: agent.proxyAccount == nil) { _, out in if out { dismiss() } }
    }

    private func native(_ model: AIProxyAccountModel) -> some View {
        NavigationStack {
            Form {
                switch model.phase {
                case .loading, .web:
                    Section { HStack { ProgressView(); Text("Loading your account…").foregroundStyle(.secondary) } }
                case .failed(let why):
                    Section {
                        ErrorCard(text: .init(title: "Couldn't load your account", detail: ErrorText.clean(why)),
                                  action: .init(title: "Try again", symbol: "arrow.clockwise") { Task { await model.load(); resetLimit() } })
                            .listRowInsets(EdgeInsets())
                    }
                case .loaded:
                    if let info = model.info {
                        who(info)
                        card(info)
                        limit(info, model)
                        usage(info)
                        history(model)
                        apps(info)
                        terms(info)
                    }
                }
            }
            .navigationTitle("Nurby AI account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if agent.proxyServer == .test || model.info?.test_mode == true { ToolbarItem(placement: .topBarLeading) { AIProxyTestBadge() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await model.load(); resetLimit() }
            // Only the card lives on the web. Back from it: the card and status may have changed.
            .sheet(isPresented: $managingCard, onDismiss: { Task { await model.load(); if !editingLimit { resetLimit() }; await agent.refreshProxyStatus() } }) {
                AIProxyManageView(server: agent.proxyServer, key: model.account.key)
            }
        }
    }

    // MARK: Sections

    private func who(_ info: AIProxy.AccountInfo) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(info.email ?? model?.account.email ?? "").font(.headline).lineLimit(1).truncationMode(.middle)
                switch info.billing {
                case .active: Label("Active", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                case .noCard: Label("No card: add one to use the agent", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case .pastDue: Label("Payment failed: update your card", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                case .freeTier: Label("Free: this account is never charged", systemImage: "gift.fill").foregroundStyle(Theme.accent)
                }
            }
            .font(.subheadline)
            .padding(.vertical, 2)
        }
    }

    private func card(_ info: AIProxy.AccountInfo) -> some View {
        Section("Card") {
            HStack(spacing: 10) {
                Image(systemName: "creditcard").foregroundStyle(.secondary)
                Text(info.card ?? "No card").foregroundStyle(info.card == nil ? .secondary : .primary).monospacedDigit()
                Spacer(minLength: 8)
                Button(info.card == nil ? "Add card" : "Manage card") { managingCard = true }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func limit(_ info: AIProxy.AccountInfo, _ model: AIProxyAccountModel) -> some View {
        Section {
            AIProxySpendMeter(spent: info.usage_today ?? 0, limit: info.limit)
            HStack(spacing: 8) {
                Text("Daily limit")
                Spacer(minLength: 8)
                Text("$").foregroundStyle(.secondary)
                TextField("Limit", text: $limitText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 72)
                    .focused($editingLimit)
                    .onSubmit { saveLimit(info, model) }
                    .onChange(of: limitText) { model.clearLimitError() }
                    .accessibilityLabel("Daily limit in dollars")
                if model.savingLimit {
                    ProgressView()
                } else if limitChanged(info) {
                    Button("Save") { saveLimit(info, model) }.buttonStyle(.borderedProminent).controlSize(.small)
                }
            }
            if let e = model.limitError {
                Label(ErrorText.clean(e), systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("Spending")
        } footer: {
            if let lo = info.limit_min, let hi = info.limit_max {
                Text("The most Nurby AI can spend in a day, across all your apps: \(AIProxyAccountModel.money(lo)) to \(AIProxyAccountModel.money(hi)).")
            } else {
                Text("The most Nurby AI can spend in a day, across all your apps.")
            }
        }
    }

    private func usage(_ info: AIProxy.AccountInfo) -> some View {
        Section {
            amountRow("Not billed yet", info.usage)
            amountRow("Last 30 days", info.usage_30d)
            ForEach(info.usage_by_app ?? []) { app in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(app.name ?? app.app)
                        if let n = app.requests { Text("\(n) request\(n == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 8)
                    Text(Usage.dollars(app.usage ?? 0)).foregroundStyle(.secondary).monospacedDigit()
                }
                .padding(.leading, 14)
            }
        } header: {
            Text("Usage")
        }
    }

    private func amountRow(_ title: String, _ value: Double?) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(value.map(Usage.dollars) ?? "–").fontWeight(.semibold).monospacedDigit()
        }
    }

    private func history(_ model: AIProxyAccountModel) -> some View {
        Section("Billing history") {
            ForEach(model.charges) { ChargeRow(charge: $0) }
            if let e = model.chargesError {
                ErrorCard(text: .init(title: "Couldn't load the billing history", detail: ErrorText.clean(e)),
                          action: .init(title: "Try again", symbol: "arrow.clockwise") { Task { await model.loadCharges(reset: model.charges.isEmpty) } })
                    .listRowInsets(EdgeInsets())
            } else if model.loadingCharges {
                HStack { ProgressView(); Text("Loading charges…").foregroundStyle(.secondary) }
            } else if model.chargesLoaded && model.charges.isEmpty {
                Text("No charges yet.").foregroundStyle(.secondary)
            } else if model.hasMore {
                Button("Show older charges") { Task { await model.loadCharges() } }
            }
        }
    }

    private func apps(_ info: AIProxy.AccountInfo) -> some View {
        Section("Connected apps") {
            let keys = info.keys ?? []
            if keys.isEmpty { Text("No apps connected.").foregroundStyle(.secondary) }
            ForEach(keys) { key in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: Self.symbol(key.device?.platform)).foregroundStyle(.secondary).frame(width: 22)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(key.name ?? key.app ?? "App")
                            if key.current == true {
                                Text("This device").font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.15), in: .capsule)
                            }
                        }
                        if let device = key.device {
                            if let name = device.name { Text(name).font(.subheadline).foregroundStyle(.secondary) }
                            if !device.detail.isEmpty { Text(device.detail).font(.caption).foregroundStyle(.secondary) }
                        } else {
                            Text("Unknown device").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let used = Self.date(key.last_used_at) {
                            Text("Last used \(used.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.tertiary)
                        } else if let made = Self.date(key.created_at) {
                            Text("Connected \(made.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func terms(_ info: AIProxy.AccountInfo) -> some View {
        if let terms = info.terms, !terms.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(terms.enumerated()), id: \.offset) { Text($0.element) }
                }
                .font(.footnote).foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            }
        }
    }

    // MARK: Limit

    private func resetLimit() {
        guard let limit = model?.info?.limit else { return }
        limitText = AIProxyAccountModel.money(limit).replacingOccurrences(of: "$", with: "")
    }

    private func limitChanged(_ info: AIProxy.AccountInfo) -> Bool {
        guard let v = AIProxyAccountModel.amount(limitText) else { return !limitText.isEmpty }
        return v != info.limit
    }

    /// Whatever number was typed goes to the server, which says why when it won't take it.
    private func saveLimit(_ info: AIProxy.AccountInfo, _ model: AIProxyAccountModel) {
        guard limitChanged(info), let v = AIProxyAccountModel.amount(limitText) else { resetLimit(); return }
        editingLimit = false
        Task {
            if await model.setLimit(v) {
                resetLimit()
                await agent.refreshProxyStatus()
            }
        }
    }

    static func date(_ ms: Double?) -> Date? {
        guard let ms, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func symbol(_ platform: String?) -> String {
        switch platform {
        case "macos": "laptopcomputer"
        case "ipados": "ipad"
        case "visionos": "visionpro"
        case "ios": "iphone"
        default: "app.badge"
        }
    }
}

/// One charge: the date, how it went and the total; opens to the period and what the total is made of.
private struct ChargeRow: View {
    let charge: AIProxy.Charge
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            if let from = AIProxyAccountView.date(charge.period_start), let to = AIProxyAccountView.date(charge.period_end) {
                line("Period", "\(from.formatted(date: .abbreviated, time: .omitted)) – \(to.formatted(date: .abbreviated, time: .omitted))")
            }
            if let n = charge.requests { line("Requests", "\(n)") }
            line("Usage", money(charge.usage))
            line("Service fee", money(charge.service_fee))
            line("Processing fee", money(charge.processing_fee))
        } label: {
            HStack(spacing: 8) {
                Text(AIProxyAccountView.date(charge.created_at)?.formatted(date: .abbreviated, time: .omitted) ?? "Charge")
                Text(status.0).font(.caption2.weight(.semibold)).foregroundStyle(status.1)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(status.1.opacity(0.15), in: .capsule)
                Spacer(minLength: 8)
                Text(money(charge.total)).fontWeight(.semibold).monospacedDigit()
            }
        }
    }

    private var status: (String, Color) {
        switch charge.status {
        case "paid": ("Paid", .green)
        case "processing": ("Processing", .secondary)
        case "open": ("Open", .orange)
        case "failed": ("Failed", .red)
        default: ((charge.status ?? "Unknown").capitalized, .secondary)
        }
    }

    private func money(_ v: Double?) -> String { v.map { AIProxyAccountModel.money($0, cents: true) } ?? "–" }

    private func line(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }
}
