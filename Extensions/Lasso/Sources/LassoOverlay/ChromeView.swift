import AppKit
import LassoCore
import LassoRender
import SwiftUI

// The overlay's SwiftUI layer: number badges, note bubbles and the hint pill,
// drawn over the Metal view. It is dark glass whatever the screenshot shows,
// so it reads on any page, and it matches the black notch it flies into.

enum ChromeStyle {
    /// Lasso's tint, #A25BFF.
    static let tint = Color(red: 0.635, green: 0.357, blue: 1)
    static let badgeTop = Color(red: 0.76, green: 0.55, blue: 1)
    static let badgeBottom = Color(red: 0.45, green: 0.27, blue: 0.98)
    static let iridescent = AngularGradient(colors: [
        Color(red: 0.635, green: 0.357, blue: 1), Color(red: 0.43, green: 0.55, blue: 1),
        Color(red: 0.36, green: 0.84, blue: 1), Color(red: 1, green: 0.48, blue: 0.85),
        Color(red: 0.635, green: 0.357, blue: 1)
    ], center: .center)
    static let amber = Color(red: 1, green: 0.74, blue: 0.3)
    static let green = Color(red: 0.36, green: 0.86, blue: 0.5)
    static let bubbleWidth: CGFloat = 300
    static let noteFont = Font.system(size: 13, weight: .medium)
    static let pillFont = Font.system(size: 12.5, weight: .medium)

    static func spring(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.4, dampingFraction: 0.82)
    }
}

/// One display as the chrome needs it.
struct ChromeDisplay: Equatable {
    var id: DisplayID
    var size: CGSize
    /// Where a finished capture flies, display-local (may lie off this display).
    var notchPoint: CGPoint
    /// Shows the pill while the pointer's display isn't known.
    var isHome: Bool
}

// MARK: Hit testing

/// The parts of the chrome that take clicks, in display-local points. The
/// hosting view lets every other click through to the pen below.
final class HitRegion {
    var rects: [CGRect] = []

    func contains(_ point: CGPoint) -> Bool { rects.contains { $0.insetBy(dx: -2, dy: -2).contains(point) } }
}

enum ChromeSpace {
    static let name = "LassoChrome"
}

struct HitRectsKey: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value.append(contentsOf: nextValue()) }
}

extension View {
    /// Marks this view as clickable while `on`.
    func takesClicks(_ on: Bool) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: HitRectsKey.self, value: on ? [proxy.frame(in: .named(ChromeSpace.name))] : [])
            }
        }
    }
}

private struct SnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Rendering a still (debug snapshots): skip entrance animations.
    var chromeSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

// MARK: Root

struct ChromeView: View {
    let model: OverlayModel
    let meter: LevelMeter
    let display: ChromeDisplay
    let hit: HitRegion

    var body: some View {
        ZStack(alignment: .topLeading) {
            HoverLayer(model: model, displayID: display.id)
            MarksLayer(model: model, meter: meter, displayID: display.id)
            PillLayer(model: model, meter: meter, display: display)
        }
        .frame(width: display.size.width, height: display.size.height, alignment: .topLeading)
        .coordinateSpace(name: ChromeSpace.name)
        .onPreferenceChange(HitRectsKey.self) { [hit] rects in hit.rects = rects }
        .modifier(ExitEffect(exit: model.exit, anchor: notchAnchor))
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    private var notchAnchor: UnitPoint {
        UnitPoint(x: display.notchPoint.x / max(display.size.width, 1),
                  y: display.notchPoint.y / max(display.size.height, 1))
    }
}

/// The chrome leaves with the overlay: toward the notch when kept, a fade when cancelled.
private struct ExitEffect: ViewModifier {
    let exit: OverlayExit?
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        content
            .opacity(exit == nil ? 1 : 0)
            .scaleEffect(exit == .commit ? 0.84 : 1, anchor: anchor)
            .animation(.easeIn(duration: exit == .commit ? 0.3 : 0.2), value: exit)
    }
}

// MARK: Hover

