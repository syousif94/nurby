import Foundation
import UIKit

/// Intelligram background requests (intelligram/docs/APP_INTEGRATION.md, "Background requests"): the server finishes
/// a model call without the app, keeps the reply for 7 days and notifies the user's devices unless the app
/// acknowledged it. Every model call Nurby sends through Intelligram is one. This file holds what a call sends
/// (`Call`), what is kept on disk to pick a call up after the app was closed (`PendingStep`), and the
/// `jobs` / `devices` endpoints (`Jobs`).
extension AIProxy {
    /// The response header that names a background request's job.
    static let jobHeader = "X-AIProxy-Job"
    /// The bundle id Intelligram knows Nurby by (notifications are sent to it).
    static let bundleID = "com.sammy.nurby"

    /// What makes a `chat/completions` call a background request, and how its stream is followed.
    struct Call {
        /// The notification's title: the chat's or design's name.
        var title: String
        /// The chat's id. It comes back in the notification.
        var ref: String
        /// The job id, as soon as the response's headers arrive (before any of the body).
        var onJob: @MainActor (String) -> Void = { _ in }
        /// The stream starts again from its first byte: forget what was shown of this call so far.
        var onRestart: @MainActor () -> Void = {}
        /// Returns once the app is active (reattaching waits for it).
        var waitActive: @MainActor () async -> Void = { await AIProxy.waitUntilActive() }
        /// Failed connections in a row before giving up (the reply stays on the server).
        var attempts = 6
        var retryDelay: Duration = .seconds(1)

        var headers: [String: String] {
            var out = ["X-AIProxy-Background": "1", "X-AIProxy-Ref": String(ref.prefix(200))]
            let encoded = String(title.prefix(80)).addingPercentEncoding(withAllowedCharacters: AIProxy.unreserved) ?? ""
            if !encoded.isEmpty { out["X-AIProxy-Title"] = encoded }
            return out
        }
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// The connection to a background request couldn't be made again. The reply is still on the server.
    struct Detached: LocalizedError {
        var errorDescription: String? { "Lost the connection to Nurby AI. The reply is kept, and Nurby picks it up when it is back online." }
    }

    /// A connection that failed or dropped, as opposed to an answer from the server or a cancelled task.
    static func isTransport(_ error: Error) -> Bool {
        if let e = error as? URLError { return e.code != .cancelled }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code != NSURLErrorCancelled
    }

    /// Waits until the app is out of the background. A suspended app runs nothing, so this only spins while
    /// iOS gives the app background time.
    @MainActor static func waitUntilActive() async {
        while UIApplication.shared.applicationState == .background, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    // MARK: Pending steps

    /// A model call that was sent and not yet finished on this device: enough to pick the agent's turn up
    /// after the app was closed. The history up to the call is the chat's file, saved when the step started.
    struct PendingStep: Codable, Equatable, Sendable {
        var job: String
        var chat: UUID
        var server: Server
        /// The design the chat works on, by name.
        var design: String
        var model: String
        /// How many messages the chat's history had when the call was sent. More than that in the chat's file
        /// means the reply was already added to it.
        var count: Int
        var created = Date()
    }

    /// Pending steps on disk, one file per chat (Application Support/AIProxy/Pending/<chat>.json).
    struct PendingStore: Sendable {
        let dir: URL

        static let shared = PendingStore(dir: URL.applicationSupportDirectory.appending(path: "AIProxy/Pending", directoryHint: .isDirectory))

        private func file(_ chat: UUID) -> URL { dir.appending(path: "\(chat.uuidString).json") }

        func save(_ step: PendingStep) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(step) { try? data.write(to: file(step.chat), options: .atomic) }
        }

        func remove(chat: UUID) { try? FileManager.default.removeItem(at: file(chat)) }

        /// Removes the chat's step if it is still this job.
        func remove(job: String, chat: UUID) { if step(chat: chat)?.job == job { remove(chat: chat) } }

        func step(chat: UUID) -> PendingStep? {
            (try? Data(contentsOf: file(chat))).flatMap { try? JSONDecoder().decode(PendingStep.self, from: $0) }
        }

        /// Every pending step, newest first.
        func all() -> [PendingStep] {
            let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            return urls.filter { $0.pathExtension == "json" }
                .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(PendingStep.self, from: $0) } }
                .sorted { $0.created > $1.created }
        }

