import Foundation

// The three ways audio becomes text off this Mac: ChatGPT directly with Codex's
// login, ChatGPT through the CLIProxyAPI hub's relay, and the OpenAI API.

// MARK: HTTP

protocol HTTPSending: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, data: Data)
}

/// An ephemeral session: no cookies, no cache, nothing of the audio left on disk.
struct URLSessionSender: HTTPSending {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 40
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        let (data, response) = try await Self.session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

enum Requests {
    static let timeout: TimeInterval = 15

    /// Sends once more after a network error or a 5xx. Anything else is the answer.
    static func send(_ request: URLRequest, with http: HTTPSending,
                     retryDelay: Duration = .milliseconds(400)) async throws -> (status: Int, data: Data) {
        do {
            let response = try await http.send(request)
            guard response.status >= 500 else { return response }
        } catch let error as URLError where error.code != .cancelled {
            // One more try below.
        }
        try Task.checkCancellation()
        try await Task.sleep(for: retryDelay)
        do {
            return try await http.send(request)
        } catch let error as URLError {
            throw TranscriptionError.network(error.code == .timedOut ? "The request timed out." : "Couldn't connect.")
        }
    }

    /// `{"text": "…"}`, the answer of every transcription endpoint used here.
    static func text(from data: Data) throws -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = root["text"] as? String else {
            throw TranscriptionError.rejected(status: 200, message: "The answer had no text.")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw TranscriptionError.empty }
        return trimmed
    }

    /// A short, token-free reason from an error body.
    static func message(from data: Data) -> String {
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let error = root["error"] as? [String: Any], let message = error["message"] as? String { return String(message.prefix(200)) }
            if let message = root["error"] as? String { return String(message.prefix(200)) }
            if let detail = root["detail"] as? String { return String(detail.prefix(200)) }
            if let message = root["message"] as? String { return String(message.prefix(200)) }
        }
        return ""
    }
}

// MARK: Multipart

/// `multipart/form-data` laid out the way the ChatGPT app sends it: the file
/// first, then plain fields.
struct Multipart {
    let boundary: String
    private(set) var body = Data()

    init(boundary: String = "----lasso-\(UUID().uuidString)") {
        self.boundary = boundary
    }

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addFile(name: String, filename: String, contentType: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    mutating func addField(name: String, value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    func finished() -> Data {
        body + Data("--\(boundary)--\r\n".utf8)
    }
}

/// The audio and what to say about it, shared by every route.
struct AudioUpload: Sendable {
    var audio: Data
    var contentType: String
    var filename: String
    /// ISO-639-1 like "en"; nil lets the service detect it.
    var language: String?

    static func languageCode(_ bcp47: String?) -> String? {
        guard let code = bcp47.nonEmpty?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return nil }
        return code.lowercased()
    }
}

// MARK: ChatGPT, directly

/// `POST chatgpt.com/backend-api/transcribe` with Codex's ChatGPT login: the
/// endpoint the ChatGPT and Codex apps dictate with.
struct ChatGPTDirect: Sendable {
    static let defaultBase = "https://chatgpt.com/backend-api"

    var login: ChatGPTLogin
    /// Codex's `chatgpt_base_url`, when it points somewhere else over HTTPS.
    var base: String = ChatGPTDirect.defaultBase

    func request(_ upload: AudioUpload) -> URLRequest {
        var form = Multipart()
        form.addFile(name: "file", filename: upload.filename, contentType: upload.contentType, data: upload.audio)
        if let language = upload.language { form.addField(name: "language", value: language) }
        var request = URLRequest(url: URL(string: base + "/transcribe")!, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Requests.timeout)
        request.httpMethod = "POST"
        request.httpBody = form.finished()
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("XNotch", forHTTPHeaderField: "User-Agent")
        if let account = login.accountID { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        return request
    }

    func transcribe(_ upload: AudioUpload, http: HTTPSending) async throws -> String {
        let (status, data) = try await Requests.send(request(upload), with: http)
        switch status {
        case 200...299:
            return try Requests.text(from: data)
        case 401, 403:
            throw TranscriptionError.rejected(status: status, message: "ChatGPT didn't accept Codex's login. Open Codex once so it signs in again.")
        case 429:
            throw TranscriptionError.rejected(status: status, message: "ChatGPT is limiting dictation right now.")
        default:
            throw TranscriptionError.rejected(status: status, message: Requests.message(from: data).nonEmpty ?? "ChatGPT answered HTTP \(status).")
        }
    }

    /// `chatgpt_base_url` from Codex's config, normalized like AI Usage does; HTTPS only.
    static func base(from config: MiniTOML) -> String {
        guard var value = config.string("chatgpt_base_url") else { return defaultBase }
        while value.hasSuffix("/") { value.removeLast() }
        guard URL(string: value)?.scheme == "https" else { return defaultBase }
        if value.hasPrefix("https://chatgpt.com") || value.hasPrefix("https://chat.openai.com"), !value.contains("/backend-api") {
            value += "/backend-api"
        }
        return value
    }
}

// MARK: ChatGPT, through a CLIProxyAPI hub

/// The hub's `POST /v0/management/api-call` relay, carrying the same request
/// as `ChatGPTDirect`. The hub swaps `$TOKEN$` for a login's own token.
///
/// The hub (v8) has no transcription route of its own: `/v1/audio/transcriptions`
/// and `/backend-api/transcribe` are 404, so the relay is the way in. It carries
/// bodies as JSON text, which is why the audio goes as `WAV.asciiSafe`.
struct ChatGPTViaHub: Sendable {
    static let target = "https://chatgpt.com/backend-api/transcribe"
    static let tokenPlaceholder = "$TOKEN$"

