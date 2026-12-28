import Foundation
import UIKit

/// Intelligram's account endpoints (contract: "The key's device" and "Native account screen"): which device
/// this key lives on, and the account the app draws itself (status, daily limit, charges, connected apps).
/// Servers from before these answer 404: `AIProxy.Unavailable`, and the app falls back to the web view.
extension AIProxy {
    /// The server doesn't have this endpoint yet (404).
    struct Unavailable: Error, Equatable {}

    // MARK: The key's device

    /// The device a key lives on: what the user calls it, its hardware identifier, platform and system.
    struct Device: Codable, Equatable, Sendable {
        var name: String?
        var model: String?
        /// `ios`, `ipados`, `macos` or `visionos`.
        var platform: String?
        /// "iOS 27.0".
        var os: String?

        /// The server keeps up to 64 characters of each.
        static let limit = 64

        init(name: String? = nil, model: String? = nil, platform: String? = nil, os: String? = nil) {
            func clip(_ s: String?) -> String? {
                guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
                return String(t.prefix(Self.limit))
            }
            self.name = clip(name); self.model = clip(model); self.platform = clip(platform); self.os = clip(os)
        }

        /// This device.
        @MainActor static var current: Device {
            #if targetEnvironment(macCatalyst)
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return Device(name: macName, model: sysctl("hw.model"), platform: "macos",
                          os: "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : ""))
            #else
            let device = UIDevice.current
            let platform = switch device.userInterfaceIdiom {
            case .pad: "ipados"
            case .vision: "visionos"
            default: "ios"
            }
            return Device(name: device.name,
                          model: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? sysctl("hw.machine"),
                          platform: platform, os: "\(device.systemName) \(device.systemVersion)")
            #endif
        }

        static func sysctl(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }

        #if targetEnvironment(macCatalyst)
        /// The Mac's name from Sharing settings (`Host.current().localizedName`, which Catalyst's headers hide:
        /// asked for by name), else the host name without ".local".
        @MainActor private static var macName: String? {
            if let host = (NSClassFromString("NSHost") as? NSObject.Type)?
                .perform(NSSelectorFromString("currentHost"))?.takeUnretainedValue() as? NSObject,
               let name = host.perform(NSSelectorFromString("localizedName"))?.takeUnretainedValue() as? String, !name.isEmpty {
                return name
            }
            let host = ProcessInfo.processInfo.hostName
            return host.hasSuffix(".local") ? String(host.dropLast(6)) : host
        }
        #endif

        /// "Mac16,10 · macOS 27.0": the second line under the device's name.
        var detail: String { [model, os].compactMap { $0 }.joined(separator: " · ") }
    }

    /// `POST {base_url}/key/device`: replaces what the server has for this key's device.
    /// Throws `Unavailable` on 404 (an older server) and `Failure.signedOut` on 401.
    static func reportDevice(_ device: Device, account: Account, session: URLSession = .shared) async throws {
        _ = try await send(account, "key/device", method: "POST", body: try JSONEncoder().encode(device), session: session)
    }

    /// Whether `GET /key`'s device needs replacing with this one: missing, or different.
    static func needsReport(_ stored: Device?, current: Device) -> Bool { stored != current }

    // MARK: Account

    /// `GET {base_url}/account`: everything the account screen shows but the charges. Amounts are dollars,
    /// times milliseconds since 1970.
    struct AccountInfo: Decodable, Equatable, Sendable {
        var email: String?
        var test_mode: Bool?
        /// `active`, `none` (no card) or `past_due`.
        var billing_status: String?
        /// Admins: never charged.
        var is_free_tier: Bool?
        /// "Visa ···· 4242", nil with no card.
        var card: String?
        var limit: Double?
        var limit_min: Double?
        var limit_max: Double?
        var limit_remaining: Double?
        var usage_today: Double?
        /// What hasn't been charged yet.
        var usage: Double?
        var usage_30d: Double?
        /// The last 30 days.
        var usage_by_app: [AppUsage]?
        /// The billing rules in sentences.
        var terms: [String]?
        /// The connected apps, newest first.
        var keys: [Key]?

