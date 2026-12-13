import XCTest
@testable import Colab

final class ColabTests: XCTestCase {
    func testProfiles() {
        let readings = ColabReader.parse("profile a\nCurrent balance: 234.30 compute units\nUsage rate: 1.24/hr\nActive assignments: 2\nprofile b\nfinished")
        XCTAssertEqual(readings, [Balance(id: "a", units: 234.30, hourly: 1.24, assignments: 2), Balance(id: "b")])
        XCTAssertFalse(ColabReader.validHost("-oProxyCommand=bad"))
        XCTAssertFalse(ColabReader.validHost("host;echo hi"))
    }

    func testRemoteRead() async throws {
        guard let host = ProcessInfo.processInfo.environment["XNOTCH_TEST_SSH_ALIAS"] else { throw XCTSkip("Opt-in live test") }
        let result = try await ColabReader.fetch(host: host)
        XCTAssertFalse(result.isEmpty)
        XCTAssertTrue(result.allSatisfy { $0.units != nil && $0.hourly != nil && $0.assignments != nil })
    }
}
