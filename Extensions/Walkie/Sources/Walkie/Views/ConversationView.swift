import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XNotchKit

/// One conversation, filling the notch page: who, what was said, and a
/// one-line composer. Holding the mic or the face records right here; your
/// words form a bubble as you speak.
struct ConversationView: View {
    let store: WalkieStore
    let player: VoicePlayer
    let ui: WalkieUI
    let contact: Contact
    let isActive: Bool
    let onHoldBegan: () -> Void
    let onHoldEnded: (Bool) -> Void
    let onBack: () -> Void
    /// Where the face flies in from.
    var faces: Namespace.ID?

    private var accent: Color { Color(hex: FacePalette.tintHex(for: contact.box)) ?? .orange }

    /// Its parts read the store for themselves: who's around redraws the header,
    /// a new message the list, typing the composer, and nothing else.
    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(store: store, ui: ui, contact: contact, accent: accent, onHoldBegan: onHoldBegan,
                               onHoldEnded: onHoldEnded, onBack: onBack, faces: faces)
                .frame(height: 40)
            if !contact.accepted { requestBanner.padding(.bottom, 4) }
            MessageList(store: store, player: player, ui: ui, contact: contact, accent: accent)
                .frame(maxHeight: .infinity)
            ConversationComposer(store: store, ui: ui, contact: contact, accent: accent, onHoldBegan: onHoldBegan,
                                 onHoldEnded: onHoldEnded)
                .padding(.top, 6)
        }
        .padding(.bottom, 2)
        .background(ReadWhileOpen(store: store, box: contact.box, isActive: isActive))
    }

    private var requestBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.badge.plus").font(.system(size: 10, weight: .semibold))
            Text("\(contact.firstName) added you. Answer in Settings → Extensions → Walkie.")
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.6))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        .background(Capsule().fill(.white.opacity(0.06)))
    }
}

/// Keeps an open conversation read: what arrives while you look at it, and
/// what came while the notch was closed on it. Its own view, so an unread
/// count changing somewhere redraws only this.
private struct ReadWhileOpen: View {
    let store: WalkieStore
    let box: String
    let isActive: Bool

    var body: some View {
        Color.clear
            .onAppear { store.markRead(box) }
            .onChange(of: store.unread[box]) { _, _ in if isActive { store.markRead(box) } }
            .onChange(of: isActive) { _, active in if active { store.markRead(box) } }
    }
}

/// Back, their face (hold it to talk), their name and whether they're around.
private struct ConversationHeader: View {
    let store: WalkieStore
    let ui: WalkieUI
    let contact: Contact
    let accent: Color
    let onHoldBegan: () -> Void
    let onHoldEnded: (Bool) -> Void
    let onBack: () -> Void
    var faces: Namespace.ID?

    @State private var faceHolding = false

    private var isRecording: Bool { ui.recording == contact.box }

    var body: some View { header }

