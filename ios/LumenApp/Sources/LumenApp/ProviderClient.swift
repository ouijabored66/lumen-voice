import Foundation

/// Which hosted assistant a key belongs to. Detection is by prefix only.
enum AIProvider: String {
    case grok, claude, gemini, groq, openRouter

    var title: String {
        switch self {
        case .grok: return "Grok"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .groq: return "Groq"
        case .openRouter: return "OpenRouter"
        }
    }

    /// Current flagship on api.x.ai. A blank Settings field uses this.
    static let defaultGrokModel = "grok-4.7"
    /// Models a person can pick. Anything else can be typed.
    static let grokModelChoices = ["grok-4.7", "grok-4.6", "grok-4.5"]

    /// `xai-` Grok, `sk-ant-` Claude, `AIza` Gemini, `gsk_` Groq, `sk-or-` OpenRouter.
    static func detect(_ key: String) -> AIProvider? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.hasPrefix("xai-") { return .grok }
        if k.hasPrefix("sk-ant-") { return .claude }
        if k.hasPrefix("AIza") { return .gemini }
        if k.hasPrefix("gsk_") { return .groq }
        if k.hasPrefix("sk-or-") { return .openRouter }
        return nil
    }
}

enum ProviderFailure: Error {
    case unrecognized, rejected, unreachable, empty, unknownModel
}

/// One session for provider calls. A new session per send adds a handshake.
struct LumenHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()
}

/// Speaks a sentence as soon as it is finished, not after the whole reply.
enum SpeechCut {
    static func takeSentence(from pending: inout String) -> String? {
        let marks: Set<Character> = [".", "!", "?"]
        var index = pending.startIndex
        while index < pending.endIndex {
            let next = pending.index(after: index)
            if marks.contains(pending[index]), next == pending.endIndex || pending[next].isWhitespace {
                let sentence = String(pending[...index]).trimmingCharacters(in: .whitespacesAndNewlines)
                pending = next < pending.endIndex ? String(pending[next...]) : ""
                pending = pending.trimmingCharacters(in: .whitespaces)
                return sentence.isEmpty ? nil : sentence
            }
            index = next
        }
        return nil
    }
}

/// Talks to a provider with URLSession only. The key is placed in a header for that call and nowhere else.
struct ProviderClient {
    static let systemPrompt = "You are Lumen, a helpful voice assistant. Answer in short spoken sentences."

    struct Turn {
        let fromMe: Bool
        let text: String
    }

    func verify(key: String, model: String? = nil) async -> Result<(AIProvider, ServerOS?), ProviderFailure> {
        guard let provider = AIProvider.detect(key) else { return .failure(.unrecognized) }
        var listed: ServerOS?
        switch await fetch(provider.modelsRequest(key: key)) {
        case .success(let data, let http):
            if provider != .grok {
                return .success((provider, ServerOS.read(response: http, data: data)))
            }
            listed = ServerOS.read(response: http, data: data)
        case .failure(.rejected): return .failure(.rejected)
        case .failure: break
        }
        let ping = provider.chatRequest(key: key, turns: [Turn(fromMe: true, text: "Hi")], model: model, maxTokens: 1)
        switch await fetch(ping, notFound: provider == .grok ? .unknownModel : .unreachable) {
        case .failure(.unknownModel): return .failure(.unknownModel)
        case .failure(.rejected): return .failure(.rejected)
        case .failure:
            // The model list already accepted the key. A one-token chat can come back empty.
            if listed != nil { return .success((provider, listed)) }
            return .failure(.unreachable)
        case .success(let data, let http):
            let text = provider.parseReply(data).trimmingCharacters(in: .whitespacesAndNewlines)
            let os = ServerOS.read(response: http, data: data) ?? listed
            if text.isEmpty {
                if listed != nil { return .success((provider, os)) }
                return .failure(.unreachable)
            }
            return .success((provider, os))
        }
    }

    func reply(key: String, history: [Turn], model: String? = nil, maxTokens: Int = 400) async -> Result<String, ProviderFailure> {
        guard let provider = AIProvider.detect(key) else { return .failure(.unrecognized) }
        let turns = Self.cleaned(history)
        guard !turns.isEmpty else { return .failure(.empty) }
        let request = provider.chatRequest(key: key, turns: turns, model: model, maxTokens: maxTokens)
        switch await fetch(request, notFound: provider == .grok ? .unknownModel : .unreachable) {
        case .failure(let error): return .failure(error)
        case .success(let data, _):
            let text = provider.parseReply(data).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .failure(.empty) : .success(text)
        }
    }

