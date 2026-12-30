import Foundation
import Observation
import UIKit

/// The design agent: Claude (Claude API) or an OpenRouter model, driving SolidCraft through the same MCP tools
/// SolidCraft's own agents use (`execute`, `batch`, `inspect_design`, `measure`…).
@MainActor @Observable
final class AgentSession {
    /// What an error row's button does: sign in again (Intelligram 401) or open Intelligram's Manage account (402, 429).
    enum ErrorAction { case signIn, manageAccount
        /// Settings, for a key or a model.
        case settings
        /// Ask the model again, from where the chat stands.
        case retry
        /// Not a failure: the step limit. Goes on.
        case carryOn
    }

    struct Entry: Identifiable {
        enum Kind { case user, agent, thinking, tool(ok: Bool), error
            /// Something the agent asked with `ask_user`: the turn ended there, and the next message answers it.
            case question
        }
        let id = UUID()
        let kind: Kind
        var text: String
        var context: String? = nil
        var images: [UIImage] = []
        /// Tool calls: the call's arguments (pretty JSON) and what it returned, shown when the row is expanded.
        var arguments: String? = nil
        var result: String? = nil
        /// The model call that produced this reply (or, with no reply text, this step's first tool call).
        var usage: Usage? = nil
        /// Thinking that is still streaming in.
        var live = false
        /// Errors: a button under the message.
        var action: ErrorAction? = nil
        /// Questions: answers to pick from.
        var options: [String] = []
    }

    /// A saved conversation (Application Support/Chats/<id>.json): what the recent-chats list shows.
    struct Chat: Identifiable, Hashable {
        let id: UUID
        let title: String
        let design: String
        let updated: Date
        var file: URL? = nil
        /// What the chat has cost so far, when known.
        var cost: Double? = nil
        /// What was said in it (lowercased), for the chat list's search.
        var words = ""

        func matches(_ query: String) -> Bool {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return q.isEmpty || title.lowercased().contains(q) || words.contains(q)
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var busy = false
    /// Saved conversations, newest first.
    private(set) var recentChats: [Chat] = []
    /// Tokens and cost of every model call in this chat so far.
    private(set) var total = Usage()
    private(set) var chatID = UUID()
    /// What the chat is about, in a few words (`OnDeviceAI.chatTitle`, after its first turn); until then it goes by its first message.
    private var chatTitle: String?
    /// Set by the start page for a new design: the studio opens on the chat.
    var opensOnChat = false
    private var chatDesign = ""
    private var history: [[String: Any]] = []
    private var tools: [[String: Any]] = []
    private var task: Task<Void, Never>?

    /// A message sent while a turn was running: it waits until the agent takes it with its next step.
    struct Queued: Identifiable {
        let id = UUID()
        var text: String
        var images: [UIImage] = []
        var drawings: [String] = []
        /// What was selected when it was sent, as the bubble's caption and as the model reads it.
        var caption: String? = nil
        var content: String
    }
    private(set) var queued: [Queued] = []

    /// The sessions of one window: the chat on screen, and the chats still running behind it. Each chat
    /// that runs has a session of its own, so several can work at once.
    @MainActor final class Group {
        var parked: [AgentSession] = []
        /// Puts a session on screen in place of the window's current one.
        var show: ((AgentSession) -> Void)?
        /// The session on screen, once the window has switched chats.
        weak var front: AgentSession?
    }
    @ObservationIgnored var group = Group()

    // What the agent talks through and writes to (tests swap these for stubs and temporary folders).
    private let net: URLSession
    private let pending: AIProxy.PendingStore
    private let chatsDir: URL
    /// Returns once the app is in front: a dropped Intelligram stream is picked up again then.
    var waitActive: @MainActor () async -> Void = { await AIProxy.waitUntilActive() }
    var retryDelay: Duration = .seconds(1)
    /// Called the first time (and each time) a message goes out through Intelligram: asks to allow notifications.
    var askNotifications: (@MainActor () -> Void)?
    /// This device's APNs token (hex), once Apple gave one: registered with Intelligram for the signed-in account.
    var deviceToken: String? { didSet { if deviceToken != oldValue { registerDevice() } } }
    /// Intelligram turn that is running: its sign-in, whether a model call is in flight, and that call's job
    /// once the response's headers named it.
    private var live: (account: AIProxy.Account, calling: Bool, job: String?)?
    private var resuming = false

    /// Where the model runs: Nurby AI until another is picked. Each provider keeps its own key, model and recent models.
    var provider: Provider = Provider(rawValue: UserDefaults.standard.string(forKey: "provider") ?? "") ?? .aiProxy {
        didSet {
            UserDefaults.standard.set(provider.rawValue, forKey: "provider")
            models = []
            modelError = nil
            settingsChanged()
        }
    }
    private var keys: [Provider: String] = Dictionary(uniqueKeysWithValues: Provider.allCases.filter(\.takesKey).compactMap { p in Keychain.read(p.keyAccount).map { (p, $0) } })
    private var chosen: [Provider: String] = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { p in
        UserDefaults.standard.string(forKey: AgentSession.defaultsKey("model", p)).map { (p, $0) } })
    private var recents: [Provider: [String]] = Dictionary(uniqueKeysWithValues: Provider.allCases.map { p in
        (p, UserDefaults.standard.stringArray(forKey: AgentSession.defaultsKey("recentModels", p)) ?? []) })
    private var compactors: [Provider: String] = AgentSession.savedCompactors()
    private static func savedCompactors() -> [Provider: String] {
        Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { p in
            UserDefaults.standard.string(forKey: "compactModel.\(p.rawValue)").map { (p, $0) } })
    }

    /// OpenRouter keeps the original UserDefaults names, so existing settings carry over.
    private static func defaultsKey(_ name: String, _ p: Provider) -> String { p == .openRouter ? name : "\(name).\(p.rawValue)" }

    // MARK: Intelligram

    /// Which Intelligram server (Settings › Developer); each has its own sign-in.
    var proxyServer: AIProxy.Server = .current {
        didSet {
            guard proxyServer != oldValue else { return }
            AIProxy.Server.current = proxyServer
            proxyAccount = AIProxy.account(proxyServer)
            recommended = AIProxy.savedRecommended(proxyServer)
            proxyStatus = nil
            proxyStatusError = nil
            if provider == .aiProxy { models = []; modelError = nil }
            registerDevice()
            settingsChanged()
        }
    }
    /// The current server's sign-in (key, email, API base URL), from the Keychain.
    private(set) var proxyAccount: AIProxy.Account? = AIProxy.account(.current)
    /// `GET {base_url}/key`: email, today's spend and limit.
    private(set) var proxyStatus: AIProxy.Status?
    private(set) var proxyStatusError: String?

    func proxySignedIn(_ account: AIProxy.Account) {
        AIProxy.save(account, for: proxyServer)
        proxyAccount = account
        proxyStatus = nil
        proxyStatusError = nil
        if provider == .aiProxy { models = []; modelError = nil }
        registerDevice()
        reportDevice()
        settingsChanged()
    }

    /// The key and device last sent to `POST key/device` (in flight, taken, or refused with a 404 by a server
    /// from before it): not sent again while both stay the same. Any other failure clears it, so the next
    /// status refresh tries again.
    private var deviceReport: (key: String, device: AIProxy.Device)?

    /// Tells Intelligram which device this key lives on (after sign-in, and when `GET /key` shows another
    /// or none). Silent when it fails.
    func reportDevice() {
        guard let account = proxyAccount else { return }
        let device = AIProxy.Device.current
        if let sent = deviceReport, sent.key == account.key, sent.device == device { return }
        deviceReport = (account.key, device)
        let net = net
        Task {
            do {
                try await AIProxy.reportDevice(device, account: account, session: net)
                if account == proxyAccount, proxyStatus != nil { proxyStatus?.device = device }
            } catch is AIProxy.Unavailable {
                // An older server: nothing to tell it, and no use asking again.
            } catch {
                if deviceReport?.key == account.key, deviceReport?.device == device { deviceReport = nil }
            }
        }
    }

    /// Tells Intelligram where to send this account's notifications (at launch, after sign-in, when the token changes).
    func registerDevice() {
        guard let token = deviceToken, let account = proxyAccount else { return }
        let jobs = AIProxy.Jobs(account: account, session: net)
        Task { try? await jobs.registerDevice(token: token) }
    }

