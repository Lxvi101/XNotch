import SwiftUI
import XNotchKit

/// A provider at a glance, in the size the user gave its tile: its name and its tightest limits as big
/// numbers, each with a bar and the time to its reset (the local reset time while hovered). Today's share
/// of a weekly limit marks that limit's bar, and takes a free lane when there is one. Click for details.
/// Only connected subscriptions get a tile: setting one up happens in Settings, never in the notch.
struct ProviderTile: View {
    struct Actions {
        var select: () -> Void
        var refresh: () -> Void
        var refreshAll: () -> Void
    }

    /// The page's tile area: two rows of cells.
    static let height: CGFloat = 152

    let provider: AIProviderID
    let state: ProviderState
    let size: TileSize
    let showsRemaining: Bool
    let showsTodayPace: Bool
    let now: Date
    let namespace: Namespace.ID
    let actions: Actions

    var body: some View {
        NotchHoverReader { hovered in
            TileFace(provider: provider, state: state, size: size, showsRemaining: showsRemaining,
                     showsTodayPace: showsTodayPace, now: now, hovered: hovered)
                .background {
                    RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous)
                        .fill(.white.opacity(hovered ? 0.09 : 0.06))
                        .matchedGeometryEffect(id: provider, in: namespace)
                }
                .contentShape(RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous))
                .onTapGesture(perform: actions.select)
                .scaleEffect(hovered ? 1.015 : 1)
                .animation(KitMotion.content, value: hovered)
        }
        .notchContextMenu {
            [.action("Refresh", symbol: "arrow.clockwise", handler: actions.refresh),
             .action("Refresh All", symbol: "arrow.triangle.2.circlepath", handler: actions.refreshAll)]
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(provider.displayName)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Show details", actions.select)
    }
}

/// What a tile shows, without any notch interaction, so Settings can draw the same tile in its preview.
struct TileFace: View {
    let provider: AIProviderID
    let state: ProviderState
    let size: TileSize
    let showsRemaining: Bool
    let showsTodayPace: Bool
    let now: Date
    var hovered = false

    private var tint: Color { Color(hex: provider.tintHex) ?? .white }