/// While holding and in tap mode, a faint outline around the element a click would mark.
private struct HoverLayer: View {
    let model: OverlayModel
    let displayID: DisplayID

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let hover = model.hover, hover.displayID == displayID, (model.phase == .holding || model.phase == .sticky) {
                let frame = hover.frame.insetBy(dx: -4, dy: -4)
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(ChromeStyle.tint.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ChromeStyle.badgeTop.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3.5])))
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(.spring(response: 0.24, dampingFraction: 0.9), value: model.hover)
    }
}

// MARK: Marks

private struct MarksLayer: View {
    let model: OverlayModel
    let meter: LevelMeter
    let displayID: DisplayID

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.marks.filter { $0.displayID == displayID }) { mark in
                MarkChrome(mark: mark, model: model, meter: meter)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct MarkChrome: View {
    let mark: MarkItem
    let model: OverlayModel
    let meter: LevelMeter

    var body: some View {
        let interactive = model.phase == .sticky
        ZStack(alignment: .topLeading) {
            NoteBubble(mark: mark, model: model, meter: meter)
            if !mark.isDrawing {
                BadgeView(number: mark.number)
                    .takesClicks(interactive)
                    .onTapGesture { if interactive { model.actions.beginEdit(mark.id) } }
                    .position(mark.badge)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The mark's number in a small glowing disc; it pops in when the mark is made.
struct BadgeView: View {
    let number: Int
    @State private var shown = false
    @Environment(\.chromeSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = shown || snapshot
        Text("\(number)")
            .font(.system(size: number > 9 ? 11.5 : 13.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.25), radius: 0.5, y: 0.5)
            .frame(width: 26, height: 26)
            .background {
                Circle()
                    .fill(LinearGradient(colors: [ChromeStyle.badgeTop, ChromeStyle.badgeBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Circle().fill(LinearGradient(colors: [.white.opacity(0.35), .clear],
                                                          startPoint: .top, endPoint: .center)).padding(2))
            }
            .overlay(Circle().strokeBorder(.white.opacity(0.95), lineWidth: 1.6))
            .shadow(color: ChromeStyle.tint.opacity(0.75), radius: 8)
            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
            .scaleEffect(visible ? 1 : (reduceMotion ? 0.9 : 0.25))
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.52)) {
                    shown = true
                }
            }
    }
}

/// How a note bubble looks right now.
private enum BubbleMode: Equatable {
    case hidden, editing, listening, transcribing, final, failed
}

private struct NoteBubble: View {
    let mark: MarkItem
    let model: OverlayModel
    let meter: LevelMeter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mode: BubbleMode {
        if model.editingID == mark.id { return .editing }
        let note = mark.note
        let pending = note.state == .listening || note.state == .transcribing
        if model.phase == .finishing, pending { return .transcribing }
        if note.state == .transcribing { return .transcribing }
        if model.phase != .finishing, model.isListening, model.targetID == mark.id { return .listening }
        if note.state == .listening { return .listening }
        if note.isEmpty { return mark.elementName == nil ? .hidden : .final }
        return note.state == .failed ? .failed : .final
    }

    var body: some View {
        let mode = mode
        let placement = mark.bubble
        let interactive = model.phase == .sticky
        ZStack(alignment: placement.side == .leading ? .topLeading : .topTrailing) {
            if mode != .hidden {
                BubbleContent(mark: mark, model: model, meter: meter, mode: mode)
                    .takesClicks(interactive)
                    .onTapGesture { if interactive, mode != .editing { model.actions.beginEdit(mark.id) } }
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: placement.side == .leading ? .topLeading : .topTrailing)))
            }
        }
        .frame(width: ChromeStyle.bubbleWidth, alignment: placement.side == .leading ? .topLeading : .topTrailing)
        .offset(x: placement.side == .leading ? placement.anchor.x : placement.anchor.x - ChromeStyle.bubbleWidth,
                y: placement.anchor.y)
        .animation(ChromeStyle.spring(reduceMotion), value: mode)
        .animation(ChromeStyle.spring(reduceMotion), value: placement)
    }
}

private struct BubbleContent: View {
    let mark: MarkItem
    let model: OverlayModel
    let meter: LevelMeter
    let mode: BubbleMode

    var body: some View {
        let note = mark.note
        let text = note.shownText
        let element = mark.elementName
        VStack(alignment: .leading, spacing: 3) {
            if mode == .editing || mode == .listening || mode == .transcribing || !text.isEmpty {
                mainRow(text: text)
            }
            if let element {
                ElementLine(name: element)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background { GlassBackground(active: mode == .listening || mode == .editing) }
        .overlay {
            if mode == .listening || mode == .transcribing {
                Sheen(period: mode == .listening ? 2.6 : 1.5, intensity: mode == .listening ? 0.1 : 0.17)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
    }

    private func mainRow(text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch mode {
            case .editing:
                NoteField(model: model)
            case .listening:
                LevelBars(meter: meter, active: model.isListening && model.targetID == mark.id)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                noteText(text.isEmpty ? "Listening…" : text, dim: text.isEmpty, newest: true)
            case .transcribing:
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                noteText(text.isEmpty ? "Writing it down…" : text, dim: true, newest: true)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ChromeStyle.amber)
                noteText(text, dim: false, newest: false)
            case .final, .hidden:
                noteText(text, dim: false, newest: false)
            }
        }
    }

    /// While words are still coming, the newest ones stay visible.
    private func noteText(_ string: String, dim: Bool, newest: Bool) -> some View {
        Text(string)
            .font(ChromeStyle.noteFont)
            .foregroundStyle(.white.opacity(dim ? 0.58 : 0.96))
            .lineLimit(3)
            .truncationMode(newest ? .head : .tail)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(1.5)
    }
}

/// The element a mark points at, small and quiet under the note.
private struct ElementLine: View {
    let name: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "scope")
                .font(.system(size: 9, weight: .semibold))
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.white.opacity(0.55))
        .transition(.opacity)
    }
}

