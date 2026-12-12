import Foundation

/// A minimal OpenRouter client: the model list and streamed chat completions with tools
/// (OpenAI-compatible format). The AI Proxy speaks the same API, so it uses this client with its own
/// base URL (`{host}/api/v1`) and key.
enum OpenRouter {
    static let base = URL(string: "https://openrouter.ai/api/v1")!

    struct Model: Decodable {
        let id: String
        let name: String
        let context_length: Int?
        let supported_parameters: [String]?
        let architecture: Architecture?
        let pricing: Pricing?
        struct Architecture: Hashable, Decodable { let input_modalities: [String]? }
        /// Dollars per token, as decimal strings.
        struct Pricing: Decodable {
            let prompt: String?
            let completion: String?
            let input_cache_read: String?
            let input_cache_write: String?
        }
        /// Per million tokens. Negative prices mean "varies" (OpenRouter's auto router): unknown.
        var price: Price? {
            func m(_ s: String?) -> Double? { s.flatMap(Double.init).map { $0 * 1_000_000 } }
            guard let i = m(pricing?.prompt), let o = m(pricing?.completion), i >= 0, o >= 0 else { return nil }
            return Price(input: i, output: o, cacheRead: m(pricing?.input_cache_read) ?? i, cacheWrite: m(pricing?.input_cache_write) ?? i)
        }
        var acceptsImages: Bool { architecture?.input_modalities?.contains("image") ?? false }
        var supportsTools: Bool { supported_parameters?.contains("tools") ?? false }
        var info: ModelInfo { ModelInfo(id: id, name: name, acceptsImages: acceptsImages, price: price) }
    }

    struct APIError: LocalizedError {
        let message: String
        /// The HTTP status (or the error's numeric `code`) and the server's own message, when known.
        var status: Int? = nil
        var detail: String? = nil
        var errorDescription: String? { message }
    }

    /// Every model OpenRouter lists that can call tools (needed to drive the CAD kernel).
    static func toolModels(base: URL = base, key: String? = nil, service: String = "OpenRouter") async throws -> [ModelInfo] {
        struct List: Decodable { let data: [Model] }
        var req = URLRequest(url: base.appending(path: "models"))
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data, service: service)
        return try JSONDecoder().decode(List.self, from: data).data.filter(\.supportsTools).map(\.info)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Checks a key against OpenRouter; returns its label and remaining credit, if any.
    static func checkKey(_ key: String) async throws -> String {
        var req = URLRequest(url: base.appending(path: "key"))
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data)
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
        if let limit = obj?["limit_remaining"] as? Double { return String(format: "Key works · $%.2f left", limit) }
        return "Key works"
    }

    /// One streamed chat completion. `messages` and `tools` are OpenAI-format JSON objects. `onThinking` gets
    /// each piece of the model's reasoning, for models that share it.
    @MainActor static func complete(base: URL = base, service: String = "OpenRouter", key: String, model: String, price: Price?, messages: [[String: Any]], tools: [[String: Any]],
                                    onThinking: @MainActor (String) -> Void = { _ in }) async throws -> [String: Any] {
        var req = URLRequest(url: base.appending(path: "chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Nurby", forHTTPHeaderField: "X-Title")
        // Keys starting with "_" are the app's own notes (e.g. Claude API content blocks), not OpenAI fields.
        let clean = messages.map { $0.filter { !$0.key.hasPrefix("_") } }
        // `usage.include` makes OpenRouter report what the call cost (in the last chunk).
        var body: [String: Any] = ["model": model, "messages": clean, "stream": true, "usage": ["include": true]]
        if !tools.isEmpty { body["tools"] = tools }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var text = ""
        var calls: [Int: [String: Any]] = [:]
        var usageObj: [String: Any]?
        try await SSE.events(req, service: service) { chunk in
            if let err = chunk["error"] as? [String: Any] {
                let msg = err["message"] as? String ?? "\(service) error"
                throw APIError(message: msg, status: err["code"] as? Int, detail: msg)
            }
            if let u = chunk["usage"] as? [String: Any] { usageObj = u }
            guard let delta = (chunk["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any] else { return }
            if let r = delta["reasoning"] as? String, !r.isEmpty { onThinking(r) }
            if let c = delta["content"] as? String { text += c }
            // Tool calls arrive in pieces, keyed by index: the id and name first, then the arguments.
            for piece in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let i = piece["index"] as? Int ?? calls.count
                var call = calls[i] ?? ["type": "function", "function": ["name": "", "arguments": ""]]
                if let id = piece["id"] as? String { call["id"] = id }
                var fn = call["function"] as? [String: Any] ?? [:]
                if let f = piece["function"] as? [String: Any] {
                    if let n = f["name"] as? String { fn["name"] = (fn["name"] as? String ?? "") + n }
                    if let a = f["arguments"] as? String { fn["arguments"] = (fn["arguments"] as? String ?? "") + a }
                }
                call["function"] = fn
                calls[i] = call
            }
        }
        var out: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text]
        let list: [[String: Any]] = calls.keys.sorted().compactMap { i in
            guard var c = calls[i] else { return nil }
            if c["id"] == nil { c["id"] = UUID().uuidString }
            if var fn = c["function"] as? [String: Any], (fn["arguments"] as? String ?? "").isEmpty { fn["arguments"] = "{}"; c["function"] = fn }
            return c
        }
        if !list.isEmpty { out["tool_calls"] = list }
        if text.isEmpty && list.isEmpty && usageObj == nil { throw APIError(message: "\(service) returned no answer") }
        out["_usage"] = usage(usageObj ?? [:], price: price)
        return out
    }

    /// The call's tokens; the cost OpenRouter reports, else priced from the model list.
    private static func usage(_ u: [String: Any], price: Price?) -> Usage {
        let details = u["prompt_tokens_details"] as? [String: Any] ?? [:]
        let prompt = u["prompt_tokens"] as? Int ?? 0
        let read = details["cached_tokens"] as? Int ?? 0
        let write = details["cache_write_tokens"] as? Int ?? 0
        var usage = Usage(input: max(0, prompt - read - write), output: u["completion_tokens"] as? Int ?? 0, cacheRead: read, cacheWrite: write)
        usage.cost = (u["cost"] as? NSNumber)?.doubleValue ?? price?.cost(usage)
        return usage
    }

    private static func check(_ resp: URLResponse, _ data: Data, service: String = "OpenRouter") throws {
        guard let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let msg = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(data: data, encoding: .utf8) ?? ""
        throw APIError(message: "\(service) \(http.statusCode): \(msg)", status: http.statusCode, detail: msg)
    }
}