    /// The limits that fit: the glance ones first, then the rest.
    private func lanes(_ snapshot: ProviderUsageSnapshot, _ count: Int) -> [QuotaWindow] {
        Array((snapshot.coreWindows + snapshot.extraWindows).prefix(count))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Spacer(minLength: 0)
            if let snapshot = state.snapshot, !snapshot.windows.isEmpty {
                content(snapshot)
            } else {
                Text("–")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(KitStyle.tertiaryText)
            }
        }
        .padding(size.rows == 1 ? 9 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func content(_ snapshot: ProviderUsageSnapshot) -> some View {
        let pace = showsTodayPace ? snapshot.todayPace(at: now) : nil
        switch size {
        case .small:
            if let window = lanes(snapshot, 1).first {
                CompactGlance(window: window, pace: showsTodayPace && window.isCore ? TodayPace(window: window, now: now) : nil,
                              showsRemaining: showsRemaining, showsResetTime: hovered, now: now)
            }
        case .wide:
            HStack(alignment: .bottom, spacing: 12) {
                ForEach(lanes(snapshot, 2)) { window in
                    CompactGlance(window: window, pace: showsTodayPace && window.isCore ? TodayPace(window: window, now: now) : nil,
                                  showsRemaining: showsRemaining, showsResetTime: hovered, now: now)
                }
            }
        case .tall:
            let windows = Array(snapshot.coreWindows.prefix(2)).nonEmptyOr(lanes(snapshot, 2))
            VStack(alignment: .leading, spacing: 10) {
                if let pace, windows.count < 2 {
                    TodayGlance(pace: pace, showsResetTime: hovered, now: now)
                }
                ForEach(windows) { window in
                    WindowGlance(window: window, pace: showsTodayPace && window.isCore ? TodayPace(window: window, now: now) : nil,
                                 showsRemaining: showsRemaining, showsResetTime: hovered, now: now)
                }
            }
        case .large:
            let windows = lanes(snapshot, 4)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], alignment: .leading, spacing: 10) {
                if let pace, windows.count < 4 {
                    TodayGlance(pace: pace, showsResetTime: hovered, now: now)
                }
                ForEach(windows) { window in
                    WindowGlance(window: window, pace: showsTodayPace && window.isCore ? TodayPace(window: window, now: now) : nil,
                                 showsRemaining: showsRemaining, showsResetTime: hovered, now: now)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: provider.symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(provider.displayName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(state.snapshot == nil ? KitStyle.tertiaryText : KitStyle.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            if state.snapshot != nil, let color = Palette.status(state.status) {
                Circle().fill(color).frame(width: 6, height: 6)
                    .accessibilityLabel(state.message ?? "Not up to date")
            }
        }
        .frame(height: 16)
    }
}

private extension Array {
    func nonEmptyOr(_ other: [Element]) -> [Element] { isEmpty ? other : self }
}

/// One limit for a one-row tile: the number, its name and reset stacked beside it, and a bar.
private struct CompactGlance: View {
    let window: QuotaWindow
    let pace: TodayPace?
    let showsRemaining: Bool
    let showsResetTime: Bool
    let now: Date

    var body: some View {
        let shown = showsRemaining ? window.displayRemaining : window.displayUsed
        let label = window.shortLabel ?? window.label
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 4) {
                Text(UsageFormat.percent(shown))
                    .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(shown == nil ? KitStyle.tertiaryText : KitStyle.primaryText)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(showsRemaining ? "\(label) left" : label)
                    if let resetsAt = window.resetsAt {
                        Text(resetsAt <= now ? "now" : showsResetTime ? UsageFormat.resetTime(resetsAt, now: now)
                             : UsageFormat.countdown(to: resetsAt, from: now))
                            .contentTransition(.numericText())
                    } else if let detail = window.detail {
                        Text(detail)
                    }
                }
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(KitStyle.tertiaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }
            .frame(height: 24)
            UsageBar(fraction: shown.map { $0 / 100 }, marker: pace?.marker(showsRemaining: showsRemaining),
                     color: Palette.fill(usedPercent: window.displayUsed))
                .frame(height: 3)
        }
        .animation(KitMotion.content, value: showsResetTime)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.label)
        .accessibilityValue(WindowAccessibility.value(window, showsRemaining: showsRemaining, now: now))
    }
}


/// "54%", a bar, and the reset: the countdown, or the local time while hovered.
private struct GlanceLane: View {
    let percent: Double?
    let label: String
    let fraction: Double?
    var marker: Double?
    let color: Color
    let resetsAt: Date?
    var detail: String?
    var paceNote: String?
    let showsResetTime: Bool
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(UsageFormat.percent(percent))
                    .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(percent == nil ? KitStyle.tertiaryText : KitStyle.primaryText)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(KitStyle.tertiaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            UsageBar(fraction: fraction, marker: marker, color: color)
                .frame(height: 3)
            HStack(spacing: 3) {
                if let resetsAt {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 7.5, weight: .bold))
                    Text(resetsAt <= now ? "now" : showsResetTime ? UsageFormat.resetTime(resetsAt, now: now)
                         : UsageFormat.countdown(to: resetsAt, from: now))
                        .contentTransition(.numericText())
                } else if let detail {
                    Text(detail)
                }
                if let paceNote, !showsResetTime {
                    Spacer(minLength: 2)
                    Text(paceNote).minimumScaleFactor(0.75).foregroundStyle(KitStyle.secondaryText)
                }
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(KitStyle.tertiaryText)
            .lineLimit(1)
            .frame(height: 12)
        }
        .animation(KitMotion.content, value: showsResetTime)
    }
}

private struct WindowGlance: View {
    let window: QuotaWindow
    let pace: TodayPace?
    let showsRemaining: Bool
    let showsResetTime: Bool
    let now: Date

