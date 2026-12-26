import Foundation
import Testing
@testable import Nurby

/// Intelligram's contract (intelligram/docs/APP_INTEGRATION.md): connect URL, callback, `/key` status and errors.
/// No network: nothing here calls the Live or Test servers.
struct AIProxyTests {
    /// OpenAI's models send a summary of their thinking, in `reasoning_details`, only when asked.
    @MainActor @Test func reasoningSummaries() throws {
        #expect(OpenRouter.asksForSummary("openai/gpt-6-astra") && OpenRouter.asksForSummary("~openai/gpt-astra-latest"))
        #expect(!OpenRouter.asksForSummary("anthropic/claude-sonnet-5.5"))
        var reply = OpenRouter.Reply(), thinking = ""
        let chunks: [[String: Any]] = [
            ["reasoning_details": [["type": "reasoning.summary", "summary": "Sizing "]]],
            // A piece that comes both ways is shown once; an encrypted piece is nothing to show.
            ["reasoning": "the part.", "reasoning_details": [["type": "reasoning.summary", "summary": "the part."]]],
            ["reasoning_details": [["type": "reasoning.encrypted", "data": "abc"]]],
            ["content": "Done."],
        ]
        for delta in chunks { try reply.feed(["choices": [["delta": delta]]], service: "OpenRouter") { thinking += $0 } }
        #expect(thinking == "Sizing the part." && reply.text == "Done.")
    }