    var hub: HubConnection

    func transcribe(_ upload: AudioUpload, http: HTTPSending) async throws -> String {
        guard let pcm = WAV.decode(upload.audio) else {
            throw TranscriptionError.notConnected("Your CLIProxyAPI hub can only carry WAV recordings.")
        }
        let logins = try await HubLogins.shared.codexLogins(hub, http: http)
        guard !logins.isEmpty else {
            throw TranscriptionError.notConnected("Your CLIProxyAPI hub at \(hub.host) has no ChatGPT login. Run `cliproxyapi -codex-device-login` on it.")
        }
        let body = Self.multipart(audio: WAV.asciiSafe(pcm), filename: upload.filename, language: upload.language)
        var lastError: Error = TranscriptionError.empty
        // A login that is limited or signed out hands over to the next one.
        for index in logins {
            do {
                return try await send(body, authIndex: index, http: http)
            } catch let TranscriptionError.rejected(status, message) where [401, 403, 429].contains(status) {
                lastError = TranscriptionError.rejected(status: status, message: message)
                if status != 429 { await HubLogins.shared.forget(hub) }
            }
        }
        throw lastError
    }

    /// Text only: the relay's `data` is a JSON string.
    static func multipart(audio: Data, filename: String, language: String?) -> (contentType: String, text: String) {
        var form = Multipart()
        form.addFile(name: "file", filename: filename, contentType: "audio/wav", data: audio)
        if let language { form.addField(name: "language", value: language) }
        return (form.contentType, String(decoding: form.finished(), as: UTF8.self))
    }

