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

/// Talks to a provider with URLSession only. The key is placed in a header for that call and nowhere else.
struct ProviderClient {
    static let systemPrompt = "You are Lumen, a helpful voice assistant."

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
        return out
    }

    private enum HTTPResult { case success(Data, HTTPURLResponse?), failure(ProviderFailure) }

    private func fetch(_ request: URLRequest, notFound: ProviderFailure = .unreachable) async -> HTTPResult {
        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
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

    func chatRequest(key: String, turns: [ProviderClient.Turn], model: String? = nil, maxTokens: Int) -> URLRequest {
        var request = URLRequest(url: chatURL, timeoutInterval: 60)
        request.httpMethod = "POST"
        authorize(&request, key: key)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = chatBody(turns: turns, model: resolvedModel(model), maxTokens: maxTokens)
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

    private func chatBody(turns: [ProviderClient.Turn], model: String, maxTokens: Int) -> Data? {
        switch self {
        case .claude:
            let messages = turns.map { ["role": $0.fromMe ? "user" : "assistant", "content": $0.text] }
            return json(["model": model, "max_tokens": maxTokens, "system": ProviderClient.systemPrompt, "messages": messages])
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
            return json(["model": model, "messages": messages, "max_tokens": maxTokens])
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

    static func deliver(url rawURL: String, key rawKey: String, message: String, source: String, stamped: Bool, replyId: String?) async -> Outcome {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failed("Enter a sender key in Settings.") }
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(), scheme == "https",
              url.host != nil else {
            return .failed(trimmedURL.isEmpty ? "Enter a webhook URL in Settings." : "The webhook address needs to start with https.")
        }
        var body: [String: String] = ["message": message, "source": source]
        if stamped {
            body["sent_at"] = stamp.string(from: Date())
            let id = replyId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !id.isEmpty { body["reply_id"] = id }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return .failed("Couldn't send that message.")
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(key, forHTTPHeaderField: "X-Automation-Key")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) { return .sent }
            if code == 401 || code == 403 { return .failed("That sender key was rejected.") }
            return .failed("The webhook returned \(code).")
        } catch {
            return .failed("Couldn't reach the webhook.")
        }
    }

    /// `{inbox}/replies/{replyId}?after={lastSeen}`. No key is attached; the id is the secret.
    static func repliesURL(inbox raw: String, replyId: String, after: Int) -> URL? {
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
        parts.queryItems = items
        return parts.url
    }

    enum InboxFetch {
        case online([(id: Int, text: String)])
        case offline(String)
    }

    /// GET the inbox. A 2xx body that parses as JSON counts as reachable.
    static func fetchReplies(inbox: String, replyId: String, after: Int) async -> InboxFetch {
        let trimmed = inbox.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .offline("Enter a reply inbox URL.") }
        guard let url = repliesURL(inbox: trimmed, replyId: replyId, after: after) else {
            return .offline("The inbox address needs to start with http or https.")
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return .offline("The inbox returned \(code).") }
            guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return .offline("The inbox didn't return JSON.")
            }
            return .online(replies(from: data))
        } catch {
            return .offline("Couldn't reach the inbox.")
        }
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
