import Foundation
import Testing
@testable import Nurby

/// The contract's sample replies, and how the stub server sends them.
enum AccountWire {
    static let key = #"""
    {"data": {"email": "user@x.com", "label": "inky · user@x.com", "usage_today": 0.12, "usage": 0.40,
              "limit": 20, "limit_remaining": 19.88, "billing_status": "active", "test_mode": false,
              "key_id": "key_1", "app": "inky", "created_at": 1766800000000,
              "device": {"name": "Sam's iPhone", "model": "iPhone17,1", "platform": "ios", "os": "iOS 27.0"}}}
    """#

    static let account = #"""
    {"data": {"email": "user@x.com", "test_mode": false, "billing_status": "active", "is_free_tier": false,
              "card": "Visa ···· 4242",
              "limit": 20, "limit_min": 1, "limit_max": 500, "limit_remaining": 19.88,
              "usage_today": 0.12, "usage": 0.40, "usage_30d": 3.10,
              "usage_by_app": [{"app": "inky", "name": "Inky", "requests": 41, "usage": 2.9}],
              "terms": ["You're charged once a month.", "Each charge adds a fee."],
              "keys": [{"id": "key_1", "app": "inky", "name": "Inky", "current": true, "created_at": 0, "last_used_at": 0,
                        "device": {"name": "Sam's iPhone", "model": "iPhone17,1", "platform": "ios", "os": "iOS 27.0"}},
                       {"id": "key_2", "app": "nurby", "name": "Nurby", "current": false, "created_at": 1766800000000,
                        "last_used_at": null, "device": null}]}}
    """#

    static let charges = #"""
    {"data": [{"id": "inv_1", "created_at": 1766800000000, "status": "paid", "requests": 212,
               "period_start": 1764200000000, "period_end": 1766790000000,
               "usage": 12.40, "service_fee": 1.50, "processing_fee": 0.79, "total": 14.69}],
     "has_more": false}
    """#

    static func json(_ text: String, status: Int = 200) -> [StubServer.Step] { [StubServer.Step.head(status, ["Content-Type": "application/json"]), .body(text)] }
    static let notFound = json(#"{"error": {"message": "Not found", "code": "not_found"}}"#, status: 404)
}

/// Intelligram's device and account endpoints (intelligram/docs/APP_INTEGRATION.md: "Account status", "The key's
/// device", "Native account screen"): the contract's sample JSON, what is sent, and the fallback on a server
/// from before them (404). Everything talks to `StubServer` on made-up `.test` hosts: never the real servers.
@MainActor
struct AIProxyAccountTests {
    typealias Fixture = AIProxyBackgroundTests.Fixture

    // MARK: Decoding the contract's samples

    @Test func statusCarriesTheDevice() throws {
        let s = try AIProxy.Status.decode(Data(AccountWire.key.utf8))
        #expect(s.key_id == "key_1" && s.app == "inky" && s.limit == 20)
        #expect(s.device == AIProxy.Device(name: "Sam's iPhone", model: "iPhone17,1", platform: "ios", os: "iOS 27.0"))
        // Not reported yet, and a server from before devices.
        #expect(try AIProxy.Status.decode(Data(#"{"data": {"email": "a@b.c", "device": null}}"#.utf8)).device == nil)
        #expect(try AIProxy.Status.decode(Data(#"{"data": {"email": "a@b.c"}}"#.utf8)).device == nil)
    }

    @Test func accountDecodes() throws {
        let a = try AIProxy.AccountInfo.decode(Data(AccountWire.account.utf8))
        #expect(a.email == "user@x.com" && a.card == "Visa ···· 4242" && a.billing == .active)
        #expect(a.limit == 20 && a.limit_min == 1 && a.limit_max == 500 && a.usage_today == 0.12 && a.usage == 0.40 && a.usage_30d == 3.10)
        #expect(a.usage_by_app == [.init(app: "inky", name: "Inky", requests: 41, usage: 2.9)])
        #expect(a.terms?.count == 2)
        let keys = try #require(a.keys)
        #expect(keys.count == 2 && keys[0].current == true && keys[0].device?.name == "Sam's iPhone" && keys[0].device?.detail == "iPhone17,1 · iOS 27.0")
        #expect(keys[1].current == false && keys[1].device == nil && keys[1].last_used_at == nil)

        // No card, a failed payment, an admin; and a sparse body still reads.
        func billing(_ fields: String) throws -> AIProxy.AccountInfo.Billing { try AIProxy.AccountInfo.decode(Data(#"{"data": {\#(fields)}}"#.utf8)).billing }
        #expect(try billing(#""billing_status": "none", "card": null"#) == .noCard)
        #expect(try billing(#""billing_status": "past_due""#) == .pastDue)
        #expect(try billing(#""billing_status": "none", "is_free_tier": true"#) == .freeTier)
        #expect(try billing(#""email": "a@b.c""#) == .active)
    }

    @Test func chargesDecode() throws {
        let page = try AIProxy.Charges.decode(Data(AccountWire.charges.utf8))
        #expect(page.has_more == false && page.data.count == 1)
        let c = page.data[0]
        #expect(c.id == "inv_1" && c.status == "paid" && c.requests == 212 && c.created_at == 1766800000000)
        #expect(c.usage == 12.40 && c.service_fee == 1.50 && c.processing_fee == 0.79 && c.total == 14.69)
        #expect(AIProxyAccountView.date(c.created_at) == Date(timeIntervalSince1970: 1766800000))
        #expect(AIProxyAccountView.date(0) == nil && AIProxyAccountView.date(nil) == nil)
    }

    @Test func amounts() {
        #expect(AIProxyAccountModel.amount("25") == 25 && AIProxyAccountModel.amount(" $12,5 ") == 12.5)
        #expect(AIProxyAccountModel.amount("") == nil && AIProxyAccountModel.amount("lots") == nil)
        #expect(AIProxyAccountModel.money(20) == "$20" && AIProxyAccountModel.money(12.5) == "$12.50" && AIProxyAccountModel.money(14, cents: true) == "$14.00")
    }

    // MARK: The key's device

    @Test func thisDevice() {
        let d = AIProxy.Device.current
        // Tests run in the Simulator: its model comes from the environment.
        #expect(d.name?.isEmpty == false && d.model?.isEmpty == false && d.os?.contains(" ") == true)
        #expect(["ios", "ipados", "macos", "visionos"].contains(d.platform ?? ""))
        #expect(d.model == ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"])
        let long = AIProxy.Device(name: String(repeating: "n", count: 80), model: "  ", platform: "ios")
        #expect(long.name?.count == 64 && long.model == nil && long.os == nil)
        #expect(AIProxy.needsReport(nil, current: d) && !AIProxy.needsReport(d, current: d))
        var renamed = d; renamed.name = "Another name"
        #expect(AIProxy.needsReport(renamed, current: d))
    }

    @Test func deviceIsPosted() async throws {
        let f = Fixture()
        f.serve { _ in Wire.json(["ok": true]) }
        let device = AIProxy.Device(name: "Sam's MacBook Pro", model: "Mac16,10", platform: "macos", os: "macOS 27.0")
        try await AIProxy.reportDevice(device, account: f.account, session: f.session)
        let post = try #require(f.requests.first)
        #expect(post.method == "POST" && post.path == "/api/v1/key/device" && post.header("Authorization") == "Bearer sk-aip-test")
        let body = try #require(try JSONSerialization.jsonObject(with: post.body) as? [String: String])
        #expect(body == ["name": "Sam's MacBook Pro", "model": "Mac16,10", "platform": "macos", "os": "macOS 27.0"])
    }

    @Test func deviceOnAnOlderServerAndSignedOut() async {
        let f = Fixture()
        f.serve { _ in AccountWire.notFound }
        await #expect(throws: AIProxy.Unavailable.self) { try await AIProxy.reportDevice(.current, account: f.account, session: f.session) }
        f.serve { _ in AccountWire.json(#"{"error": {"message": "bad key"}}"#, status: 401) }
        await #expect(throws: AIProxy.Failure.signedOut) { try await AIProxy.reportDevice(.current, account: f.account, session: f.session) }
    }

    /// A status refresh reports the device when the server has none or another, once; not when it has this one.
    @Test func refreshReportsADeviceThatDiffers() async throws {
        let f = Fixture()
        let stored = Flag()
        let current = String(data: try JSONEncoder().encode(AIProxy.Device.current), encoding: .utf8)!
        f.serve { req in
            if req.httpMethod == "POST" { stored.set(true); return Wire.json(["ok": true]) }
            return AccountWire.json(#"{"data": {"email": "a@example.com", "device": \#(stored.value ? current : "null")}}"#)
        }
        let agent = f.agent()
        await agent.refreshProxyStatus()
        #expect(await until { f.count("POST", "key/device") == 1 && agent.proxyStatus?.device == .current })
        let body = try #require(f.requests.first { $0.method == "POST" }?.body)
        #expect(try JSONDecoder().decode(AIProxy.Device.self, from: body) == .current)
        // The server has it now: nothing more to send.
        await agent.refreshProxyStatus()
        await agent.refreshProxyStatus()
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.count("POST", "key/device") == 1 && f.count("GET", "key") == 3)
    }

    /// A server from before `key/device` (no `device` in `/key`, 404 on the POST): asked once, quietly.
    @Test func olderServerIsAskedOnceAndStaysQuiet() async throws {
        let f = Fixture()
        f.serve { req in req.httpMethod == "POST" ? AccountWire.notFound : AccountWire.json(#"{"data": {"email": "a@example.com", "usage_today": 0.5, "limit": 20}}"#) }
        let agent = f.agent()
        await agent.refreshProxyStatus()
        #expect(await until { f.count("POST", "key/device") == 1 })
        await agent.refreshProxyStatus()
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.count("POST", "key/device") == 1)
        #expect(agent.proxyStatus?.usage_today == 0.5 && agent.proxyStatusError == nil && agent.proxyAccount != nil)
    }

    /// Any other failure is silent too, and the next refresh tries again.
    @Test func aFailedReportIsTriedAgain() async throws {
        let f = Fixture()
        f.serve { req in req.httpMethod == "POST" ? AccountWire.json(#"{"error": {"message": "busy"}}"#, status: 503) : AccountWire.json(#"{"data": {"email": "a@example.com"}}"#) }
        let agent = f.agent()
        await agent.refreshProxyStatus()
        #expect(await until { f.count("POST", "key/device") == 1 })
        try await Task.sleep(for: .milliseconds(100))
        await agent.refreshProxyStatus()
        #expect(await until { f.count("POST", "key/device") == 2 })
        #expect(agent.proxyStatusError == nil && agent.proxyAccount != nil)
    }

    // MARK: The account screen

    @Test func accountScreenLoads() async throws {
        let f = Fixture()
        f.serve { req in req.url!.path.hasSuffix("charges") ? AccountWire.json(AccountWire.charges) : AccountWire.json(AccountWire.account) }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        #expect(model.phase == .loading)
        await model.load()
        #expect(model.phase == .loaded && model.info?.card == "Visa ···· 4242" && !model.signedOut)
        #expect(model.charges.map(\.id) == ["inv_1"] && model.chargesLoaded && !model.hasMore && model.chargesError == nil)
        #expect(f.requests.allSatisfy { $0.header("Authorization") == "Bearer sk-aip-test" })
        #expect(f.requests.map(\.path) == ["/api/v1/account", "/api/v1/account/charges"])
    }

    /// 404 for `/account`: the web dashboard takes over, and nothing else is asked.
    @Test func olderServerFallsBackToTheWebView() async {
        let f = Fixture()
        f.serve { _ in AccountWire.notFound }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        await model.load()
        #expect(model.phase == .web && !model.signedOut && model.info == nil)
        #expect(f.requests.map(\.path) == ["/api/v1/account"])
    }

    @Test func revokedKeySignsOut() async {
        let f = Fixture()
        f.serve { _ in AccountWire.json(#"{"error": {"message": "bad key"}}"#, status: 401) }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        await model.load()
        #expect(model.signedOut && model.phase != .web)
    }

    @Test func aFailureSaysWhyAndCanBeRetried() async {
        let f = Fixture()
        let up = Flag()
        f.serve { req in
            guard up.value else { return AccountWire.json(#"{"error": {"message": "The database is resting."}}"#, status: 500) }
            return req.url!.path.hasSuffix("charges") ? AccountWire.json(#"{"data": [], "has_more": false}"#) : AccountWire.json(AccountWire.account)
        }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        await model.load()
        #expect(model.phase == .failed("The database is resting."))
        up.set(true)
        await model.load()
        // No charges yet: loaded, and empty.
        #expect(model.phase == .loaded && model.charges.isEmpty && model.chargesLoaded && !model.hasMore)
    }

    @Test func dailyLimit() async throws {
        let f = Fixture()
        f.serve { req in
            if req.url!.path.hasSuffix("charges") { return AccountWire.json(AccountWire.charges) }
            guard req.httpMethod == "PATCH" else { return AccountWire.json(AccountWire.account) }
            return AccountWire.json(AccountWire.account.replacingOccurrences(of: #""limit": 20"#, with: #""limit": 25"#))
        }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        await model.load()
        #expect(await model.setLimit(25))
        #expect(model.info?.limit == 25 && model.limitError == nil)
        let patch = try #require(f.requests.last)
        #expect(patch.method == "PATCH" && patch.path == "/api/v1/account" && patch.header("Content-Type") == "application/json")
        #expect(try JSONSerialization.jsonObject(with: patch.body) as? [String: Double] == ["limit": 25])

        // Outside the range: the server's own words, and the limit stays.
        f.serve { _ in AccountWire.json(#"{"error": {"message": "The daily limit must be between $1 and $500.", "code": "invalid_limit"}}"#, status: 400) }
        #expect(await model.setLimit(9000) == false)
        #expect(model.limitError == "The daily limit must be between $1 and $500." && model.info?.limit == 25 && model.phase == .loaded)
    }

    @Test func olderChargesPageWithBefore() async throws {
        let f = Fixture()
        func charge(_ id: String, _ at: Int) -> String { #"{"id": "\#(id)", "created_at": \#(at), "status": "paid", "total": 1}"# }
        let first = #"{"data": [\#(charge("inv_3", 3000)), \#(charge("inv_2", 2000))], "has_more": true}"#
        let second = #"{"data": [\#(charge("inv_2", 2000)), \#(charge("inv_1", 1000))], "has_more": false}"#
        f.serve { req in
            guard req.url!.path.hasSuffix("charges") else { return AccountWire.json(AccountWire.account) }
            return AccountWire.json(req.url!.query()?.contains("before=2000") == true ? second : first)
        }
        let model = AIProxyAccountModel(account: f.account, session: f.session)
        await model.load()
        #expect(model.charges.map(\.id) == ["inv_3", "inv_2"] && model.hasMore)
        await model.loadCharges()
        // One already shown isn't listed twice.
        #expect(model.charges.map(\.id) == ["inv_3", "inv_2", "inv_1"] && !model.hasMore)
        let page = try await AIProxy.charges(f.account, before: 1766800000000, limit: 50, session: f.session)
        #expect(page.data.count == 2)
    }

    func until(_ seconds: Double = 10, _ done: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return done()
    }
}
