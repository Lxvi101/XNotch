/*
 * Per-app control adapted from boring.notch and Atoll (DynamicIsland),
 * MediaControllers/SpotifyController.swift and AppleMusicController.swift
 * Copyright (C) 2024-2026 boring.notch and Atoll Contributors.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import AppKit
import Carbon

enum MusicSourceStatus: Equatable {
    case ready
    /// The user turned down XNotch's request to control the app.
    case denied
    /// The app runs, but nothing answers (Pear Desktop's API Server plugin is off).
    case unreachable
}

/// One music app, read and controlled directly. Subclasses do the talking.
@MainActor
class MusicSource: NSObject {
    let provider: MusicProvider
    private(set) var track: NowPlayingTrack?
    private(set) var artwork: DecodedArtwork?
    private(set) var status = MusicSourceStatus.ready
    var onChange: (() -> Void)?

    private(set) var isStarted = false
    private var artworkKey: String?
    private var artworkTask: Task<Void, Never>?

    init(_ provider: MusicProvider) {
        self.provider = provider
    }

    var isAppRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: provider.bundleIdentifier).isEmpty
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(appLaunched), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(appQuit), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        if isAppRunning { appBecameAvailable() }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        appWentAway()
    }

    @objc private func appLaunched(_ notification: Notification) {
        if isOurs(notification) { appBecameAvailable() }
    }

    @objc private func appQuit(_ notification: Notification) {
        if isOurs(notification) { appWentAway() }
    }

    private func isOurs(_ notification: Notification) -> Bool {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        return app?.bundleIdentifier == provider.bundleIdentifier
    }

    // MARK: For subclasses

    func appBecameAvailable() {}

    func appWentAway() {
        setStatus(.ready)
        update(nil)
    }

    /// Reads the app again. `mayAsk` lets macOS ask for permission if it hasn't yet.
    func refresh(mayAsk: Bool) {}

    enum Command {
        case togglePlayPause, next, previous
        case seek(Double)
    }

    func perform(_ command: Command) {}

    final func setStatus(_ status: MusicSourceStatus) {
        guard status != self.status else { return }
        self.status = status
        onChange?()
    }

    /// Publishes a track. `loadArtwork` runs only when the track is a new one.
    final func update(_ track: NowPlayingTrack?, loadArtwork: (@Sendable () async -> Data?)? = nil) {
        self.track = track
        if let track {
            if track.identity != artworkKey {
                artworkKey = track.identity
                artworkTask?.cancel()
                // The old artwork stays until the new one is there, so it doesn't blink.
                artworkTask = Task { [weak self] in
                    let decoded = await Self.decode(loadArtwork)
                    guard !Task.isCancelled, let self else { return }
                    artwork = decoded
                    onChange?()
                }
            }
        } else {
            artworkTask?.cancel()
            artworkKey = nil
            artwork = nil
        }
        onChange?()
    }

    private nonisolated static func decode(_ load: (@Sendable () async -> Data?)?) async -> DecodedArtwork? {
        guard let data = await load?() else { return nil }
        return DecodedArtwork(data: data)
    }

    /// Shows a command's effect right away; the app confirms it a moment later.
    final func predict(_ command: Command) {
        guard var track else { return }
        switch command {
        case .togglePlayPause:
            track.elapsed = track.position()
            track.isPlaying.toggle()
        case .seek(let seconds):
            track.elapsed = seconds
        case .next, .previous:
            return
        }
        track.anchor = Date()
        self.track = track
        onChange?()
    }
}

/// Spotify and Music: both announce changes with a distributed notification
/// and answer AppleScript, once the user allows it.
@MainActor
final class ScriptedMusicSource: MusicSource {
    private let runner = ScriptRunner.shared
    private var isRefreshScheduled = false
    private var isAsking = false
    /// Kept until a read gets through, so a newer one doesn't swallow the question.
    private var mayAsk = false
    /// Raised by every read and command; an answer from an older one is dropped.
    private var generation = 0

    private var notificationName: Notification.Name {
        Notification.Name(provider == .spotify ? "com.spotify.client.PlaybackStateChanged" : "com.apple.Music.playerInfo")
    }

    override func start() {
        guard !isStarted else { return }
        // Delivered even though XNotch is never the active app.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(playerChanged), name: notificationName, object: nil,
            suspensionBehavior: .deliverImmediately)
        super.start()
    }

    override func stop() {
        DistributedNotificationCenter.default().removeObserver(self)
        super.stop()
    }

    override func appBecameAvailable() { refresh(mayAsk: false) }

    override func appWentAway() {
        generation += 1
        super.appWentAway()
    }

    @objc private func playerChanged(_ notification: Notification) {
        let state = notification.userInfo?["Player State"] as? String
        if state == "Stopped" {
            // Also sent while quitting, when a script would open the app again.
            generation += 1
            update(nil)
        } else {
            refresh(mayAsk: state == "Playing")
        }
    }

    // MARK: Reading

    override func refresh(mayAsk: Bool) {
        guard isStarted, !isAsking else { return }
        if mayAsk { self.mayAsk = true }
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        generation += 1
        let request = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self else { return }
            isRefreshScheduled = false
            guard request == generation, isStarted, isAppRunning else { return }
            read(request)
        }
    }

    private func read(_ request: Int) {
        let provider = provider
        runner.queue.async { [runner, weak self] in
            let permission = AutomationPermission.check(provider.bundleIdentifier, ask: false)
            let result = permission == .granted ? runner.read(provider) : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finish(request, permission, result) }
            }
        }
    }

    private func finish(_ request: Int, _ permission: AutomationPermission, _ result: ScriptRunner.Reading?) {
        guard request == generation, isStarted else { return }
        let mayAsk = mayAsk
        self.mayAsk = false
        switch permission {
        case .granted:
            setStatus(.ready)
            switch result {
            case .track(let track, let artworkURL):
                let provider = provider
                update(track) { await MusicArtwork.load(for: track, from: provider, url: artworkURL) }
            case .nothing:
                update(nil)
            case .noAnswer, nil:
                break
            }
        case .denied:
            setStatus(.denied)
            update(nil)
        case .notAsked:
            if mayAsk { ask() }
        case .unavailable:
            update(nil)
        }
    }

    /// Waits for the user's answer off the script queue, so the other app keeps working.
    private func ask() {
        guard !isAsking else { return }
        isAsking = true
        let bundleIdentifier = provider.bundleIdentifier
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = AutomationPermission.check(bundleIdentifier, ask: true)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isAsking = false
                    self.refresh(mayAsk: false)
                }
            }
        }
    }

    // MARK: Commands

    override func perform(_ command: Command) {
        guard isAppRunning else { return }
        predict(command)
        generation += 1
        let provider = provider
        let line = switch command {
        case .togglePlayPause: "playpause"
        case .next: "next track"
        case .previous: "previous track"
        case .seek(let seconds): String(format: "set player position to %.3f", seconds)
        }
        runner.queue.async { [runner, weak self] in
            runner.run(line, in: provider)
            // The app needs a moment before it reports the new state.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated { self?.refresh(mayAsk: false) }
            }
        }
    }
}

enum AutomationPermission {
    case granted, denied, notAsked, unavailable

    /// Blocks until the user answers if `ask` is set and they haven't been asked.
    static func check(_ bundleIdentifier: String, ask: Bool) -> AutomationPermission {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        guard let desc = target.aeDesc else { return .unavailable }
        let status = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
        return switch Int(status) {
        case Int(noErr): .granted
        case errAEEventNotPermitted: .denied
        case -1744: .notAsked // errAEEventWouldRequireUserConsent
        default: .unavailable
        }
    }
}

/// Runs the AppleScripts, one at a time on its own queue. An app is only
/// scripted while it runs: AppleScript would otherwise open it.
final class ScriptRunner: @unchecked Sendable {
    static let shared = ScriptRunner()

    enum Reading {
        case track(NowPlayingTrack, artworkURL: String?)
        case nothing
        /// The app is busy; what's known stays.
        case noAnswer
    }

    let queue = DispatchQueue(label: "dev.levi.XNotch.music-scripts", qos: .userInitiated)
    /// Compiled scripts, touched only on `queue`.
    private var scripts: [String: NSAppleScript] = [:]

    func read(_ provider: MusicProvider) -> Reading {
        let artwork = provider == .spotify ? "artwork url of current track" : "\"\""
        let (result, error) = execute("""
            set theAlbum to ""
            set theArtwork to ""
            try
                set theAlbum to album of current track
            end try
            try
                set theArtwork to \(artwork)
            end try
            return {player state is playing, name of current track, artist of current track, theAlbum, ¬
                player position, duration of current track, theArtwork}
            """, in: provider, cached: true)
        guard let result, result.numberOfItems == 7 else {
            return error == errAETimeout ? .noAnswer : .nothing
        }
        var track = NowPlayingTrack()
        track.isPlaying = result.atIndex(1)?.booleanValue ?? false
        track.title = result.atIndex(2)?.stringValue ?? ""
        track.artist = result.atIndex(3)?.stringValue ?? ""
        track.album = result.atIndex(4)?.stringValue ?? ""
        track.elapsed = result.atIndex(5)?.doubleValue ?? 0
        track.anchor = Date()
        // Spotify counts milliseconds, Music seconds.
        track.duration = (result.atIndex(6)?.doubleValue ?? 0) / (provider == .spotify ? 1000 : 1)
        track.bundleIdentifier = provider.bundleIdentifier
        guard !track.title.isEmpty else { return .nothing }
        return .track(track, artworkURL: result.atIndex(7)?.stringValue)
    }

    /// The artwork file Music keeps with the current track, if it has one.
    func musicArtwork() async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let (result, _) = execute("return raw data of artwork 1 of current track", in: .appleMusic, cached: true)
                let data = result?.data
                continuation.resume(returning: (data?.count ?? 0) > 100 ? data : nil)
            }
        }
    }

    func run(_ line: String, in provider: MusicProvider) {
        let (_, error) = execute(line, in: provider, cached: false)
        if let error { NSLog("XNotch: \(provider.name) didn't take a command (\(error))") }
    }

    private func execute(_ body: String, in provider: MusicProvider, cached: Bool) -> (NSAppleEventDescriptor?, Int?) {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: provider.bundleIdentifier).isEmpty else {
            return (nil, Int(procNotFound))
        }
        let source = """
            with timeout of 5 seconds
            tell application id "\(provider.bundleIdentifier)"
            \(body)
            end tell
            end timeout
            """
        guard let script = scripts[source] ?? NSAppleScript(source: source) else { return (nil, nil) }
        if cached { scripts[source] = script }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        guard let error else { return (result, nil) }
        return (nil, error[NSAppleScript.errorNumber] as? Int ?? -1)
    }
}

enum MusicArtwork {
    static func load(for track: NowPlayingTrack, from provider: MusicProvider, url: String?) async -> Data? {
        if let url, let url = URL(string: url), url.scheme == "https" { return await download(url) }
        guard provider == .appleMusic else { return nil }
        // Streamed songs come without a file, so theirs is looked up in Apple's catalog.
        if let data = await ScriptRunner.shared.musicArtwork() { return data }
        return await catalogArtwork(for: track)
    }

    private struct CatalogResponse: Decodable {
        struct Song: Decodable {
            let trackName: String?
            let artistName: String?
            let collectionName: String?
            let artworkUrl100: String?
        }
        let results: [Song]
    }

    private static func catalogArtwork(for track: NowPlayingTrack) async -> Data? {
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: "\(track.title) \(track.artist)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10")
        ]
        guard let url = components?.url, let data = await download(url),
              let songs = try? JSONDecoder().decode(CatalogResponse.self, from: data).results else { return nil }
        func same(_ a: String?, _ b: String) -> Bool { a?.caseInsensitiveCompare(b) == .orderedSame }
        // No artwork is better than another song's.
        let match = songs.first { same($0.collectionName, track.album) && same($0.artistName, track.artist) }
            ?? songs.first { same($0.trackName, track.title) && same($0.artistName, track.artist) }
        guard let artwork = match?.artworkUrl100?.replacingOccurrences(of: "100x100", with: "600x600"),
              let artworkURL = URL(string: artwork) else { return nil }
        return await download(artworkURL)
    }

    static func download(_ url: URL) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}
