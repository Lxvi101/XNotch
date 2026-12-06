import XCTest
@testable import AIUsage

final class BentoLayoutTests: XCTestCase {
    private func grid(_ tiles: [(AIProviderID, TileSize)]) -> BentoGrid {
        BentoGrid(tiles.map { (id: $0.0, size: $0.1) })
    }

    private func spot(_ grid: BentoGrid, _ id: AIProviderID) -> (Int, Int, TileSize)? {
        grid.placements.first { $0.id == id }.map { ($0.column, $0.row, $0.size) }
    }

    func testTallTilesShareTheWidthLikeBefore() {
        let packed = grid([(.claude, .tall), (.codex, .tall), (.cursor, .tall)])
        XCTAssertEqual(packed.columns, 3)
        XCTAssertEqual(packed.placements.map(\.column), [0, 1, 2])
        let frames = packed.frames(width: 392, height: 152, gap: 8)
        XCTAssertEqual(frames[.claude]?.width ?? 0, (392 - 16) / 3, accuracy: 0.01)
        XCTAssertEqual(frames[.codex]?.height, 152)
    }

    func testSmallTilesStackDownThenAcross() {
        let packed = grid([(.claude, .small), (.codex, .small), (.cursor, .small), (.antigravity, .small)])
        XCTAssertEqual(spot(packed, .claude)?.0, 0)
        XCTAssertEqual(spot(packed, .claude)?.1, 0)
        XCTAssertEqual(spot(packed, .codex)?.0, 0)
        XCTAssertEqual(spot(packed, .codex)?.1, 1)
        XCTAssertEqual(spot(packed, .cursor)?.0, 1)
        XCTAssertEqual(packed.columns, 2)
    }

    func testALoneSmallTileFillsItsColumn() {
        let packed = grid([(.claude, .tall), (.codex, .small)])
        XCTAssertEqual(spot(packed, .codex)?.2, .tall)
        XCTAssertEqual(packed.placements.first { $0.id == .codex }?.chosen, .small)
    }

    func testALoneWideTileFillsBothRows() {
        let packed = grid([(.claude, .wide)])
        XCTAssertEqual(spot(packed, .claude)?.2, .large)
    }

    func testAHoleBesideASmallTileWidensIt() {
        // small (0,0), wide under it at row 1 across two columns, leaving (1,0) empty.
        let packed = grid([(.claude, .small), (.codex, .wide)])
        XCTAssertEqual(spot(packed, .codex)?.1, 1)
        XCTAssertEqual(spot(packed, .claude)?.2, .wide)
    }

    func testLargeTilesTakeFourCells() {
        let packed = grid([(.claude, .large), (.codex, .small), (.cursor, .small)])
        XCTAssertEqual(packed.columns, 3)
        XCTAssertEqual(spot(packed, .codex)?.0, 2)
        let frames = packed.frames(width: 392, height: 152, gap: 8)
        let column = (392 - 16) / 3.0
        XCTAssertEqual(frames[.claude]?.width ?? 0, 2 * column + 8, accuracy: 0.01)
        XCTAssertEqual(frames[.cursor]?.minY ?? 0, 80, accuracy: 0.01)
    }

    func testDroppingNearASpotMovesTheTileThere() {
        let order: [AIProviderID] = [.claude, .codex, .cursor]
        let index = BentoGrid.dropIndex(for: .claude, at: CGPoint(x: 360, y: 76), order: order, sizes: { _ in .tall },
                                        width: 392, height: 152, gap: 8)
        XCTAssertEqual(index, 2)
    }

    func testMoveKeepsHiddenProvidersInTheOrder() {
        var layout = UsageLayout()
        layout.move(.antigravity, to: 0, among: [.claude, .codex, .antigravity])
        XCTAssertEqual(layout.arranged([.claude, .codex, .antigravity]), [.antigravity, .claude, .codex])
        XCTAssertEqual(Set(layout.order), Set(AIProviderID.allCases))
    }

