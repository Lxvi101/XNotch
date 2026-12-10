import AppKit
import QuartzCore
import SwiftUI

/// A finished voice note's waveform; bars up to `progress` light up.
struct NoteWaveform: View, Equatable {
    let levels: [UInt8]
    /// Bars lit from the left: a bar lights once progress passes its middle. Kept
    /// as a count, so the waveform redraws when a bar lights, not on every tick.
    let lit: Int
    var bars = 36
    var tint: Color = .white

    init(levels: [UInt8], progress: Double, bars: Int = 36, tint: Color = .white) {
        self.levels = levels
        self.bars = bars
        self.tint = tint
        let passed = progress * Double(bars) + 0.5
        lit = passed.isFinite ? Int(min(max(passed, 0), Double(bars)).rounded(.down)) : 0
    }

    var body: some View {
        Canvas { context, size in
            let samples = Self.resample(levels, to: bars)
            let pitch = size.width / CGFloat(bars)
            let barWidth = max(2, pitch * 0.5)
            for (index, sample) in samples.enumerated() {
                let level = CGFloat(sample) / 255
                let height = max(barWidth, pow(level, 0.8) * size.height)
                let x = CGFloat(index) * pitch + (pitch - barWidth) / 2
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2),
                             with: .color(tint.opacity(index < lit ? 1 : 0.38)))
            }
        }
    }

    static func resample(_ levels: [UInt8], to count: Int) -> [UInt8] {
        guard !levels.isEmpty else { return Array(repeating: 20, count: count) }
        return (0..<count).map { index in
            let from = index * levels.count / count
            let to = max(from + 1, (index + 1) * levels.count / count)
            return levels[from..<min(to, levels.count)].max() ?? 0
        }
    }
}

enum Durations {
    static func clock(_ seconds: Double) -> String {
        // A length from another Mac can be any number; Int(_:) traps on NaN or huge ones.
        let total = seconds.isFinite ? Int(min(max(seconds, 0), 360_000).rounded(.down)) : 0
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The recording's waveform: newest sound enters on the right and scrolls
/// left. Quiet moments are dots, speech rises into rounded bars, and the
/// oldest bars fade out at the left edge.
///
/// A layer per bar. The levels change ~47 times a second; the bars follow the
/// recorder themselves, so SwiftUI redraws nothing as they move.
struct RecorderWaveform: NSViewRepresentable {
    let recorder: VoiceRecorder
    var color: Color = .white

    func makeNSView(context: Context) -> RecorderWaveformView {
        let view = RecorderWaveformView()
        view.follow(recorder)
        return view
    }

    func updateNSView(_ view: RecorderWaveformView, context: Context) {
        view.color = NSColor(color)
    }
}

final class RecorderWaveformView: LayerView {
    private var bars: [CALayer] = []
    private var levels: [Float] = []
    private var watch: Watch<[Float]>?

    var color: NSColor = .white {
        didSet { if color != oldValue { place() } }
    }

    func follow(_ recorder: VoiceRecorder) {
        watch = Watch({ [weak recorder] in recorder?.levels ?? [] }) { [weak self] levels in
            self?.levels = levels
            self?.place()
        }
    }

    override func layoutLayers(_ bounds: CGRect) { place() }

    private func place() {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        while bars.count < levels.count {
            let bar = CALayer()
            root.addSublayer(bar)
            bars.append(bar)
        }
        while bars.count > levels.count { bars.removeLast().removeFromSuperlayer() }
        let size = bounds.size, count = levels.count
        guard count > 0, size.width > 0, size.height > 0 else { return }
        let pitch = size.width / CGFloat(count)
        let barWidth = max(2, pitch * 0.42)
        let fill = color.cgColor
        for (index, level) in levels.enumerated() {
            let x = CGFloat(index) * pitch + pitch / 2
            let position = CGFloat(index) / CGFloat(max(1, count - 1))
            let fade = min(1, position * 3.2)
            let shaped = CGFloat(pow(Double(level), 0.8))
            let height = max(barWidth, shaped * size.height)
            let bar = bars[index]
            bar.frame = CGRect(x: x - barWidth / 2, y: (size.height - height) / 2, width: barWidth, height: height)
            bar.cornerRadius = barWidth / 2
            bar.backgroundColor = fill
            bar.opacity = Float((level < 0.04 ? 0.35 : 0.55 + 0.45 * Double(shaped)) * Double(fade))
        }
    }
}

/// A voice note's waveform and clock while it plays: the only views that
/// redraw with the player's progress.
struct PlayingWaveform: View {
    let player: VoicePlayer
    let levels: [UInt8]
    var bars = 36
    var tint: Color = .white

    var body: some View {
        NoteWaveform(levels: levels, progress: player.progress, bars: bars, tint: tint)
    }
}

/// "0:07" counting up as a note plays; unchanged text costs no redraw below it.
struct PlayingClock: View {
    let player: VoicePlayer
    let duration: Double

    var body: some View {
        Text(Durations.clock(duration * player.progress))
    }
}
