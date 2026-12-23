import XCTest
@testable import XNotch

final class MusicSourceTests: XCTestCase {
    private func track(_ bundle: String, playing: Bool, album: String = "") -> NowPlayingTrack {
        NowPlayingTrack(title: "Song", album: album, isPlaying: playing, bundleIdentifier: bundle)
    }

    private func pick(_ tracks: [MusicProvider: Bool], system: NowPlayingTrack? = nil, last: MusicProvider? = nil,
                      settings: MusicSourceSettings = MusicSourceSettings()) -> MusicSourceChoice? {
        MusicSourceChoice.pick(settings: settings, tracks: tracks.reduce(into: [:]) { $0[$1.key] = track($1.key.bundleIdentifier, playing: $1.value) },
                               system: system, lastPlayed: last)
    }

    func testVideoDoesNotTakeOverMusic() {
        let video = track("com.google.Chrome", playing: true)
        XCTAssertEqual(pick([.spotify: true], system: video), .app(.spotify))
        XCTAssertEqual(pick([.spotify: false], system: video, last: .spotify), .app(.spotify))
        // A music app that is merely open hasn't earned the notch yet.
        XCTAssertEqual(pick([.spotify: false], system: video), .system(nil))
        XCTAssertEqual(pick([:], system: video), .system(nil))
    }

    func testPriorityDecidesBetweenPlayingApps() {
        XCTAssertEqual(pick([.spotify: true, .appleMusic: true]), .app(.spotify))
        let reversed = MusicSourceSettings(providers: [.appleMusic, .spotify])
        XCTAssertEqual(pick([.spotify: true, .appleMusic: true], settings: reversed), .app(.appleMusic))
        XCTAssertEqual(pick([.spotify: true, .appleMusic: false], last: .appleMusic, settings: reversed), .app(.spotify))
    }

    func testAppWithoutPermissionCountsThroughTheSystemSession() {
        XCTAssertEqual(pick([:], system: track("com.spotify.client", playing: true)), .system(.spotify))
        XCTAssertEqual(pick([.appleMusic: false], system: track("com.spotify.client", playing: true), last: .appleMusic),
                       .system(.spotify))
    }

    func testSwitches() {
        let video = track("com.google.Chrome", playing: true)
        XCTAssertNil(pick([:], system: video, settings: MusicSourceSettings(showsOtherMedia: false)))
        XCTAssertEqual(pick([.spotify: true], system: video, settings: MusicSourceSettings(prefersMusicApps: false)), .system(nil))
        // A provider switched off is like any other player.
        XCTAssertEqual(pick([:], system: track("com.spotify.client", playing: true),
                            settings: MusicSourceSettings(providers: [.appleMusic])), .system(nil))
    }

    func testBrowserMusicIsToldByItsAlbum() {
        XCTAssertEqual(MusicProvider(systemTrack: track("com.apple.Safari", playing: true, album: "Album")), .youTubeMusic)
        XCTAssertNil(MusicProvider(systemTrack: track("com.apple.Safari", playing: true)))
        XCTAssertNil(MusicProvider(systemTrack: track("com.apple.podcasts", playing: true, album: "Show")))
    }

    func testSavedOrderIsCompleted() {
        XCTAssertEqual(MusicProvider.order(from: ["youTubeMusic", "gone", "youTubeMusic"]), [.youTubeMusic, .spotify, .appleMusic])
    }

    /// The whole Pear Desktop round trip, against Tests/pear_server.py.
    @MainActor
    func testYouTubeMusicFollowsAndControlsPearDesktop() async throws {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("pear_server.py").path]
        let output = Pipe()
        server.standardOutput = output
        try server.run()
        defer { server.terminate() }
        let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let source = YouTubeMusicSource(server: URL(string: "http://127.0.0.1:\(port)")!, assumesRunning: true)
        source.start()
        defer { source.stop() }
        try await wait { source.track?.title == "One" && source.track?.isPlaying == true }
        XCTAssertEqual(source.track?.duration, 200)

        source.perform(.togglePlayPause)
        XCTAssertEqual(source.track?.isPlaying, false)
        source.perform(.next)
        try await wait { source.track?.title == "Two" && source.track?.isPlaying == false }
        source.perform(.seek(42))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(source.track?.elapsed, 42)
        // The server skips to another song by itself, which only the WebSocket tells.
        _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/skip")!)
        try await wait(seconds: 1) { source.track?.title == "Three" }
    }

    @MainActor
    private func wait(seconds: Double = 5, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