        struct AppUsage: Decodable, Equatable, Sendable, Identifiable {
            var app: String
            var name: String?
            var requests: Int?
            var usage: Double?
            var id: String { app }
        }

        struct Key: Decodable, Equatable, Sendable, Identifiable {
            var id: String
            var app: String?
            var name: String?
            /// This app's own key.
            var current: Bool?
            var created_at: Double?
            var last_used_at: Double?
            var device: Device?
        }

        enum Billing: Equatable { case active, noCard, pastDue, freeTier }

        var billing: Billing {
            if is_free_tier == true { return .freeTier }
            switch billing_status {
            case "none": return .noCard
            case "past_due": return .pastDue
            default: return .active
            }
        }

        static func decode(_ data: Data) throws -> AccountInfo {
            struct Wrapper: Decodable { let data: AccountInfo }
            return try JSONDecoder().decode(Wrapper.self, from: data).data
        }
    }

    /// One charge of the billing history.
    struct Charge: Decodable, Equatable, Sendable, Identifiable {
        var id: String
        var created_at: Double?
        /// `paid`, `processing`, `open` or `failed`.
        var status: String?
        var requests: Int?
        var period_start: Double?
        var period_end: Double?
        var usage: Double?
        var service_fee: Double?
        var processing_fee: Double?
        /// `usage` + `service_fee` + `processing_fee`.
        var total: Double?
    }

    /// `GET {base_url}/account/charges`: newest first; `has_more` says there are older ones.
    struct Charges: Decodable, Equatable, Sendable {
        var data: [Charge]
        var has_more: Bool?

        static func decode(_ data: Data) throws -> Charges { try JSONDecoder().decode(Charges.self, from: data) }
    }

    static func accountInfo(_ account: Account, session: URLSession = .shared) async throws -> AccountInfo {
        try AccountInfo.decode(try await send(account, "account", session: session))
    }

    /// `PATCH {base_url}/account {"limit": n}`: the daily limit in dollars. Answers like `GET /account`; outside
    /// `limit_min`…`limit_max` the server's 400 comes back as an `OpenRouter.APIError` whose `detail` is its message.
    static func setLimit(_ limit: Double, account: Account, session: URLSession = .shared) async throws -> AccountInfo {
        let body = try JSONSerialization.data(withJSONObject: ["limit": limit])
        return try AccountInfo.decode(try await send(account, "account", method: "PATCH", body: body, session: session))
    }

    /// A page of charges; `before` is the `created_at` of the last one already shown.
    static func charges(_ account: Account, before: Double? = nil, limit: Int? = nil, session: URLSession = .shared) async throws -> Charges {
        var query: [URLQueryItem] = []
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let before { query.append(URLQueryItem(name: "before", value: String(Int64(before)))) }
        return try Charges.decode(try await send(account, "account/charges", query: query, session: session))
    }

    /// What to say for an error from these calls: the server's own message when it sent one.
    static func message(_ error: Error) -> String {
        if let e = error as? OpenRouter.APIError, let d = e.detail, !d.isEmpty { return d }
        return error.localizedDescription
    }

    /// One call with the key: the body of a 2xx. 401 throws `Failure.signedOut`, 404 `Unavailable`, anything
    /// else an `OpenRouter.APIError` with the status and the server's message.
    private static func send(_ account: Account, _ path: String, method: String = "GET", query: [URLQueryItem] = [],
                             body: Data? = nil, session: URLSession) async throws -> Data {
        var url = account.baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("Bearer \(account.key)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if code == 401 { throw Failure.signedOut }
            if code == 404 { throw Unavailable() }
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String ?? obj?["message"] as? String ?? obj?["error"] as? String
            throw OpenRouter.APIError(message: "Nurby AI \(code): \(msg ?? "")", status: code, detail: msg)
        }
        return data
    }
}