    /// Deletes the current server's stored key, and stops its notifications to this device.
    func proxySignOut() {
        if let token = deviceToken, let account = proxyAccount {
            let jobs = AIProxy.Jobs(account: account, session: net)
            Task { await jobs.unregisterDevice(token: token) }
        }
        AIProxy.save(nil, for: proxyServer)
        proxyAccount = nil
        proxyStatus = nil
        proxyStatusError = nil
        if provider == .aiProxy { models = [] }
        settingsChanged()
    }

    /// Reloads the account status; a 401 means the key was revoked (or this app disconnected): signed out.
    func refreshProxyStatus() async {
        guard let account = proxyAccount else { return }
        let server = proxyServer
        do {
            let status = try await AIProxy.status(account, session: net)
            guard server == proxyServer, account == proxyAccount else { return }
            proxyStatus = status
            proxyStatusError = nil
            if AIProxy.needsReport(status.device, current: .current) { reportDevice() }
        } catch {
            guard server == proxyServer, account == proxyAccount else { return }
            if AIProxy.Failure(error) == .signedOut { proxySignOut() } else { proxyStatusError = error.localizedDescription }
        }
    }

    /// The current provider's key (Keychain; Intelligram's comes from signing in).
    var apiKey: String? {
        get { key(for: provider) }
        set { setKey(newValue, for: provider) }
    }
    /// A provider's key, whether or not the agent runs on it (Settings looks at the others too).
    func key(for p: Provider) -> String? { p == .aiProxy ? proxyAccount?.key : keys[p] }
    func setKey(_ new: String?, for p: Provider) {
        if p == .aiProxy { if new == nil { proxySignOut() }; return }
        keys[p] = new?.isEmpty == false ? new : nil
        Keychain.write(p.keyAccount, keys[p])
        if p == provider, p == .anthropic || p == .openAI { models = [] }
        settingsChanged()
    }
    func hasKey(_ p: Provider) -> Bool { p == .aiProxy ? proxyAccount != nil : !(keys[p] ?? "").isEmpty }
    var hasKey: Bool { hasKey(provider) }

    /// The current provider's model id.
    var model: String {
        get { model(for: provider) }
        set { setModel(newValue, for: provider) }
    }
    /// A provider's model, whether or not the agent runs on it.
    func model(for p: Provider) -> String { chosen[p] ?? "" }
    /// The user's own choice of model (Settings). On Intelligram it stays put from then on; until then the
    /// model follows the server's recommended default.
    func pickModel(_ id: String, for p: Provider) {
        if p == .aiProxy { pickedProxyModel = true }
        setModel(id, for: p)
    }
    func setModel(_ id: String, for p: Provider) {
        chosen[p] = id
        UserDefaults.standard.set(id, forKey: AgentSession.defaultsKey("model", p))
        guard !id.isEmpty else { return }
        recents[p] = Array(([id] + (recents[p] ?? []).filter { $0 != id }).prefix(5))
        UserDefaults.standard.set(recents[p], forKey: AgentSession.defaultsKey("recentModels", p))
        settingsChanged()
    }

    /// The model that writes the summary when a long chat is compacted on this provider (Settings); empty:
    /// the chat's own model.
    func compactModel(for p: Provider) -> String { compactors[p] ?? "" }
    func setCompactModel(_ id: String, for p: Provider) {
        compactors[p] = id.isEmpty ? nil : id
        UserDefaults.standard.set(id.isEmpty ? nil : id, forKey: "compactModel.\(p.rawValue)")
        settingsChanged()
    }

    // MARK: Settings shared between windows

    /// Every window has an agent of its own (the Mac's Settings window too): a change to the provider, a key,
    /// a sign-in or the model in one is posted, and the others read it back from UserDefaults and the Keychain.
    private static let settingsNote = Notification.Name("NurbyAgentSettingsChanged")
    @ObservationIgnored private var applyingSettings = false
    @ObservationIgnored private var settingsObserver: NSObjectProtocol?

    private func settingsChanged() {
        guard !applyingSettings else { return }
        NotificationCenter.default.post(name: Self.settingsNote, object: self)
    }