    func testLayoutRoundTripsThroughDefaults() {
        var layout = UsageLayout()
        layout.move(.codex, to: 0, among: [.claude, .codex])
        layout.sizes[.claude] = .large
        let restored = UsageLayout(encoded: layout.encoded)
        XCTAssertEqual(restored, layout)
        XCTAssertFalse(restored.isDefault)
        XCTAssertTrue(UsageLayout(encoded: nil).isDefault)
    }

    func testOnlyWhatsOnThePageDecidesIfItLooksChanged() {
        var layout = UsageLayout()
        layout.order = [.claude, .codex, .cursor, .antigravity]
        XCTAssertTrue(layout.looksDefault(with: [.claude, .codex]))
        XCTAssertFalse(layout.looksDefault(with: [.cursor, .codex]))
        layout.sizes[.antigravity] = .large
        XCTAssertTrue(layout.looksDefault(with: [.claude, .codex]))
    }

    func testAnOldSavedOrderGainsNewProviders() {
        let restored = UsageLayout(encoded: ["order": ["codex", "claude"], "sizes": ["codex": "small", "bogus": "large"]])
        XCTAssertEqual(restored.order.prefix(2), [.codex, .claude])
        XCTAssertEqual(Set(restored.order), Set(AIProviderID.allCases))
        XCTAssertEqual(restored.size(of: .codex), .small)
    }
}

final class AntigravityTests: XCTestCase {
    private let summary = """
    {"groups": [
      {"displayName": "Gemini Models", "buckets": [
        {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.8, "resetTime": "2026-12-10T00:00:00Z"},
        {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": "40%", "resetTime": "2026-12-06T15:00:00Z"}
      ]},
      {"displayName": "Claude and GPT", "buckets": [
        {"bucket_id": "claude-5h", "window": "5h", "remaining_fraction": 1}
      ]},
      {"displayName": "Empty", "buckets": [{"bucketId": "x"}]}
    ]}
    """

    func testParsesGroupsAndBuckets() throws {
        let groups = AntigravityUsageProvider.parseGroups(Data(summary.utf8))
        XCTAssertEqual(groups.map(\.label), ["Gemini Models", "Claude and GPT"])
        let gemini = try XCTUnwrap(groups.first)
        XCTAssertEqual(gemini.buckets.map(\.id), ["gemini-5h", "gemini-weekly"])
        XCTAssertEqual(gemini.buckets.first?.remainingFraction ?? 0, 0.4, accuracy: 0.0001)
        XCTAssertEqual(gemini.buckets.last?.windowSeconds, TodayPace.week)
    }

    func testEachGroupsTightestLimitIsTheGlance() {
        let groups = AntigravityUsageProvider.parseGroups(Data(summary.utf8))
        let snapshot = AntigravityUsageProvider.snapshot(groups: groups, accountKey: "k", fingerprint: nil, planLabel: "Pro",
                                                         accountLabel: nil, now: Date())
        XCTAssertEqual(snapshot.coreWindows.map(\.label), ["Gemini Models · 5h", "Claude and GPT · 5h"])
        XCTAssertEqual(snapshot.coreWindows.first?.percentUsed ?? 0, 60, accuracy: 0.0001)
        XCTAssertEqual(snapshot.coreWindows.first?.shortLabel, "Gemini")
        XCTAssertEqual(snapshot.extraWindows.map(\.label), ["Gemini Models · Weekly"])
        XCTAssertEqual(snapshot.source, .cliProxyHub)
    }

    func testReadsTheProjectAndPlan() {
        XCTAssertEqual(AntigravityUsageProvider.project(in: ["cloudaicompanionProject": "proj-1"]), "proj-1")
        XCTAssertEqual(AntigravityUsageProvider.project(in: ["cloudaicompanionProject": ["id": "proj-2"]]), "proj-2")
        XCTAssertEqual(AntigravityUsageProvider.tierName(in: ["currentTier": ["id": "free-tier"],
                                                              "paidTier": ["id": "g1-ultra-tier"]]), "Ultra")
    }

