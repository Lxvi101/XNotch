import AVFoundation
import Foundation
import LassoCore
import Speech

/// Which service will write speech down, for Settings.
public struct TranscriptionStatus: Sendable, Hashable {
    /// The source that will actually be used (never `.automatic`).
    public var source: TranscriptionSource
    /// "ChatGPT", "OpenAI API", "This Mac".
    public var title: String
    /// e.g. "you@example.com, through Codex's login" or why it isn't available.
    public var detail: String
    public var isReady: Bool

    public init(source: TranscriptionSource, title: String, detail: String, isReady: Bool) {
        self.source = source
        self.title = title
        self.detail = detail
        self.isReady = isReady
    }
}

public enum TranscriptionError: Error, Sendable {
    case notConnected(String)
    case rejected(status: Int, message: String)
    case network(String)
    case empty
}

extension TranscriptionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .notConnected(reason): reason
        case let .rejected(_, message): message
        case let .network(reason): reason
        case .empty: "Nothing was heard."
        }
    }
}

/// Turns recorded audio into text with the configured service.
///
/// `.automatic` tries ChatGPT (Codex's own login, else the CLIProxyAPI hub Codex
/// goes through), then the user's OpenAI key, then leaves it to this Mac.
public struct TranscriptionService: Sendable {
    public var config: TranscriptionConfig
    var environment: TranscriptionEnvironment

    public init(config: TranscriptionConfig) {
        self.init(config: config, environment: .live)
    }

    init(config: TranscriptionConfig, environment: TranscriptionEnvironment) {
        self.config = config
        self.environment = environment
    }

    /// Which service `transcribe` will use, without sending anything.
    public func status() async -> TranscriptionStatus {
        let chatGPT = resolveChatGPT()
        let openAI = resolveOpenAI()
        switch config.source {
        case .automatic:
            if chatGPT.status.isReady { return chatGPT.status }
            if openAI.status.isReady { return openAI.status }
            var onDevice = onDeviceStatus()
            // Why not ChatGPT, and what would turn it on.
            if onDevice.isReady { onDevice.detail += " " + chatGPT.status.detail }
            return onDevice
        case .chatGPT: return chatGPT.status
        case .openAIKey: return openAI.status
        case .onDevice: return onDeviceStatus()
        }
    }