    private func observeSettings() {
        settingsObserver = NotificationCenter.default.addObserver(forName: Self.settingsNote, object: nil, queue: .main) { [weak self] note in
            let from = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, from != ObjectIdentifier(self) else { return }
                self.reloadSettings()
            }
        }
    }

    /// Reads the shared settings again (another window changed them).
    private func reloadSettings() {
        applyingSettings = true
        defer { applyingSettings = false }
        let p = Provider(rawValue: UserDefaults.standard.string(forKey: "provider") ?? "") ?? .aiProxy
        if p != provider { provider = p }
        if AIProxy.Server.current != proxyServer { proxyServer = AIProxy.Server.current }
        let saved = AIProxy.savedRecommended(proxyServer)
        if saved != recommended { recommended = saved }
        let account = AIProxy.account(proxyServer)
        if account != proxyAccount {
            proxyAccount = account
            proxyStatus = nil
            proxyStatusError = nil
            if provider == .aiProxy { models = []; modelError = nil }
        }
        let newKeys = Dictionary(uniqueKeysWithValues: Provider.allCases.filter(\.takesKey).compactMap { p in Keychain.read(p.keyAccount).map { (p, $0) } })
        if newKeys != keys {
            if newKeys[provider] != keys[provider], provider == .anthropic || provider == .openAI { models = [] }
            keys = newKeys
        }
        let newChosen = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { p in
            UserDefaults.standard.string(forKey: AgentSession.defaultsKey("model", p)).map { (p, $0) } })
        if newChosen != chosen { chosen = newChosen }
        let newRecents = Dictionary(uniqueKeysWithValues: Provider.allCases.map { p in
            (p, UserDefaults.standard.stringArray(forKey: AgentSession.defaultsKey("recentModels", p)) ?? []) })
        if newRecents != recents { recents = newRecents }
        let newCompactors = Self.savedCompactors()
        if newCompactors != compactors { compactors = newCompactors }
    }
    /// The last few models used with this provider, newest first (the composer's quick model menu).
    var recentModels: [String] { recents[provider] ?? [] }
    /// The provider's models (tool-calling ones for OpenRouter), loaded once for names and image support.
    private(set) var models: [ModelInfo] = []
    private(set) var modelError: String?
    private var loadingModels = false
    /// The models Intelligram's admin recommends for Nurby, in order (`AIProxy.recommendedModels`).
    private(set) var recommended = AIProxy.savedRecommended(.current)
    /// Whether the Intelligram model is one the user chose in Settings, rather than the default.
    private var pickedProxyModel: Bool {
        get { UserDefaults.standard.bool(forKey: "modelPicked.aiProxy") }
        set { UserDefaults.standard.set(newValue, forKey: "modelPicked.aiProxy") }
    }

    /// Asks the server for its recommended models. A failure keeps the last answer.
    private func loadRecommended() async {
        let server = proxyServer
        guard let list = try? await AIProxy.recommendedModels(base: server.host.appending(path: "api/v1")) else { return }
        AIProxy.saveRecommended(list, for: server)
        if server == proxyServer { recommended = list }
    }

    func loadModels(force: Bool = false) async {
        guard force || models.isEmpty, !loadingModels else { return }
        let p = provider
        // OpenRouter's list is public, and so is Intelligram's: it shows before anyone signs in.
        if p != .openRouter && p != .aiProxy && !hasKey(p) { return }
        let account = proxyAccount, server = proxyServer
        loadingModels = true
        defer { loadingModels = false }
        do {
            async let asked: Void = p == .aiProxy ? loadRecommended() : ()
            let list = try await listModels(for: p)
            await asked
            guard p == provider, p != .aiProxy || (server == proxyServer && account == proxyAccount) else { return }
            models = list
            modelError = nil
            let wanted = Self.modelToUse(model, list, p, recommended: recommended, picked: p == .aiProxy && pickedProxyModel)
            if wanted != model {
                if p == .aiProxy { pickedProxyModel = false }
                model = wanted
            }
        } catch {
            if p == .aiProxy, AIProxy.Failure(error) == .signedOut, account == proxyAccount { proxySignOut(); return }
            if p == provider { modelError = "Couldn't load models: \(error.localizedDescription)" }
        }
    }

    /// A provider's models, straight from it (Settings, for a provider the agent isn't running on).
    func listModels(for p: Provider) async throws -> [ModelInfo] {
        switch p {
        case .anthropic: return try await Anthropic.models(key: keys[p] ?? "")
        case .openRouter: return try await OpenRouter.toolModels()
        case .openAI: return try await OpenRouter.openAIModels(key: keys[p] ?? "")
        case .aiProxy:
            // Signed out, the server's own list: the same models and prices, with no key.
            let base = proxyAccount?.baseURL ?? proxyServer.host.appending(path: "api/v1")
            var list = try await OpenRouter.toolModels(base: base, key: proxyAccount?.key, service: "Nurby AI")
            // The Test server's free model calls no tools, so the list leaves it out: offer it for flow tests.
            if proxyServer == .test && !list.contains(where: { $0.id == AIProxy.echoModel }) {
                list.insert(ModelInfo(id: AIProxy.echoModel, name: "Nurby AI: Echo (test, free)", acceptsImages: true), at: 0)
            }
            return list
        }
    }

    /// Gives a provider a model when it has none (Settings, once its key is saved or it is signed in).
    func chooseDefaultModel(for p: Provider) async {
        if p == provider { await loadModels(force: true); return }
        if p == .aiProxy { await loadRecommended() }
        guard let list = try? await listModels(for: p) else { return }
        let wanted = Self.modelToUse(model(for: p), list, p, recommended: recommended, picked: p == .aiProxy && pickedProxyModel)
        guard wanted != model(for: p) else { return }
        if p == .aiProxy { pickedProxyModel = false }
        setModel(wanted, for: p)
    }

    /// The model a provider should run on once its list has loaded: the current one, unless there is none or
    /// it is no longer listed. On Intelligram a model the user didn't pick follows the recommended default.
    static func modelToUse(_ current: String, _ models: [ModelInfo], _ p: Provider, recommended: [String] = [], picked: Bool = false) -> String {
        if current.isEmpty || (!models.isEmpty && !models.contains { $0.id == current }) {
            return defaultModel(models, p, recommended: recommended) ?? ""
        }
        if p == .aiProxy, !picked, let first = recommended.first(where: { id in models.contains { $0.id == id } }) { return first }
        return current
    }

    /// A strong default: Claude Opus 5.5 on the Claude API; on Intelligram the first recommended model that
    /// is listed; otherwise, and on OpenRouter, the newest Claude Sonnet, else Claude Opus, else the first listed.
    static func defaultModel(_ models: [ModelInfo], _ p: Provider, recommended: [String] = []) -> String? {
        if p == .aiProxy, let first = recommended.first(where: { id in models.contains { $0.id == id } }) { return first }
        if p == .anthropic {
            return ["claude-opus-5-5", "claude-sonnet-5-5"].first { id in models.contains { $0.id == id } } ?? models.first?.id
        }
        if p == .openAI { return models.first?.id }
        for family in ["anthropic/claude-sonnet", "anthropic/claude-opus"] {
            if let m = models.map(\.id).filter({ $0.hasPrefix(family) && !$0.contains(":") }).sorted(by: >).first { return m }
        }
        return models.first(where: { !$0.id.contains(":") })?.id
    }

    func info(_ id: String) -> ModelInfo? { models.first { $0.id == id } }

    /// A short display name for a model id ("Claude Sonnet 4.5" rather than "anthropic/claude-sonnet-4.5").
    func displayName(_ id: String) -> String {
        if let m = info(id) { return m.shortName }
        return id.split(separator: "/").last.map(String.init) ?? id
    }

    /// Whether the current model can see attached images (unknown counts as yes).
    var modelSeesImages: Bool { info(model)?.acceptsImages ?? true }

    /// Well-known tool models offered in the quick menu when they are listed.
    var suggestedModels: [String] {
        if provider == .anthropic {
            return ["claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-haiku-5-5"].filter { id in models.contains { $0.id == id } }
        }
        if provider == .openAI { return Array(models.prefix(4).map(\.id)) }
        let wanted = ["anthropic/claude-sonnet", "anthropic/claude-opus", "openai/gpt-5", "google/gemini-3"]
        var out: [String] = provider == .aiProxy && proxyServer == .test ? [AIProxy.echoModel] : []
        // Intelligram's recommended models come first, in the admin's order.
        if provider == .aiProxy {
            for id in recommended where !out.contains(id) && models.contains(where: { $0.id == id }) { out.append(id) }
        }
        for prefix in wanted {
            if let m = models.map(\.id).filter({ $0.hasPrefix(prefix) && !$0.contains(":") }).sorted(by: >).first, !out.contains(m) { out.append(m) }
        }
        return out
    }

    private let maxSteps = 60
    /// The size of the last call's conversation as the provider counted it, and how long the history was then.
    @ObservationIgnored private var counted: (messages: Int, tokens: Int)?
    /// A compaction that failed: not tried again until the history has grown past this.
    @ObservationIgnored private var compactAfter = 0
    /// Tests: compact past this many tokens instead of the model's own limit.
    @ObservationIgnored var compactLimit: Int?
    private let maxToolText = 24_000

    /// `proxy` and `model` (tests): an Intelligram sign-in to use instead of the Keychain's.
    init(session: URLSession = .shared, pending: AIProxy.PendingStore = .shared, chats: URL? = nil,
         proxy: AIProxy.Account? = nil, model: String? = nil) {
        net = session
        self.pending = pending
        chatsDir = chats ?? Self.defaultChatsDir
        if let proxy {
            provider = .aiProxy
            proxyAccount = proxy
            if let model { chosen[.aiProxy] = model }
        } else {
            observeSettings()
        }
        loadRecentChats()
    }

    func newChat() {
        stop()
        entries = []
        history = []
        queued = []
        total = Usage()
        chatID = UUID()
        chatTitle = nil
    }

    // MARK: Several chats at once

    /// A session for another chat of this window, with this one's settings.
    private func sibling() -> AgentSession {
        let s = AgentSession(session: net, pending: pending, chats: chatsDir)
        s.group = group
        s.windowID = windowID
        s.askNotifications = askNotifications
        s.waitActive = waitActive
        s.retryDelay = retryDelay
        s.models = models
        s.tools = tools
        return s
    }

    /// Puts `other` on screen. This session stays alive behind it while its turn runs.
    private func hand(to other: AgentSession) {
        group.parked.removeAll { $0 === other || !$0.busy }
        if busy { group.parked.append(self) }
        group.front = other
        other.loadRecentChats()
        group.show?(other)
    }

    /// The chats (of this window) that are in a turn right now.
    var runningChats: Set<UUID> { Set(([self] + group.parked).filter(\.busy).map(\.chatID)) }

    /// Whether this window is running the chat with this id (a notification's `ref`).
    func isRunning(chat ref: String) -> Bool { runningChats.contains { $0.uuidString == ref } }

    /// The chat panel's "new chat" and "all chats": a chat that is running carries on behind the new one.
    func anotherChat() {
        if busy, group.show != nil { hand(to: sibling()) } else { newChat() }
    }

    /// The chat panel opens a saved chat: the session running it if there is one, else this session
    /// (or a new one, when this one is busy with another chat).
    func show(_ chat: Chat) {
        if chat.id == chatID, busy { return }
        if let live = group.parked.first(where: { $0.busy && $0.chatID == chat.id }) { hand(to: live); return }
        if busy, group.show != nil {
            let s = sibling()
            s.open(chat)
            hand(to: s)
        } else {
            open(chat)
        }
    }

    /// The window is leaving its design (the start page opens another): every chat stops.
    func leaveDesign() {
        for s in group.parked { s.stop() }
        group.parked = []
        newChat()
    }

    // MARK: Saved chats

    static var defaultChatsDir: URL {
        let dir = URL.applicationSupportDirectory.appending(path: "Chats", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A saved chat by id, if its file is there.
    func chat(_ id: UUID) -> Chat? {
        let file = chatsDir.appending(path: "\(id.uuidString).json")
        guard let obj = (try? Data(contentsOf: file)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else { return nil }
        return Chat(id: id, title: obj["title"] as? String ?? "Chat", design: obj["design"] as? String ?? "",
                    updated: Date(timeIntervalSince1970: obj["updated"] as? Double ?? 0), file: file, cost: Usage(json: obj["usage"])?.cost)
    }

    private static let keepChats = 40

    /// The saved chats of one design (by its name), newest first: what its chat list shows.
    func chats(for design: String) -> [Chat] { recentChats.filter { $0.design == design } }

    /// A design was deleted: its chats go with it.
    func designDeleted(_ name: String) {
        loadRecentChats()
        for chat in chats(for: name) { delete(chat) }
    }

    /// A design's file was renamed: its chats follow it.
    func designRenamed(from old: String, to new: String) {
        for chat in recentChats where chat.design == old {
            guard let file = chat.file, var obj = Self.read(file) else { continue }
            obj["design"] = new
            if let data = try? JSONSerialization.data(withJSONObject: obj) { try? data.write(to: file, options: .atomic) }
        }
        for s in [self] + group.parked where s.chatDesign == old { s.chatDesign = new }
        for s in [self] + group.parked { s.loadRecentChats() }
    }

    /// Pick up a saved conversation where it left off (pictures aren't kept, only their mention).
    func open(_ chat: Chat) {
        stop()
        guard let data = try? Data(contentsOf: chat.file ?? chatsDir.appending(path: "\(chat.id.uuidString).json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        entries = (obj["entries"] as? [[String: Any]] ?? []).compactMap { e in
            let text = e["t"] as? String ?? ""
            let kind: Entry.Kind
            switch e["k"] as? String {
            case "user": kind = .user
            case "agent": kind = .agent
            case "thinking": kind = .thinking
            case "tool": kind = .tool(ok: true)
            case "toolError": kind = .tool(ok: false)
            case "error": kind = .error
            case "question": kind = .question
            default: return nil
            }
            return Entry(kind: kind, text: text, context: e["c"] as? String, arguments: e["a"] as? String, result: e["r"] as? String, usage: Usage(json: e["u"]),
                         options: e["o"] as? [String] ?? [])
        }
        total = Usage(json: obj["usage"]) ?? Usage()
        history = obj["history"] as? [[String: Any]] ?? []
        // Saving dropped the pictures, which changes the conversation Claude's thinking blocks were made in.
        if history.contains(where: { ($0["content"] as? String)?.hasSuffix("[picture not kept]") == true }) {
            history = Anthropic.strippingThinking(history)
        }
        queued = []
        chatID = chat.id
        chatTitle = obj["named"] as? String
        chatDesign = chat.design
    }

    func delete(_ chat: Chat) {
        try? FileManager.default.removeItem(at: chat.file ?? chatsDir.appending(path: "\(chat.id.uuidString).json"))
        pending.remove(chat: chat.id)
        // A session still running it behind the one on screen stops (it would save the chat again).
        for s in group.parked where s.chatID == chat.id { s.stop() }
        group.parked.removeAll { $0.chatID == chat.id }
        if chat.id == chatID { newChat() }
        refreshLists()
    }

    private func saveChat() {
        guard let first = entries.first(where: { if case .user = $0.kind { true } else { false } }) else { return }
        let encoded: [[String: Any]] = entries.map { e in
            let k: String
            switch e.kind {
            case .user: k = "user"
            case .agent: k = "agent"
            case .thinking: k = "thinking"
            case .tool(let ok): k = ok ? "tool" : "toolError"
            case .error: k = "error"
            case .question: k = "question"
            }
            var out: [String: Any] = ["k": k, "t": e.text]
            if let c = e.context { out["c"] = c }
            if let u = e.usage { out["u"] = u.json }
            if let a = e.arguments { out["a"] = String(a.prefix(4000)) }
            if let r = e.result { out["r"] = String(r.prefix(4000)) }
            if !e.options.isEmpty { out["o"] = e.options }
            return out
        }
        // Pictures are large: keep the words, note that a picture was there.
        let slim: [[String: Any]] = history.map { m in
            guard let parts = m["content"] as? [[String: Any]] else { return m }
            var copy = m
            copy["content"] = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") + "\n[picture not kept]"
            return copy
        }
        var obj: [String: Any] = ["id": chatID.uuidString, "title": chatTitle ?? String(first.text.prefix(80)), "design": chatDesign,
                                  "updated": Date().timeIntervalSince1970, "entries": encoded, "history": slim, "usage": total.json]
        if let chatTitle { obj["named"] = chatTitle }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: chatsDir.appending(path: "\(chatID.uuidString).json"), options: .atomic)
        }
        // The window's other chats list this one too.
        refreshLists()
    }

    /// Every session of the window reads the saved chats again.
    private func refreshLists() {
        var sessions = [self] + group.parked
        if let front = group.front, !sessions.contains(where: { $0 === front }) { sessions.append(front) }
        for s in sessions { s.loadRecentChats() }
    }

    private func loadRecentChats() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: nil)) ?? []
        var chats: [(Chat, URL)] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (obj["id"] as? String).flatMap(UUID.init) else { continue }
            chats.append((Chat(id: id, title: obj["title"] as? String ?? "Chat", design: obj["design"] as? String ?? "",
                               updated: Date(timeIntervalSince1970: obj["updated"] as? Double ?? 0), file: url,
                               cost: Usage(json: obj["usage"])?.cost,
                               words: (obj["entries"] as? [[String: Any]] ?? [])
                                   .filter { ["user", "agent"].contains($0["k"] as? String ?? "") }
                                   .compactMap { $0["t"] as? String }.joined(separator: "\n").lowercased()), url))
        }
        chats.sort { $0.0.updated > $1.0.updated }
        for (_, url) in chats.dropFirst(Self.keepChats) { try? FileManager.default.removeItem(at: url) }
        recentChats = chats.prefix(Self.keepChats).map(\.0)
    }

    /// Names the chat once it has an answer: a few words from the device's own model, saved with it.
    private func nameChat() {
        guard chatTitle == nil,
              let asked = entries.first(where: { if case .user = $0.kind { true } else { false } })?.text,
              let reply = entries.last(where: { if case .agent = $0.kind { true } else if case .question = $0.kind { true } else { false } })?.text else { return }
        let id = chatID
        Task {
            guard let title = await OnDeviceAI.chatTitle(request: asked, reply: reply), id == chatID, chatTitle == nil else { return }
            chatTitle = title
            saveChat()
        }
    }

    // MARK: Questions

    /// The tool the agent asks the person something with. It isn't SolidCraft's: the loop answers it itself.
    static let askTool = "ask_user"

    private static let askToolDefinition: [String: Any] = ["type": "function", "function": [
        "name": askTool,
        "description": "Ask the person a question and wait for their answer. Use it when the request can be read in ways that would give "
            + "different parts, or when a choice is theirs to make (a size, a standard, which of two shapes) and a wrong guess would waste "
            + "the work. Don't ask what you can find out with your tools or decide sensibly yourself. Ask one short question, with the likely "
            + "answers as options when there are some; the person can also answer in their own words. Your turn ends with the question, "
            + "and their answer comes back as this call's result.",
        "parameters": [
            "type": "object",
            "properties": [
                "question": ["type": "string", "description": "The question, in a sentence or two."],
                "options": ["type": "array", "items": ["type": "string"], "description": "Two to four short answers to pick from."],
            ],
            "required": ["question"],
        ] as [String: Any],
    ] as [String: Any]]

    /// The `ask_user` calls of the last reply that have no answer yet.
    private var openQuestions: [String] {
        guard let at = history.lastIndex(where: { $0["role"] as? String == "assistant" }) else { return [] }
        let answered = Set(history[(at + 1)...].compactMap { $0["tool_call_id"] as? String })
        return (history[at]["tool_calls"] as? [[String: Any]] ?? [])
            .filter { ($0["function"] as? [String: Any])?["name"] as? String == Self.askTool }
            .compactMap { $0["id"] as? String }
            .filter { !answered.contains($0) }
    }

    /// The agent asked something and is waiting: the next message is the answer.
    var awaitingAnswer: Bool { !busy && !openQuestions.isEmpty }

    func stop() {
        task?.cancel()
        task = nil
        busy = false
        // Intelligram keeps running a background request whose connection is dropped: cancel it there too, so it
        // stops costing money and never notifies.
        guard let live else { return }
        self.live = nil
        let chat = chatID
        pending.remove(chat: chat)
        guard live.calling else { return }
        let jobs = AIProxy.Jobs(account: live.account, session: net)
        Task {
            if let job = live.job {
                await jobs.cancel(job)
            } else {
                // Stopped before the response's headers named the job: find it by the chat.
                try? await Task.sleep(for: .seconds(1))
                await jobs.cancelRunning(ref: chat.uuidString)
            }
        }
    }

    /// Whether the agent's current turn changed the design.
    private var turnChanged = false

    /// A version name from the request: its first line, cut to a few words.
    private static func versionTitle(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 48 ? String(line.prefix(47)).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// What a message says about pictures from draw mode: they show what to make, and where.
    static func drawingContext(_ drawings: [String]) -> String {
        guard !drawings.isEmpty else { return "" }
        return "\n\n[The orange strokes were drawn by the person over the viewport to show what they want made or changed. "
            + "Read them as a rough hand sketch of the intended shape, not exact geometry: build it in the design with your tools, clean "
            + "(straight lines straight, round things round), sized and placed to match the drawing and any existing part. Dimensions written in it win over the coordinates below.]"
            + drawings.map { $0.isEmpty ? "" : "\n\n[\($0)]" }.joined()
    }

    /// What a message says about the selection: the bubble's caption, and the text the model gets.
    private func compose(_ text: String, design: DesignModel) -> (caption: String?, content: String) {
        let picks = design.selection
        guard !picks.isEmpty else { return (nil, text) }
        return ("with " + picks.map(\.label).joined(separator: ", "),
                text + "\n\n[Selected in the viewport, and set as SolidCraft's current selection: "
                    + picks.map { p in p.context + (design.pickOrigins[p.id].map { o in o.isEmpty ? "" : ", made by " + o.map { "\"\($0.name)\"" }.joined(separator: " and ") } ?? "") }.joined(separator: "; ") + ". Face and edge indices are the ones select.set and inspect_design use.]")
    }

    /// A user turn with pictures.
    private static func pictureMessage(_ content: String, images: [UIImage], drawings: [String]) -> [String: Any] {
        let content = content + "\n\n[\(images.count == 1 ? "An image is" : "\(images.count) images are") attached. A picture of the viewport, "
            + "possibly with pen markup drawn on it, shows what the person is pointing at.]"
            + drawingContext(drawings)
        var parts: [[String: Any]] = [["type": "text", "text": content]]
        for img in images {
            if let url = dataURL(img) { parts.append(["type": "image_url", "image_url": ["url": url]]) }
        }
        return ["role": "user", "content": parts]
    }

    /// Hands the messages sent during the turn to the model: after a step's tool results (`during`), or
    /// when the turn would have ended. False when there are none (or a question is waiting for its answer).
    private func takeQueued(during: Bool) -> Bool {
        guard !queued.isEmpty, openQuestions.isEmpty else { return false }
        for q in queued {
            entries.append(.init(kind: .user, text: q.text, context: q.caption, images: q.images))
            let content = (during ? "[Sent while you were working. Take it into account and carry on.]\n\n" : "") + q.content
            history.append(q.images.isEmpty ? ["role": "user", "content": content] : Self.pictureMessage(content, images: q.images, drawings: q.drawings))
        }
        queued = []
        return true
    }

    /// Take a queued message back before the agent has read it.
    func unqueue(_ id: UUID) { queued.removeAll { $0.id == id } }

    /// Sends what is still queued after a turn that was stopped or failed.
    func sendQueued(design: DesignModel) {
        guard !busy, !queued.isEmpty else { return }
        let first = queued.removeFirst()
        if !begin(first.text, images: first.images, drawings: first.drawings, design: design) { queued.insert(first, at: 0) }
    }

    /// Sends a message; false if it couldn't be sent (no key or no model), so the composer keeps it. While a
    /// turn is running the message is queued: the agent gets it with its next step, and carries on.
    @discardableResult
    func send(_ text: String, images: [UIImage] = [], drawings: [String] = [], design: DesignModel) -> Bool {
        guard busy || !queued.isEmpty else { return begin(text, images: images, drawings: drawings, design: design) }
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && !images.isEmpty { text = drawings.isEmpty ? "Here is a picture." : "Make what I drew." }
        guard !text.isEmpty else { return false }
        let said = compose(text, design: design)
        queued.append(Queued(text: text, images: images, drawings: drawings, caption: said.caption, content: said.content))
        // Nothing is running (the last turn was stopped or failed): the queue goes out now, oldest first.
        if !busy { sendQueued(design: design) }
        return true
    }

    private func begin(_ text: String, images: [UIImage] = [], drawings: [String] = [], design: DesignModel) -> Bool {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && !images.isEmpty { text = drawings.isEmpty ? "Here is a picture." : "Make what I drew." }
        guard !text.isEmpty, !busy else { return false }
        guard let key = apiKey, !key.isEmpty else {
            entries.append(provider == .aiProxy ? .init(kind: .error, text: "Sign in to Nurby AI in Settings first.", action: .signIn)
                                                : .init(kind: .error, text: "Add your \(provider.keyName) in Settings first.", action: .settings))
            return false
        }
        guard !model.isEmpty else {
            entries.append(.init(kind: .error, text: "Pick a model first.", action: .settings))
            return false
        }
        let said = compose(text, design: design)
        var content = said.content
        entries.append(.init(kind: .user, text: text, context: said.caption, images: images))
        chatDesign = design.name
        // The agent asked something (`ask_user`): this message is that call's result.
        let asked = openQuestions
        for id in asked { history.append(["role": "tool", "tool_call_id": id, "content": content]) }
        if images.isEmpty {
            if asked.isEmpty { history.append(["role": "user", "content": content]) }
        } else {
            // Tool results are text only: with an answer, the pictures follow it as a turn of their own.
            if !asked.isEmpty { content = "[Sent with my answer.]" }
            history.append(Self.pictureMessage(content, images: images, drawings: drawings))
        }
        if provider == .aiProxy {
            askNotifications?()
            // A reply this chat was still waiting for is left behind by the new message.
            if let stale = pending.step(chat: chatID), let account = proxyAccount {
                pending.remove(chat: chatID)
                let jobs = AIProxy.Jobs(account: account, session: net)
                Task { await jobs.ack(stale.job) }
            }
        }
        let turn = Turn(provider: provider, key: key, account: provider == .aiProxy ? proxyAccount : nil, server: proxyServer, model: model)
        run(turn, design: design, title: Self.versionTitle(text))
        return true
    }

    /// Asks the model again after a failed call: the history still ends with what it hadn't answered.
    func retry(design: DesignModel) {
        guard !busy, let last = entries.last, case .error = last.kind, last.action == .retry, let key = apiKey, !key.isEmpty, !model.isEmpty,
              let asked = entries.last(where: { if case .user = $0.kind { true } else { false } }) else { return }
        entries.removeLast()
        let turn = Turn(provider: provider, key: key, account: provider == .aiProxy ? proxyAccount : nil, server: proxyServer, model: model)
        run(turn, design: design, title: Self.versionTitle(asked.text))
    }

    /// One turn's model: the provider, its key and model, and for Intelligram the sign-in and server.
    private struct Turn {
        let provider: Provider
        let key: String
        var account: AIProxy.Account? = nil
        var server: AIProxy.Server = .live
        let model: String
        /// Set when the chat's design couldn't be opened: its name. The reply is shown, tools aren't run.
        var missingDesign: String? = nil
    }

    /// Where a turn's first step gets its reply.
    private enum Start {
        /// A new model call.
        case fresh
        /// An Intelligram background request that was already sent: read its stored reply.
        case job(String)
        /// The reply is already the last message of the history: go on with its tool calls.
        case saved
    }

    private func run(_ turn: Turn, design: DesignModel, title: String, from start: Start = .fresh) {
        busy = true
        turnChanged = false
        live = turn.account.map { (account: $0, calling: false, job: nil) }
        task = Task { [weak self] in
            await self?.loop(turn, design: design, start: start)
            // Each turn that changed the design is a version, so it can be compared or undone.
            if self?.turnChanged == true { await design.saveVersion(named: title, author: "Agent") }
            // A stopped turn already gave up `busy` (and another may have started since).
            if !Task.isCancelled {
                self?.busy = false
                self?.live = nil
                // A new design got its file (and name) with the turn's first change: the chat is that design's.
                if design.name != "New design" { self?.chatDesign = design.name }
            }
            self?.saveChat()
            if !Task.isCancelled { self?.nameChat() }
            // What was sent too late for the turn to take starts the next one, unless the turn failed
            // (then it waits, to be sent or taken back).
            if !Task.isCancelled, let self, !self.busy {
                if case .error = self.entries.last?.kind {} else { self.sendQueued(design: design) }
            }
        }
    }

    /// What Intelligram's notification for this chat is titled: the design's name, else how the chat began.
    private var notificationTitle: String {
        if !chatDesign.isEmpty, chatDesign != "New design" { return chatDesign }
        let first = entries.first(where: { if case .user = $0.kind { true } else { false } })?.text ?? ""
        return first.isEmpty ? "Nurby" : Self.versionTitle(first)
    }

    private func loop(_ turn: Turn, design: DesignModel, start: Start = .fresh) async {
        let provider = turn.provider, key = turn.key, model = turn.model
        let studio = design.studio
        if tools.isEmpty {
            tools = Self.openAITools(from: (try? studio.toolsJson()) ?? "[]") + [Self.askToolDefinition]
        }
        let system = Self.systemPrompt(studio.instructions())
        var start = start
        for _ in 0..<maxSteps {
            if Task.isCancelled { return }
            let from = start
            start = .fresh
            if case .fresh = from {
                await compact(turn)
                if Task.isCancelled { return }
            }
            var message: [String: Any] = [:]
            // The model's thinking streams into one row per call, opened by its first piece.
            var thinking: UUID?
            let think: @MainActor (String) -> Void = { [weak self] piece in
                guard let self else { return }
                if let id = thinking, let i = self.entries.lastIndex(where: { $0.id == id }) {
                    self.entries[i].text += piece
                } else {
                    let e = Entry(kind: .thinking, text: piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : piece, live: true)
                    thinking = e.id
                    self.entries.append(e)
                }
            }
            defer {
                if let id = thinking, let i = entries.lastIndex(where: { $0.id == id }) {
                    entries[i].live = false
                    entries[i].text = entries[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if entries[i].text.isEmpty { entries.remove(at: i) }
                }
            }
            // Intelligram: the call is a background request. Its job is written down the moment the response's
            // headers arrive, with the chat saved as it was sent, so the step can be picked up after anything.
            let chat = chatID
            var job: String?
            var call: AIProxy.Call?
            if let account = turn.account {
                if case .fresh = from {
                    if design.name != "New design" || chatDesign.isEmpty { chatDesign = design.name }
                    saveChat()
                }
                let count = history.count
                call = AIProxy.Call(title: notificationTitle, ref: chat.uuidString, onJob: { [weak self] id in
                    guard let self else { return }
                    job = id
                    self.pending.save(.init(job: id, chat: chat, server: turn.server, design: self.chatDesign, model: model, count: count))
                    self.live?.job = id
                }, onRestart: { [weak self] in
                    // The reply is read again from its start: drop the thinking shown so far.
                    guard let self, let id = thinking else { return }
                    self.entries.removeAll { $0.id == id }
                    thinking = nil
                }, waitActive: waitActive, retryDelay: retryDelay)
                live = (account, true, nil)
            }
            do {
                switch (provider, from) {
                case (_, .saved):
                    message = history.last ?? [:]
                case (.aiProxy, .job(let id)):
                    guard let account = turn.account, let call else { return }
                    job = id
                    live?.job = id
                    message = try await OpenRouter.reattach(base: account.baseURL, key: key, job: id, price: info(model)?.price, call: call,
                                                            session: net, onThinking: think)
                case (.anthropic, _):
                    let m = info(model) ?? ModelInfo(id: model, name: model, acceptsImages: true)
                    message = try await Anthropic.complete(key: key, model: m, system: system, history: history, tools: tools, onThinking: think)
                case (.openRouter, _):
                    message = try await OpenRouter.complete(key: key, model: model, price: info(model)?.price,
                                                            messages: [["role": "system", "content": system]] + history, tools: tools,
                                                            webSearch: true, session: net, onThinking: think)
                case (.openAI, _):
                    message = try await OpenRouter.complete(base: OpenRouter.openAIBase, service: "OpenAI", key: key, model: model, price: nil,
                                                            messages: [["role": "system", "content": system]] + history, tools: tools,
                                                            openAI: true, session: net, onThinking: think)
                case (.aiProxy, _):
                    guard let account = turn.account, let call else { return }
                    let began = Date()
                    do {
                        message = try await OpenRouter.complete(base: account.baseURL, service: "Nurby AI", key: key, model: model, price: info(model)?.price,
                                                                messages: [["role": "system", "content": system]] + history, tools: tools,
                                                                webSearch: model != AIProxy.echoModel, background: call, session: net, onThinking: think)
                    } catch {
                        // The connection went before the headers came (the app was left right after sending): the
                        // server may be running the call all the same. Sending it again would bill twice, so look
                        // for it by the chat and read that.
                        guard job == nil, AIProxy.isTransport(error), !Task.isCancelled,
                              let found = await sentJob(account, chat: chat, since: began) else { throw error }
                        call.onJob(found)
                        message = try await OpenRouter.reattach(base: account.baseURL, key: key, job: found, price: info(model)?.price, call: call,
                                                                session: net, onThinking: think)
                    }
                }
            } catch {
                if Task.isCancelled { return }
                live?.calling = false
                live?.job = nil
                if error is AIProxy.Detached {
                    // The step stays pending: it is picked up the next time the app comes to the front.
                    entries.append(.init(kind: .error, text: error.localizedDescription))
                    return
                }
                // The server answered with an error: this call is over. Acknowledged, so it doesn't notify too.
                if let job, let account = turn.account {
                    pending.remove(job: job, chat: chat)
                    let jobs = AIProxy.Jobs(account: account, session: net)
                    Task { await jobs.ack(job) }
                }
                if provider == .aiProxy, let failure = AIProxy.Failure(error) {
                    // 401: the key was revoked; forget it (if it's still the stored one) so Settings shows Sign in.
                    if failure == .signedOut, proxyAccount?.key == key { proxySignOut() }
                    entries.append(.init(kind: .error, text: failure.localizedDescription, action: failure.action))
                } else {
                    entries.append(.init(kind: .error, text: error.localizedDescription, action: .retry))
                }
                return
            }
            if let id = thinking, let i = entries.lastIndex(where: { $0.id == id }) {
                entries[i].live = false
                entries[i].text = entries[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if Task.isCancelled { return }
            let calls = message["tool_calls"] as? [[String: Any]] ?? []
            var stepUsage: Usage?
            if case .saved = from {
                // Already in the history and the transcript (and counted): only its tool calls are left.
            } else {
                let usage = message["_usage"] as? Usage
                if let usage { add(usage) }
                var kept: [String: Any] = ["role": "assistant", "content": message["content"] ?? NSNull()]
                if let raw = message["_anthropic"] { kept["_anthropic"] = raw }
                if !calls.isEmpty { kept["tool_calls"] = calls }
                history.append(kept)
                if let usage, usage.promptTokens > 0 { counted = (history.count, usage.promptTokens + usage.output) }
                // No reply text: the step's cost goes on its first tool call.
                var replied = false
                // The model searched the web on the way (OpenRouter ran it): a row with what it found.
                if let n = usage?.searches, n > 0 {
                    entries.append(.init(kind: .tool(ok: true), text: usage?.searchLabel.map { "web search · \($0)" } ?? "web search",
                                         result: message["_sources"] as? String))
                }
                if let text = message["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    entries.append(.init(kind: .agent, text: text, usage: usage))
                    replied = true
                }
                stepUsage = replied ? nil : usage
            }
            // The whole reply is here: save it, forget the pending step and tell the server not to notify.
            if let account = turn.account {
                live?.calling = false
                live?.job = nil
                saveChat()
                pending.remove(chat: chat)
                if let job {
                    let jobs = AIProxy.Jobs(account: account, session: net)
                    Task { await jobs.ack(job) }
                }
            }
            if calls.isEmpty {
                // The person wrote again while this ran: the turn goes on with that.
                if takeQueued(during: false) { continue }
                return
            }
            if let name = turn.missingDesign {
                entries.append(.init(kind: .error, text: "The design \"\(name)\" isn't on this device any more, so the agent stopped here."))
                return
            }

            var changed = false
            var asked = false
            var shots: [UIImage] = []
            for call in calls {
                let id = call["id"] as? String ?? UUID().uuidString
                let fn = call["function"] as? [String: Any] ?? [:]
                let name = fn["name"] as? String ?? ""
                let args = fn["arguments"] as? String ?? "{}"
                if name == Self.askTool {
                    // No result yet: the person's next message is the answer (`send`).
                    let obj = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]
                    let question = (obj?["question"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let options = (obj?["options"] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    entries.append(.init(kind: .question, text: question.isEmpty ? "What would you like?" : question, usage: stepUsage, options: options))
                    stepUsage = nil
                    asked = true
                    continue
                }
                let label = Self.label(name, args)
                let i = entries.count
                let callUsage = stepUsage
                stepUsage = nil
                let pretty = Self.pretty(args)
                entries.append(.init(kind: .tool(ok: true), text: label + "…", arguments: pretty, usage: callUsage))
                let result = await Task.detached { () -> ToolResult in
                    do { return try studio.callTool(name: name, argsJson: args) } catch { return ToolResult(text: "\(error)", images: [], isError: true) }
                }.value
                let pictures = result.images.compactMap { Data(base64Encoded: $0.data).flatMap(UIImage.init(data:)) }
                entries[i] = .init(kind: .tool(ok: !result.isError), text: result.isError ? "\(label): \(result.text.prefix(200))" : label,
                                   images: pictures, arguments: pretty, result: Self.pretty(result.text), usage: callUsage)
                shots += pictures
                var text = result.text
                if text.count > maxToolText {
                    text = String(text.prefix(maxToolText)) + "\n…[cut: \(text.count - maxToolText) more characters; ask for less, e.g. with filter/limit/compact]"
                }
                var toolMessage: [String: Any] = ["role": "tool", "tool_call_id": id, "content": text]
                if result.isError { toolMessage["_is_error"] = true }
                history.append(toolMessage)
                if !Self.readOnly.contains(name) { changed = true }
            }
            if asked {
                // The turn waits for the person here. (Pictures from this step's other calls stay on their rows:
                // a user turn can't come before the answer.)
                if changed { turnChanged = true; await design.refresh() }
                return
            }
            // Tool results are text only in the chat format both providers take here, so pictures a tool
            // returned (`screenshot`) follow the results as a user turn the model can see.
            if !shots.isEmpty {
                if modelSeesImages {
                    var parts: [[String: Any]] = [["type": "text", "text": "[\(shots.count == 1 ? "The picture" : "The \(shots.count) pictures") your screenshot call returned.]"]]
                    for img in shots { if let url = Self.dataURL(img) { parts.append(["type": "image_url", "image_url": ["url": url]]) } }
                    history.append(["role": "user", "content": parts])
                } else {
                    history.append(["role": "user", "content": "[The screenshot was taken, but this model can't see pictures.]"])
                }
            }
            if changed { turnChanged = true; await design.refresh() }
            // What the person wrote while these ran goes to the model with their results.
            if !Task.isCancelled { _ = takeQueued(during: true) }
        }
        entries.append(.init(kind: .error, text: "Stopped after \(maxSteps) steps, to check in with you.", action: .carryOn))
    }

    // MARK: Auto-compaction

    /// About how many tokens the next call sends: the last call's own count plus what was added since.
    private var historyTokens: Int {
        guard let counted, counted.messages <= history.count else { return Compaction.estimate(history[...]) }
        return counted.tokens + Compaction.estimate(history[counted.messages...])
    }

    /// Before a model call: when the history has grown close to the model's context window, a model writes up
    /// the history and the summary takes its place; the person's message it ends with, when short, is kept after
    /// the summary word for word. A failed summary leaves the history as it was.
    private func compact(_ turn: Turn) async {
        let limit = compactLimit ?? Compaction.limit(window: info(turn.model)?.contextLength)
        guard history.count > 2, history.count >= compactAfter, turn.model != AIProxy.echoModel || compactLimit != nil,
              historyTokens > limit else { return }
        let keep = Compaction.keepFrom(history, room: limit / 3)
        let tail = Array(history[keep...])
        let wanted = compactModel(for: turn.provider)
        let model = wanted.isEmpty ? turn.model : wanted
        let row = Entry(kind: .tool(ok: true), text: "compacting the conversation…", live: true)
        entries.append(row)
        var i: Int? { entries.lastIndex { $0.id == row.id } }
        let asked: [[String: Any]] = [["role": "user", "content": "The transcript to summarize:\n\n" + Compaction.transcript(history[..<keep])]]
        do {
            let reply: [String: Any]
            switch turn.provider {
            case .anthropic:
                // No thinking or extra effort: it is a write-up, not modelling.
                let m = ModelInfo(id: model, name: model, acceptsImages: false, price: info(model)?.price)
                reply = try await Anthropic.complete(key: turn.key, model: m, system: Compaction.system, history: asked, tools: [])
            case .openRouter, .openAI, .aiProxy:
                let base = turn.provider == .openAI ? OpenRouter.openAIBase : turn.account?.baseURL ?? OpenRouter.base
                reply = try await OpenRouter.complete(base: base, service: turn.provider.title, key: turn.key, model: model, price: info(model)?.price,
                                                      messages: [["role": "system", "content": Compaction.system]] + asked, tools: [],
                                                      openAI: turn.provider == .openAI, session: net)
            }
            if Task.isCancelled { if let i { entries.remove(at: i) }; return }
            let summary = (reply["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { throw Anthropic.APIError(message: "The model wrote no summary.") }
            let usage = reply["_usage"] as? Usage
            if let usage { add(usage) }
            history = [Compaction.message(summary, midTask: tail.isEmpty)] + tail
            counted = nil
            compactAfter = 0
            if let i {
                entries[i] = .init(kind: .tool(ok: true), text: "compacted the conversation", result: summary, usage: usage)
            }
        } catch {
            if let i { entries.remove(at: i) }
            if Task.isCancelled { return }
            // Carry on with the whole history; try again once it has grown some more.
            compactAfter = history.count + 8
        }
    }

    // MARK: Intelligram background requests

    /// The job of a call whose connection was lost before the response's headers: the chat's newest unseen
    /// job, if the server started one since `since`. Nil when it never got the request.
    private func sentJob(_ account: AIProxy.Account, chat: UUID, since: Date) async -> String? {
        let jobs = AIProxy.Jobs(account: account, session: net)
        for attempt in 0..<3 {
            await waitActive()
            if Task.isCancelled { return nil }
            if let list = try? await jobs.unseen(ref: chat.uuidString) {
                // A minute's slack for clocks that disagree.
                return list.first { $0.status != "cancelled" && ($0.created_at ?? 0) >= since.timeIntervalSince1970 - 60 }?.id
            }
            try? await Task.sleep(for: retryDelay * (attempt + 1))
        }
        return nil
    }

    /// Opens the chat's design if it isn't the one that is open. False when it can't be found or opened.
    /// The window this agent belongs to (`OpenWindows`), so it leaves other windows' designs to them.
    @ObservationIgnored var windowID: UUID?
    /// Chats whose pending step some window is resuming.
    private static var resumingChats: Set<UUID> = []

    private func openDesign(_ name: String, in design: DesignModel) async -> Bool {
        if design.name == name { return true }
        guard let saved = DesignModel.savedDesigns().first(where: { $0.name == name }) else { return false }
        return await design.open(saved.url)
    }

    /// Picks up an Intelligram model call that was sent and never finished here (the app was closed or suspended):
    /// at launch, when the app comes to the front, and from a notification. Opens that chat, reads the stored
    /// reply, and carries on with its tool calls and the next steps. A failed call shows its error; one that
    /// was cancelled or has expired is dropped. `only`: just this chat's.
    /// True when a chat was opened (the caller shows the studio).
    @discardableResult
    func resumePending(design: DesignModel, chat only: UUID? = nil) async -> Bool {
        guard !busy, !resuming else { return false }
        resuming = true
        defer { resuming = false }
        for step in pending.all() where only == nil || step.chat == only {
            // Another window has the step's design open: it carries the step on. And one window at a time per step.
            if let window = windowID, OpenWindows.shared.designElsewhere(named: step.design, than: window) { continue }
            // A chat running behind the one on screen is reading its own reply.
            if group.parked.contains(where: { $0.busy && $0.chatID == step.chat }) { continue }
            guard Self.resumingChats.insert(step.chat).inserted else { continue }
            defer { Self.resumingChats.remove(step.chat) }
            guard let account = step.server == proxyServer ? proxyAccount : AIProxy.account(step.server), let chat = chat(step.chat) else {
                pending.remove(chat: step.chat)   // signed out, or the chat was deleted
                continue
            }
            let jobs = AIProxy.Jobs(account: account, session: net)
            let job: AIProxy.Job?
            do {
                job = try await jobs.status(step.job)
            } catch {
                if AIProxy.Failure(error) == .signedOut {
                    pending.remove(chat: step.chat)
                    if account == proxyAccount { proxySignOut() }
                }
                continue   // offline or the server is down: it stays for next time
            }
            guard !busy else { return false }   // a message was sent meanwhile
            guard let job, job.status != "cancelled" else {
                pending.remove(chat: step.chat)
                continue
            }
            // Another design would have to be opened over a sketch that is being drawn: wait until it is closed.
            if design.sketch != nil, design.name != step.design { continue }
            open(chat)
            // The chat's file already has the reply (saved in the background, or just before the app was closed).
            let saved = history.count > step.count && history.last?["role"] as? String == "assistant"
            if job.status == "failed", !saved {
                let failure = AIProxy.Failure(status: job.http_status, detail: job.error)
                if failure == .signedOut, account == proxyAccount { proxySignOut() }
                entries.append(.init(kind: .error, text: failure?.localizedDescription ?? job.error ?? "Nurby AI couldn't finish this request.", action: failure?.action))
                pending.remove(chat: step.chat)
                saveChat()
                await jobs.ack(job.id)
                return true
            }
            var turn = Turn(provider: .aiProxy, key: account.key, account: account, server: step.server, model: step.model)
            if !(await openDesign(step.design, in: design)) { turn.missingDesign = step.design }
            guard !busy, chatID == step.chat else { return false }
            if saved { Task { await jobs.ack(step.job) } }
            let first = entries.first(where: { if case .user = $0.kind { true } else { false } })?.text ?? chat.title
            run(turn, design: design, title: Self.versionTitle(first), from: saved ? .saved : .job(step.job))
            return true
        }
        return false
    }

    /// A notification for `ref` (a chat's id) was tapped: opens that chat, picking its reply up if it is still
    /// pending. `job`: the notification's job, taken up when nothing on disk knows it (the app was closed
    /// before the response's headers came). True when the chat is open.
    func openChat(ref: String, job: String?, design: DesignModel) async -> Bool {
        guard let id = UUID(uuidString: ref) else { return false }
        // The chat is running behind the one on screen: bring it forward.
        if chatID != id, let live = group.parked.first(where: { $0.busy && $0.chatID == id }) { hand(to: live); return true }
        if busy { return chatID == id }
        if let job, pending.step(chat: id) == nil { await adopt(job, chat: id) }
        if await resumePending(design: design, chat: id) { return true }
        guard !busy, let chat = chat(id) else { return false }
        if chatID != id { open(chat) }
        _ = await openDesign(chat.design, in: design)
        return true
    }

    /// Makes a pending step for a job this device has no record of, when the chat is waiting for a reply.
    private func adopt(_ job: String, chat id: UUID) async {
        guard let account = proxyAccount, let chat = chat(id),
              let history = Self.read(chat.file)?["history"] as? [[String: Any]],
              ["user", "tool"].contains(history.last?["role"] as? String ?? ""),
              let found = try? await AIProxy.Jobs(account: account, session: net).status(job), found.ref == id.uuidString else { return }
        pending.save(.init(job: job, chat: id, server: proxyServer, design: chat.design, model: found.model ?? model, count: history.count))
    }

    private static func read(_ file: URL?) -> [String: Any]? {
        file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    }

    /// Shows the chat again from its file, after a reply was saved into it in the background.
    func reload(chat id: UUID) {
        guard !busy, chatID == id, let chat = chat(id) else { return }
        open(chat)
    }

    /// A notification came while the app is in the background: reads the finished reply from the server and
    /// saves it into the chat's file (history, transcript, cost), so it is there before the app is opened.
    /// Tools aren't run here; a reply with tool calls keeps its pending step, and `resumePending` runs them
    /// when the app is in front. True when a reply was saved.
    static func storeReply(job: String, pending: AIProxy.PendingStore = .shared, chats: URL = defaultChatsDir, session: URLSession = .shared,
                           account: (AIProxy.Server) -> AIProxy.Account? = AIProxy.account) async -> Bool {
        guard let step = pending.step(job: job), let account = account(step.server) else { return false }
        let file = chats.appending(path: "\(step.chat.uuidString).json")
        guard var obj = read(file), var history = obj["history"] as? [[String: Any]], history.count == step.count else { return false }
        // One try, without waiting for the app to be in front: there are only seconds of background time.
        let call = AIProxy.Call(title: "", ref: step.chat.uuidString, waitActive: {}, attempts: 1)
        guard let message = try? await OpenRouter.reattach(base: account.baseURL, key: account.key, job: job, price: nil, call: call, session: session) else { return false }
        // The app may have come to the front and finished the step itself meanwhile.
        guard pending.step(chat: step.chat)?.job == job, (read(file)?["history"] as? [[String: Any]])?.count == step.count else { return false }
        let calls = message["tool_calls"] as? [[String: Any]] ?? []
        var kept: [String: Any] = ["role": "assistant", "content": message["content"] ?? NSNull()]
        if !calls.isEmpty { kept["tool_calls"] = calls }
        history.append(kept)
        obj["history"] = history
        let usage = message["_usage"] as? Usage
        if let text = message["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var entry: [String: Any] = ["k": "agent", "t": text]
            if let usage { entry["u"] = usage.json }
            obj["entries"] = (obj["entries"] as? [[String: Any]] ?? []) + [entry]
        }
        if let usage {
            var total = Usage(json: obj["usage"]) ?? Usage()
            total.add(usage)
            obj["usage"] = total.json
        }
        obj["updated"] = Date().timeIntervalSince1970
        guard let data = try? JSONSerialization.data(withJSONObject: obj), (try? data.write(to: file, options: .atomic)) != nil else { return false }
        if calls.isEmpty { pending.remove(job: job, chat: step.chat) }
        await AIProxy.Jobs(account: account, session: session).ack(job)
        return true
    }

    private func add(_ u: Usage) { total.add(u) }

    /// JPEG, at most 1568 px on the long side (what vision models use at full detail).
    private static func dataURL(_ image: UIImage) -> String? {
        let maxSide: CGFloat = 1568
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let k = min(1, maxSide / max(px.width, px.height, 1))
        let size = CGSize(width: (px.width * k).rounded(), height: (px.height * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let data = scaled.jpegData(compressionQuality: 0.8) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    private static let readOnly: Set<String> = ["version", "list_commands", "describe_command", "inspect_design", "measure",
                                                "body_topology", "skill_reference", "screenshot", "running", "pending", "check_parameters"]

    /// JSON pretty-printed for the expanded tool row; other text as it is.
    private static func pretty(_ text: String) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
              obj is [String: Any] || obj is [Any],
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let out = String(data: data, encoding: .utf8) else { return text }
        return out
    }

    /// A short line for the chat: the tool and, for `execute`, the command it ran.
    private static func label(_ name: String, _ args: String) -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]
        if name == "execute", let c = obj?["command"] as? String { return c }
        if name == "batch", let steps = obj?["steps"] as? [Any] { return "batch · \(steps.count) steps" }
        if name == "describe_command", let c = obj?["id"] as? String { return "describe \(c)" }
        return name.replacingOccurrences(of: "_", with: " ")
    }

    private static func openAITools(from json: String) -> [[String: Any]] {
        guard let list = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return [] }
        return list.compactMap { t in
            guard let name = t["name"] as? String else { return nil }
            return ["type": "function", "function": [
                "name": name,
                "description": t["description"] as? String ?? "",
                "parameters": t["inputSchema"] ?? ["type": "object", "properties": [:]],
            ] as [String: Any]]
        }
    }

    private static func systemPrompt(_ instructions: String) -> String {
        """
        You are the design agent inside Nurby, a parametric CAD app on iPad and iPhone. The person \
        sees the 3D model update live beside this chat and reads your replies on a small panel, so keep \
        replies short: say what you built or changed and the key dimensions, no long plans.

        You model with SolidCraft's tools below, in an in-process headless session (no window; \
        the `screenshot` tool renders with the CPU). Lengths are millimetres. Make important \
        dimensions parameters so the person can change them later. Prefer `batch` for several steps. \
        Check your work with `inspect_design` or `measure` before saying it is done. Nurby saves the design \
        after every change by itself: don't call `save`, `new_design` or `open` unless the person asks for \
        another design. Files can only be read and written under the app's Documents folder: \
        \(DesignModel.filesDir.path) (designs in Designs/, exports in Exports/, imported files in Imports/).

        Sheet metal (a part bent from one sheet: brackets, enclosures, flanges, hems, a flat pattern or DXF \
        for cutting) is built with the `sheet.*` commands, not extrudes: call \
        `skill_reference {"skill":"solidcraft-sheetmetal"}` first and follow it.

        SolidCraft's own instructions for agents:

        \(instructions)
        """
    }
}