    private var header: some View {
        HStack(spacing: 8) {
            BackChevron(action: onBack)
            ZStack {
                if store.talking.contains(contact.box) {
                    TalkingRipples(color: accent)
                }
                if isRecording {
                    Circle().fill((ui.cancelArmed ? Color.red : accent).opacity(0.35)).scaleEffect(1.3).blur(radius: 3)
                }
                FaceImage(name: contact.name, seed: contact.box, avatar: contact.avatar)
                    .matchedFace(contact.box, in: faces)
            }
            .frame(width: 30, height: 30)
            .overlay(alignment: .bottomTrailing) {
                if store.online.contains(contact.box) {
                    Circle()
                        .fill(KitStyle.green)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(.black, lineWidth: 2))
                        .offset(x: 2, y: 2)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .scaleEffect(faceHolding ? 1.12 : 1)
            .animation(.smooth(duration: 0.3, extraBounce: 0.15), value: faceHolding)
            .contentShape(Circle())
            .modifier(HoldToTalkGesture(ui: ui, holding: $faceHolding, onHoldBegan: onHoldBegan, onHoldEnded: onHoldEnded,
                                        onClick: onBack))
            .help("Hold to talk to \(contact.firstName)")

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(contact.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Image(systemName: contact.verified ? "checkmark.seal.fill" : "lock.fill")
                        .font(.system(size: contact.verified ? 10 : 8, weight: .semibold))
                        .foregroundStyle(contact.verified ? accent : .white.opacity(0.3))
                        .help(contact.verified
                              ? "Keys checked. End-to-end encrypted with X-Wing (ML-KEM-768 + X25519), signed with ML-DSA-65 and Ed25519."
                              : "End-to-end encrypted. Compare safety numbers in Settings → Extensions → Walkie to check the keys.")
                }
                Text(statusText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                    .contentTransition(.interpolate)
                    .animation(KitMotion.content, value: statusText)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 2)
    }

    private var statusText: String {
        if isRecording { return ui.cancelArmed ? "Let go to throw it away" : "Listening…" }
        if store.talking.contains(contact.box) { return "Talking to you…" }
        if store.online.contains(contact.box) { return "Active now" }
        return "Gets it when they're back"
    }

    private var statusColor: Color {
        if isRecording { return ui.cancelArmed ? .red.opacity(0.9) : .white.opacity(0.75) }
        if store.talking.contains(contact.box) { return accent }
        return store.online.contains(contact.box) ? KitStyle.green.opacity(0.85) : .white.opacity(0.4)
    }
}

/// What was said, newest at the bottom, and your words forming as you speak.
private struct MessageList: View {
    let store: WalkieStore
    let player: VoicePlayer
    let ui: WalkieUI
    let contact: Contact
    let accent: Color

    private var items: [ChatItem] { store.chats[contact.box] ?? [] }
    private var isRecording: Bool { ui.recording == contact.box }

    var body: some View { messages }

    private var messages: some View {
        // Worked out once per update, not once per use.
        let rows = MessageRowModel.rows(for: items)
        let split = EagerRows.split(rows.count)
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    if rows.isEmpty && !isRecording {
                        emptyState
                    }
                    // History above the fold is built only once it's scrolled to:
                    // each drawn piece of a row is a view AppKit visits on every
                    // frame, and a full chat has thousands of them.
                    LazyVStack(spacing: 0) {
                        ForEach(rows[..<split]) { row in messageRow(row) }
                    }
                    // The newest are always built, so their real heights keep the
                    // bottom anchor exact.
                    ForEach(rows[split...]) { row in messageRow(row) }
                    if isRecording {
                        LiveNoteBubble(recorder: store.recorder, ui: ui, accent: accent,
                                       onGrow: { scrollToEnd(proxy) })
                            .padding(.top, rows.last?.item.fromMe == true ? 3 : 8)
                            .transition(.offset(y: 12).combined(with: .opacity)
                                .combined(with: .scale(scale: 0.85, anchor: .bottomTrailing)))
                    }
                    Color.clear.frame(height: 1).id(Self.end)
                }
                .padding(.horizontal, 2)
                .padding(.top, 8)
                .animation(.smooth(duration: 0.44, extraBounce: 0.06), value: rows.map(\.id))
                .animation(.smooth(duration: 0.4, extraBounce: 0.1), value: isRecording)
            }
            .defaultScrollAnchor(.bottom)
            // Older messages dissolve under the header instead of being cut by it.
            .mask(VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 26)
                Color.black
            })
            .onAppear {
                // Open on the newest message, after the first layout pass.
                for delay in [0.0, 0.08] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo(Self.end, anchor: .bottom) }
                }
            }
            .onChange(of: items.last?.id) { _, _ in scrollToEnd(proxy) }
            .onChange(of: isRecording) { _, _ in scrollToEnd(proxy) }
        }
    }

    private static let end = "end"

    private func messageRow(_ row: MessageRowModel) -> some View {
        // Equatable: a row redraws only when its own message changes.
        MessageRow(row: row, store: store, player: player, contact: contact, accent: accent)
            .equatable()
            .id(row.id)
            .transition(.asymmetric(
                insertion: .offset(y: 12).combined(with: .opacity)
                    .combined(with: .scale(scale: 0.9, anchor: row.item.fromMe ? .bottomTrailing : .bottomLeading)),
                removal: .opacity))
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        // After the new row's first layout, or it scrolls to where the row isn't yet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.smooth(duration: 0.42)) { proxy.scrollTo(Self.end, anchor: .bottom) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "waveform")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(accent.opacity(0.9))
            Text("Hold the mic or \(contact.firstName)'s face to talk.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 22)
    }

}

