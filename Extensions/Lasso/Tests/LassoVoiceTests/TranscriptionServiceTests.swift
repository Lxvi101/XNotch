import LassoCore
import XCTest
@testable import LassoVoice

final class TranscriptionServiceTests: XCTestCase {
    let hub = HubConnection(origin: URL(string: "https://hub.example.ts.net:8317")!, managementKey: "management-secret")
    let wav = WAV.encode(tone(0.5, amplitude: 0.5))

    private func environment(_ dir: TempDir, hub: HubConnection? = nil, key: String? = nil, speech: Bool = true,
                             http: FakeHTTP) -> TranscriptionEnvironment {
        TranscriptionEnvironment(codex: CodexHome(environment: ["CODEX_HOME": dir.url.path], home: dir.url),
                                 savedHub: { hub }, openAIKey: { key }, speechReady: { _ in speech }, http: http,
                                 now: { Date(timeIntervalSince1970: 1_900_000_000) })
    }

    private func chatGPTAuth(_ dir: TempDir, exp: Double = 2_000_000_000) -> String {
        let access = makeJWT(["exp": exp])
        let id = makeJWT(["email": "you@example.com"])
        dir.write("auth.json", String(decoding: json(["tokens": ["access_token": access, "id_token": id, "account_id": "acct-1"]]), as: UTF8.self))
        return access
    }

    private func service(_ source: TranscriptionSource, _ env: TranscriptionEnvironment, language: String? = nil) -> TranscriptionService {
        TranscriptionService(config: TranscriptionConfig(source: source, language: language, liveCaptions: true), environment: env)
    }

    func testDirectChatGPTRequest() async throws {
        let dir = TempDir()
        let token = chatGPTAuth(dir)
        let http = FakeHTTP { _, _ in (200, json(["text": " Make this button bigger and blue. "])) }
        let text = try await service(.automatic, environment(dir, http: http), language: "en-US")
            .transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        XCTAssertEqual(text, "Make this button bigger and blue.")
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://chatgpt.com/backend-api/transcribe")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct-1")
        XCTAssertEqual(request.timeoutInterval, 15)
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertNotNil(body.range(of: wav), "the WAV goes as is")
        XCTAssertNotNil(body.range(of: Data("name=\"language\"\r\n\r\nen\r\n".utf8)))
        XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)

