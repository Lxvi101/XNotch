import AppKit
import Foundation
import SwiftUI

/// What the user chose in Settings. Persisted in the extension's defaults; never holds credentials.
struct AIUsageSettings: Equatable, Sendable {
    var enabled: Set<AIProviderID> = [.claude, .cursor, .codex]
    var showsRemaining = false
    var refreshMinutes = 5
    var slowerOnLowPower = true
    var showsAccountLabels = false
    var showsExtras = true
    var claudeKeychainAccess = false
    var cursorSource: CursorSourcePreference = .automatic
    var badgesNearLimit = false
    var showsTodayPace = false
    var antigravitySource = AntigravitySource.cli
    var reminders = ReminderSettings()
    var layout = UsageLayout()

    static let refreshChoices = [1, 2, 5, 10, 15, 30, 60]

    func isEnabled(_ id: AIProviderID) -> Bool { enabled.contains(id) }

    fileprivate static func load(from defaults: UserDefaults) -> AIUsageSettings {
        var settings = AIUsageSettings()
        if let raw = defaults.array(forKey: Keys.enabled) as? [String] {
            settings.enabled = Set(raw.compactMap(AIProviderID.init(rawValue:)))
            // A provider added since these settings were saved starts switched on, like on a fresh install.
            let known = (defaults.array(forKey: Keys.knownProviders) as? [String]).map { Set($0) }
                ?? ["claude", "cursor", "codex"]
            settings.enabled.formUnion(AIProviderID.allCases.filter { $0 != .antigravity && !known.contains($0.rawValue) })
        }
        settings.showsRemaining = defaults.object(forKey: Keys.showsRemaining) as? Bool ?? settings.showsRemaining
        if let minutes = defaults.object(forKey: Keys.refreshMinutes) as? Int, refreshChoices.contains(minutes) {
            settings.refreshMinutes = minutes
        }
        settings.slowerOnLowPower = defaults.object(forKey: Keys.slowerOnLowPower) as? Bool ?? settings.slowerOnLowPower
        settings.showsAccountLabels = defaults.object(forKey: Keys.showsAccountLabels) as? Bool ?? settings.showsAccountLabels
        settings.showsExtras = defaults.object(forKey: Keys.showsExtras) as? Bool ?? settings.showsExtras
        settings.claudeKeychainAccess = defaults.object(forKey: Keys.claudeKeychainAccess) as? Bool ?? false
        settings.cursorSource = defaults.string(forKey: Keys.cursorSource).flatMap(CursorSourcePreference.init) ?? .automatic
        settings.badgesNearLimit = defaults.object(forKey: Keys.badgesNearLimit) as? Bool ?? settings.badgesNearLimit
        settings.showsTodayPace = defaults.object(forKey: Keys.showsTodayPace) as? Bool ?? settings.showsTodayPace
        settings.antigravitySource = defaults.string(forKey: "agySource").flatMap(AntigravitySource.init) ?? .cli
        if let data = defaults.data(forKey: "reminders.v1"),
           let value = try? JSONDecoder().decode(ReminderSettings.self, from: data) { settings.reminders = value }
        settings.layout = UsageLayout(encoded: defaults.object(forKey: Keys.layout))
        return settings
    }

    fileprivate func save(to defaults: UserDefaults) {
        defaults.set(AIProviderID.allCases.filter(enabled.contains).map(\.rawValue), forKey: Keys.enabled)
        defaults.set(AIProviderID.allCases.map(\.rawValue), forKey: Keys.knownProviders)
        defaults.set(showsRemaining, forKey: Keys.showsRemaining)
        defaults.set(refreshMinutes, forKey: Keys.refreshMinutes)
        defaults.set(slowerOnLowPower, forKey: Keys.slowerOnLowPower)
        defaults.set(showsAccountLabels, forKey: Keys.showsAccountLabels)
        defaults.set(showsExtras, forKey: Keys.showsExtras)
        defaults.set(claudeKeychainAccess, forKey: Keys.claudeKeychainAccess)
        defaults.set(cursorSource.rawValue, forKey: Keys.cursorSource)
        defaults.set(badgesNearLimit, forKey: Keys.badgesNearLimit)
        defaults.set(showsTodayPace, forKey: Keys.showsTodayPace)
        defaults.set(antigravitySource.rawValue, forKey: "agySource")
        defaults.set(try? JSONEncoder().encode(reminders), forKey: "reminders.v1")
        defaults.set(layout.encoded, forKey: Keys.layout)
    }

    enum Keys {
        static let enabled = "enabledProviders"
        static let knownProviders = "knownProviders"
        static let showsRemaining = "showsRemaining"
        static let refreshMinutes = "refreshMinutes"
        static let slowerOnLowPower = "slowerOnLowPower"
        static let showsAccountLabels = "showsAccountLabels"
        static let showsExtras = "showsExtras"
        static let claudeKeychainAccess = "claudeKeychainAccess"
        static let cursorSource = "cursorSource"
        static let badgesNearLimit = "badgesNearLimit"
        static let showsTodayPace = "showsTodayPace"
        static let layout = "layout.v1"
        static let snapshots = "snapshots.v1"
    }
}