/// The mic to hold, and a line to type a message or a to-do.
private struct ConversationComposer: View {
    let store: WalkieStore
    let ui: WalkieUI
    let contact: Contact
    let accent: Color
    let onHoldBegan: () -> Void
    let onHoldEnded: (Bool) -> Void

    @State private var draft = ""
    @State private var todoMode = false
    @State private var remind: Reminder = .none
    @FocusState private var focused: Bool

    private var isRecording: Bool { ui.recording == contact.box }

    var body: some View { composer }

    private var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespaces).isEmpty }

    private var composer: some View {
        HStack(spacing: 6) {
            HoldToTalkButton(onBegan: onHoldBegan, onEnded: onHoldEnded, ui: ui, accent: accent,
                             isRecording: isRecording)
            ZStack {
                if isRecording {
                    RecordingStrip(recorder: store.recorder, firstName: contact.firstName, cancelArmed: ui.cancelArmed)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    field
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(height: 32)
            .background {
                Capsule()
                    .fill(fieldFill)
                    .overlay(Capsule().strokeBorder(.white.opacity(focused && !isRecording ? 0.16 : 0.07)))
            }
            .animation(KitMotion.content, value: isRecording)
            .animation(KitMotion.content, value: ui.cancelArmed)
            .animation(KitMotion.content, value: focused)
        }
        .frame(height: 32)
    }

    private var fieldFill: Color {
        if isRecording { return ui.cancelArmed ? Color.red.opacity(0.2) : accent.opacity(0.16) }
        return .white.opacity(focused ? 0.11 : 0.08)
    }

    private var field: some View {
        HStack(spacing: 6) {
            if todoMode {
                Image(systemName: "circle.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                    .transition(.scale.combined(with: .opacity))
            }
            TextField(todoMode ? "A to-do for \(contact.firstName)…" : "Message \(contact.firstName)…", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(.white)
                .focused($focused)
                .onSubmit(send)
            if todoMode {
                Menu {
                    ForEach(Reminder.allCases, id: \.self) { choice in
                        Button(choice.title) { remind = choice }
                    }
                } label: {
                    Image(systemName: remind == .none ? "bell" : "bell.fill")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(remind == .none ? .white.opacity(0.55) : accent)
                .help(remind == .none ? "Add a reminder" : "Reminder: \(remind.title)")
                .transition(.scale.combined(with: .opacity))
            }
            ZStack(alignment: .trailing) {
                if hasDraft {
                    Button(action: send) {
                        Image(systemName: todoMode ? "checkmark" : "arrow.up")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(accent))
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.86))
                    .help(todoMode ? "Hand over the to-do" : "Send")
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else {
                    HStack(spacing: 2) {
                        ComposerIcon(symbol: "camera.viewfinder", help: "Send a screenshot", action: screenshot)
                        ComposerIcon(symbol: "paperclip", help: "Send files", action: pickFiles)
                        ComposerIcon(symbol: "checklist", help: todoMode ? "Back to a message" : "Hand over a to-do",
                                     isOn: todoMode, tint: accent) {
                            withAnimation(.smooth(duration: 0.37, extraBounce: 0.12)) { todoMode.toggle() }
                            focused = true
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
                }
            }
            .animation(.smooth(duration: 0.3, extraBounce: 0.15), value: hasDraft)
        }
        .padding(.leading, todoMode ? 10 : 13)
        .padding(.trailing, 4)
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if todoMode {
            store.sendTodo(text, remindAt: remind.date, to: contact)
            withAnimation(.smooth(duration: 0.37, extraBounce: 0.12)) { todoMode = false }
            remind = .none
        } else {
            store.sendText(text, to: contact)
        }
        draft = ""
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Send to \(contact.firstName)"
        let store = store, contact = contact
        panel.presentAboveOverlays { urls in
            if !urls.isEmpty { store.sendFiles(urls, to: contact) }
        }
    }

    /// The system's own selection capture; Esc cancels it.
    private func screenshot() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Screenshot \(Self.stamp.string(from: Date())).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-i", "-x", url.path]
        process.terminationHandler = { _ in
            Task { @MainActor in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                store.sendFiles([url], to: contact)
                try? FileManager.default.removeItem(at: url)
            }
        }
        try? process.run()
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()
}

/// Where a conversation's rows split into history, built lazily as it's
/// scrolled to, and the newest, always built. The newest sixteen or so stay
/// built, and the split moves in steps, so a new message rarely moves a row
/// from one side to the other.
enum EagerRows {
    static func split(_ count: Int, newest: Int = 16, step: Int = 8) -> Int {
        guard count > newest else { return 0 }
        return (count - newest) / step * step
    }
}

/// "‹": back to the faces.
private struct BackChevron: View {
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovering in
            Button(action: action) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white.opacity(hovering ? 0.95 : 0.5))
                    .frame(width: 24, height: 28)
                    .background(Circle().fill(.white.opacity(hovering ? 0.1 : 0)).frame(width: 26, height: 26))
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.85))
            .animation(KitMotion.content, value: hovering)
            .help("Back to everyone")
        }
    }
}