    private static func cleaned(_ history: [Turn]) -> [Turn] {
        var out: [Turn] = []
        for turn in history {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = out.last, last.fromMe == turn.fromMe {
                out[out.count - 1] = Turn(fromMe: turn.fromMe, text: last.text + "\n" + text)
            } else {
                out.append(Turn(fromMe: turn.fromMe, text: text))
            }
        }
        if out.first?.fromMe == false { out.removeFirst() }
        if out.count > 8 { out.removeFirst(out.count - 8) }
        return out
    }

    /// Streams when the provider speaks SSE. `onDelta` gets each new piece of text.
    func replyStream(key: String, history: [Turn], model: String? = nil, maxTokens: Int = 400, onDelta: (String) async -> Void) async -> Result<String, ProviderFailure> {
        guard let provider = AIProvider.detect(key) else { return .failure(.unrecognized) }
        let turns = Self.cleaned(history)
        guard !turns.isEmpty else { return .failure(.empty) }
        var request = provider.chatRequest(key: key, turns: turns, model: model, maxTokens: maxTokens, stream: true)
        request.timeoutInterval = 45
        do {
            let (bytes, resp) = try await LumenHTTP.session.bytes(for: request)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { return .failure(.rejected) }
            if code == 404 { return .failure(provider == .grok ? .unknownModel : .unreachable) }
            guard (200...299).contains(code) else { return .failure(.unreachable) }
            var all = ""
            for try await line in bytes.lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let piece = Self.deltaText(obj)
                guard !piece.isEmpty else { continue }
                all += piece
                await onDelta(piece)
            }
            let text = all.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .failure(.empty) : .success(text)
        } catch {
            return .failure(.unreachable)
        }
    }

    static func deltaText(_ obj: [String: Any]) -> String {
        if let choices = obj["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any],
           let text = delta["content"] as? String { return text }
        if let delta = obj["delta"] as? [String: Any], let text = delta["text"] as? String { return text }
        let candidates = obj["candidates"] as? [[String: Any]] ?? []
        let content = candidates.first?["content"] as? [String: Any]
        let parts = content?["parts"] as? [[String: Any]] ?? []
        return parts.compactMap { $0["text"] as? String }.joined()
    }

    private enum HTTPResult { case success(Data, HTTPURLResponse?), failure(ProviderFailure) }

    private func fetch(_ request: URLRequest, notFound: ProviderFailure = .unreachable) async -> HTTPResult {
        do {
            let (data, resp) = try await LumenHTTP.session.data(for: request)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            if code == 401 || code == 403 { return .failure(.rejected) }
            if code == 404 { return .failure(notFound) }
            if (200...299).contains(code) { return .success(data, http) }
            return .failure(.unreachable)
        } catch {
            return .failure(.unreachable)
        }
    }
}

private extension AIProvider {
    func modelsRequest(key: String) -> URLRequest {
        var request = URLRequest(url: modelsURL, timeoutInterval: 20)
        request.httpMethod = "GET"
        authorize(&request, key: key)
        return request
    }

    func chatRequest(key: String, turns: [ProviderClient.Turn], model: String? = nil, maxTokens: Int, stream: Bool = false) -> URLRequest {
        var request = URLRequest(url: stream ? streamURL : chatURL, timeoutInterval: 45)
        request.httpMethod = "POST"
        authorize(&request, key: key)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = chatBody(turns: turns, model: resolvedModel(model), maxTokens: maxTokens, stream: stream)
        return request
    }

    /// Grok uses the typed model, or grok-4.7 when the field is blank. Other providers keep their fixed model.
    func resolvedModel(_ typed: String?) -> String {
        guard self == .grok else { return modelName }
        let name = typed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? Self.defaultGrokModel : name
    }

