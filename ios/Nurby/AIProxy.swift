import Foundation
import SwiftUI
import WebKit

/// Intelligram: a paid, OpenRouter-compatible API the user signs in to by email (billed daily to their card).
/// The agent talks to it with the OpenRouter client, at `{host}/api/v1` with the proxy's key.
/// The server contract is intelligram/docs/APP_INTEGRATION.md: connect URL and callback, Live/Test servers,
/// `/key` status, error codes and the `/manage` web view. The key's device and the native account screen
/// are in AIProxyAccount.swift and AIProxyAccountView.swift.
enum AIProxy {
    /// Nurby's app id on the proxy, and the scheme its sign-in calls back on.
    static let app = "nurby"
    static let scheme = "nurby"
    static let redirectURI = "\(scheme)://aiproxy"
    /// The Test server's free model: it replies with the last user message and calls no tools.
    static let echoModel = "aiproxy/echo"

    /// Which proxy the app uses: Live, unless launched with `-aiproxyTest`. Each keeps its own stored account, so switching
    /// back and forth doesn't sign out.
    enum Server: String, CaseIterable, Identifiable, Sendable, Codable {
        case live, test

        var id: String { rawValue }
        var title: String { self == .live ? "Live" : "Test" }
        var host: URL { URL(string: self == .live ? "https://intelligram.org" : "https://dev.intelligram.org")! }
        /// Keychain account of this server's sign-in.
        var account: String { "aiproxy-\(rawValue)" }

        static var current: Server {
            // Live, always: there is no switch in Settings any more. The Test server is for development,
            // picked with the launch argument `-aiproxyTest`.
            get { ProcessInfo.processInfo.arguments.contains("-aiproxyTest") ? .test : .live }
            set { }
        }
    }

    /// One server's sign-in, kept in the Keychain as JSON.
    struct Account: Codable, Equatable, Sendable {
        let key: String
        let email: String
        /// The OpenRouter-compatible API, `{host}/api/v1`.
        let baseURL: URL
    }

    /// A sign-in saved when the server had another address (aiproxy.sammyy.dev, before Intelligram) keeps
    /// its key and moves to `server`'s API: the key never goes to a host other than the server's.
    static func account(_ server: Server) -> Account? {
        guard let saved = Keychain.read(server.account).flatMap({ try? JSONDecoder().decode(Account.self, from: Data($0.utf8)) }) else { return nil }
        return saved.baseURL.host() == server.host.host() ? saved : Account(key: saved.key, email: saved.email, baseURL: server.host.appending(path: "api/v1"))
    }