/// The composer while you talk: a pulsing dot, your voice, and the clock.
/// Each piece reads the recorder for itself, so the strip doesn't redraw with every level.
private struct RecordingStrip: View {
    let recorder: VoiceRecorder
    let firstName: String
    let cancelArmed: Bool

    var body: some View {
        HStack(spacing: 9) {
            RecordingDot(color: cancelArmed ? Color.white.opacity(0.6) : Color(red: 1, green: 0.3, blue: 0.25),
                         dim: 0.35)
            RecordingClock(recorder: recorder)
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
            RecorderWaveform(recorder: recorder, color: cancelArmed ? .red : .white.opacity(0.85))
                .frame(height: 18)
            Text(cancelArmed ? "Let go to cancel" : "Let go to send")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(cancelArmed ? Color.red.opacity(0.95) : .white.opacity(0.5))
                .contentTransition(.interpolate)
                .fixedSize()
        }
        .padding(.horizontal, 13)
    }
}

/// Your voice note forming in the conversation, words and all, before you let go.
private struct LiveNoteBubble: View {
    let recorder: VoiceRecorder
    /// Read here, not by the list: arming cancel redraws only this bubble.
    let ui: WalkieUI
    let accent: Color
    /// The words wrapped onto another line or so: keep the bubble in view.
    let onGrow: () -> Void

    private var cancelArmed: Bool { ui.cancelArmed }

    var body: some View {
        HStack {
            Spacer(minLength: 54)
            Text(recorder.transcript.isEmpty ? "…" : recorder.transcript)
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(recorder.transcript.isEmpty ? 0.5 : 0.92))
                .lineLimit(4)
                .truncationMode(.head)
                .contentTransition(.interpolate)
                .animation(.easeInOut(duration: 0.2), value: recorder.transcript)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill((cancelArmed ? Color.red : accent).opacity(0.28))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .foregroundStyle((cancelArmed ? Color.red : accent).opacity(0.8)))
                }
                .opacity(cancelArmed ? 0.55 : 1)
                .animation(KitMotion.content, value: cancelArmed)
        }
        .onChange(of: recorder.transcript.count / 24) { _, _ in onGrow() }
    }
}

enum Reminder: CaseIterable, Hashable {
    case none, inAnHour, thisEvening, tomorrowMorning

    var title: String {
        switch self {
        case .none: "No reminder"
        case .inAnHour: "In an hour"
        case .thisEvening: "This evening, 18:00"
        case .tomorrowMorning: "Tomorrow, 9:00"
        }
    }

    /// "today, 18:00", "tomorrow, 9:00", "Fri, 9:00" or "14 Nov, 9:00", in
    /// the same language as the rest of Walkie; the time follows the Mac's clock style.
    static func describe(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "today, \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow, \(time)"
        }
        let english = DateFormatter()
        english.locale = Locale(identifier: "en_GB")
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        english.dateFormat = (0..<7).contains(days) ? "EEE" : "d MMM"
        return "\(english.string(from: date)), \(time)"
    }

    var date: Date? {
        let calendar = Calendar.current
        let now = Date()
        switch self {
        case .none: return nil
        case .inAnHour: return now.addingTimeInterval(3600)
        case .thisEvening:
            let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now) ?? now
            return evening > now ? evening : calendar.date(byAdding: .day, value: 1, to: evening)
        case .tomorrowMorning:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
        }
    }
}

// MARK: Rows