    /// `audio` is a complete file (e.g. WAV or M4A). Throws on failure; callers
    /// fall back to on-device text. `.onDevice` throws `.notConnected` here,
    /// since its text comes from the live recognizer.
    public func transcribe(audio: Data, contentType: String, filename: String) async throws -> String {
        let upload = AudioUpload(audio: audio, contentType: contentType, filename: filename,
                                 language: AudioUpload.languageCode(config.language))
        let routes: [Route]
        let reason: String
        switch config.source {
        case .automatic:
            let chatGPT = resolveChatGPT()
            routes = chatGPT.routes + resolveOpenAI().routes
            reason = chatGPT.status.detail
        case .chatGPT:
            let chatGPT = resolveChatGPT()
            routes = chatGPT.routes
            reason = chatGPT.status.detail
        case .openAIKey:
            let openAI = resolveOpenAI()
            routes = openAI.routes
            reason = openAI.status.detail
        case .onDevice:
            throw TranscriptionError.notConnected("Speech is written down on this Mac.")
        }
        guard !routes.isEmpty else { throw TranscriptionError.notConnected(reason) }

        var lastError: Error = TranscriptionError.notConnected(reason)
        for route in routes {
            do {
                return try await route.transcribe(upload, http: environment.http)
            } catch let error as TranscriptionError {
                // A refused login or key hands over to the next service. A network
                // failure would only fail again there, and the clock is ticking,
                // unless it was the hub that couldn't be reached: the internet may be fine.
                if case .empty = error { throw error }
                if case .network = error, !route.isHub { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: Resolving

    struct Resolution {
        var routes: [Route]
        var status: TranscriptionStatus
    }

    func resolveChatGPT() -> Resolution {
        let codex = environment.codex
        let auth = codex.auth()
        let config = codex.config()
        let proxy = CodexRoute.from(config)?.proxyOrigin
        let hub = environment.savedHub()
        var routes: [Route] = []
        var status: TranscriptionStatus?
        func ready(_ detail: String) -> TranscriptionStatus {
            TranscriptionStatus(source: .chatGPT, title: "ChatGPT", detail: detail, isReady: true)
        }

        if case let .chatGPT(login) = auth, !login.isExpired(now: environment.now()) {
            routes.append(.chatGPTDirect(ChatGPTDirect(login: login, base: ChatGPTDirect.base(from: config))))
            status = ready(login.email.map { "\($0), through Codex's login" } ?? "Through Codex's login")
        }
        if let hub {
            // The hub Codex goes through, or one connected in AI Usage: it holds ChatGPT logins either way.
            routes.append(.chatGPTHub(ChatGPTViaHub(hub: hub)))
            if status == nil { status = ready("Through your CLIProxyAPI hub at \(hub.host)") }
        }
        if let status { return Resolution(routes: routes, status: status) }

        let reason: String
        if case let .chatGPT(login) = auth, login.isExpired(now: environment.now()) {
            reason = "Codex's ChatGPT login has expired. Open Codex once so it signs in again."
        } else if let host = proxy?.host {
            reason = "Codex goes through \(host), and XNotch has no key for it. Connect that hub under AI Usage in Settings."
        } else {
            switch auth {
            case .apiKey: reason = "Codex is signed in with an API key. Run `codex login` and choose ChatGPT."
            case .unreadable: reason = "Codex's login couldn't be read. Run `codex login` and choose ChatGPT."
            case .missing, .chatGPT: reason = "Sign in to Codex with ChatGPT: run `codex login`."
            }
        }
        return Resolution(routes: [], status: TranscriptionStatus(source: .chatGPT, title: "ChatGPT", detail: reason, isReady: false))
    }

    func resolveOpenAI() -> Resolution {
        guard let key = environment.openAIKey().nonEmpty else {
            return Resolution(routes: [], status: TranscriptionStatus(source: .openAIKey, title: "OpenAI API",
                                                                      detail: "Add an OpenAI API key in Settings.", isReady: false))
        }
        return Resolution(routes: [.openAI(OpenAIAPI(key: key))],
                          status: TranscriptionStatus(source: .openAIKey, title: "OpenAI API",
                                                      detail: "With your API key, kept in the Keychain", isReady: true))
    }

    func onDeviceStatus() -> TranscriptionStatus {
        environment.speechReady(config.language)
            ? TranscriptionStatus(source: .onDevice, title: "This Mac", detail: "Speech recognition on this Mac; nothing leaves it.", isReady: true)
            : TranscriptionStatus(source: .onDevice, title: "This Mac",
                                  detail: "Allow Speech Recognition for XNotch so this Mac can write down what you say.", isReady: false)
    }
}

enum Route: Sendable {
    case chatGPTDirect(ChatGPTDirect)
    case chatGPTHub(ChatGPTViaHub)
    case openAI(OpenAIAPI)

    var isHub: Bool {
        if case .chatGPTHub = self { return true }
        return false
    }

    func transcribe(_ upload: AudioUpload, http: HTTPSending) async throws -> String {
        switch self {
        case let .chatGPTDirect(route): try await route.transcribe(upload, http: http)
        case let .chatGPTHub(route): try await route.transcribe(upload, http: http)
        case let .openAI(route): try await route.transcribe(upload, http: http)
        }
    }
}

/// Everything the service reads, so tests can stand in for files, the Keychain
/// and the network.
struct TranscriptionEnvironment: Sendable {
    var codex: CodexHome
    var savedHub: @Sendable () -> HubConnection?
    var openAIKey: @Sendable () -> String?
    /// Speech Recognition is allowed and can run on this Mac for the language.
    var speechReady: @Sendable (_ language: String?) -> Bool
    var http: HTTPSending
    var now: @Sendable () -> Date

    static let live = TranscriptionEnvironment(
        codex: CodexHome(),
        savedHub: { HubConnection.saved() },
        openAIKey: { OpenAIKeyStore.read() },
        speechReady: { language in
            VoicePermissions.speechAuthorized && LiveCaptions.recognizer(for: language)?.supportsOnDeviceRecognition == true
        },
        http: URLSessionSender(),
        now: { Date() })
}

/// The OpenAI API key a user pastes in Settings, in XNotch's Keychain item.
public enum OpenAIKeyStore {
    static let service = "dev.levi.XNotch.lasso"
    static let account = "openai"

    public static func read() -> String? {
        Keychain.read(service: service, account: account).map { String(decoding: $0, as: UTF8.self) }?.nonEmpty
    }

    @discardableResult public static func save(_ key: String) -> Bool {
        guard let key = key.nonEmpty else { return false }
        return Keychain.write(service: service, account: account, label: "XNotch Lasso (OpenAI API key)", value: Data(key.utf8))
    }

    public static func delete() {
        Keychain.delete(service: service, account: account)
    }
}

public enum VoicePermissions {
    public static var micAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    public static func requestMic() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public static var speechAuthorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    public static func requestSpeech() async -> Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return speechAuthorized }
        return await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
    }
}