/// The typed note. Focuses itself when it appears.
private struct NoteField: View {
    let model: OverlayModel
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        TextField("", text: $model.draft, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.45)), axis: .vertical)
            .textFieldStyle(.plain)
            .font(ChromeStyle.noteFont)
            .foregroundStyle(.white)
            .tint(.white)
            .lineLimit(1...4)
            .focused($focused)
            .onSubmit { model.actions.commitEdit() }
            .frame(width: 252, alignment: .leading)
            .onAppear { DispatchQueue.main.async { focused = true } }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { model.actions.commitEdit() }
            }
    }

    private var placeholder: String {
        if model.micAvailable, let key = model.shortcutText { return "Type a note, or hold \(key) to talk" }
        return "Type a note"
    }
}

/// Smoked glass: legible on white pages and dark ones alike.
private struct GlassBackground: View {
    var active: Bool
    var radius: CGFloat = 16

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(.ultraThinMaterial)
            .overlay(shape.fill(Color(white: 0.06).opacity(0.74)))
            .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.09), .clear], startPoint: .top, endPoint: .center)))
            .overlay {
                if active {
                    shape.strokeBorder(ChromeStyle.iridescent, lineWidth: 1.2).opacity(0.9)
                } else {
                    shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
                }
            }
            .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
    }
}

// MARK: Hint pill

private struct PillLayer: View {
    let model: OverlayModel
    let meter: LevelMeter
    let display: ChromeDisplay

    var body: some View {
        let shows = model.pointerDisplay.map { $0 == display.id } ?? display.isHome
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if shows {
                // The cap goes outside the pill, so the pill itself hugs what it says.
                HintPill(model: model, meter: meter)
                    .frame(maxWidth: 520)
                    .padding(.bottom, 30)
                    .transition(.opacity.combined(with: .offset(y: 12)))
            }
        }
        .frame(width: display.size.width, height: display.size.height)
        .animation(.easeOut(duration: 0.2), value: shows)
    }
}