    func request(_ body: (contentType: String, text: String), authIndex: String) -> URLRequest {
        let call: [String: Any] = [
            "auth_index": authIndex,
            "method": "POST",
            "url": Self.target,
            "header": [
                "Authorization": "Bearer \(Self.tokenPlaceholder)",
                "Content-Type": body.contentType,
                "Accept": "application/json",
                "User-Agent": "XNotch",
            ],
            "data": body.text,
        ]
        var request = URLRequest(url: hub.origin.appendingPathComponent("v0/management/api-call"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Requests.timeout + 5)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: call)
        request.setValue("Bearer \(hub.managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// ChatGPT itself answered with a 5xx, inside a relay answer that was fine.
    private struct UpstreamFailed: Error {
        var status: Int
    }

    /// One more try when ChatGPT answers with a 5xx through the relay (the relay's
    /// own failures are retried by `Requests.send`).
    private func send(_ body: (contentType: String, text: String), authIndex: String, http: HTTPSending) async throws -> String {
        do {
            return try await sendOnce(body, authIndex: authIndex, http: http)
        } catch is UpstreamFailed {
            try await Task.sleep(for: .milliseconds(400))
            do {
                return try await sendOnce(body, authIndex: authIndex, http: http)
            } catch let failure as UpstreamFailed {
                throw TranscriptionError.network("ChatGPT couldn't transcribe this right now (HTTP \(failure.status)).")
            }
        }
    }

    private func sendOnce(_ body: (contentType: String, text: String), authIndex: String, http: HTTPSending) async throws -> String {
        let (status, data) = try await Requests.send(request(body, authIndex: authIndex), with: http)
        try HubLogins.check(status, data: data, hub: hub)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let upstream = (root["status_code"] as? NSNumber)?.intValue else {
            throw TranscriptionError.rejected(status: status, message: "Your CLIProxyAPI hub relayed an unexpected answer.")
        }
        let answer: Data
        switch root["body"] {
        case let text as String: answer = Data(text.utf8)
        case let object? where JSONSerialization.isValidJSONObject(object): answer = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        default: answer = Data()
        }
        switch upstream {
        case 200...299:
            return try Requests.text(from: answer)
        case 401, 403:
            throw TranscriptionError.rejected(status: upstream, message: "ChatGPT didn't accept the hub's login. Sign it in again on the hub.")
        case 429:
            throw TranscriptionError.rejected(status: upstream, message: "ChatGPT is limiting dictation right now.")
        case 500...599:
            throw UpstreamFailed(status: upstream)
        default:
            throw TranscriptionError.rejected(status: upstream, message: Requests.message(from: answer).nonEmpty ?? "ChatGPT answered HTTP \(upstream).")
        }
    }
}

/// The hub's ChatGPT logins, listed once every few minutes rather than per chunk.
actor HubLogins {
    static let shared = HubLogins()
    private var cache: [String: (indexes: [String], at: Date)] = [:]

    func codexLogins(_ hub: HubConnection, http: HTTPSending) async throws -> [String] {
        let key = hub.origin.absoluteString
        if let hit = cache[key], Date().timeIntervalSince(hit.at) < 300 { return hit.indexes }
        var request = URLRequest(url: hub.origin.appendingPathComponent("v0/management/auth-files"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Requests.timeout)
        request.setValue("Bearer \(hub.managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (status, data) = try await Requests.send(request, with: http)
        try Self.check(status, data: data, hub: hub)
        let indexes = Self.codexIndexes(in: data)
        cache[key] = (indexes, Date())
        return indexes
    }

    func forget(_ hub: HubConnection) {
        cache[hub.origin.absoluteString] = nil
    }

    /// Enabled `codex` logins' `auth_index`, in the hub's stable file order.
    static func codexIndexes(in data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let files = root["files"] as? [[String: Any]] else { return [] }
        return files.compactMap { file -> (id: String, index: String)? in
            let kind = ((file["provider"] as? String).nonEmpty ?? (file["type"] as? String).nonEmpty)?.lowercased()
            guard kind == "codex", (file["disabled"] as? Bool) != true,
                  (file["status"] as? String)?.lowercased() != "disabled",
                  let index = (file["auth_index"] as? String).nonEmpty else { return nil }
            return ((file["id"] as? String).nonEmpty ?? (file["name"] as? String).nonEmpty ?? index, index)
        }
        .sorted { $0.id < $1.id }
        .map(\.index)
    }

    static func check(_ status: Int, data: Data, hub: HubConnection) throws {
        switch status {
        case 200...299: return
        case 401, 403: throw TranscriptionError.notConnected("Your CLIProxyAPI hub at \(hub.host) didn't accept XNotch's management key.")
        case 404: throw TranscriptionError.notConnected("Your CLIProxyAPI hub at \(hub.host) has remote management off.")
        default: throw TranscriptionError.network("Your CLIProxyAPI hub at \(hub.host) answered HTTP \(status).")
        }
    }
}

// MARK: OpenAI API

/// `POST api.openai.com/v1/audio/transcriptions` with the user's own key.
struct OpenAIAPI: Sendable {
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let models = ["gpt-4o-transcribe", "whisper-1"]

    var key: String

    func request(_ upload: AudioUpload, model: String) -> URLRequest {
        var form = Multipart()
        form.addFile(name: "file", filename: upload.filename, contentType: upload.contentType, data: upload.audio)
        form.addField(name: "model", value: model)
        form.addField(name: "response_format", value: "json")
        if let language = upload.language { form.addField(name: "language", value: language) }
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Requests.timeout)
        request.httpMethod = "POST"
        request.httpBody = form.finished()
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func transcribe(_ upload: AudioUpload, http: HTTPSending) async throws -> String {
        for (offset, model) in Self.models.enumerated() {
            let (status, data) = try await Requests.send(request(upload, model: model), with: http)
            switch status {
            case 200...299:
                return try Requests.text(from: data)
            case 401:
                throw TranscriptionError.rejected(status: status, message: "OpenAI didn't accept the API key.")
            case let refused where [400, 403, 404].contains(refused) && offset + 1 < Self.models.count && Self.refusedModel(data):
                continue  // This key can't use the newer model; Whisper it is.
            default:
                throw TranscriptionError.rejected(status: status, message: Requests.message(from: data).nonEmpty ?? "OpenAI answered HTTP \(status).")
            }
        }
        throw TranscriptionError.empty
    }

    static func refusedModel(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        return text.contains("model")
    }
}
