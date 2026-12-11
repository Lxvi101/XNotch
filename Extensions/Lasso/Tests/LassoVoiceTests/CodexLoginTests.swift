import XCTest
@testable import LassoVoice

final class CodexLoginTests: XCTestCase {
    func testChatGPTAuth() {
        let id = makeJWT(["email": "you@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-from-id"]])
        let access = makeJWT(["exp": 2_000_000_000])
        let auth = CodexAuth.parse(json([
            "auth_mode": "chatgpt",
            "tokens": ["access_token": access, "id_token": id, "account_id": "acct-1", "refresh_token": "r"],
        ]))
        guard case let .chatGPT(login) = auth else { return XCTFail("expected a ChatGPT login") }
        XCTAssertEqual(login.accessToken, access)
        XCTAssertEqual(login.accountID, "acct-1")
        XCTAssertEqual(login.email, "you@example.com")
        XCTAssertEqual(login.expiresAt, Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertFalse(login.isExpired(now: Date(timeIntervalSince1970: 1_900_000_000)))
        XCTAssertTrue(login.isExpired(now: Date(timeIntervalSince1970: 2_000_000_001)))
    }

    func testAccountAndEmailFromClaims() {
        let id = makeJWT(["https://api.openai.com/profile": ["email": "pro@example.com"],
                          "https://api.openai.com/auth": ["chatgpt_account_id": "acct-claim"]])
        guard case let .chatGPT(login) = CodexAuth.parse(json(["tokens": ["access_token": "opaque", "id_token": id]])) else {
            return XCTFail("expected a ChatGPT login")
        }
        XCTAssertEqual(login.accountID, "acct-claim")
        XCTAssertEqual(login.email, "pro@example.com")
        XCTAssertNil(login.expiresAt)
    }

    func testFlatLoginLikeCLIProxyAPIFiles() {
        guard case let .chatGPT(login) = CodexAuth.parse(json(["access_token": "a", "account_id": "x", "email": "e@example.com", "type": "codex"])) else {
            return XCTFail("expected a ChatGPT login")
        }
        XCTAssertEqual(login.accountID, "x")
        XCTAssertEqual(login.email, "e@example.com")
    }

    func testAPIKeyAndBrokenAuth() {
        XCTAssertEqual(CodexAuth.parse(json(["auth_mode": "apikey", "OPENAI_API_KEY": "sk-test"])), .apiKey)
        XCTAssertEqual(CodexAuth.parse(json(["OPENAI_API_KEY": "proxy-key"])), .apiKey)
        XCTAssertEqual(CodexAuth.parse(json(["something": "else"])), .missing)
        XCTAssertEqual(CodexAuth.parse(Data("{nope".utf8)), .unreadable)
    }