/// A message with what's drawn around it: a time above when a while has
/// passed, tight spacing within a run from one person, and the delivery
/// status under your latest message only.
struct MessageRowModel: Identifiable, Equatable {
    let item: ChatItem
    let stamp: Date?
    let tight: Bool
    let showsStatus: Bool
    var id: String { item.id }

    /// A text message's words with its links, worked out once per text rather
    /// than on every redraw (finding links is the costliest thing a row does).
    @MainActor var linked: AttributedString { Self.linkedText(item.displayText) }

    static func == (a: MessageRowModel, b: MessageRowModel) -> Bool {
        a.item == b.item && a.stamp == b.stamp && a.tight == b.tight && a.showsStatus == b.showsStatus
    }

    static func rows(for items: [ChatItem]) -> [MessageRowModel] {
        let visible = items.filter(\.hasContent)
        let lastMine = visible.last(where: \.fromMe)?.id
        var rows: [MessageRowModel] = []
        rows.reserveCapacity(visible.count)
        var previous: ChatItem?
        for item in visible {
            let gap = previous.map { item.at.timeIntervalSince($0.at) } ?? .infinity
            // Either way: a message that waited on the server can be older than the one above it.
            let stamp = abs(gap) > 15 * 60 ? item.at : nil
            let tight = stamp == nil && previous?.fromMe == item.fromMe && gap < 120
            rows.append(MessageRowModel(item: item, stamp: stamp, tight: tight,
                                        showsStatus: item.id == lastMine || item.delivery == .failed))
            previous = item
        }
        return rows
    }

    @MainActor private static var linkCache: [String: AttributedString] = [:]

    @MainActor
    private static func linkedText(_ text: String) -> AttributedString {
        if let cached = linkCache[text] { return cached }
        let linked = MessageRow.linked(text)
        // A few conversations' worth; past that, start over rather than grow without end.
        if linkCache.count > 2_000 { linkCache.removeAll(keepingCapacity: true) }
        linkCache[text] = linked
        return linked
    }

    /// "12:37" today, "Yesterday 12:37", "Mon 12:37" this week, "14 Nov 12:37" before.
    static func describe(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if calendar.isDateInYesterday(date) { return "Yesterday \(time)" }
        let english = DateFormatter()
        english.locale = Locale(identifier: "en_GB")
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        english.dateFormat = days < 7 ? "EEE" : "d MMM"
        return "\(english.string(from: date)) \(time)"
    }
}

extension ChatItem {
    /// The words as a bubble shows them: no stray blank lines or spaces at either
    /// end, and a run of blank lines kept to one, so paragraphs stay tidy.
    /// Copy still takes the text exactly as it was sent.
    var displayText: String {
        Self.tidy(text ?? "")
    }

    static func tidy(_ text: String) -> String {
        var lines: [Substring] = []
        for var line in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            // Trailing spaces only: leading ones may be someone's indentation.
            while let last = line.last, last.isWhitespace { line.removeLast() }
            // No blank line first, and never two in a row.
            if line.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(line)
        }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// What Copy puts on the clipboard: the message, a voice note's words, a to-do.
    var copyableText: String? {
        guard kind != .files, let text, !text.isEmpty else { return nil }
        return text
    }

    /// Something to draw: an empty text or file list would leave a bare bubble.
    var hasContent: Bool {
        switch kind {
        case .text: !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .files: !(files ?? []).isEmpty
        case .voice: audio != nil
        case .todo: true
        }
    }
}

extension View {
    /// Right-click a message to copy it. The notch panel isn't key while you
    /// point at it, so the menu has to be XNotch's own, not SwiftUI's.
    @ViewBuilder
    func copyMenu(_ item: ChatItem) -> some View {
        if let text = item.copyableText {
            notchContextMenu {
                [.action(item.kind == .voice ? "Copy Words" : "Copy", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }]
            }
        } else {
            self
        }
    }
}

private struct MessageRow: View, Equatable {
    let row: MessageRowModel
    let store: WalkieStore
    let player: VoicePlayer
    let contact: Contact
    let accent: Color

    private var item: ChatItem { row.item }

    /// What the row draws: its message and spacing, and the name and colour of
    /// whom it's with. The store and player are the same objects every time.
    nonisolated static func == (a: MessageRow, b: MessageRow) -> Bool {
        a.row == b.row && a.accent == b.accent && a.contact.box == b.contact.box && a.contact.name == b.contact.name
    }