        func step(job: String) -> PendingStep? { all().first { $0.job == job } }
    }

    // MARK: Jobs and devices

    /// `GET {base_url}/jobs/{id}`.
    struct Job: Decodable, Equatable, Sendable {
        let id: String
        /// `running`, `done`, `failed` or `cancelled`.
        let status: String
        var ref: String?
        var error: String?
        var preview: String?
        var http_status: Int?
        var model: String?
        /// Unix seconds.
        var created_at: Double?
    }

    /// The `jobs` and `devices` endpoints, for one sign-in.
    struct Jobs: Sendable {
        let account: Account
        var session: URLSession = .shared

        private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) -> URLRequest {
            var url = account.baseURL.appending(path: path)
            if !query.isEmpty { url.append(queryItems: query) }
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 30
            req.setValue("Bearer \(account.key)", forHTTPHeaderField: "Authorization")
            return req
        }

        /// The job, or nil when the server no longer has it (404: it expired). 401 throws `Failure.signedOut`.
        func status(_ id: String) async throws -> Job? {
            let (data, resp) = try await session.data(for: request("jobs/\(id)"))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return nil }
            guard (200..<300).contains(code) else {
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let msg = (obj?["error"] as? [String: Any])?["message"] as? String
                if let f = Failure(status: code, detail: msg) { throw f }
                throw OpenRouter.APIError(message: "Nurby AI \(code): \(msg ?? "")", status: code, detail: msg)
            }
            struct Wrapper: Decodable { let data: Job }
            return try JSONDecoder().decode(Wrapper.self, from: data).data
        }

        /// The chat's jobs nobody acknowledged yet, newest first.
        func unseen(ref: String) async throws -> [Job] {
            let (data, _) = try await session.data(for: request("jobs", query: [URLQueryItem(name: "ref", value: ref), URLQueryItem(name: "unseen", value: "1")]))
            struct List: Decodable { let data: [Job] }
            return try JSONDecoder().decode(List.self, from: data).data
        }

        /// The app has the whole reply: the server won't notify for it.
        func ack(_ id: String) async { _ = try? await session.data(for: request("jobs/\(id)/ack", method: "POST")) }

        /// The user stopped it: cancels the model call (it stops costing money) and never notifies.
        func cancel(_ id: String) async { _ = try? await session.data(for: request("jobs/\(id)", method: "DELETE")) }

        /// Cancels what is still running for a chat (a call stopped before its job id arrived).
        func cancelRunning(ref: String) async {
            let req = request("jobs", query: [URLQueryItem(name: "ref", value: ref), URLQueryItem(name: "status", value: "running")])
            struct List: Decodable { struct Item: Decodable { let id: String }; let data: [Item] }
            guard let (data, _) = try? await session.data(for: req), let list = try? JSONDecoder().decode(List.self, from: data) else { return }
            for job in list.data { await cancel(job.id) }
        }

        /// What `POST {base_url}/devices` takes. Development builds get tokens from Apple's sandbox; if this is
        /// wrong the server tries the other one and remembers.
        static func deviceBody(token: String) -> [String: String] {
            #if DEBUG
            let environment = "sandbox"
            #else
            let environment = "production"
            #endif
            #if targetEnvironment(macCatalyst)
            let platform = "macos"
            #else
            let platform = "ios"
            #endif
            return ["token": token, "bundle_id": AIProxy.bundleID, "environment": environment, "platform": platform]
        }

        /// Tells the server where to send this account's notifications.
        func registerDevice(token: String) async throws {
            var req = request("devices", method: "POST")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: Self.deviceBody(token: token))
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let msg = (obj?["error"] as? [String: Any])?["message"] as? String
                throw OpenRouter.APIError(message: "Nurby AI \(http.statusCode): \(msg ?? "")", status: http.statusCode, detail: msg)
            }
        }

        /// On sign-out: this device stops getting the account's notifications.
        func unregisterDevice(token: String) async { _ = try? await session.data(for: request("devices/\(token)", method: "DELETE")) }
    }

    /// An APNs device token as the server takes it: lowercase hex.
    static func hex(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }
}