    /// Header only. The key is never written into the URL.
    private func authorize(_ request: inout URLRequest, key: String) {
        request.setValue("LumenVoice", forHTTPHeaderField: "User-Agent")
        switch self {
        case .claude:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        default:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    private var modelsURL: URL {
        switch self {
        case .grok: return URL(string: "https://api.x.ai/v1/models")!
        case .claude: return URL(string: "https://api.anthropic.com/v1/models")!
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
        case .groq: return URL(string: "https://api.groq.com/openai/v1/models")!
        case .openRouter: return URL(string: "https://openrouter.ai/api/v1/models")!
        }
    }

    private var streamURL: URL {
        switch self {
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")!
        default: return chatURL
        }
    }

    private var chatURL: URL {
        switch self {
        case .grok: return URL(string: "https://api.x.ai/v1/chat/completions")!
        case .claude: return URL(string: "https://api.anthropic.com/v1/messages")!
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")!
        case .groq: return URL(string: "https://api.groq.com/openai/v1/chat/completions")!
        case .openRouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        }
    }

    private var modelName: String {
        switch self {
        case .grok: return Self.defaultGrokModel
        case .claude: return "claude-sonnet-4-5"
        case .gemini: return "gemini-2.5-flash"
        case .groq: return "llama-3.3-70b-versatile"
        case .openRouter: return "meta-llama/llama-3.3-70b-instruct"
        }
    }

    private func chatBody(turns: [ProviderClient.Turn], model: String, maxTokens: Int, stream: Bool = false) -> Data? {
        switch self {
        case .claude:
            var payload: [String: Any] = ["model": model, "max_tokens": maxTokens, "system": ProviderClient.systemPrompt, "messages": turns.map { ["role": $0.fromMe ? "user" : "assistant", "content": $0.text] }]
            if stream { payload["stream"] = true }
            return json(payload)
        case .gemini:
            let contents = turns.map { turn -> [String: Any] in
                ["role": turn.fromMe ? "user" : "model", "parts": [["text": turn.text]]]
            }
            return json([
                "systemInstruction": ["parts": [["text": ProviderClient.systemPrompt]]],
                "contents": contents,
                "generationConfig": ["maxOutputTokens": maxTokens],
            ])
        default:
            var messages: [[String: String]] = [["role": "system", "content": ProviderClient.systemPrompt]]
            messages += turns.map { ["role": $0.fromMe ? "user" : "assistant", "content": $0.text] }
            var payload: [String: Any] = ["model": model, "messages": messages, "max_tokens": maxTokens]
            if stream { payload["stream"] = true }
            return json(payload)
        }
    }

    func parseReply(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        switch self {
        case .claude:
            let parts = obj["content"] as? [[String: Any]] ?? []
            return parts.compactMap { $0["text"] as? String }.joined()
        case .gemini:
            let candidates = obj["candidates"] as? [[String: Any]] ?? []
            let content = candidates.first?["content"] as? [String: Any]
            let parts = content?["parts"] as? [[String: Any]] ?? []
            return parts.compactMap { $0["text"] as? String }.joined()
        default:
            let choices = obj["choices"] as? [[String: Any]] ?? []
            let message = choices.first?["message"] as? [String: Any]
            if let text = message?["content"] as? String { return text }
            return ""
        }
    }

    private func json(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }
}

/// Posts one line to the owner's Grok Bot webhook. The sender key is a header only.
enum AssistantWebhook {
    static let defaultURL = "https://api2.cursor.sh/automations/webhook/747cd26b-7135-506a-b220-df3ea754f4a9"
    static let keyAccount = "assistant.senderKey"
    static let authAccount = "agent.authValue"
    static let replyAccount = "assistant.replyId"
    static let talkSource = "lumen-voice"
    static let probeSource = "probe"

    /// UUID v4, created the first time and kept in the Keychain.
    static func loadReplyId() -> String {
        let found = Keychain.get(replyAccount).trimmingCharacters(in: .whitespacesAndNewlines)
        if !found.isEmpty { return found }
        let made = UUID().uuidString
        Keychain.set(made, for: replyAccount)
        return made
    }

    enum Outcome: Equatable {
        case sent
        case failed(String)
    }

    struct Posted {
        var failed: String? = nil
        var syncReply: String? = nil
        var rows: [(id: Int, text: String)] = []
    }

    /// One contract for every agent. Grok Bot also sends its two key headers.
    static func deliver(url rawURL: String, key rawKey: String, message: String, source: String, stamped: Bool, replyId: String?, grok: Bool, authName: String = "", authValue: String = "") async -> Posted {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if grok && key.isEmpty { return Posted(failed: "Enter a sender key in Settings.") }
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host != nil else {
            return Posted(failed: trimmedURL.isEmpty ? "Enter a webhook URL in Settings." : "The webhook address needs to start with http or https.")
        }
        var body: [String: String] = ["message": message, "source": source]
        if stamped {
            body["sent_at"] = stamp.string(from: Date())
            let id = replyId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !id.isEmpty { body["reply_id"] = id }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return Posted(failed: "Couldn't send that message.")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if grok && !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue(key, forHTTPHeaderField: "X-Automation-Key")
        }
        let header = authName.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = authValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !grok && !header.isEmpty && !secret.isEmpty {
            request.setValue(secret, forHTTPHeaderField: header)
        }
        do {
            let (data, response) = try await LumenHTTP.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                let parsed = sync(from: data)
                return Posted(failed: nil, syncReply: parsed.reply, rows: parsed.rows)
            }
            if code == 401 || code == 403 { return Posted(failed: "That key was rejected.") }
            return Posted(failed: "The webhook returned \(code).")
        } catch {
            return Posted(failed: "Couldn't reach the webhook.")
        }
    }

    static func sync(from data: Data) -> (reply: String?, rows: [(id: Int, text: String)]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, []) }
        let reply = (obj["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = replies(from: data)
        return ((reply?.isEmpty == false) ? reply : nil, rows)
    }

    /// `{inbox}/replies/{replyId}?after={lastSeen}`. No key is attached; the id is the secret.
    static func repliesURL(inbox raw: String, replyId: String, after: Int, wait: Int = 0) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty,
              var parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parts.host != nil else { return nil }
        let id = replyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? replyId
        if parts.path.isEmpty || parts.path == "/" { parts.path = "/replies/\(id)" }
        else { parts.path += "/replies/\(id)" }
        var items = parts.queryItems ?? []
        items.append(URLQueryItem(name: "after", value: String(max(0, after))))
        if wait > 0 { items.append(URLQueryItem(name: "wait", value: String(wait))) }
        parts.queryItems = items
        return parts.url
    }