/// What's happening and what the keys do, at the bottom of the screen like
/// the screenshot toolbar, so it never covers a page's header or tabs.
private struct HintPill: View {
    let model: OverlayModel
    let meter: LevelMeter
    @State private var shown = false
    @Environment(\.chromeSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sticky = model.phase == .sticky
        let general = model.general.shownText
        let generalLive = model.isListening && model.targetID == nil && model.phase != .finishing
        VStack(alignment: .leading, spacing: 7) {
            if !general.isEmpty {
                Text(general)
                    .font(ChromeStyle.noteFont)
                    .foregroundStyle(.white.opacity(generalLive || model.general.state == .transcribing ? 0.7 : 0.95))
                    .lineLimit(2)
                    .truncationMode(.head)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                status
                if sticky { buttons }
            }
            if let problem = model.micProblem {
                Label(problem, systemImage: "mic.slash.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ChromeStyle.amber)
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, sticky ? 7 : 16)
        .padding(.vertical, sticky ? 7 : 9)
        .frame(minHeight: 38)
        .background { PillBackground() }
        .overlay {
            if model.phase == .finishing && !model.copied {
                Sheen(period: 1.5, intensity: 0.16)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
        .takesClicks(sticky && !model.pillDimmed)
        .opacity(model.pillDimmed ? 0.16 : 1)
        .scaleEffect(shown || snapshot ? 1 : 0.94)
        .opacity(shown || snapshot ? 1 : 0)
        .animation(.easeOut(duration: 0.18), value: model.pillDimmed)
        .animation(ChromeStyle.spring(reduceMotion), value: model.phase)
        .animation(ChromeStyle.spring(reduceMotion), value: model.isListening)
        .animation(ChromeStyle.spring(reduceMotion), value: model.copied)
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.78).delay(0.08)) {
                shown = true
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .finishing:
            if model.copied {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ChromeStyle.green)
                    Text("Copied").font(ChromeStyle.pillFont.weight(.semibold)).foregroundStyle(.white)
                    if let app = model.pasteTarget {
                        Text("Pasting into \(app)").font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Text(model.hasPendingSpeech ? "Writing it down…" : "Saving…")
                        .font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.85))
                }
            }
        case .holding:
            HStack(spacing: 8) {
                if model.isListening {
                    LevelBars(meter: meter, active: true)
                    Text("Listening…").font(ChromeStyle.pillFont.weight(.semibold)).foregroundStyle(.white)
                } else {
                    Image(systemName: "lasso")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ChromeStyle.badgeTop)
                    Text("Circle what you mean").font(ChromeStyle.pillFont.weight(.semibold)).foregroundStyle(.white)
                }
                Text("Let go to finish").font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.5))
            }
        case .sticky:
            HStack(spacing: 6) {
                if model.isListening {
                    LevelBars(meter: meter, active: true)
                    Text("Listening…").font(ChromeStyle.pillFont.weight(.semibold)).foregroundStyle(.white)
                        .padding(.leading, 2)
                } else if model.micAvailable, let key = model.shortcutText {
                    Text("Hold").font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.75))
                    KeyCap(text: key)
                    Text("to talk").font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.75))
                } else {
                    Image(systemName: "lasso")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ChromeStyle.badgeTop)
                    Text("Circle what you mean").font(ChromeStyle.pillFont).foregroundStyle(.white.opacity(0.85))
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            PillButton(title: "Cancel", key: "esc", prominent: false) { model.actions.cancel() }
            PillButton(title: "Done", key: "⏎", prominent: true) { model.actions.done() }
        }
    }
}

private struct PillBackground: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        shape.fill(Color.black.opacity(0.84))
            .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.08), .clear], startPoint: .top, endPoint: .center)))
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
    }
}

/// A key as printed on a keycap.
private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(.white.opacity(0.13)))
            .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
    }
}

private struct PillButton: View {
    let title: String
    let key: String
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(key)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(prominent ? 0.75 : 0.5))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background {
                Capsule().fill(prominent
                               ? AnyShapeStyle(LinearGradient(colors: [ChromeStyle.badgeTop, ChromeStyle.badgeBottom],
                                                              startPoint: .top, endPoint: .bottom))
                               : AnyShapeStyle(Color.white.opacity(0.12)))
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PillPressStyle())
    }
}

private struct PillPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: configuration.isPressed)
    }
}
