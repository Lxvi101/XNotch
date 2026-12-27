import XCTest
import XNotchKit
import os
@testable import AIUsage

@MainActor
private final class ReminderHost: ExtensionHost, NotchControl, NotchActivityShowing {
    let extensionID = UUID().uuidString
    lazy var storage = ExtensionStorage(id: extensionID, root: temporaryDirectory())
    var notch: NotchControl { self }
    var shelf: ShelfAccess { fatalError() }
    let workspace = ExtensionWorkspace()
    let feedback = ExtensionFeedback { false }
    let log = Logger()
    var isOpen = false
    var current: NotchAlert?
    func open(page: String) {}
    func close() {}
    func pagesDidChange() {}
    func openSettings() {}
    func showAlert(_ alert: NotchAlert) {}
    func showActivity(_ activity: NotchAlert) { current = activity }
    func endActivity() { current = nil }
}

final class ReminderTests: XCTestCase {
    @MainActor func testIndependentPacingAndInventory() async throws {
        let hub = CLIProxyHub(baseURL: URL(string: "https://example.test")!, managementKey: "test")
        var a = makeSnapshot(.claude, account: "a", percent: 31)
        var b = makeSnapshot(.claude, account: "b", percent: 53)
        a.windows[0].resetsAt = referenceDate.addingTimeInterval(2.5 * 86400)
        b.windows[0].resetsAt = referenceDate.addingTimeInterval(3600)
        let expiry = referenceDate.addingTimeInterval(3600)
        a.credits = CreditSummary(savedResets: 2, savedResetsNextExpiry: expiry,
                                  inventory: [ResetCredit(expiry: expiry), ResetCredit(expiry: nil)])
        b.credits = CreditSummary(savedResets: 1, savedResetsNextExpiry: expiry)
        let merged = try hub.merge([.success(a), .success(b)], provider: .claude, now: referenceDate)
        let rows = ProviderDetails.rows(merged, showsTodayPace: true, now: referenceDate)
        let shares = rows.compactMap { row -> Double? in
            if case .today(let pace) = row { return pace.left }
            return nil
        }
        XCTAssertEqual(shares.count, 2)
        XCTAssertEqual(shares.first ?? -1, 500.0 / 7 - 31, accuracy: 0.001)
        XCTAssertEqual(shares.last, 47)
        let data = try JSONEncoder().encode(merged.cacheable)
        let restored = try JSONDecoder().decode(ProviderUsageSnapshot.self, from: data)
        let saved = ResetEvent.events(restored, now: referenceDate).filter { $0.kind == .saved }
        XCTAssertEqual(saved.map(\.owner), ["a", "a", "b"])
        XCTAssertEqual(Set(saved.map(\.id)).count, 3)
        XCTAssertEqual(saved.map(\.date), [expiry, nil, expiry])
    }

    func testExpiryAndThresholds() throws {
        var snapshot = makeSnapshot(percent: 95)
        let expiry = referenceDate.addingTimeInterval(86400)
        snapshot.credits = CreditSummary(savedResets: 1, savedResetsNextExpiry: expiry)
        let events = ResetEvent.events(snapshot, now: referenceDate)
        let credit = try XCTUnwrap(events.first { $0.kind == .saved })
        let week = try XCTUnwrap(events.first { $0.kind == .weekly })
        var settings = ReminderSettings()
        XCTAssertNil(credit.stage(settings, now: referenceDate))
        settings.saved = true
        settings.weekly = true
        XCTAssertEqual(credit.stage(settings, now: referenceDate), "day")
        let soon = expiry.addingTimeInterval(-3600)
        XCTAssertEqual(credit.stage(settings, now: soon), "soon")
        XCTAssertNil(week.stage(settings, now: soon))
        settings.minimum = 5
        XCTAssertEqual(week.stage(settings, now: soon), "soon")
        settings.muted.insert(week.owner)
        XCTAssertNil(week.stage(settings, now: soon))
        XCTAssertTrue(ResetEvent.events(snapshot, now: expiry).isEmpty)
    }

    @MainActor func testAcknowledgementSurvivesRestartAndDoesNotMuteNextWeek() async throws {
        let host = ReminderHost()
        defer { UserDefaults.standard.removePersistentDomain(forName: host.storage.suiteName) }
        let store = AIUsageStore()
        store.load(defaults: host.storage.defaults)
        store.settings.reminders.weekly = true
        store.settings.reminders.notch = true
        var reading = makeSnapshot(at: Date())
        reading.windows[0].resetsAt = Date().addingTimeInterval(3500)
        store.apply(reading)
        let controller = ReminderController(store: store, host: host)
        controller.update()
        XCTAssertNotNil(host.current)
        controller.acknowledge(try XCTUnwrap(store.due.first))
        XCTAssertNil(host.current)
        controller.stop()
        let next = ReminderController(store: store, host: host)
        next.update()
        XCTAssertNil(host.current)
        reading.windows[0].resetsAt = Date().addingTimeInterval(3300)
        store.apply(reading)
        next.update()
        XCTAssertNotNil(host.current)
        next.stop()
        XCTAssertNil(host.current)
    }

    func testLiveT3Profiles() async throws {
        guard ProcessInfo.processInfo.environment["XNOTCH_TEST_T3"] == "1" else { throw XCTSkip("Opt-in live test") }
        let reading = try await AntigravityUsageProvider(source: { .t3 }).fetch(FetchContext())
        XCTAssertEqual(reading.source, .t3Profiles)
        XCTAssertFalse(reading.coreWindows.isEmpty)
        XCTAssertTrue(reading.coreWindows.allSatisfy { $0.displayUsed != nil })
        XCTAssertFalse(reading.windows.contains { $0.detail == "No reading" }, "Every profile should be read")
    }
}