    var body: some View {
        VStack(spacing: 0) {
            if let stamp = row.stamp {
                Text(MessageRowModel.describe(stamp))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.3))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                    .padding(.bottom, 6)
            }
            HStack(alignment: .bottom, spacing: 0) {
                if item.fromMe { Spacer(minLength: 54) }
                VStack(alignment: item.fromMe ? .trailing : .leading, spacing: 3) {
                    content
                        .copyMenu(item)
                    if row.showsStatus, item.fromMe { status }
                }
                if !item.fromMe { Spacer(minLength: 54) }
            }
        }
        .padding(.top, row.stamp != nil ? 0 : row.tight ? 3 : 8)
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .voice: VoiceBubble(item: item, store: store, player: player, accent: accent, box: contact.box)
        case .files: FilesBubble(item: item, store: store)
        case .text:
            Text(row.linked)
                .font(.system(size: 12.5))
                .foregroundStyle(.white)
                .tint(.white)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(item.fromMe ? accent.opacity(0.88) : Color.white.opacity(0.11))
                )
        case .todo: TodoCard(item: item, store: store, contact: contact)
        }
    }

    @ViewBuilder
    private var status: some View {
        Group {
            switch item.delivery {
            case .sending:
                Text("Sending…")
            case .failed:
                Button {
                    store.retry(item, to: contact)
                } label: {
                    Label("Not sent · Try again", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red.opacity(0.95))
                }
                .buttonStyle(.plain)
            case .heard:
                Text(item.kind == .voice ? "Heard" : "Seen")
            default:
                // On the server; it reaches their Mac when it's online.
                Text("Sent")
            }
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.white.opacity(0.32))
        .padding(.trailing, 4)
        .contentTransition(.interpolate)
        .animation(KitMotion.content, value: item.delivery)
    }

    /// Links in a message, underlined and clickable.
    static func linked(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard text.contains("."), let detector = linkDetector else { return attributed }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].link = url
            attributed[lower..<upper].underlineStyle = .single
        }
        return attributed
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

private struct VoiceBubble: View {
    let item: ChatItem
    let store: WalkieStore
    let player: VoicePlayer
    let accent: Color
    let box: String

    private var isPlaying: Bool { player.playing == item.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Button {
                    guard let audio = item.audio else { return }
                    player.toggle(item.id, url: store.mediaURL(audio), box: box)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(item.fromMe ? accent : .black)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(.white))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(PressScaleStyle(scale: 0.86))
                // Only while it plays does the bubble follow the player, and then
                // only its waveform and clock.
                Group {
                    if isPlaying {
                        PlayingWaveform(player: player, levels: item.levels ?? [], bars: 26, tint: .white)
                    } else {
                        NoteWaveform(levels: item.levels ?? [], progress: 0, bars: 26, tint: .white)
                    }
                }
                .frame(width: 112, height: 20)
                Group {
                    if isPlaying {
                        PlayingClock(player: player, duration: item.duration ?? 0)
                    } else {
                        Text(Durations.clock(item.duration ?? 0))
                    }
                }
                    .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .contentTransition(.numericText())
                if !item.fromMe, item.heard != true {
                    Circle().fill(.white).frame(width: 6, height: 6).transition(.scale)
                }
            }
            if !item.displayText.isEmpty {
                Text(item.displayText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.78))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: 270, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(item.fromMe ? accent.opacity(0.88) : Color.white.opacity(0.11))
        )
        .animation(KitMotion.content, value: isPlaying)
    }
}

private struct FilesBubble: View {
    let item: ChatItem
    let store: WalkieStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let files = item.files ?? []
            let urls = files.map { store.mediaURL($0.path) }
            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                FileChip(file: file, url: urls[index], urls: urls, index: index, fromMe: item.fromMe)
            }
        }
    }
}

private struct FileChip: View {
    let file: ChatItem.StoredFile
    let url: URL
    /// The message's files, for stepping through them in Quick Look.
    let urls: [URL]
    let index: Int
    let fromMe: Bool
    @State private var thumbnail: NSImage?

