/*
 * Stream merging and playback-anchor handling adapted from Atoll (DynamicIsland),
 * MediaControllers/NowPlayingController.swift
 * Copyright (C) 2024-2026 Atoll Contributors, originally from boring.notch.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import AppKit
import ImageIO
import SwiftUI

struct NowPlayingTrack: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    /// Position at `anchor`; together they extrapolate the live position.
    var elapsed: Double = 0
    var anchor = Date()
    var rate: Double = 1
    var isPlaying = false
    var bundleIdentifier = ""

    var identity: String { "\(title)\u{1}\(artist)\u{1}\(album)" }

    func position(at date: Date = Date()) -> Double {
        var position = elapsed
        if isPlaying { position += date.timeIntervalSince(anchor) * rate }
        return duration > 0 ? min(max(position, 0), duration) : max(position, 0)
    }
}

/// What the notch shows as playing: the user's music apps, read and controlled
/// directly, and behind them the system media session. That one is read through
/// mediaremote-adapter (macOS 15.4+ blocks direct MediaRemote reads for
/// third-party apps) and controlled through MediaRemote commands, which always
/// go to whichever app played last.
@MainActor
final class NowPlayingService: ObservableObject {
    @Published private(set) var track: NowPlayingTrack?
    @Published private(set) var artwork: NSImage?
    @Published private(set) var artworkGlow: NSImage?
    @Published private(set) var accent: Color = .white
    /// Providers that can't be read directly right now, and why.
    @Published private(set) var sourceProblems: [MusicProvider: MusicSourceStatus] = [:]

    var settings = MusicSourceSettings() {
        didSet { if settings != oldValue, isRunning { updateSources() } }
    }

    private var systemTrack: NowPlayingTrack?
    private var systemArtwork: DecodedArtwork?
    private var sources: [MusicProvider: MusicSource] = [:]
    private var choice: MusicSourceChoice?
    private var lastPlayed: MusicProvider?

    /// A sample older than this can't anchor a play/pause transition.
    private static let currentSampleWindow: TimeInterval = 2

    private var process: Process?
    private var isRunning = false
    private var restartDelay: TimeInterval = 1

    func start() {
        guard !isRunning else { return }
        isRunning = true
        launch()
        updateSources()
    }

    /// Also clears the track, so nothing stale shows while it's off.
    func stop() {
        isRunning = false
        process?.terminate()
        process = nil
        systemTrack = nil
        systemArtwork = nil
        lastPlayed = nil
        updateSources()
    }

    // MARK: Sources

    /// Runs a source for each music app in use, and none while media is off.
    private func updateSources() {
        let wanted = isRunning && settings.prefersMusicApps ? settings.providers : []
        for (provider, source) in sources where !wanted.contains(provider) {
            sources[provider] = nil
            source.onChange = nil
            source.stop()
        }
        for provider in wanted where sources[provider] == nil {
            let source = provider == .youTubeMusic ? YouTubeMusicSource() : ScriptedMusicSource(provider)
            sources[provider] = source
            source.onChange = { [weak self] in self?.present() }
            source.start()
        }
        present()
    }

    /// Tries a source again after the user turned it down or set it up.
    func retry(_ provider: MusicProvider) {
        sources[provider]?.refresh(mayAsk: true)
    }

    /// Publishes the track and artwork of the source that counts now.
    /// Assigned only on a change: each publish re-renders every notch.
    private func present() {
        let problems = sources.compactMapValues { $0.status == .ready ? nil : $0.status }
        if problems != sourceProblems { sourceProblems = problems }

        choice = MusicSourceChoice.pick(settings: settings, tracks: sources.compactMapValues(\.track),
                                        system: systemTrack, lastPlayed: lastPlayed)
        let shown: NowPlayingTrack?
        let decoded: DecodedArtwork?
        switch choice {
        case .app(let provider):
            shown = sources[provider]?.track
            decoded = sources[provider]?.artwork
            if shown?.isPlaying == true { lastPlayed = provider }
        case .system(let provider):
            shown = systemTrack
            decoded = systemArtwork
            if let provider, shown?.isPlaying == true { lastPlayed = provider }
        case nil:
            shown = nil
            decoded = nil
        }
        if decoded?.image !== artwork {
            artwork = decoded?.image
            artworkGlow = decoded?.glow
            accent = decoded.map { Color(nsColor: $0.accent) } ?? .white
        }
        if shown != track { track = shown }
    }

    /// The app to send commands to, or nil for the system session.
    private var chosenSource: MusicSource? {
        guard case .app(let provider) = choice else { return nil }
        return sources[provider]
    }

    // MARK: Commands

    func togglePlayPause() {
        if let chosenSource { return chosenSource.perform(.togglePlayPause) }
        guard track != nil, var current = systemTrack else { return }
        current.elapsed = current.position()
        current.anchor = Date()
        current.isPlaying.toggle()
        systemTrack = current
        present()
        MediaRemote.send(.togglePlayPause)
    }

    func nextTrack() {
        if let chosenSource { return chosenSource.perform(.next) }
        MediaRemote.send(.nextTrack)
    }

    func previousTrack() {
        if let chosenSource { return chosenSource.perform(.previous) }
        MediaRemote.send(.previousTrack)
    }

    func seek(to seconds: Double) {
        if let chosenSource { return chosenSource.perform(.seek(seconds)) }
        guard track != nil, var current = systemTrack else { return }
        current.elapsed = seconds
        current.anchor = Date()
        systemTrack = current
        present()
        MediaRemote.setElapsedTime(seconds)
    }

    // MARK: Adapter process

    private func launch() {
        guard let script = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let framework = Bundle.main.resourceURL?.appendingPathComponent("MediaRemoteAdapter.framework") else {
            NSLog("XNotch: mediaremote-adapter is missing from the app bundle")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [script.path, framework.path, "stream", "--micros", "--debounce=40"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let reader = AdapterLineReader { [weak self] update, artwork in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.apply(update, artwork: artwork) }
            }
        }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                reader.consume(data)
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.processExited() }
            }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            NSLog("XNotch: failed to launch mediaremote-adapter: \(error)")
        }
    }

    private func processExited() {
        process = nil
        guard isRunning else { return }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning, self.process == nil else { return }
            self.launch()
        }
    }

    // MARK: Merging

    private func apply(_ update: NowPlayingUpdate, artwork change: ArtworkChange) {
        guard isRunning else { return }
        restartDelay = 1
        let payload = update.payload
        let diff = update.diff ?? false
        let previous = systemTrack ?? NowPlayingTrack()
        var next = NowPlayingTrack()

        next.title = payload.title ?? (diff ? previous.title : "")
        next.artist = payload.artist ?? (diff ? previous.artist : "")
        next.album = payload.album ?? (diff ? previous.album : "")
        next.duration = payload.resolvedDuration ?? (diff ? previous.duration : 0)
        next.rate = payload.playbackRate ?? (diff ? previous.rate : 1)
        next.bundleIdentifier = payload.parentApplicationBundleIdentifier
            ?? payload.bundleIdentifier ?? (diff ? previous.bundleIdentifier : "")

        // Position and the instant it was sampled are a matched pair.
        if let elapsed = payload.resolvedElapsedTime {
            next.elapsed = elapsed
            next.anchor = payload.resolvedTimestamp ?? Date()
        } else if payload.clearsElapsedTime || !diff {
            next.elapsed = 0
            next.anchor = payload.resolvedTimestamp ?? Date()
        } else {
            next.elapsed = previous.elapsed
            next.anchor = previous.anchor
        }

        // Some senders (Spotify) never republish on pause/resume, so re-anchor
        // on the transition itself unless this update carries a current sample.
        let wasPlaying = previous.isPlaying
        next.isPlaying = payload.playing ?? (diff ? wasPlaying : false)
        let now = Date()
        let hasCurrentSample: Bool = {
            guard payload.resolvedElapsedTime != nil else { return false }
            guard let stamp = payload.resolvedTimestamp else { return true }
            return abs(now.timeIntervalSince(stamp)) <= Self.currentSampleWindow
        }()
        if wasPlaying != next.isPlaying, !hasCurrentSample {
            let instant: Date = {
                guard let stamp = payload.resolvedTimestamp,
                      abs(now.timeIntervalSince(stamp)) <= Self.currentSampleWindow else { return now }
                return stamp
            }()
            if wasPlaying {
                next.elapsed = max(0, previous.elapsed + instant.timeIntervalSince(previous.anchor) * previous.rate)
            } else {
                next.elapsed = max(0, previous.elapsed)
            }
            next.anchor = instant
        }

        switch change {
        case .new(let decoded): systemArtwork = decoded
        case .cleared: systemArtwork = nil
        case .unchanged: break
        }
        systemTrack = next.title.isEmpty && !next.isPlaying ? nil : next
        present()
        nudgeSource()
    }

    /// Music says nothing when the user seeks in it, but the system session
    /// does. It's also the first sign of an app XNotch hasn't been allowed to read.
    private func nudgeSource() {
        guard let systemTrack, let source = sources.values.first(where: { $0.provider.bundleIdentifier == systemTrack.bundleIdentifier })
        else { return }
        if let known = source.track, known.identity == systemTrack.identity, known.isPlaying == systemTrack.isPlaying,
           abs(known.position() - systemTrack.position()) < 1.5 { return }
        source.refresh(mayAsk: systemTrack.isPlaying && source.status == .ready)
    }
}

struct DecodedArtwork: @unchecked Sendable {
    let image: NSImage
    let glow: NSImage?
    let accent: NSColor

    /// Players send artwork at up to 3000 px; the largest place it's shown is
    /// 100 pt, so it's decoded straight to this size.
    private static let maxPixelSize = 320

    init?(data: Data) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let thumbnail = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceCreateThumbnailWithTransform: true,
                         kCGImageSourceShouldCacheImmediately: true,
                         kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail) else { return nil }
        image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2))
        glow = ArtworkGlow.image(of: image)
        accent = ArtworkAccent.color(of: image)
    }
}

enum ArtworkChange: Sendable {
    case unchanged
    case new(DecodedArtwork)
    case cleared
}

/// Splits the adapter's stdout into JSON lines and decodes them, including the
/// base64 artwork, on the pipe's background queue.
private final class AdapterLineReader: @unchecked Sendable {
    private var buffer = Data()
    private let decoder = JSONDecoder()
    /// The artwork last decoded; players resend the same image with every full update.
    private var artworkHash: Int?
    private let onUpdate: (NowPlayingUpdate, ArtworkChange) -> Void

    init(onUpdate: @escaping (NowPlayingUpdate, ArtworkChange) -> Void) {
        self.onUpdate = onUpdate
    }

    func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard !line.isEmpty, let update = try? decoder.decode(NowPlayingUpdate.self, from: line) else { continue }
            onUpdate(update, artworkChange(in: update))
        }
    }

    private func artworkChange(in update: NowPlayingUpdate) -> ArtworkChange {
        if let base64 = update.payload.artworkData {
            let hash = base64.hashValue
            guard hash != artworkHash else { return .unchanged }
            if let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
               let decoded = DecodedArtwork(data: data) {
                artworkHash = hash
                return .new(decoded)
            }
        }
        // A full update without artwork, or a diff that nulls it, clears it.
        guard update.diff != true || update.payload.clearsArtwork else { return .unchanged }
        artworkHash = nil
        return .cleared
    }
}

struct NowPlayingUpdate: Decodable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Decodable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let durationMicros: Double?
    let elapsedTimeMicros: Double?
    let timestampEpochMicros: Double?
    let artworkData: String?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    /// A diff omits unchanged keys; a key that is present but null means the
    /// sender cleared it, which optional decoding alone can't distinguish.
    let clearsElapsedTime: Bool
    let clearsArtwork: Bool

    private enum CodingKeys: String, CodingKey {
        case title, artist, album, duration, elapsedTime
        case durationMicros, elapsedTimeMicros, timestampEpochMicros
        case artworkData, playbackRate, playing
        case parentApplicationBundleIdentifier, bundleIdentifier
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        artist = try container.decodeIfPresent(String.self, forKey: .artist)
        album = try container.decodeIfPresent(String.self, forKey: .album)
        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        elapsedTime = try container.decodeIfPresent(Double.self, forKey: .elapsedTime)
        durationMicros = try container.decodeIfPresent(Double.self, forKey: .durationMicros)
        elapsedTimeMicros = try container.decodeIfPresent(Double.self, forKey: .elapsedTimeMicros)
        timestampEpochMicros = try container.decodeIfPresent(Double.self, forKey: .timestampEpochMicros)
        artworkData = try container.decodeIfPresent(String.self, forKey: .artworkData)
        playbackRate = try container.decodeIfPresent(Double.self, forKey: .playbackRate)
        playing = try container.decodeIfPresent(Bool.self, forKey: .playing)
        parentApplicationBundleIdentifier = try container.decodeIfPresent(String.self, forKey: .parentApplicationBundleIdentifier)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)

        func isExplicitlyNull(_ key: CodingKeys) throws -> Bool {
            try container.contains(key) && container.decodeNil(forKey: key)
        }
        clearsElapsedTime = try isExplicitlyNull(.elapsedTime) || isExplicitlyNull(.elapsedTimeMicros)
        clearsArtwork = try isExplicitlyNull(.artworkData)
    }

    var resolvedDuration: Double? {
        durationMicros.map { $0 / 1_000_000 } ?? duration
    }

    var resolvedElapsedTime: Double? {
        elapsedTimeMicros.map { $0 / 1_000_000 } ?? elapsedTime
    }

    var resolvedTimestamp: Date? {
        timestampEpochMicros.map { Date(timeIntervalSince1970: $0 / 1_000_000) }
    }
}
