import XCTest
@testable import Notchcast

@MainActor
final class NotchcastInstallerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeApp(_ name: String, version: String, build: String, commit: String?) throws -> URL {
        let app = root.appendingPathComponent(name).appendingPathComponent("Notchcast.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleVersion": build]
        if let commit { info[NotchcastInstaller.commitKey] = commit }
        (info as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
        return app
    }

    func testInstallsAndDetectsUpdates() throws {
        let shipped = try makeApp("shipped", version: "0.17.0", build: "1", commit: "abcdef1234")
        let installer = NotchcastInstaller(bundled: shipped, directory: root.appendingPathComponent("Applications"))
        installer.refresh()
        XCTAssertFalse(installer.isInstalled)
        XCTAssertFalse(installer.needsUpdate)

        try NotchcastInstaller.copy(shipped, to: installer.destination)
        installer.refresh()
        XCTAssertTrue(installer.isInstalled)
        XCTAssertFalse(installer.needsUpdate)
        XCTAssertEqual(installer.installedVersion, "0.17.0 (abcdef1)")

        let newer = try makeApp("newer", version: "0.17.0", build: "1", commit: "0123456789")
        let updating = NotchcastInstaller(bundled: newer, directory: root.appendingPathComponent("Applications"))
        updating.refresh()
        XCTAssertTrue(updating.needsUpdate, "a different source commit is an update")

        try NotchcastInstaller.copy(newer, to: updating.destination)
        updating.refresh()
        XCTAssertFalse(updating.needsUpdate)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Applications/.Notchcast.new.app").path), "staging is cleaned up")
    }

    func testVersionWithoutCommit() throws {
        let app = try makeApp("plain", version: "1.2", build: "3", commit: nil)
        XCTAssertEqual(NotchcastInstaller.version(of: app), "1.2")
        XCTAssertEqual(NotchcastInstaller.stamp(of: app), "1.2/3/")
        XCTAssertNil(NotchcastInstaller.stamp(of: root.appendingPathComponent("missing.app")))
    }

    func testMissingBundleExplainsItself() async {
        let installer = NotchcastInstaller(bundled: nil, directory: root)
        await installer.install()
        XCTAssertFalse(installer.isInstalled)
        XCTAssertNotNil(installer.error)
    }
}