    var body: some View {
        NotchHoverReader { hovering in
            Group {
                if let thumbnail, isImage {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 180, height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12)))
                } else {
                    HStack(spacing: 8) {
                        Image(nsImage: thumbnail ?? NSWorkspace.shared.icon(forFile: url.path))
                            .resizable()
                            .frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                                .font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.5))
                        }
                        .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: 220, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.1)))
                }
            }
            .scaleEffect(hovering ? 1.03 : 1)
            .shadow(color: .black.opacity(hovering ? 0.4 : 0), radius: 8, y: 3)
            .animation(.smooth(duration: 0.34, extraBounce: 0.12), value: hovering)
            .overlay { FileInteraction(urls: urls, index: index, dragImage: thumbnail) }
            .help("Click to preview, double-click to open, drag to take a copy anywhere")
        }
        .task(id: url) { thumbnail = await Self.thumbnail(url) }
    }

    private var isImage: Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    private static func thumbnail(_ url: URL) async -> NSImage? {
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
        return await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 480,
                      kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary) else { return nil }
            return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }.value
    }
}

private struct TodoCard: View {
    let item: ChatItem
    let store: WalkieStore
    let contact: Contact

    private var done: Bool { item.done ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Button {
                    guard !item.fromMe else { return }
                    withAnimation(.smooth(duration: 0.39, extraBounce: 0.12)) { store.toggleTodo(item, of: contact) }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(style: StrokeStyle(lineWidth: 1.6, dash: done ? [] : [2.2, 2.2]))
                            .foregroundStyle(.white.opacity(done ? 0 : 0.8))
                        Circle()
                            .fill(.white.opacity(0.6))
                            .scaleEffect(done ? 1 : 0.1)
                            .opacity(done ? 1 : 0)
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(.black.opacity(0.75))
                            .scaleEffect(done ? 1 : 0.2)
                            .opacity(done ? 1 : 0)
                    }
                    .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(item.fromMe ? "\(contact.firstName) ticks this off" : "Tick it off; \(contact.firstName) sees it")
                Text(item.displayText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(done ? 0.45 : 0.95))
                    .fixedSize(horizontal: false, vertical: true)
                    .strikethrough(done, color: .white.opacity(0.6))
                    .animation(.smooth(duration: 0.3), value: done)
            }
            if let remindAt = item.remindAt {
                Label {
                    Text("Reminder \(Reminder.describe(remindAt))")
                } icon: {
                    Image(systemName: "bell.fill")
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.42))
                .padding(.leading, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 270, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.09))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.08)))
        )
    }
}

// MARK: Controls

/// The mic beside the composer works like a face: hold to talk.
private struct HoldToTalkButton: View {
    let onBegan: () -> Void
    let onEnded: (Bool) -> Void
    let ui: WalkieUI
    let accent: Color
    let isRecording: Bool
    @State private var down = false

    var body: some View {
        NotchHoverReader { hovering in
            Image(systemName: "mic.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isRecording || hovering ? 1 : 0.7))
                .frame(width: 32, height: 32)
                .background {
                    Circle().fill(isRecording ? (ui.cancelArmed ? Color.red.opacity(0.75) : accent)
                                  : .white.opacity(hovering ? 0.14 : 0.08))
                }
                .scaleEffect(isRecording ? 1.1 : 1)
                .animation(.smooth(duration: 0.3, extraBounce: 0.15), value: isRecording)
                .animation(KitMotion.content, value: ui.cancelArmed)
                .animation(KitMotion.content, value: hovering)
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !down {
                                down = true
                                onBegan()
                            }
                            let armed = hypot(value.translation.width, value.translation.height) > 70
                            if armed != ui.cancelArmed { withAnimation(KitMotion.content) { ui.cancelArmed = armed } }
                        }
                        .onEnded { _ in
                            down = false
                            onEnded(false)
                        }
                )
                .help("Hold to talk")
        }
    }
}

private struct ComposerIcon: View {
    let symbol: String
    let help: String
    var isOn = false
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovering in
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isOn ? tint : .white.opacity(hovering ? 0.95 : 0.5))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(.white.opacity(hovering ? 0.1 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.85))
            .animation(KitMotion.content, value: hovering)
            .help(help)
        }
    }
}

struct PillButtonStyle: ButtonStyle {
    let fill: Color
    let text: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(fill))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(KitMotion.press, value: configuration.isPressed)
    }
}
