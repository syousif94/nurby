import Foundation

/// A minimal OpenRouter client: the model list and streamed chat completions with tools
/// (OpenAI-compatible format). Intelligram speaks the same API, so it uses this client with its own
/// base URL (`{host}/api/v1`) and key.
enum OpenRouter {
    static let base = URL(string: "https://openrouter.ai/api/v1")!
    /// OpenAI's own API speaks the same Chat Completions format (`complete(openAI: true)`).
    static let openAIBase = URL(string: "https://api.openai.com/v1")!
    /// OpenRouter's server tool: the model decides when to search, OpenRouter runs it. Exa, so each
    /// search has one known price (`Usage.searchPrice`).
    static var webSearchTool: [String: Any] { ["type": "openrouter:web_search", "parameters": ["engine": "exa", "max_results": 5]] }

    /// OpenAI's chat models that can call tools, newest names first (its list has no names, prices or abilities).
    static func openAIModels(key: String) async throws -> [ModelInfo] {
        struct List: Decodable { struct M: Decodable { let id: String }; let data: [M] }
        var req = URLRequest(url: openAIBase.appending(path: "models"))
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data, service: "OpenAI")
        let other = ["audio", "realtime", "tts", "transcribe", "image", "embedding", "instruct", "search", "moderation", "codex"]
        return try JSONDecoder().decode(List.self, from: data).data.map(\.id)
            .filter { id in (id.hasPrefix("gpt-") || id.range(of: "^o[0-9]", options: .regularExpression) != nil) && !other.contains { id.contains($0) } }
            .sorted(by: >)
            .map { ModelInfo(id: $0, name: $0, acceptsImages: true) }
    }

    /// Checks a key against OpenAI.
    static func checkOpenAIKey(_ key: String) async throws -> String {
        _ = try await openAIModels(key: key)
        return "Key works"
    }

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
        var info: ModelInfo { ModelInfo(id: id, name: name, acceptsImages: acceptsImages, price: price, contextLength: context_length) }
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
        let left = await balance(key, ofKey: (obj?["limit_remaining"] as? NSNumber)?.doubleValue)
        return left.map { String(format: "Key works · $%.2f left", $0) } ?? "Key works"
    }

    /// What is left to spend on a key, in dollars: the account's credits less what it has used (`credits`),
    /// or, for a key with a limit of its own or one that can't read the account's credits, what is left of
    /// that limit (`ofKey`, from `key`; looked up when not given). Nil when there is nothing to show.
    static func balance(_ key: String, ofKey: Double? = nil) async -> Double? {
        func get(_ path: String) async -> [String: Any]? {
            var req = URLRequest(url: base.appending(path: path))
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
        }
        func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        var ofKey = ofKey
        if ofKey == nil { ofKey = number(await get("key")?["limit_remaining"]) }
        if let c = await get("credits"), let bought = number(c["total_credits"]), let used = number(c["total_usage"]) {
            return min(bought - used, ofKey ?? .infinity)
        }
        return ofKey
    }

    /// One streamed chat completion. `messages` and `tools` are OpenAI-format JSON objects. `onThinking` gets
    /// each piece of the model's reasoning, for models that share it. `background` (Intelligram only) sends it as a
    /// background request: once the job id is known, a lost connection reattaches to the job's stream instead
    /// of failing (and never sends the POST again, which would bill twice).
    /// `webSearch` offers OpenRouter's web search tool beside `tools`; `openAI` is OpenAI's own API (it refuses
    /// OpenRouter's extra fields and reports usage only when asked through `stream_options`).
    @MainActor static func complete(base: URL = base, service: String = "OpenRouter", key: String, model: String, price: Price?, messages: [[String: Any]], tools: [[String: Any]],
                                    webSearch: Bool = false, openAI: Bool = false,
                                    background: AIProxy.Call? = nil, session: URLSession = .shared,
                                    onThinking: @MainActor (String) -> Void = { _ in }) async throws -> [String: Any] {
        var req = URLRequest(url: base.appending(path: "chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Nurby", forHTTPHeaderField: "X-Title")
        for (name, value) in background?.headers ?? [:] { req.setValue(value, forHTTPHeaderField: name) }
        // Keys starting with "_" are the app's own notes (e.g. Claude API content blocks), not OpenAI fields.
        let clean = messages.map { $0.filter { !$0.key.hasPrefix("_") } }
        // `usage.include` makes OpenRouter report what the call cost (in the last chunk).
        var body: [String: Any] = ["model": model, "messages": clean, "stream": true]
        if openAI { body["stream_options"] = ["include_usage": true] } else { body["usage"] = ["include": true] }
        // OpenAI's models keep their reasoning to themselves and send a summary of it only when asked.
        if !openAI, asksForSummary(model) { body["reasoning"] = ["summary": "auto"] }
        let offered = tools + (webSearch && !openAI ? [webSearchTool] : [])
        if !offered.isEmpty { body["tools"] = offered }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var reply = Reply()
        var job: String?
        do {
            let done = try await SSE.events(req, session: session, service: service, onResponse: { http in
                guard let background, let id = http.value(forHTTPHeaderField: AIProxy.jobHeader), !id.isEmpty else { return }
                job = id
                background.onJob(id)
            }) { chunk in try reply.feed(chunk, service: service, onThinking: onThinking) }
            // Closed without `[DONE]`: the connection went away quietly. The job has the whole reply.
            if !done, let job, let background {
                return try await reattach(base: base, service: service, key: key, job: job, price: price, call: background, session: session, onThinking: onThinking)
            }
        } catch {
            guard let job, let background, AIProxy.isTransport(error), !Task.isCancelled else { throw error }
            return try await reattach(base: base, service: service, key: key, job: job, price: price, call: background, session: session, onThinking: onThinking)
        }
        return try reply.message(service: service, price: price)
    }

    /// An OpenAI model on OpenRouter ("openai/gpt-6-astra", or an alias such as "~openai/gpt-astra-latest").
    static func asksForSummary(_ model: String) -> Bool {
        (model.hasPrefix("~") ? String(model.dropFirst()) : model).hasPrefix("openai/")
    }

    /// The reply of an Intelligram background request, read from `GET jobs/{id}/stream`: the same SSE from its
    /// first byte (live while the call still runs), into a clean accumulator. A connection that fails is tried
    /// again once the app is active; `AIProxy.Detached` after several failures in a row (the reply stays stored).
    @MainActor static func reattach(base: URL, service: String = "Nurby AI", key: String, job: String, price: Price?, call: AIProxy.Call,
                                    session: URLSession = .shared, onThinking: @MainActor (String) -> Void = { _ in }) async throws -> [String: Any] {
        var req = URLRequest(url: base.appending(path: "jobs/\(job)/stream"))
        req.timeoutInterval = 300
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        var failures = 0
        while true {
            await call.waitActive()
            try Task.checkCancellation()
            call.onRestart()
            var reply = Reply()
            do {
                try await SSE.events(req, session: session, service: service, onResponse: { _ in failures = 0 }) { chunk in
                    try reply.feed(chunk, service: service, onThinking: onThinking)
                }
                return try reply.message(service: service, price: price)
            } catch {
                guard AIProxy.isTransport(error), !Task.isCancelled else { throw error }
                failures += 1
                if failures >= call.attempts { throw AIProxy.Detached() }
                try await Task.sleep(for: call.retryDelay * (1 << min(failures - 1, 3)))
            }
        }
    }

    /// One reply, put together from its stream's chunks.
    struct Reply {
        var text = ""
        var calls: [Int: [String: Any]] = [:]
        var usage: [String: Any]?
        /// Web pages a search turned up (`url_citation` annotations), in order, each once.
        var sources: [(title: String, url: String)] = []

        @MainActor mutating func feed(_ chunk: [String: Any], service: String, onThinking: @MainActor (String) -> Void) throws {
            if let err = chunk["error"] as? [String: Any] {
                let msg = err["message"] as? String ?? "\(service) error"
                throw APIError(message: msg, status: err["code"] as? Int, detail: msg)
            }
            if let u = chunk["usage"] as? [String: Any] { usage = u }
            guard let delta = (chunk["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any] else { return }
            if let r = delta["reasoning"] as? String, !r.isEmpty {
                onThinking(r)
            } else {
                // The same thinking in its detailed form, for a reply with no plain `reasoning`: a summary
                // (OpenAI models) or the text itself. Encrypted pieces have neither.
                for d in delta["reasoning_details"] as? [[String: Any]] ?? [] {
                    if let r = (d["summary"] ?? d["text"]) as? String, !r.isEmpty { onThinking(r) }
                }
            }
            if let c = delta["content"] as? String { text += c }
            for a in delta["annotations"] as? [[String: Any]] ?? [] {
                guard let c = a["url_citation"] as? [String: Any], let url = c["url"] as? String, !sources.contains(where: { $0.url == url }) else { continue }
                sources.append((c["title"] as? String ?? url, url))
            }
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

        /// The assistant message (OpenAI format), with the call's `_usage`.
        func message(service: String, price: Price?) throws -> [String: Any] {
            var out: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text]
            let list: [[String: Any]] = calls.keys.sorted().compactMap { i in
                guard var c = calls[i] else { return nil }
                if c["id"] == nil { c["id"] = UUID().uuidString }
                if var fn = c["function"] as? [String: Any], (fn["arguments"] as? String ?? "").isEmpty { fn["arguments"] = "{}"; c["function"] = fn }
                return c
            }
            if !list.isEmpty { out["tool_calls"] = list }
            if text.isEmpty && list.isEmpty && usage == nil { throw APIError(message: "\(service) returned no answer") }
            out["_usage"] = OpenRouter.usage(usage ?? [:], price: price)
            if !sources.isEmpty { out["_sources"] = sources.map { "\($0.title)\n\($0.url)" }.joined(separator: "\n\n") }
            return out
        }
    }

    /// The call's tokens; the cost OpenRouter reports, else priced from the model list.
    private static func usage(_ u: [String: Any], price: Price?) -> Usage {
        let details = u["prompt_tokens_details"] as? [String: Any] ?? [:]
        let prompt = u["prompt_tokens"] as? Int ?? 0
        let read = details["cached_tokens"] as? Int ?? 0
        let write = details["cache_write_tokens"] as? Int ?? 0
        var usage = Usage(input: max(0, prompt - read - write), output: u["completion_tokens"] as? Int ?? 0, cacheRead: read, cacheWrite: write)
        usage.cost = (u["cost"] as? NSNumber)?.doubleValue ?? price?.cost(usage)
        // Searches the model ran through the web search tool. `cost` above already includes them.
        usage.searches = ((u["server_tool_use_details"] as? [String: Any])?["web_search_requests"] as? NSNumber)?.intValue ?? 0
        if usage.searches > 0 {
            let details = u["cost_details"] as? [String: Any] ?? [:]
            usage.searchCost = ((details["server_tool_cost"] ?? details["web_search_cost"]) as? NSNumber)?.doubleValue
                ?? Double(usage.searches) * Usage.searchPrice
        }
        return usage
    }

    private static func check(_ resp: URLResponse, _ data: Data, service: String = "OpenRouter") throws {
        guard let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let msg = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(data: data, encoding: .utf8) ?? ""
        throw APIError(message: "\(service) \(http.statusCode): \(msg)", status: http.statusCode, detail: msg)
    }
}
