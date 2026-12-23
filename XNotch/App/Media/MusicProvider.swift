import Foundation

/// A music app XNotch can follow and control on its own, whatever else the
/// system media session is busy with.
enum MusicProvider: String, CaseIterable, Identifiable {
    case spotify, appleMusic, youTubeMusic

    var id: String { rawValue }

    var name: String {
        switch self {
        case .spotify: "Spotify"
        case .appleMusic: "Apple Music"
        case .youTubeMusic: "YouTube Music"
        }
    }

    /// The app XNotch talks to. YouTube Music has no desktop app of its own;
    /// this is Pear Desktop, whose API Server plugin can be controlled.
    var bundleIdentifier: String {
        switch self {
        case .spotify: "com.spotify.client"
        case .appleMusic: "com.apple.Music"
        case .youTubeMusic: "com.github.th-ch.youtube-music"
        }
    }

    /// The provider behind the system session's track, or nil for anything else.
    init?(systemTrack track: NowPlayingTrack) {
        let bundle = track.bundleIdentifier
        if let match = Self.allCases.first(where: { $0.bundleIdentifier == bundle }) {
            self = match
        } else if bundle.hasSuffix(".app." + Self.youTubeMusicWebApp)
                    || (Self.browsers.contains(bundle) && !track.album.isEmpty) {
            // A browser never says which site is playing. YouTube Music names
            // an album, ordinary videos don't, so that's the best hint there is.
            self = .youTubeMusic
        } else {
            return nil
        }
    }

    /// YouTube Music installed as an app from a Chromium browser.
    private static let youTubeMusicWebApp = "cinhimbnkkaeohfgghhklpknlkffjgod"
    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "app.zen-browser.zen", "org.chromium.Chromium"
    ]

    /// A saved order, completed with any provider it doesn't know yet.
    static func order(from saved: [String]) -> [MusicProvider] {
        var order: [MusicProvider] = []
        for provider in saved.compactMap(MusicProvider.init(rawValue:)) + allCases where !order.contains(provider) {
            order.append(provider)
        }
        return order
    }
}

struct MusicSourceSettings: Equatable {
    /// Off follows the system media session alone.
    var prefersMusicApps = true
    /// Most important first, without the ones switched off.
    var providers = MusicProvider.allCases
    /// Whether anything else (a video, a podcast) shows while no music app has a track.
    var showsOtherMedia = true
}

/// Decides whose track the notch shows and its controls act on.
enum MusicSourceChoice: Equatable {
    /// Read from and controlled in the app itself.
    case app(MusicProvider)
    /// The system media session, naming the provider if it is one.
    case system(MusicProvider?)

    /// `tracks` holds what each app reports itself; `system` is the system
    /// session's track; `lastPlayed` is the provider last seen playing.
    static func pick(settings: MusicSourceSettings, tracks: [MusicProvider: NowPlayingTrack],
                     system: NowPlayingTrack?, lastPlayed: MusicProvider?) -> MusicSourceChoice? {
        guard settings.prefersMusicApps else { return system == nil ? nil : .system(nil) }
        let systemProvider = system.flatMap(MusicProvider.init(systemTrack:))
            .flatMap { settings.providers.contains($0) ? $0 : nil }

        // An app that can't be read directly still counts through the system session.
        func choice(_ provider: MusicProvider) -> (MusicSourceChoice, NowPlayingTrack)? {
            if let track = tracks[provider] { return (.app(provider), track) }
            if provider == systemProvider, let system { return (.system(provider), system) }
            return nil
        }

        for provider in settings.providers {
            if let (choice, track) = choice(provider), track.isPlaying { return choice }
        }
        // Music that was paused stays, so a video can't take over the controls.
        for provider in [lastPlayed, systemProvider].compactMap({ $0 }) where settings.providers.contains(provider) {
            if let (choice, _) = choice(provider) { return choice }
        }
        return system != nil && settings.showsOtherMedia ? .system(nil) : nil
    }
}
