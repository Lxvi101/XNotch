import SwiftUI
import UserNotifications
import XNotchKit

struct ResetViews: View {
    @ObservedObject var store: AIUsageStore
    let now: Date
    let acknowledge: (ResetEvent) -> Void

    var body: some View {
        let events = store.events(now: now)
        let saved = events.filter { $0.kind == .saved }
        let due = store.due.filter { ($0.date ?? .distantPast) > now }
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Button {
                    withAnimation(KitMotion.content) { store.showingResets.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: store.showingResets ? "chevron.left" : "clock.arrow.circlepath")
                        if let first = due.first, let date = first.date {
                            Text(first.name + " · " + first.detail).lineLimit(1).minimumScaleFactor(0.8)
                            Spacer(minLength: 2)
                            Text(UsageFormat.countdown(to: date, from: now)).monospacedDigit()
                            if due.count > 1 { Text("+\(due.count - 1)") }
                        } else {
                            Text("Upcoming resets")
                            Spacer()
                            if !saved.isEmpty {
                                Label("\(saved.count) saved", systemImage: "ticket.fill").foregroundStyle(Palette.caution)
                            } else if let next = events.first, let date = next.date {
                                Text(next.name + " · " + UsageFormat.countdown(to: date, from: now))
                                    .foregroundStyle(KitStyle.secondaryText)
                            }
                            if !store.showingResets { Image(systemName: "chevron.right") }
                        }
                    }.frame(maxWidth: .infinity).contentShape(Rectangle())
                }
                if let first = due.first {
                    Button("Got it") { acknowledge(first) }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.white.opacity(0.13), in: Capsule())
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(due.isEmpty ? KitStyle.primaryText : Palette.caution)
            .padding(.horizontal, 10).frame(height: 32)
            .background(due.isEmpty ? KitStyle.fill : Palette.caution.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))
            if store.showingResets {
                ScrollView {
                    VStack(spacing: 4) {
                        if events.isEmpty { Text("No upcoming resets reported.").padding() }
                        ForEach(events) { event in
                            HStack(spacing: 8) {
                                Image(systemName: event.kind == .saved ? "ticket.fill" : event.provider.symbol)
                                    .foregroundStyle(event.kind == .saved ? Palette.caution : Color(hex: event.provider.tintHex) ?? .white)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(event.name + (store.state(for: event.provider).status == .fresh ? "" : " · Cached")).fontWeight(.semibold)
                                    Text(event.date == nil ? "Saved reset" : event.detail).foregroundStyle(KitStyle.secondaryText)
                                }
                                Spacer(minLength: 2)
                                VStack(alignment: .trailing, spacing: 2) {
                                    if let date = event.date {
                                        Text(UsageFormat.fullResetTime(date))
                                        Text(UsageFormat.countdown(to: date, from: now)).foregroundStyle(KitStyle.secondaryText)
                                    } else { Text("No expiry reported") }
                                }.monospacedDigit()
                                if due.first != event && due.contains(event) {
                                    Button("Got it") { acknowledge(event) }.foregroundStyle(Palette.caution)
                                }
                            }.lineLimit(1).minimumScaleFactor(0.75)
                             .padding(.horizontal, 9).frame(height: 38)
                             .background(KitStyle.fill, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }.font(.system(size: 11)).foregroundStyle(KitStyle.primaryText)
            }
        }.buttonStyle(.plain)
    }
}

struct ReminderPreferences: View {
    @ObservedObject var store: AIUsageStore
    @Binding var settings: ReminderSettings
    @State private var denied = false

    var body: some View {
        Section("Reminders") {
            Toggle("Show upcoming resets in the notch", isOn: $settings.overview)
            Toggle("Weekly limits", isOn: $settings.weekly)
            if settings.weekly {
                Stepper("At least \(settings.minimum)% unused", value: $settings.minimum, in: 0...100, step: 5)
            }
            Toggle("Session limits", isOn: $settings.session)
            Toggle("Saved reset expirations", isOn: $settings.saved)
                .disabled(!store.settings.showsExtras)
            if !store.settings.showsExtras {
                Text("Turn on model limits, credits and spend to include saved resets.").font(.caption)
            } else if settings.saved {
                Toggle("Also remind me a day before expiry", isOn: $settings.dayBefore)
            }
            Picker("Remind me", selection: $settings.minutes) {
                ForEach([15, 30, 60, 120, 360], id: \.self) { value in
                    Text(value < 60 ? "\(value) minutes before" : value == 60 ? "1 hour before" : "\(value / 60) hours before").tag(value)
                }
            }
            Toggle("Show in the closed notch", isOn: $settings.notch)
            if settings.notch { Toggle("Keep visible until acknowledged", isOn: $settings.persistent) }
            Toggle("macOS notifications", isOn: $settings.notifications)
                .onChange(of: settings.notifications) { _, enabled in
                    if enabled {
                        Task {
                            denied = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) != true
                            if denied { settings.notifications = false }
                        }
                    }
                }
            if denied { Text("Allow notifications for XNotch in System Settings.").font(.caption) }
            if settings.weekly || settings.session || settings.saved {
                if !settings.notch && !settings.notifications {
                    Text("Choose the closed notch or macOS notifications to receive reminders.").font(.caption)
                }
                DisclosureGroup("Providers and accounts") {
                    ForEach(store.visibleProviders) { provider in
                        Toggle(provider.displayName, isOn: included(provider.rawValue))
                        if !settings.muted.contains(provider.rawValue) {
                            ForEach(store.state(for: provider).snapshot?.coreWindows ?? []) { window in
                                if let key = window.ownerKey, let name = window.ownerLabel {
                                    Toggle(name, isOn: included(key)).padding(.leading, 14)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func included(_ key: String) -> Binding<Bool> {
        Binding(get: { !settings.muted.contains(key) }, set: {
            if $0 { settings.muted.remove(key) } else { settings.muted.insert(key) }
        })
    }
}