    /// The server's recommended models: the first one that is listed is the default, until the user picks.
    @MainActor @Test func recommendedModels() throws {
        let body = Data(#"{"data":{"app":"nurby","models":{"agent":["x/gone","openai/gpt-5.5","anthropic/claude-opus-5.5"]}}}"#.utf8)
        let rec = try AIProxy.parseRecommended(body)
        #expect(rec == ["x/gone", "openai/gpt-5.5", "anthropic/claude-opus-5.5"])
        #expect(try AIProxy.parseRecommended(Data(#"{"data":{"app":"nurby","models":{}}}"#.utf8)).isEmpty)
        #expect(throws: (any Error).self) { try AIProxy.parseRecommended(Data("{}".utf8)) }

        let list = ["anthropic/claude-opus-5.5", "anthropic/claude-sonnet-5.5", "openai/gpt-5.5"].map { ModelInfo(id: $0, name: $0, acceptsImages: true) }
        // A recommended model the server doesn't list is skipped; none usable means the built-in default.
        #expect(AgentSession.defaultModel(list, .aiProxy, recommended: rec) == "openai/gpt-5.5")
        #expect(AgentSession.defaultModel(list, .aiProxy, recommended: ["x/gone"]) == "anthropic/claude-sonnet-5.5")
        #expect(AgentSession.defaultModel(list, .aiProxy) == "anthropic/claude-sonnet-5.5")
        #expect(AgentSession.defaultModel(list, .openRouter, recommended: rec) == "anthropic/claude-sonnet-5.5")

        let use = { (current: String, rec: [String], picked: Bool) in AgentSession.modelToUse(current, list, .aiProxy, recommended: rec, picked: picked) }
        #expect(use("", rec, false) == "openai/gpt-5.5")
        // Not picked by the user: it follows the admin's default. Picked: it stays.
        #expect(use("anthropic/claude-sonnet-5.5", rec, false) == "openai/gpt-5.5")
        #expect(use("anthropic/claude-sonnet-5.5", rec, true) == "anthropic/claude-sonnet-5.5")
        // Nothing recommended: whatever is there stays.
        #expect(use("anthropic/claude-opus-5.5", [], false) == "anthropic/claude-opus-5.5")
        // A picked model that is gone gives way to the default.
        #expect(use("x/old", rec, true) == "openai/gpt-5.5")
        #expect(AgentSession.modelToUse("anthropic/claude-sonnet-5.5", list, .openRouter, recommended: rec) == "anthropic/claude-sonnet-5.5")
    }

    @Test func connectURL() throws {
        let url = AIProxy.connectURL(.test, state: "abc123")
        let c = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(c.scheme == "https" && c.host == "dev.intelligram.org" && c.path == "/connect")
        let q = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(q == ["app": "nurby", "redirect_uri": "nurby://aiproxy", "state": "abc123"])
        #expect(AIProxy.connectURL(.live, state: "s").host() == "intelligram.org")
    }

    @Test func statesAreFreshAndLong() {
        let a = AIProxy.newState(), b = AIProxy.newState()
        #expect(a != b && a.count == 64)
    }

    @Test func callbackParses() throws {
        let url = URL(string: "nurby://aiproxy?key=sk-aip-123&base_url=https%3A%2F%2Fdev.intelligram.org%2Fapi%2Fv1&email=a%2Bb%40example.com&state=s1")!
        let account = try AIProxy.parseCallback(url, state: "s1", server: .test)
        #expect(account == AIProxy.Account(key: "sk-aip-123", email: "a+b@example.com",
                                           baseURL: URL(string: "https://dev.intelligram.org/api/v1")!))
    }

    @Test func signInCodeFromTheEmailLink() {
        #expect(AIProxy.signInCode(URL(string: "nurby://signin?code=012345")!) == "012345")
        // Not a code, another app's link, and the key callback (never read as a code).
        for bad in ["nurby://signin?code=12345", "nurby://signin?code=1234567", "nurby://signin?code=12a456", "nurby://signin",
                    "traces://signin?code=123456", "nurby://aiproxy?code=123456", "https://intelligram.org/open?app=nurby&code=123456"] {
            #expect(AIProxy.signInCode(URL(string: bad)!) == nil)
        }
        // And a sign-in link is never a key callback.
        #expect(throws: AIProxy.SignInError.notCallback) {
            try AIProxy.parseCallback(URL(string: "nurby://signin?code=123456&key=k&state=s")!, state: "s", server: .live)
        }
    }

    @Test func callbackChecksState() {
        let url = URL(string: "nurby://aiproxy?key=k&base_url=https://intelligram.org/api/v1&email=e&state=other")!
        #expect(throws: AIProxy.SignInError.wrongState) { try AIProxy.parseCallback(url, state: "mine", server: .live) }
        let none = URL(string: "nurby://aiproxy?key=k&base_url=https://intelligram.org/api/v1")!
        #expect(throws: AIProxy.SignInError.wrongState) { try AIProxy.parseCallback(none, state: "mine", server: .live) }
        // An empty expected state never matches.
        let empty = URL(string: "nurby://aiproxy?key=k&base_url=https://intelligram.org/api/v1&state=")!
        #expect(throws: AIProxy.SignInError.wrongState) { try AIProxy.parseCallback(empty, state: "", server: .live) }
    }

    @Test func callbackRejectsOtherHostsAndMissingKey() {
        // The key must only go to the server signed in to.
        let live = URL(string: "nurby://aiproxy?key=k&base_url=https://intelligram.org/api/v1&state=s")!
        #expect(throws: AIProxy.SignInError.badBaseURL) { try AIProxy.parseCallback(live, state: "s", server: .test) }
        let evil = URL(string: "nurby://aiproxy?key=k&base_url=https://evil.example/api/v1&state=s")!
        #expect(throws: AIProxy.SignInError.badBaseURL) { try AIProxy.parseCallback(evil, state: "s", server: .live) }
        let http = URL(string: "nurby://aiproxy?key=k&base_url=http://intelligram.org/api/v1&state=s")!
        #expect(throws: AIProxy.SignInError.badBaseURL) { try AIProxy.parseCallback(http, state: "s", server: .live) }
        let noKey = URL(string: "nurby://aiproxy?base_url=https://intelligram.org/api/v1&state=s")!
        #expect(throws: AIProxy.SignInError.missingKey) { try AIProxy.parseCallback(noKey, state: "s", server: .live) }
        let other = URL(string: "inkyai://aiproxy?key=k&base_url=https://intelligram.org/api/v1&state=s")!
        #expect(throws: AIProxy.SignInError.notCallback) { try AIProxy.parseCallback(other, state: "s", server: .live) }
    }

    @Test func statusDecodes() throws {
        let json = #"{"data": {"email": "user@x.com", "label": "nurby · user@x.com", "usage_today": 0.12, "usage": 0.40, "limit": 20, "limit_remaining": 19.88, "billing_status": "active", "test_mode": true}}"#
        let s = try AIProxy.Status.decode(Data(json.utf8))
        #expect(s.email == "user@x.com" && s.usage_today == 0.12 && s.limit == 20 && s.billing_status == "active" && s.test_mode == true)
        let sparse = try AIProxy.Status.decode(Data(#"{"data": {"email": "a@b.c", "limit": null}}"#.utf8))
        #expect(sparse.limit == nil && sparse.usage_today == nil)
    }

    @Test func errorMapping() {
        #expect(AIProxy.Failure(status: 401, detail: "bad key") == .signedOut)
        #expect(AIProxy.Failure(status: 402, detail: "Add a card") == .paymentRequired("Add a card"))
        #expect(AIProxy.Failure(status: 429, detail: "Daily limit of $20 reached") == .dailyLimit("Daily limit of $20 reached"))
        #expect(AIProxy.Failure(status: 500, detail: "oops") == nil)
        #expect(AIProxy.Failure(status: nil, detail: "x") == nil)
        if case .paymentRequired(let m) = AIProxy.Failure(status: 402, detail: "  ") { #expect(!m.isEmpty) } else { Issue.record("402") }
        #expect(AIProxy.Failure(status: 401, detail: nil)?.action == .signIn)
        #expect(AIProxy.Failure(status: 429, detail: nil)?.action == .manageAccount)
        // From what the clients throw: the stream's HTTP error and an in-stream error code.
        #expect(AIProxy.Failure(Anthropic.APIError(message: "Intelligram 402: no card", status: 402, detail: "no card")) == .paymentRequired("no card"))
        #expect(AIProxy.Failure(OpenRouter.APIError(message: "limit", status: 429, detail: "limit")) == .dailyLimit("limit"))
        #expect(AIProxy.Failure(OpenRouter.APIError(message: "OpenRouter returned no answer")) == nil)
        #expect(AIProxy.Failure(URLError(.notConnectedToInternet)) == nil)
    }

    @Test func manageRequestKeepsKeyOutOfURL() {
        let req = AIProxy.manageRequest(.live, key: "sk-aip-secret")
        #expect(req.url?.absoluteString == "https://intelligram.org/manage")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-aip-secret")
    }

    @Test func serversKeepSeparateKeychainEntries() {
        #expect(AIProxy.Server.live.account == "aiproxy-live" && AIProxy.Server.test.account == "aiproxy-test")
    }
}