    var body: some View {
        let shown = showsRemaining ? window.displayRemaining : window.displayUsed
        let label = window.shortLabel ?? window.label
        GlanceLane(percent: shown, label: showsRemaining ? "\(label) left" : label, fraction: shown.map { $0 / 100 },
                   marker: pace?.marker(showsRemaining: showsRemaining), color: Palette.fill(usedPercent: window.displayUsed),
                   resetsAt: window.resetsAt, detail: window.detail,
                   paceNote: window.shortLabel == nil ? nil : pace.map {
                       $0.over > 0 ? "\(UsageFormat.percent($0.over)) over" : "\(UsageFormat.percent($0.left)) left today"
                   }, showsResetTime: showsResetTime, now: now)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(window.label)
            .accessibilityValue([WindowAccessibility.value(window, showsRemaining: showsRemaining, now: now),
                                 pace.map(WindowAccessibility.value)].compactMap { $0 }.joined(separator: ", "))
    }
}

/// What's left of today's share of the week, draining from the whole allowance to nothing.
private struct TodayGlance: View {
    let pace: TodayPace
    let showsResetTime: Bool
    let now: Date

    var body: some View {
        GlanceLane(percent: pace.over > 0 ? pace.over : pace.left, label: pace.over > 0 ? "over today" : "Today left",
                   fraction: pace.left / pace.allowance, color: Palette.fill(usedPercent: pace.used / pace.allowance * 100),
                   resetsAt: pace.dayEndsAt, showsResetTime: showsResetTime, now: now)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Today")
            .accessibilityValue(WindowAccessibility.value(pace))
    }
}

/// Everything else about the open tile's provider: plan, every window with its local reset time,
/// spend and credits, and what's wrong when something is.
struct ProviderDetails: View {
    static let padding: CGFloat = 12
    static let headerHeight: CGFloat = 20
    static let messageHeight: CGFloat = 28
    static let rowHeight: CGFloat = 18
    static let rowSpacing: CGFloat = 5
    static let sectionSpacing: CGFloat = 10

    let provider: AIProviderID
    let state: ProviderState
    let settings: AIUsageSettings
    let now: Date
    let namespace: Namespace.ID
    let actions: ProviderTile.Actions

    @MainActor
    static func height(state: ProviderState, settings: AIUsageSettings) -> CGFloat {
        var height = 2 * padding + headerHeight
        if showsMessage(state) { height += sectionSpacing + messageHeight }
        let rows = rows(state.snapshot, showsTodayPace: settings.showsTodayPace).count
        if rows > 0 { height += sectionSpacing + CGFloat(rows) * rowHeight + CGFloat(rows - 1) * rowSpacing }
        return height
    }

    private static func showsMessage(_ state: ProviderState) -> Bool {
        state.status != .fresh && state.message != nil
    }

    enum Row: Identifiable {
        case window(QuotaWindow)
        case today(TodayPace)
        case spend(SpendLine)
        case value(id: String, label: String, value: String, trailing: String?)

        var id: String {
            switch self {
            case let .window(window): "w.\(window.id)"
            case let .today(pace): "t.\(pace.windowID)"
            case let .spend(line): "s.\(line.id)"
            case let .value(id, _, _, _): "v.\(id)"
            }
        }
    }