/// A copy of the settings providers can read off the main actor.
final class SettingsMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var current = AIUsageSettings()

    var value: AIUsageSettings {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// The page's and Settings' single source of truth: settings, per-provider state, and the last
/// good reading of each provider (restored on launch, marked stale until refreshed).
@MainActor
final class AIUsageStore: ObservableObject {
    @Published private(set) var states: [AIProviderID: ProviderState] = [:]
    @Published var settings = AIUsageSettings() {
        didSet {
            guard settings != oldValue else { return }
            mirror.value = settings
            if let defaults { settings.save(to: defaults) }
            onSettingsChange?(oldValue, settings)
            onChange?()
        }
    }
    /// The provider whose details are open under the tiles; survives the page closing.
    @Published var selected: AIProviderID? {
        didSet { if selected != oldValue { onChange?() } }
    }
    @Published var showingResets = false {
        didSet { if showingResets != oldValue { onChange?() } }
    }
    @Published var due = [ResetEvent]()
    @Published private(set) var hasSavedCursorCookie = false
    /// True while XNotch waits for the user to finish signing in to Cursor in their browser.
    @Published var isSigningInToCursor = false
    /// What Claude Code and Codex send their requests to: the provider, a CLIProxyAPI hub, another proxy.
    @Published private(set) var proxyRoutes: [AIProviderID: ProxyRoute] = [:]
    /// How many logins the connected hub holds per provider.
    @Published private(set) var hubInventory: [AIProviderID: Int] = [:]
    /// macOS reports no usable network path. A Wi-Fi that's up but goes nowhere still counts as online.
    @Published private(set) var isOffline = false {
        didSet { if isOffline != oldValue { onChange?() } }
    }

    let mirror = SettingsMirror()
    var onSettingsChange: ((AIUsageSettings, AIUsageSettings) -> Void)?
    /// Called after anything that can change the page's height or badge.
    var onChange: (() -> Void)?

    private var defaults: UserDefaults?
    /// What defaults hold, so a reading that only moved its timestamp waits for quit.
    private var saved: [ProviderUsageSnapshot] = []
    private var quitObserver: NSObjectProtocol?

    func load(defaults: UserDefaults) {
        self.defaults = defaults
        quitObserver = quitObserver ?? NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.persist(dated: true) }
        }
        let loaded = AIUsageSettings.load(from: defaults)
        let callback = onSettingsChange
        onSettingsChange = nil
        settings = loaded
        mirror.value = loaded
        onSettingsChange = callback
        var restored: [AIProviderID: ProviderState] = [:]
        saved = []
        if let data = defaults.data(forKey: AIUsageSettings.Keys.snapshots),
           let snapshots = try? JSONDecoder().decode([ProviderUsageSnapshot].self, from: data) {
            saved = snapshots
            for snapshot in snapshots {
                if snapshot.provider == .antigravity && snapshot.source == .cliProxyHub { continue }
                restored[snapshot.provider] = ProviderState(status: .stale, snapshot: snapshot,
                                                            message: "Last reading, from before XNotch restarted.")
            }
        }
        states = restored
    }

    func state(for id: AIProviderID) -> ProviderState {
        states[id] ?? ProviderState()
    }

    var visibleProviders: [AIProviderID] {
        AIProviderID.allCases.filter(settings.isEnabled)
    }

    /// What the notch shows: switched-on subscriptions with a reading, in the user's order. Setting one up
    /// happens in Settings.
    var connectedProviders: [AIProviderID] {
        settings.layout.arranged(visibleProviders.filter { states[$0]?.snapshot != nil })
    }

    /// The page's tiles, packed the way the user arranged them.
    var grid: BentoGrid {
        BentoGrid(connectedProviders.map { ($0, settings.layout.size(of: $0)) })
    }

    /// Whether a switched-on subscription is still being read for the first time.
    var isLoadingFirstReading: Bool {
        visibleProviders.contains { states[$0]?.snapshot == nil && states[$0]?.status == .loading }
    }

    /// Why the notch has no tiles, so a dropped connection never reads as "nothing set up".
    enum EmptyReason: Equatable {
        case loading
        /// No network at all.
        case offline
        /// Online, but these couldn't be reached or answered nonsense: a Wi-Fi sign-in page, a dead
        /// connection, a hub that's down.
        case unreachable([AIProviderID])
        /// Asked too often; they'll be asked again once the wait is over.
        case waiting([AIProviderID])
        /// Set up, but each needs something only Settings can fix: a sign-in, Keychain access.
        case needsAttention([AIProviderID])
        case notSetUp
    }

    /// Nil while there are tiles to show.
    var emptyReason: EmptyReason? {
        guard connectedProviders.isEmpty else { return nil }
        let unread = visibleProviders.filter { states[$0]?.snapshot == nil }
        func having(_ match: (ProviderStatus) -> Bool) -> [AIProviderID] {
            unread.filter { match(state(for: $0).status) }
        }
        let setUp = having { $0 != .notConnected }
        if isOffline, !setUp.isEmpty { return .offline }
        let unreachable = having { $0 == .unavailable || $0 == .error }
        if !unreachable.isEmpty { return .unreachable(unreachable) }
        if isLoadingFirstReading { return .loading }
        let blocked = having { $0 == .unauthorized || $0 == .needsKeychainAccess }
        if !blocked.isEmpty { return .needsAttention(blocked) }
        let waiting = having { if case .rateLimited = $0 { true } else { false } }
        if !waiting.isEmpty { return .waiting(waiting) }
        return .notSetUp
    }

    /// Whether a retry is running for anything the notch can't show yet.
    var isRetrying: Bool {
        visibleProviders.contains { states[$0]?.snapshot == nil && states[$0]?.isRefreshing == true }
    }

    func setOffline(_ offline: Bool) {
        if isOffline != offline { isOffline = offline }
    }

    func setProxyRoute(_ route: ProxyRoute?, for id: AIProviderID) {
        if proxyRoutes[id] != route { proxyRoutes[id] = route }
    }

    func setHubInventory(_ inventory: [AIProviderID: Int]) {
        if hubInventory != inventory { hubInventory = inventory }
    }

    func setSavedCursorCookie(_ saved: Bool) {
        if hasSavedCursorCookie != saved { hasSavedCursorCookie = saved }
    }

    // MARK: Updates

    func beginRefresh(_ id: AIProviderID, at date: Date) {
        var state = state(for: id)
        state.isRefreshing = true
        state.lastAttempt = date
        // Only a first reading shows as loading: a retry keeps showing what went wrong until it's back.
        if state.snapshot == nil, state.status == .notConnected {
            state.status = .loading
        }
        states[id] = state
    }

    func endRefresh(_ id: AIProviderID) {
        guard states[id]?.isRefreshing == true else { return }
        states[id]?.isRefreshing = false
        if states[id]?.status == .loading { states[id]?.status = states[id]?.snapshot == nil ? .notConnected : .stale }
    }

    func apply(_ snapshot: ProviderUsageSnapshot) {
        var state = state(for: snapshot.provider)
        // A different account replaces the old reading outright; nothing is merged across accounts.
        state.snapshot = snapshot
        state.status = .fresh
        state.message = nil
        state.isRefreshing = false
        update(snapshot.provider, to: state)
    }

    func apply(_ failure: ProviderFailure, for id: AIProviderID) {
        var state = state(for: id)
        state.isRefreshing = false
        state.message = failure.message
        // Keep the last reading only when it provably belongs to the same login, with its original timestamp.
        if let previous = state.snapshot, !Self.belongsToSameLogin(previous, failure) {
            state.snapshot = nil
        }
        let hasReading = state.snapshot != nil
        switch failure.kind {
        case .notConnected:
            state.snapshot = nil
            state.status = .notConnected
        case .needsKeychainAccess:
            state.status = .needsKeychainAccess
        case .unauthorized:
            state.status = .unauthorized
        case let .rateLimited(retryAfter):
            state.status = .rateLimited(until: retryAfter)
        case .unavailable:
            state.status = hasReading ? .stale : .unavailable
        case .invalidResponse:
            state.status = .error
        }
        update(id, to: state)
    }

    /// A disabled provider forgets its reading and is left alone.
    func clear(_ id: AIProviderID) {
        states[id] = nil
        if selected == id { selected = nil }
        persist()
        onChange?()
    }

    static func belongsToSameLogin(_ snapshot: ProviderUsageSnapshot, _ failure: ProviderFailure) -> Bool {
        if let key = failure.accountKey { return key == snapshot.accountKey }
        if let fingerprint = failure.credentialFingerprint { return fingerprint == snapshot.credentialFingerprint }
        return false
    }

    private func update(_ id: AIProviderID, to state: ProviderState) {
        states[id] = state
        persist()
        onChange?()
    }

    // MARK: Derived

    /// Providers with a core window at 90% or more, for the optional page badge.
    var nearLimitCount: Int {
        visibleProviders.filter { id in
            state(for: id).snapshot?.coreWindows.contains { ($0.displayUsed ?? 0) >= 90 } ?? false
        }.count
    }

    var badge: Int? {
        guard settings.badgesNearLimit else { return nil }
        let count = nearLimitCount
        return count > 0 ? count : nil
    }

    /// Each write rewrites the whole plist, so a newer `refreshedAt` alone is only written when `dated`.
    private func persist(dated: Bool = false) {
        guard let defaults else { return }
        let snapshots = AIProviderID.allCases.compactMap { states[$0]?.snapshot?.cacheable }
        guard snapshots != saved, dated || snapshots.map(\.undated) != saved.map(\.undated) else { return }
        if let data = try? JSONEncoder().encode(snapshots) {
            defaults.set(data, forKey: AIUsageSettings.Keys.snapshots)
            saved = snapshots
        }
    }
}

private extension ProviderUsageSnapshot {
    var undated: ProviderUsageSnapshot {
        var copy = self
        copy.refreshedAt = .distantPast
        return copy
    }
}
