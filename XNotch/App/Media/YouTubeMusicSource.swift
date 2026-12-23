/*
 * Pear Desktop client adapted from boring.notch and Atoll (DynamicIsland),
 * MediaControllers/YouTube Music Controller
 * Copyright (C) 2024-2026 boring.notch and Atoll Contributors.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import Foundation

/// YouTube Music through Pear Desktop's API Server plugin, a local server
/// that pushes changes over a WebSocket.
@MainActor
final class YouTubeMusicSource: MusicSource {
    private let server: URL
    private let assumesRunning: Bool
    private let session = URLSession(configuration: .ephemeral)
    private var token: String?
    private var connection: Task<Void, Never>?
    /// Raised by every read and command; an answer from an older one is dropped.
    private var generation = 0

    private enum Failure: Error { case refused, unauthorized, badAnswer }

    /// Tests pass their own server, which has no app behind it.
    init(server: URL = URL(string: "http://127.0.0.1:26538")!, assumesRunning: Bool = false) {
        self.server = server
        self.assumesRunning = assumesRunning
        super.init(.youTubeMusic)
    }

    override var isAppRunning: Bool { assumesRunning || super.isAppRunning }

    override func appBecameAvailable() {
        connection?.cancel()
        connection = Task { [weak self] in await self?.stayConnected() }
    }

    override func appWentAway() {
        connection?.cancel()
        connection = nil
        token = nil
        generation += 1
        super.appWentAway()
    }

    /// Asks again after the user turned XNotch down in Pear Desktop.
    override func refresh(mayAsk: Bool) {
        guard isStarted, isAppRunning else { return }
        if mayAsk && status != .ready {
            appBecameAvailable()
        } else if token != nil {
            Task { try? await readSong() }
        }
    }

    // MARK: Connection

    private func stayConnected() async {
        var delay = 2.0
        while !Task.isCancelled {
            var isReadable = false
            do {
                if token == nil { token = try await authenticate() }
                try await readSong()
                isReadable = true
                try await listen()
            } catch Failure.refused {
                setStatus(.denied)
                return
            } catch Failure.unauthorized {
                token = nil
            } catch where !isReadable && !Task.isCancelled {
                setStatus(.unreachable)
                update(nil)
            } catch {}
            guard !Task.isCancelled else { return }
            // Without a WebSocket (older versions) this loop is the polling.
            if isReadable {
                delay = 2
            } else {
                delay = min(delay * 2, 30)
            }
            try? await Task.sleep(for: .seconds(isReadable && track?.isPlaying != true ? 5 : delay))
        }
    }

    /// Pear Desktop asks the user the first time, then remembers XNotch.
    private func authenticate() async throws -> String {
        struct Answer: Decodable { let accessToken: String }
        var request = URLRequest(url: server.appendingPathComponent("auth/XNotch"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(Answer.self, from: data).accessToken
        case 401, 403: throw Failure.refused
        default: throw Failure.badAnswer
        }
    }

    private func listen() async throws {
        guard let token, var components = URLComponents(url: server.appendingPathComponent("api/v1/ws"),
                                                        resolvingAgainstBaseURL: false) else { return }
        components.scheme = "ws"
        // Current versions read the token from the query, older ones from the header.
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Nothing arrives while paused, which must not count as a timeout.
        request.timeoutInterval = 86_400
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await withTaskCancellationHandler {
            while true {
                let data: Data = switch try await socket.receive() {
                case .string(let text): Data(text.utf8)
                case .data(let data): data
                @unknown default: Data()
                }
                try await received(data)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private struct Event: Decodable {
        let type: String
        let position: Double?
    }

    private func received(_ data: Data) async throws {
        guard let event = try? JSONDecoder().decode(Event.self, from: data) else { return }
        switch event.type {
        case "POSITION_CHANGED":
            // Sent all the time while playing; only a jump is news.
            guard var track, let position = event.position, abs(track.position() - position) > 1.5 else { return }
            track.elapsed = position
            track.anchor = Date()
            update(track)
        case "PLAYER_INFO", "VIDEO_CHANGED", "PLAYER_STATE_CHANGED":
            try await readSong()
        default:
            break
        }
    }

    // MARK: Requests

    private struct Song: Decodable {
        let title: String?
        let artist: String?
        let album: String?
        let isPaused: Bool?
        let elapsedSeconds: Double?
        let songDuration: Double?
        let imageSrc: String?
    }

    private func readSong() async throws {
        generation += 1
        let request = generation
        let data = try await call("song", method: "GET")
        let song = data.isEmpty ? nil : try JSONDecoder().decode(Song.self, from: data)
        guard request == generation else { return }
        setStatus(.ready)
        guard let song, let title = song.title, !title.isEmpty else { return update(nil) }
        var track = NowPlayingTrack()
        track.title = title
        track.artist = song.artist ?? ""
        track.album = song.album ?? ""
        track.duration = song.songDuration ?? 0
        track.elapsed = song.elapsedSeconds ?? 0
        track.anchor = Date()
        track.isPlaying = song.isPaused == false
        track.bundleIdentifier = provider.bundleIdentifier
        update(track) { [track] in
            await MusicArtwork.load(for: track, from: .youTubeMusic, url: song.imageSrc)
        }
    }

    private func call(_ path: String, method: String, body: [String: Double]? = nil) async throws -> Data {
        var request = URLRequest(url: server.appendingPathComponent("api/v1/\(path)"))
        request.httpMethod = method
        request.timeoutInterval = 5
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return data
        case 401, 403: throw Failure.unauthorized
        default: throw Failure.badAnswer
        }
    }

    override func perform(_ command: Command) {
        predict(command)
        generation += 1
        Task {
            do {
                switch command {
                case .togglePlayPause: _ = try await call("toggle-play", method: "POST")
                case .next: _ = try await call("next", method: "POST")
                case .previous: _ = try await call("previous", method: "POST")
                case .seek(let seconds): _ = try await call("seek-to", method: "POST", body: ["seconds": seconds])
                }
            } catch {
                NSLog("XNotch: YouTube Music didn't take a command (\(error))")
            }
            try? await Task.sleep(for: .milliseconds(300))
            try? await readSong()
        }
    }
}