    static func rows(_ snapshot: ProviderUsageSnapshot?, showsTodayPace: Bool = false, now: Date = Date()) -> [Row] {
        guard let snapshot else { return [] }
        var rows = [Row]()
        for window in snapshot.windows {
            if showsTodayPace, window.isCore, let pace = TodayPace(window: window, now: now) {
                rows.append(.today(pace))
            }
            rows.append(.window(window))
        }
        rows += (snapshot.spending?.lines ?? []).map(Row.spend)
        if let credits = snapshot.credits {
            if credits.isUnlimited {
                rows.append(.value(id: "credits", label: "Credits", value: "Unlimited", trailing: nil))
            } else if let balance = credits.balance {
                let value = credits.balanceUnit == "USD" ? Money.format(balance, "USD")
                    : balance.formatted(.number.precision(.fractionLength(0...2)))
                rows.append(.value(id: "credits", label: "Credits", value: value, trailing: nil))
            }
            for event in ResetEvent.events(snapshot, now: now) where event.kind == .saved {
                rows.append(.value(id: event.id, label: event.account ?? "Saved reset",
                                   value: event.account == nil ? "1" : "1 reset",
                                   trailing: event.date.map(UsageFormat.fullResetTime) ?? "No expiry reported"))
            }
        }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.sectionSpacing) {
            header
            // Scrolls only when there's more than the notch can show.
            ViewThatFits(in: .vertical) {
                details
                ScrollView(.vertical, showsIndicators: false) { details }
            }
        }
        .padding(Self.padding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous)
                .fill(KitStyle.fill)
                .matchedGeometryEffect(id: provider, in: namespace)
        }
        .notchContextMenu {
            [.action("Back", symbol: "chevron.left", handler: actions.select),
             .action("Refresh", symbol: "arrow.clockwise", handler: actions.refresh)]
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: Self.sectionSpacing) {
            if Self.showsMessage(state), let message = state.message {
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.caution)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: Self.messageHeight, maxHeight: Self.messageHeight, alignment: .topLeading)
            }
            let rows = Self.rows(state.snapshot, showsTodayPace: settings.showsTodayPace, now: now)

            if !rows.isEmpty {
                VStack(spacing: Self.rowSpacing) {
                    ForEach(rows) { row in
                        DetailRow(row: row, showsPace: settings.showsTodayPace, showsRemaining: settings.showsRemaining, now: now)
                            .frame(height: Self.rowHeight)
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            BackButton(action: actions.select)
            Image(systemName: provider.symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color(hex: provider.tintHex) ?? .white)
                .accessibilityHidden(true)
            Text(provider.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(KitStyle.primaryText)
            if let plan = state.snapshot?.planLabel {
                Text(plan)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(KitStyle.secondaryText)
                    .padding(.horizontal, 6)
                    .frame(height: 17)
                    .background(Capsule().fill(KitStyle.hoverFill))
            }
            if settings.showsAccountLabels, let account = state.snapshot?.accountLabel {
                Text(account)
                    .font(.system(size: 10))
                    .foregroundStyle(KitStyle.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let snapshot = state.snapshot {
                Text(UsageFormat.age(of: snapshot.refreshedAt, now: now))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(KitStyle.tertiaryText)
                    .help(snapshot.source.label)
            }
            RefreshButton(isRefreshing: state.isRefreshing, action: actions.refresh)
        }
        .frame(height: Self.headerHeight)
    }
}

private struct DetailRow: View {
    let row: ProviderDetails.Row
    let showsPace: Bool
    let showsRemaining: Bool
    let now: Date

    var body: some View {
        HStack(spacing: 8) {
            switch row {
            case let .window(window):
                let pace = showsPace && window.isCore ? TodayPace(window: window, now: now) : nil
                label(window.label)
                let shown = showsRemaining ? window.displayRemaining : window.displayUsed
                UsageBar(fraction: shown.map { $0 / 100 },
                         marker: pace?.windowID == window.id ? pace?.marker(showsRemaining: showsRemaining) : nil,
                         color: Palette.fill(usedPercent: window.displayUsed))
                    .frame(height: 3)
                value(UsageFormat.percent(shown)).frame(width: 44, alignment: .trailing)
                trailing(window.resetsAt.map { $0 <= now ? "now" : UsageFormat.resetTime($0, now: now) } ?? window.detail ?? "")
            case let .today(pace):
                label("Today left")
                UsageBar(fraction: pace.left / pace.allowance, color: Palette.fill(usedPercent: pace.used / pace.allowance * 100))
                    .frame(height: 3)
                value(UsageFormat.percent(pace.left)).frame(width: 44, alignment: .trailing)
                trailing(pace.over > 0 ? "\(UsageFormat.percent(pace.over)) over" : "to \(UsageFormat.percent(pace.allowance))")
            case let .spend(line):
                label(line.label)
                let used = Money.format(line.used, line.currencyCode)
                value(line.limit.map { "\(used) of \(Money.format($0, line.currencyCode))" } ?? used)
                Spacer(minLength: 0)
                trailing(line.resetsAt.map { UsageFormat.resetTime($0, now: now) } ?? "")
            case let .value(_, title, text, extra):
                label(title)
                value(text)
                Spacer(minLength: 0)
                trailing(extra ?? "")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(KitStyle.secondaryText)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 104, alignment: .leading)
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(KitStyle.primaryText)
            .lineLimit(1)
    }

    private func trailing(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(KitStyle.tertiaryText)
            .lineLimit(1)
            .frame(width: 78, alignment: .trailing)
    }
}

enum WindowAccessibility {
    static func value(_ window: QuotaWindow, showsRemaining: Bool, now: Date) -> String {
        var parts: [String] = []
        if let used = window.displayUsed {
            parts.append(showsRemaining ? "\(Int((100 - used).rounded())) percent remaining" : "\(Int(used.rounded())) percent used")
        } else {
            parts.append("usage unknown")
        }
        if let resetsAt = window.resetsAt, resetsAt > now {
            parts.append("resets in \(UsageFormat.countdown(to: resetsAt, from: now)), \(UsageFormat.fullResetTime(resetsAt))")
        }
        if let detail = window.detail { parts.append(detail) }
        return parts.joined(separator: ", ")
    }

    static func value(_ pace: TodayPace) -> String {
        let allowance = "today's allowance is \(Int(pace.allowance.rounded())) percent of the week"
        return pace.over > 0 ? "\(Int(pace.over.rounded())) percent over, \(allowance)"
            : "\(Int(pace.left.rounded())) percent left, \(allowance)"
    }
}

enum Palette {
    static let caution = Color(red: 1, green: 0.74, blue: 0.3)
    static let critical = Color(red: 1, green: 0.39, blue: 0.36)

    /// White until a quota runs low: colour only ever means "careful".
    static func fill(usedPercent: Double?) -> Color {
        guard let used = usedPercent else { return .white.opacity(0.8) }
        if used >= 90 { return critical }
        if used >= 75 { return caution }
        return .white.opacity(0.8)
    }

    /// The dot on a tile whose reading isn't current.
    static func status(_ status: ProviderStatus) -> Color? {
        switch status {
        case .fresh, .loading, .notConnected: nil
        case .error: critical
        default: caution
        }
    }
}

struct UsageBar: View {
    /// 0…1, or nil when unknown (drawn as an empty, dashed track).
    let fraction: Double?
    /// 0…1, a tick standing out from the bar.
    var marker: Double?
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                if let fraction {
                    Capsule()
                        .fill(color)
                        .frame(width: max(fraction > 0 ? 3 : 0, proxy.size.width * min(1, max(0, fraction))))
                } else {
                    Capsule().strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
            }
            .overlay(alignment: .leading) {
                if let marker {
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 2, height: proxy.size.height + 5)
                        .offset(x: min(proxy.size.width - 2, max(0, proxy.size.width * marker - 1)))
                }
            }
        }
        .animation(reduceMotion ? nil : KitMotion.content, value: fraction)
    }
}

private struct BackButton: View {
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            Button(action: action) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(hovered ? 0.95 : 0.6))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.white.opacity(hovered ? 0.14 : 0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .animation(KitMotion.content, value: hovered)
            .accessibilityLabel("Back")
        }
    }
}

private struct RefreshButton: View {
    let isRefreshing: Bool
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            Button(action: action) {
                Group {
                    if isRefreshing {
                        ProgressView().controlSize(.mini).scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold))
                    }
                }
                .foregroundStyle(.white.opacity(hovered ? 0.9 : 0.5))
                .frame(width: 20, height: 20)
                .background(Circle().fill(.white.opacity(hovered ? 0.1 : 0)))
                .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .animation(KitMotion.content, value: hovered)
            .accessibilityLabel("Refresh")
        }
    }
}
