import CryptoKit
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
    func testT3ProfilesReadFromAPrivateCopyOfTheirSignIn() async throws {
        let root = temporaryDirectory()
        let instance: (Bool, String) -> [String: Any] = { ["driver": "antigravity", "enabled": $0, "usageAccess": $1] }
        let settings = ["providerInstances": ["on": instance(true, "allowed"), "off": instance(false, "allowed"),
                                              "denied": instance(true, "denied"), "signedOut": instance(true, "allowed")]]
        try JSONSerialization.data(withJSONObject: settings).write(to: root.appendingPathComponent("settings.json"))
        func folder(_ key: String) -> URL {
            let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return root.appendingPathComponent("providers/antigravity/\(hash)")
        }
        let name = "antigravity-oauth-token"
        for key in ["on", "off", "denied"] {
            let acp = folder(key).appendingPathComponent("antigravity-acp")
            try FileManager.default.createDirectory(at: acp, withIntermediateDirectories: true)
            try Data("original".utf8).write(to: acp.appendingPathComponent(name))
        }
        // The home T3 Code used to keep signed in; on its own it no longer counts.
        try FileManager.default.createDirectory(at: folder("signedOut").appendingPathComponent("usage-home"),
                                                withIntermediateDirectories: true)

        let profiles = try AntigravityUsageProvider.profiles(root: root)
        XCTAssertEqual(profiles.map(\.path), [folder("on").path])
        let source = folder("on").appendingPathComponent("antigravity-acp/" + name)
        let home = try await AntigravityUsageProvider.withTemporaryHome(profile: folder("on")) { home in
            let copy = home.appendingPathComponent(".gemini/antigravity-cli/" + name)
            XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "original")
            let mode = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            try Data("refreshed".utf8).write(to: copy)
            return home
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
    }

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
        XCTAssertEqual(snapshot.source, .agy)
    }

    @MainActor func testOfficialUsageEnvelope() async {
        let data = Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","remaining_fraction":0.65,"window":"weekly","reset_time":"2026-12-15T10:14:32Z"}]}]}}}"#.utf8)
        let groups = AntigravityUsageProvider.parseGroups(data)
        XCTAssertEqual(groups.first?.label, "Gemini Models")
        XCTAssertEqual(groups.first?.buckets.first?.id, "gemini-weekly")
        XCTAssertNotNil(groups.first?.buckets.first?.resetsAt)
        XCTAssertNil(HubAccountLogin.startPath(for: .antigravity))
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
