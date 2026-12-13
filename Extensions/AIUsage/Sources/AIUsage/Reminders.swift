import Foundation
import UserNotifications
import XNotchKit

struct ResetCredit: Codable, Equatable, Sendable {
    var expiry: Date?
    var ownerKey: String?
    var ownerLabel: String?
}

struct ReminderSettings: Codable, Equatable, Sendable {
    var overview = true
    var weekly = false
    var session = false
    var saved = false
    var notch = false
    var notifications = false
    var persistent = true
    var minutes = 60
    var dayBefore = true
    var minimum = 10
    var muted = Set<String>()
}

struct ResetEvent: Identifiable, Equatable {
    enum Kind { case weekly, session, saved, other }
    let provider: AIProviderID
    let owner: String
    let account: String?
    let kind: Kind
    let label: String
    let date: Date?
    let remaining: Double?
    let key: String

    var id: String { Hashing.key(provider.rawValue, owner, key, String(Int(date?.timeIntervalSince1970 ?? 0))) }
    var name: String { (provider == .claude ? "Claude" : provider.displayName) + (account.map { " · " + $0 } ?? "") }
    var compactTitle: String {
        let short = provider == .claude ? "Claude" : provider.displayName
        return short + (account.map { " " + $0.replacingOccurrences(of: "Account ", with: "") } ?? "")
    }

    var detail: String {
        if kind == .saved { return "Saved reset expires" }
        return label + " resets" + (remaining.map { " · " + UsageFormat.percent($0) + " left" } ?? "")
    }

    static func events(_ snapshot: ProviderUsageSnapshot, now: Date) -> [Self] {
        var result = snapshot.windows.compactMap { window -> Self? in
            guard let date = window.resetsAt, date > now else { return nil }
            let kind: Kind = window.windowSeconds == TodayPace.week ? .weekly :
                window.windowSeconds == 18000 ? .session : .other
            let label = window.ownerLabel.map { window.label.replacingOccurrences(of: " · " + $0, with: "") } ?? window.label
            return Self(provider: snapshot.provider, owner: window.ownerKey ?? snapshot.accountKey,
                        account: window.ownerLabel, kind: kind, label: label, date: date,
                        remaining: window.displayRemaining, key: window.id)
        }
        var counts = [String: Int]()
        for credit in snapshot.credits?.availableCredits ?? [] {
            if let date = credit.expiry, date <= now { continue }
            let owner = credit.ownerKey ?? snapshot.accountKey
            let group = owner + String(credit.expiry?.timeIntervalSince1970 ?? 0)
            let ordinal = counts[group, default: 0] + 1
            counts[group] = ordinal
            result.append(Self(provider: snapshot.provider, owner: owner, account: credit.ownerLabel, kind: .saved,
                               label: "Saved reset", date: credit.expiry, remaining: nil, key: "credit-\(ordinal)"))
        }
        return result
    }

    func stage(_ settings: ReminderSettings, now: Date) -> String? {
        guard let date, date > now, !settings.muted.contains(provider.rawValue),
              !settings.muted.contains(owner) else { return nil }
        switch kind {
        case .weekly: guard settings.weekly, let remaining, remaining >= Double(settings.minimum) else { return nil }
        case .session: guard settings.session else { return nil }
        case .saved: guard settings.saved else { return nil }
        case .other: return nil
        }
        let seconds = date.timeIntervalSince(now)
        if seconds <= Double(settings.minutes) * 60 { return "soon" }
        if kind == .saved, settings.dayBefore, seconds <= 86400 { return "day" }
        return nil
    }
}

extension AIUsageStore {
    func events(now: Date, freshOnly: Bool = false) -> [ResetEvent] {
        connectedProviders.flatMap { provider -> [ResetEvent] in
            let state = state(for: provider)
            guard let snapshot = state.snapshot, !freshOnly || state.status == .fresh else { return [] }
            return ResetEvent.events(snapshot, now: now)
        }.sorted { ($0.date ?? .distantFuture, $0.id) < ($1.date ?? .distantFuture, $1.id) }
    }
}

@MainActor
final class ReminderController {
    private let store: AIUsageStore
    private let host: ExtensionHost
    private var timer: Task<Void, Never>?
    private var last: NotchAlert?
    private var history: [String: Date]
    private static let historyKey = "resetHistory.v1"

    init(store: AIUsageStore, host: ExtensionHost) {
        self.store = store
        self.host = host
        history = host.storage.defaults.dictionary(forKey: Self.historyKey) as? [String: Date] ?? [:]
    }

    func stop() {
        timer?.cancel()
        if last != nil { (host.notch as? NotchActivityShowing)?.endActivity() }
        last = nil
    }

    func acknowledge(_ event: ResetEvent) {
        history[event.id] = event.date
        host.storage.defaults.set(history, forKey: Self.historyKey)
        update()
    }

    func update(now: Date = Date()) {
        timer?.cancel()
        let settings = store.settings.reminders
        let previous = history
        history = history.filter { $0.value > now }
        var due = [ResetEvent]()
        if (settings.notch || settings.notifications) && (settings.weekly || settings.session || settings.saved) {
            for event in store.events(now: now, freshOnly: true) {
                guard history[event.id] == nil, let stage = event.stage(settings, now: now),
                      let date = event.date else { continue }
                let key = event.id + stage
                let alert = NotchAlert(symbol: event.kind == .saved ? "ticket.fill" : "clock.arrow.circlepath",
                                       tint: "#FFB340", title: event.compactTitle,
                                       value: UsageFormat.countdown(to: date, from: now), page: AIUsageExtension.pageID)
                if settings.notch && settings.persistent { due.append(event) }
                if settings.notch && !settings.persistent && history[key + "flash"] == nil {
                    host.notch.showAlert(alert)
                    history[key + "flash"] = date
                }
                if settings.notifications && history[key + "push"] == nil {
                    let content = UNMutableNotificationContent()
                    content.title = event.name + " · " + date.formatted(date: .abbreviated, time: .shortened)
                    content.body = event.detail + " · " + alert.value
                    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: content, trigger: nil),
                                                           withCompletionHandler: nil)
                    history[key + "push"] = date
                }
            }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.update()
            }
        }
        if previous != history { host.storage.defaults.set(history, forKey: Self.historyKey) }
        if store.due != due { store.due = due }
        let activity = host.notch as? NotchActivityShowing
        if let event = due.first, let date = event.date {
            let alert = NotchAlert(symbol: event.kind == .saved ? "ticket.fill" : "clock.arrow.circlepath",
                                   tint: "#FFB340", title: event.compactTitle,
                                   value: UsageFormat.countdown(to: date, from: now), page: AIUsageExtension.pageID)
            if alert != last { activity?.showActivity(alert); last = alert }
        } else if last != nil {
            activity?.endActivity()
            last = nil
        }
    }
}