    func testReadsEveryAntigravityLoginOnTheHub() async throws {
        let root = temporaryDirectory()
        let keys = root.appendingPathComponent(".config/cliproxyapi/hub-keys.json")
        try FileManager.default.createDirectory(at: keys.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"url": "https://hub.synthetic.ts.net:8317", "management_key": "mgmt-synthetic"}"#.utf8).write(to: keys)
        let hubs = CLIProxyHubLocator(environment: [:], home: root, codexHome: CodexHome(environment: [:], home: root))
        let summary = summary
        let transport = MockTransport { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("auth-files") {
                return MockTransport.json(200, """
                {"files": [
                  {"provider": "antigravity", "id": "ag-a.json", "auth_index": "a", "project_id": "p-a", "email": "a@synthetic"},
                  {"provider": "antigravity", "id": "ag-b.json", "auth_index": "b", "project_id": "p-b"},
                  {"provider": "claude", "id": "c.json", "auth_index": "c"}
                ]}
                """)
            }
            let call = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
            let url = call["url"] as? String ?? ""
            if url.hasSuffix("loadCodeAssist") {
                return MockTransport.json(200, #"{"status_code": 200, "body": {"paidTier": {"id": "g1-pro-tier"}}}"#)
            }
            XCTAssertEqual((call["header"] as? [String: String])?["Authorization"], "Bearer $TOKEN$")
            let body = String(data: try JSONSerialization.data(withJSONObject: ["status_code": 200, "body": summary]), encoding: .utf8)!
            return MockTransport.json(200, body)
        }
        let provider = AntigravityUsageProvider(transport: transport, hubs: hubs)
        let snapshot = try await provider.fetch(FetchContext())
        XCTAssertEqual(snapshot.planLabel, "2× Pro")
        XCTAssertEqual(snapshot.coreWindows.map(\.shortLabel), ["Account 1", "Account 2"])
        // The first summary host already had Gemini: one quota call per login.
        let quotaCalls = transport.requests.filter { String(data: $0.httpBody ?? Data(), encoding: .utf8)?.contains("QuotaSummary") == true }
        XCTAssertEqual(quotaCalls.count, 2)
    }

    func testNoHubMeansNotConnected() async {
        let root = temporaryDirectory()
        let hubs = CLIProxyHubLocator(environment: [:], home: root, codexHome: CodexHome(environment: [:], home: root))
        let provider = AntigravityUsageProvider(transport: MockTransport { _ in throw URLError(.badURL) }, hubs: hubs)
        do {
            _ = try await provider.fetch(FetchContext())
            XCTFail("Expected a failure")
        } catch {
            assertFailure(error, .notConnected)
        }
    }
}

final class HubAccountLoginTests: XCTestCase {
    func testFindsTheCallbackPortInTheSignInPage() {
        let signIn = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A51121%2Foauth-callback&state=s")!
        XCTAssertEqual(HubAccountLogin.callbackPort(in: signIn), 51121)
        let remote = URL(string: "https://example.com/auth?redirect_uri=https%3A%2F%2Fexample.com%3A9%2Fcb")!
        XCTAssertNil(HubAccountLogin.callbackPort(in: remote))
    }

    func testOnlyALocalReturnWithACodeCounts() {
        XCTAssertTrue(HubAccountLogin.isCallback(URL(string: "http://localhost:51121/oauth-callback?code=c&state=s")!))
        XCTAssertTrue(HubAccountLogin.isCallback(URL(string: "http://127.0.0.1:1455/auth/callback?error=denied&state=s")!))
        XCTAssertFalse(HubAccountLogin.isCallback(URL(string: "http://localhost:51121/favicon.ico")!))
        XCTAssertFalse(HubAccountLogin.isCallback(URL(string: "https://evil.example/cb?code=c&state=s")!))
    }
}