        let status = await service(.automatic, environment(dir, http: http)).status()
        XCTAssertEqual(status, TranscriptionStatus(source: .chatGPT, title: "ChatGPT", detail: "you@example.com, through Codex's login", isReady: true))
    }

    func testHubRelay() async throws {
        let dir = TempDir()
        dir.write("auth.json", #"{"auth_mode":"apikey","OPENAI_API_KEY":"proxy-client-key"}"#)
        dir.write("config.toml", "model_provider = \"cliproxy\"\n[model_providers.cliproxy]\nbase_url = \"https://hub.example.ts.net:8317/v1\"\n")
        let http = FakeHTTP { request, _ in
            switch request.url?.path {
            case "/v0/management/auth-files":
                return (200, json(["files": [["provider": "codex", "auth_index": "idx-1", "id": "codex-a.json"]]]))
            case "/v0/management/api-call":
                return (200, json(["status_code": 200, "header": [:], "body": #"{"text":"Hello hub"}"#]))
            default:
                return (404, Data())
            }
        }
        let env = environment(dir, hub: hub, http: http)
        let text = try await service(.chatGPT, env).transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        XCTAssertEqual(text, "Hello hub")
        let relay = try XCTUnwrap(http.requests.last)
        XCTAssertEqual(relay.value(forHTTPHeaderField: "Authorization"), "Bearer management-secret")
        let call = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(relay.httpBody)) as? [String: Any])
        XCTAssertEqual(call["auth_index"] as? String, "idx-1")
        let data = try XCTUnwrap(call["data"] as? String)
        XCTAssertTrue(data.utf8.allSatisfy { $0 < 0x80 }, "the relay only carries text")

        let status = await service(.automatic, env).status()
        XCTAssertEqual(status.detail, "Through your CLIProxyAPI hub at hub.example.ts.net")
        XCTAssertTrue(status.isReady)
    }

    func testHubTriesTheNextLoginWhenOneIsLimited() async throws {
        let dir = TempDir()
        let http = FakeHTTP { request, _ in
            if request.url?.path == "/v0/management/auth-files" {
                return (200, json(["files": [["provider": "codex", "auth_index": "a", "id": "1"],
                                             ["provider": "codex", "auth_index": "b", "id": "2"]]]))
            }
            let call = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            return call["auth_index"] as? String == "a"
                ? (200, json(["status_code": 429, "body": #"{"detail":"slow down"}"#]))
                : (200, json(["status_code": 200, "body": ["text": "second login"]]))
        }
        let other = HubConnection(origin: URL(string: "https://hub2.example.ts.net")!, managementKey: "m2")
        let text = try await service(.chatGPT, environment(dir, hub: other, http: http)).transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        XCTAssertEqual(text, "second login")
    }

    func testAutomaticFallsBackToOpenAIKeyWhenChatGPTRefuses() async throws {
        let dir = TempDir()
        _ = chatGPTAuth(dir)
        let http = FakeHTTP { request, _ in
            request.url?.host == "chatgpt.com" ? (401, json(["detail": "nope"])) : (200, json(["text": "from openai"]))
        }
        let text = try await service(.automatic, environment(dir, key: "sk-user", http: http))
            .transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        XCTAssertEqual(text, "from openai")
        let openAI = try XCTUnwrap(http.requests.last)
        XCTAssertEqual(openAI.url, OpenAIAPI.endpoint)
        XCTAssertEqual(openAI.value(forHTTPHeaderField: "Authorization"), "Bearer sk-user")
        XCTAssertNotNil(openAI.httpBody?.range(of: Data("name=\"model\"\r\n\r\ngpt-4o-transcribe\r\n".utf8)))
    }

    func testOpenAIFallsBackToWhisperWhenTheModelIsRefused() async throws {
        let dir = TempDir()
        let http = FakeHTTP { _, count in
            count == 0 ? (404, json(["error": ["message": "The model `gpt-4o-transcribe` does not exist"]])) : (200, json(["text": "whisper"]))
        }
        let text = try await service(.openAIKey, environment(dir, key: "sk-user", http: http))
            .transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        XCTAssertEqual(text, "whisper")
        XCTAssertNotNil(http.requests.last?.httpBody?.range(of: Data("whisper-1".utf8)))
    }

    func testRetriesOnceAfterServerErrorOrNetworkFailure() async throws {
        let dir = TempDir()
        _ = chatGPTAuth(dir)
        let flaky = FakeHTTP { _, count in count == 0 ? (502, Data()) : (200, json(["text": "ok"])) }
        let ok = try await service(.chatGPT, environment(dir, http: flaky)).transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
        XCTAssertEqual(ok, "ok")
        XCTAssertEqual(flaky.requests.count, 2)

        let offline = FakeHTTP { _, _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await service(.automatic, environment(dir, key: "sk", http: offline)).transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
            XCTFail("expected a network error")
        } catch TranscriptionError.network {
            XCTAssertEqual(offline.requests.count, 2, "one retry, and no second service after a network failure")
        }
    }

    func testOnDeviceAndNothingConnected() async throws {
        let dir = TempDir()
        dir.write("auth.json", #"{"auth_mode":"apikey","OPENAI_API_KEY":"k"}"#)
        let http = FakeHTTP { _, _ in XCTFail("nothing may be sent"); return (500, Data()) }
        let env = environment(dir, http: http)
        do {
            _ = try await service(.automatic, env).transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
            XCTFail("expected notConnected")
        } catch TranscriptionError.notConnected {}
        do {
            _ = try await service(.onDevice, env).transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
            XCTFail("expected notConnected")
        } catch TranscriptionError.notConnected {}

        let automatic = await service(.automatic, env).status()
        XCTAssertEqual(automatic.source, .onDevice)
        XCTAssertTrue(automatic.isReady)
        XCTAssertTrue(automatic.detail.contains("codex login"))
        let chatGPT = await service(.chatGPT, env).status()
        XCTAssertFalse(chatGPT.isReady)
        XCTAssertEqual(chatGPT.detail, "Codex is signed in with an API key. Run `codex login` and choose ChatGPT.")
        let noSpeech = await service(.onDevice, environment(dir, speech: false, http: http)).status()
        XCTAssertFalse(noSpeech.isReady)
    }

    func testStatusReasons() async {
        let dir = TempDir()
        let http = FakeHTTP { _, _ in (500, Data()) }
        let missing = await service(.chatGPT, environment(dir, http: http)).status()
        XCTAssertEqual(missing.detail, "Sign in to Codex with ChatGPT: run `codex login`.")

        _ = chatGPTAuth(dir, exp: 1_000)
        let expired = await service(.chatGPT, environment(dir, http: http)).status()
        XCTAssertFalse(expired.isReady)
        XCTAssertTrue(expired.detail.contains("expired"))

        dir.write("auth.json", #"{"OPENAI_API_KEY":"k"}"#)
        dir.write("config.toml", "openai_base_url = \"https://proxy.example.com/v1\"\n")
        let proxy = await service(.chatGPT, environment(dir, http: http)).status()
        XCTAssertEqual(proxy.detail, "Codex goes through proxy.example.com, and XNotch has no key for it. Connect that hub under AI Usage in Settings.")

        let key = await service(.openAIKey, environment(dir, key: "sk", http: http)).status()
        XCTAssertEqual(key.title, "OpenAI API")
        XCTAssertTrue(key.isReady)
    }
}

extension TranscriptionServiceTests {
    func testUnreachableHubHandsOverToTheOpenAIKey() async throws {
        let dir = TempDir()
        let http = FakeHTTP { request, _ in
            if request.url?.host == "api.openai.com" { return (200, json(["text": "from openai"])) }
            throw URLError(.cannotConnectToHost)
        }
        let far = HubConnection(origin: URL(string: "https://far-hub.example.ts.net")!, managementKey: "m")
        let text = try await TranscriptionService(config: TranscriptionConfig(source: .automatic, language: nil, liveCaptions: false),
                                                  environment: TranscriptionEnvironment(
                                                    codex: CodexHome(environment: ["CODEX_HOME": dir.url.path], home: dir.url),
                                                    savedHub: { far }, openAIKey: { "sk" }, speechReady: { _ in true }, http: http,
                                                    now: { Date() }))
            .transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
        XCTAssertEqual(text, "from openai")
    }

    func testRelayRetriesOnceWhenChatGPTFails() async throws {
        let dir = TempDir()
        let http = FakeHTTP { request, count in
            if request.url?.path == "/v0/management/auth-files" {
                return (200, json(["files": [["provider": "codex", "auth_index": "a", "id": "1"]]]))
            }
            return count == 1 ? (200, json(["status_code": 503, "body": "busy"])) : (200, json(["status_code": 200, "body": ["text": "again"]]))
        }
        let busy = HubConnection(origin: URL(string: "https://busy-hub.example.ts.net")!, managementKey: "m")
        let text = try await TranscriptionService(config: TranscriptionConfig(source: .chatGPT, language: nil, liveCaptions: false),
                                                  environment: TranscriptionEnvironment(
                                                    codex: CodexHome(environment: ["CODEX_HOME": dir.url.path], home: dir.url),
                                                    savedHub: { busy }, openAIKey: { nil }, speechReady: { _ in true }, http: http,
                                                    now: { Date() }))
            .transcribe(audio: wav, contentType: "audio/wav", filename: "a.wav")
        XCTAssertEqual(text, "again")
        XCTAssertEqual(http.requests.count, 3)
    }
}