    /// Stores (or, with nil, deletes) a server's sign-in.
    static func save(_ account: Account?, for server: Server) {
        Keychain.write(server.account, account.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) })
    }

    // MARK: Sign in

    /// What `ASWebAuthenticationSession` opens: `{host}/connect?app=nurby&redirect_uri=nurby://aiproxy&state=…`.
    static func connectURL(_ server: Server, state: String) -> URL {
        var c = URLComponents(url: server.host.appending(path: "connect"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "app", value: app), URLQueryItem(name: "redirect_uri", value: redirectURI),
                        URLQueryItem(name: "state", value: state)]
        return c.url!
    }

    /// A fresh random `state` for one sign-in (32 random bytes, hex).
    static func newState() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }

    enum SignInError: LocalizedError, Equatable {
        case notCallback, wrongState, missingKey, badBaseURL
        var errorDescription: String? {
            switch self {
            case .notCallback: "Nurby AI sent back something unexpected. Try signing in again."
            case .wrongState: "That sign-in wasn't the one Nurby started. Try signing in again."
            case .missingKey: "Nurby AI didn't send a key. Try signing in again."
            case .badBaseURL: "Nurby AI sent an address on another server. Try signing in again."
            }
        }
    }

    /// Reads `nurby://aiproxy?key=…&base_url=…&email=…&state=…`: the state must be the one this sign-in
    /// sent, and the API must be on the server signed in to (so the key never goes anywhere else).
    static func parseCallback(_ url: URL, state: String, server: Server) throws -> Account {
        guard url.scheme == scheme, url.host() == "aiproxy",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { throw SignInError.notCallback }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let got = value("state"), !state.isEmpty, got == state else { throw SignInError.wrongState }
        guard let key = value("key"), !key.isEmpty else { throw SignInError.missingKey }
        guard let base = value("base_url").flatMap(URL.init(string:)), base.scheme == "https",
              base.host() == server.host.host() else { throw SignInError.badBaseURL }
        return Account(key: key, email: value("email") ?? "", baseURL: base)
    }

    // MARK: Sign-in code

    /// The code in `nurby://signin?code=123456`, which the "Open Nurby" button of the sign-in email opens.
    /// Nil for anything else (the key callback is `nurby://aiproxy`, read by `parseCallback` alone).
    static func signInCode(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == "signin",
              let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value,
              code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return code
    }

    /// The email's button brought Nurby forward with the code. The sign-in sheet that asked for it is still
    /// open and is the browser's, so the code can't be typed there from here: it goes on the clipboard to paste.
    @discardableResult
    static func receiveSignInCode(_ url: URL) -> Bool {
        guard let code = signInCode(url) else { return false }
        UIPasteboard.general.string = code
        return true
    }

    // MARK: Recommended models

    /// `GET {base_url}/apps/nurby/models` (no key): the agent models the server's admin recommends, in their
    /// order. The first one the server lists is the default for anyone who hasn't chosen a model; an empty
    /// list leaves the choice to the app.
    static func recommendedModels(base: URL, session: URLSession = .shared) async throws -> [String] {
        let (data, resp) = try await session.data(from: base.appending(path: "apps/\(app)/models"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try parseRecommended(data)
    }

    static func parseRecommended(_ data: Data) throws -> [String] {
        struct Body: Decodable { struct D: Decodable { let models: [String: [String]] }; let data: D }
        return try JSONDecoder().decode(Body.self, from: data).data.models["agent"] ?? []
    }

    /// The last answer from each server, for when it can't be reached.
    static func savedRecommended(_ server: Server) -> [String] {
        UserDefaults.standard.stringArray(forKey: "aiproxyRecommended.\(server.rawValue)") ?? []
    }
    static func saveRecommended(_ models: [String], for server: Server) {
        UserDefaults.standard.set(models, forKey: "aiproxyRecommended.\(server.rawValue)")
    }

    // MARK: Account status

    /// `GET {base_url}/key`: who is signed in and what they have spent.
    struct Status: Decodable, Equatable, Sendable {
        var email: String?
        /// Dollars spent today, and the daily limit.
        var usage_today: Double?
        var limit: Double?
        /// The unbilled balance, in dollars.
        var usage: Double?
        var limit_remaining: Double?
        /// `active`, `none` (no card) or `past_due`.
        var billing_status: String?
        var test_mode: Bool?
        /// This key: its id, the app it was made for, and the device it lives on (nil until the app reports it).
        var key_id: String?
        var app: String?
        var device: Device?

        static func decode(_ data: Data) throws -> Status {
            struct Wrapper: Decodable { let data: Status }
            return try JSONDecoder().decode(Wrapper.self, from: data).data
        }
    }

    /// The account's status; throws `Failure.signedOut` on 401 (the key was revoked or the app disconnected).
    static func status(_ account: Account, session: URLSession = .shared) async throws -> Status {
        var req = URLRequest(url: account.baseURL.appending(path: "key"))
        req.setValue("Bearer \(account.key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String
            if let f = Failure(status: http.statusCode, detail: msg) { throw f }
            throw OpenRouter.APIError(message: "Nurby AI \(http.statusCode): \(msg ?? "")", status: http.statusCode, detail: msg)
        }
        return try Status.decode(data)
    }

    // MARK: Errors

    /// The proxy's errors the app acts on: 401 signs out; 402 (no card / payment failed) and 429 (daily limit)
    /// show the message with a button to Manage account.
    enum Failure: Error, Equatable, LocalizedError {
        case signedOut
        case paymentRequired(String)
        case dailyLimit(String)

        init?(status: Int?, detail: String?) {
            let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = detail?.isEmpty == false ? detail : nil
            switch status {
            case 401: self = .signedOut
            case 402: self = .paymentRequired(msg ?? "Nurby AI needs a card on your account to continue.")
            case 429: self = .dailyLimit(msg ?? "You've reached today's Nurby AI spending limit.")
            default: return nil
            }
        }

        /// From an error the OpenRouter client (or the stream) threw talking to the proxy.
        init?(_ error: Error) {
            if let f = error as? Failure { self = f; return }
            if let e = error as? OpenRouter.APIError { self.init(status: e.status, detail: e.detail); return }
            if let e = error as? Anthropic.APIError { self.init(status: e.status, detail: e.detail); return }
            return nil
        }

        var errorDescription: String? {
            switch self {
            case .signedOut: "You're signed out of Nurby AI. Sign in again to keep going."
            case .paymentRequired(let m), .dailyLimit(let m): m
            }
        }

        /// What the error row's button does.
        var action: AgentSession.ErrorAction { self == .signedOut ? .signIn : .manageAccount }
    }

    // MARK: Manage account

    /// `{host}/manage` with the key in the Authorization header, never in the URL.
    static func manageRequest(_ server: Server, key: String) -> URLRequest {
        var req = URLRequest(url: server.host.appending(path: "manage"))
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return req
    }
}

/// "TEST" next to the provider while the Test server is picked.
struct AIProxyTestBadge: View {
    var body: some View {
        Text("TEST").font(.caption2.weight(.bold)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.orange, in: .capsule)
            .accessibilityLabel("Test server")
    }
}

/// The proxy's account dashboard on the web (the card and receipts; all of the account on a server from
/// before `GET /account`), signed in with the stored key. Opened from `AIProxyAccountView`. A fresh non-persistent web data store each time, so nothing stays behind.
struct AIProxyManageView: View {
    let server: AIProxy.Server
    let key: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ManageWebView(request: AIProxy.manageRequest(server, key: key))
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Nurby AI")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if server == .test { ToolbarItem(placement: .topBarLeading) { AIProxyTestBadge() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

private struct ManageWebView: UIViewRepresentable {
    let request: URLRequest

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.uiDelegate = context.coordinator
        view.load(request)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    /// Stripe's pages and links that ask for a new window open in the same view, and come back to it.
    final class Coordinator: NSObject, WKUIDelegate {
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
