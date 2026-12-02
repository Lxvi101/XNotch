// Live sliders for Walkie's progressive blur. Built by run.sh together with
// Sources/Walkie/Views/ProgressiveBlur.swift, so it shows the real effect.
import AppKit
import SwiftUI

struct Look: Equatable {
    var radius: Double = 3
    var reach: Double = 60
    var topExtra: Double = 89
    var sideExtra: Double = 92
    var bottomExtra: Double = 28
    var falloff: Double = 8
    var saturation: Double = 1
    var contrast: Double = 1
    var brightness: Double = 0
    var tint: Double = 0

    /// What Walkie ships today (ProgressiveBackdrop).
    static let walkieDark = Look()
    static let walkieLight = Look()
}

struct Tuner: View {
    @State private var dark = Look.walkieDark
    @State private var light = Look.walkieLight
    @State private var isDark = true
    @State private var bubbles = true
    @State private var showMap = false
    @State private var background = 0
    @State private var offset = CGSize(width: 60, height: 10)
    @State private var dragStart: CGSize?
    @State private var copied = false

    private var look: Binding<Look> { isDark ? $dark : $light }

    var body: some View {
        HStack(spacing: 0) {
            scene.frame(width: 860, height: 680).clipped()
            controls.frame(width: 300).background(Color(nsColor: .windowBackgroundColor))
        }
        .onChange(of: isDark) { _, dark in NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
    }

    // MARK: Scene

    private var scene: some View {
        let l = look.wrappedValue
        let reach = CGFloat(l.reach)
        let feather = EdgeInsets(top: reach + l.topExtra, leading: reach + l.sideExtra,
                                 bottom: reach + l.bottomExtra, trailing: reach + l.sideExtra)
        return ZStack {
            Desktop(kind: background)
            Conversation(bubbles: bubbles)
                .background {
                    ZStack {
                        ProgressiveBlur(radius: l.radius, feather: feather,
                                        tint: (isDark ? Color.black : .white).opacity(l.tint),
                                        saturation: l.saturation, brightness: l.brightness, contrast: l.contrast,
                                        falloff: l.falloff, dark: isDark)
                        if showMap {
                            GeometryReader { proxy in
                                Image(decorative: BlurMap(size: proxy.size, feather: .init(top: feather.top, left: feather.leading, bottom: feather.bottom, right: feather.trailing), falloff: l.falloff).image(), scale: 1)
                                    .resizable().colorMultiply(.red).opacity(0.45)
                                    .overlay(Rectangle().strokeBorder(.red.opacity(0.6), style: .init(lineWidth: 1, dash: [4])))
                            }
                        }
                    }
                    .padding(-reach)
                }
                .offset(offset)
                .gesture(DragGesture()
                    .onChanged { value in
                        let start = dragStart ?? offset
                        dragStart = start
                        offset = CGSize(width: start.width + value.translation.width, height: start.height + value.translation.height)
                    }
                    .onEnded { _ in dragStart = nil })
            Text("drag the conversation around")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                .padding(6).background(.black.opacity(0.35), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(10)
        }
    }

    // MARK: Controls

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Walkie blur").font(.headline)
                    Spacer()
                    Text(ProgressiveBlurView.renderer.rawValue)
                        .font(.caption.monospaced()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Picker("", selection: $isDark) { Text("Dark").tag(true); Text("Light").tag(false) }
                    .pickerStyle(.segmented).labelsHidden()
                Picker("Behind", selection: $background) {
                    Text("Desktop").tag(0); Text("White page").tag(1); Text("Photo").tag(2)
                }
                Toggle("Bubbles", isOn: $bubbles)
                Toggle("Show strength map", isOn: $showMap)

                section("Blur")
                slider("Radius", look.radius, 0...60, "%.0f pt")
                slider("Falloff (softness)", look.falloff, 0.5...8, "%.1f")
                section("Reach & feather")
                slider("Reach past bubbles", look.reach, 0...105, "%.0f pt")
                slider("Feather top +", look.topExtra, 0...160, "%.0f")
                slider("Feather sides +", look.sideExtra, 0...160, "%.0f")
                slider("Feather bottom +", look.bottomExtra, 0...160, "%.0f")
                section("Colour")
                slider("Saturation", look.saturation, 0...3, "%.2f")
                slider("Contrast", look.contrast, 0.6...1.6, "%.2f")
                slider("Brightness", look.brightness, -0.4...0.4, "%+.2f")
                slider(isDark ? "Black tint" : "White tint", look.tint, 0...0.7, "%.2f")

                HStack {
                    Button("Reset") { if isDark { dark = .walkieDark } else { light = .walkieLight } }
                    Spacer()
                    Button(copied ? "Copied" : "Copy Swift") { copySwift() }.keyboardShortcut("c", modifiers: [.command, .shift])
                }
                Button("Relaunch as \(ProgressiveBlurView.renderer == .stepped ? "variable" : "stepped") renderer") { relaunch() }
                    .font(.caption)
                Text("Walkie's panel is as wide as the bubbles plus reach on each side, so a bigger reach also needs FloatingConversation.backdropReach changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
        }
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text(String(format: format, value.wrappedValue)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    private func copySwift() {
        func n(_ v: Double) -> String { String(format: "%g", (v * 1000).rounded() / 1000) }
        func pick(_ d: Double, _ l: Double) -> String { d == l ? n(d) : "light ? \(n(l)) : \(n(d))" }
        let d = dark, l = light
        let text = """
        // FloatingConversation.backdropReach = \(n(d.reach))\(d.reach != l.reach ? "  (light wants \(n(l.reach)))" : "")
        ProgressiveBlur(radius: \(pick(d.radius, l.radius)),
                        feather: EdgeInsets(top: reach + \(pick(d.topExtra, l.topExtra)), leading: reach + \(pick(d.sideExtra, l.sideExtra)),
                                            bottom: reach + \(pick(d.bottomExtra, l.bottomExtra)), trailing: reach + \(pick(d.sideExtra, l.sideExtra))),
                        tint: light ? .white.opacity(\(n(l.tint))) : .black.opacity(\(n(d.tint))),
                        saturation: \(pick(d.saturation, l.saturation)),
                        brightness: \(pick(d.brightness, l.brightness)),
                        contrast: \(pick(d.contrast, l.contrast)),
                        falloff: \(pick(d.falloff, l.falloff)),
                        dark: !light)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        print(text)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        var environment = ProcessInfo.processInfo.environment
        environment["WALKIE_BLUR"] = ProgressiveBlurView.renderer == .stepped ? "variable" : "stepped"
        process.environment = environment
        try? process.run()
        NSApp.terminate(nil)
    }
}

/// What the panel sits over: the real wallpaper with a light and a dark window,
/// a plain white page, or a colourful photo-like gradient.
struct Desktop: View {
    let kind: Int

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if kind == 0 {
                window(light: true, lines: 15).frame(width: 420, height: 380).offset(x: 60, y: 50)
                window(light: false, lines: 12).frame(width: 380, height: 320).offset(x: 420, y: 300)
            } else if kind == 1 {
                window(light: true, lines: 26).frame(width: 760, height: 600).offset(x: 50, y: 40)
            }
        }
        .background {
            switch kind {
            case 2:
                ZStack {
                    LinearGradient(colors: [.orange, .pink, .purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                    ForEach(0..<14, id: \.self) { i in
                        Circle().fill([Color.yellow, .teal, .red, .white, .green][i % 5].opacity(0.8))
                            .frame(width: CGFloat(40 + i * 9)).offset(x: CGFloat((i * 137) % 700) - 350, y: CGFloat((i * 89) % 560) - 280)
                    }
                }
            default:
                if let url = NSScreen.main.flatMap({ NSWorkspace.shared.desktopImageURL(for: $0) }), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    LinearGradient(colors: [.blue, .purple], startPoint: .top, endPoint: .bottom)
                }
            }
        }
        .clipped()
    }

    private func window(light: Bool, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) { Circle().fill(.red); Circle().fill(.yellow); Circle().fill(.green) }.frame(height: 11)
            Text("Quarterly plan").font(.system(size: 18, weight: .bold))
            ForEach(0..<lines, id: \.self) { i in
                Text("Line \(i): the quick brown fox jumps over the lazy dog, 0123456789")
                    .font(.system(size: 12)).foregroundStyle(i % 4 == 0 ? Color.accentColor : (light ? .black : .white))
            }
            RoundedRectangle(cornerRadius: 6).fill(Color.accentColor).frame(width: 90, height: 26)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(light ? Color(white: 0.97) : Color(white: 0.14)))
        .foregroundStyle(light ? .black : .white)
        .clipped()
    }
}

/// Stand-ins for Walkie's floating conversation: glass bubbles and the composer.
struct Conversation: View {
    let bubbles: Bool

    var body: some View {
        VStack(spacing: 8) {
            bubble("Are you coming tonight?", mine: false)
            bubble("Yes! Leaving in 10", mine: true)
            bubble("Bring the cables pls, the long ones from the studio", mine: false)
            bubble("On it 👍", mine: true)
            HStack {
                Text("Message Mira").foregroundStyle(.white.opacity(0.5)).font(.system(size: 13))
                Spacer()
                Image(systemName: "mic.fill").foregroundStyle(.white)
            }
            .padding(.horizontal, 14).frame(height: 38)
            .background { glass(shade: 0.45) }
        }
        .opacity(bubbles ? 1 : 0)
        .frame(width: 372)
        .contentShape(Rectangle())
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background { glass(shade: mine ? 0.6 : 0.18) }
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    @ViewBuilder private func glass(shade: Double) -> some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.tint(.black.opacity(shade)), in: Capsule())
        } else {
            Capsule().fill(.black.opacity(shade))
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.appearance = NSAppearance(named: .darkAqua)
let window = NSWindow(contentRect: NSRect(x: 40, y: 80, width: 1160, height: 680), styleMask: [.titled, .closable, .miniaturizable],
                      backing: .buffered, defer: false)
window.title = "Walkie Blur Tuner"
window.contentView = NSHostingView(rootView: Tuner())
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
final class Quit: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
let quit = Quit()
app.delegate = quit
app.run()