    func testJWT() {
        let token = makeJWT(["email": "a@b.c", "exp": 1_700_000_000])
        XCTAssertEqual(JWT.claims(token)?["email"] as? String, "a@b.c")
        XCTAssertEqual(JWT.expiry(token), Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(JWT.claims("not-a-jwt"))
        XCTAssertNil(JWT.claims("a..b"))
    }

    func testCodexHomeReadsAuthAndConfig() {
        let dir = TempDir()
        dir.write("auth.json", #"{"auth_mode":"apikey","OPENAI_API_KEY":"k"}"#)
        let home = CodexHome(environment: ["CODEX_HOME": dir.url.path], home: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertEqual(home.auth(), .apiKey)
        XCTAssertEqual(CodexHome(environment: [:], home: dir.url).auth(), .missing, "~/.codex is used without CODEX_HOME")
    }
}

final class MiniTOMLTests: XCTestCase {
    let config = """
    model_provider = "cliproxy"   # where requests go
    model = "gpt-6.1-sol"
    notify = ["/a", "b"]

    [marketplaces.openai-bundled]
    source = "/tmp/x#y"

    [plugins."visualize@openai-bundled"]
    enabled = true

    [model_providers.cliproxy]
    name = "CLIProxyAPI"
    base_url = "https://hub.example.ts.net:8317/v1"
    env_key = 'CLIPROXY_KEY'
    http_headers = { "X-OpenAI-Actor-Authorization" = "local-proxy" }

    [model_providers.other]
    base_url = "https://other.example.com/v1"
    """

    func testReadsSectionsQuotesAndComments() {
        let toml = MiniTOML(config)
        XCTAssertEqual(toml.string("model_provider"), "cliproxy")
        XCTAssertEqual(toml.string("source", in: "marketplaces.openai-bundled"), "/tmp/x#y", "# inside quotes isn't a comment")
        XCTAssertEqual(toml.string("base_url", in: "model_providers.cliproxy"), "https://hub.example.ts.net:8317/v1")
        XCTAssertEqual(toml.string("env_key", in: "model_providers.cliproxy"), "CLIPROXY_KEY")
        XCTAssertNil(toml.string("enabled", in: "plugins.visualize@openai-bundled"), "only strings")
        XCTAssertNil(toml.string("base_url"), "not top-level")
    }

    func testCodexRoute() {
        let route = CodexRoute.from(MiniTOML(config))
        XCTAssertEqual(route, CodexRoute(baseURL: "https://hub.example.ts.net:8317/v1", envKey: "CLIPROXY_KEY"))
        XCTAssertEqual(route?.proxyOrigin, URL(string: "https://hub.example.ts.net:8317"))

        XCTAssertEqual(CodexRoute.from(MiniTOML("openai_base_url = \"http://localhost:8317/v1\""))?.proxyOrigin,
                       URL(string: "http://localhost:8317"))
        XCTAssertNil(CodexRoute.from(MiniTOML("model_provider = \"openai\"")))
        XCTAssertNil(CodexRoute.from(MiniTOML("model = \"x\"")))
        XCTAssertNil(CodexRoute(baseURL: "https://api.openai.com/v1", envKey: nil).proxyOrigin, "OpenAI itself is no proxy")
        XCTAssertNil(CodexRoute(baseURL: "http://hub.example.com/v1", envKey: nil).proxyOrigin, "no plain HTTP off this Mac")
    }

    func testChatGPTBase() {
        XCTAssertEqual(ChatGPTDirect.base(from: MiniTOML("")), "https://chatgpt.com/backend-api")
        XCTAssertEqual(ChatGPTDirect.base(from: MiniTOML("chatgpt_base_url = \"https://chatgpt.com/\"")), "https://chatgpt.com/backend-api")
        XCTAssertEqual(ChatGPTDirect.base(from: MiniTOML("chatgpt_base_url = \"http://evil.test\"")), "https://chatgpt.com/backend-api")
    }
}

final class HubConnectionTests: XCTestCase {
    func testSavedHubFromKeysFile() {
        let dir = TempDir()
        dir.write(".config/cliproxyapi/hub-keys.json", #"{"url":"https://hub.example.ts.net:8317/","management_key":"m","access_key":"a"}"#)
        let hub = HubConnection.saved(environment: [:], home: dir.url, keychain: false)
        XCTAssertEqual(hub?.origin, URL(string: "https://hub.example.ts.net:8317"))
        XCTAssertEqual(hub?.managementKey, "m")
        XCTAssertEqual(hub?.host, "hub.example.ts.net")
        XCTAssertNil(HubConnection.saved(environment: [:], home: URL(fileURLWithPath: "/nonexistent"), keychain: false))
        XCTAssertNil(HubConnection.decode(json(["url": "https://x"])), "needs a management key")
    }

    func testSameOrigin() {
        XCTAssertTrue(HubConnection.sameOrigin(URL(string: "https://a.test")!, URL(string: "https://A.test:443")!))
        XCTAssertFalse(HubConnection.sameOrigin(URL(string: "https://a.test:8317")!, URL(string: "https://a.test")!))
    }

    func testCodexLoginIndexes() {
        let listing = json(["files": [
            ["provider": "claude", "auth_index": "1", "id": "a"],
            ["provider": "codex", "auth_index": "9", "id": "z"],
            ["type": "codex", "auth_index": "3", "id": "b"],
            ["provider": "codex", "auth_index": "4", "id": "c", "disabled": true],
            ["provider": "codex", "auth_index": "5", "id": "d", "status": "disabled"],
        ]])
        XCTAssertEqual(HubLogins.codexIndexes(in: listing), ["3", "9"])
    }
}