    enum InboxFetch {
        case online([(id: Int, text: String)], held: Bool)
        case offline(String)
    }

    /// 2xx on /health or the base URL. A 404 on the base still counts if /replies answers.
    static func reach(_ inbox: String, replyId: String, after: Int) async -> InboxFetch {
        let trimmed = inbox.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .offline("Enter a reply inbox URL.") }
        if await status(join(trimmed, "health")) == .up { return .online([], held: false) }
        let base = await status(root(trimmed))
        if base == .up { return .online([], held: false) }
        let replies = await fetchReplies(inbox: trimmed, replyId: replyId, after: after, wait: 0)
        if case .online = replies { return replies }
        if base == .missing { return replies }
        return replies
    }

    private enum Probe { case up, missing, down }

    private static func status(_ url: URL?) async -> Probe {
        guard let url else { return .down }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await LumenHTTP.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) { return .up }
            if code == 404 { return .missing }
            return .down
        } catch {
            return .down
        }
    }

    static func fetchReplies(inbox: String, replyId: String, after: Int, wait: Int) async -> InboxFetch {
        let trimmed = inbox.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .offline("Enter a reply inbox URL.") }
        guard let url = repliesURL(inbox: trimmed, replyId: replyId, after: after, wait: wait) else {
            return .offline("The inbox address needs to start with http or https.")
        }
        var request = URLRequest(url: url, timeoutInterval: wait > 0 ? TimeInterval(wait + 5) : 10)
        request.httpMethod = "GET"
        let started = Date()
        do {
            let (data, response) = try await LumenHTTP.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return .offline("The inbox returned \(code).") }
            guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return .offline("The inbox didn't return JSON.")
            }
            let rows = replies(from: data)
            let held = wait > 0 && Date().timeIntervalSince(started) >= 8
            return .online(rows, held: held || !rows.isEmpty)
        } catch {
            return .offline("Couldn't reach the inbox.")
        }
    }

    static func root(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), url.host != nil else { return nil }
        return url
    }

    static func join(_ raw: String, _ path: String) -> URL? {
        guard let base = root(raw) else { return nil }
        var text = base.absoluteString
        if !text.hasSuffix("/") { text += "/" }
        return URL(string: text + path)
    }

    static func replies(from data: Data) -> [(id: Int, text: String)] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["replies"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            let id: Int
            if let number = row["id"] as? Int { id = number }
            else if let number = row["id"] as? NSNumber { id = number.intValue }
            else { return nil }
            guard id > 0 else { return nil }
            return (id, (row["text"] as? String) ?? "")
        }
    }

    private static let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
