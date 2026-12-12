import XCTest
@testable import MCPHub

final class ResourcesTests: XCTestCase {
    func testNeverSignalSelfOrSystemProcess() {
        XCTAssertNil(AppProcess.identify(getpid()))
        XCTAssertNil(AppProcess.identify(1))
        XCTAssertNil(AppProcess.identify(-1))
    }

    func testOnlyIdleIOSDevicesAndOnlySuccessfulShutdownRestored() {
        let suite = "MCPHub.Tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let busy = UUID().uuidString, idle = UUID().uuidString, failed = UUID().uuidString
        let watch = UUID().uuidString
        let restored = expectation(description: "restored idle simulator")
        let fixture = Fixture()
        let service = SimulatorRecovery(defaults: defaults) { command in
            if command.first == "/bin/ps" {
                return Data("xcodebuild test -destination id=\(busy)".utf8)
            }
            switch command[2] {
            case "list":
                let devices = ["com.apple.CoreSimulator.SimRuntime.iOS-18-0": [busy, idle, failed],
                               "com.apple.CoreSimulator.SimRuntime.watchOS-12": [watch]]
                let rows = devices.mapValues { ids in
                    ids.filter { !fixture.shutdown.contains($0) }.map { ["udid": $0, "state": "Booted"] }
                }
                return try? JSONSerialization.data(withJSONObject: ["devices": rows])
            case "shutdown":
                XCTAssertTrue([idle, failed].contains(command[3]))
                if command[3] == failed { return nil }
                fixture.shutdown.append(command[3])
            case "boot":
                XCTAssertEqual(command[3], idle)
                restored.fulfill()
            default: XCTFail("Unexpected command")
            }
            return Data()
        }
        let shutDown = expectation(description: "successful shutdown")
        service.enter { _ in shutDown.fulfill() }
        wait(for: [shutDown], timeout: 3)
        service.restore()
        wait(for: [restored], timeout: 3)
        XCTAssertEqual(fixture.shutdown, [idle])
    }

    private final class Fixture: @unchecked Sendable {
        var shutdown: [String] = []
    }
}
