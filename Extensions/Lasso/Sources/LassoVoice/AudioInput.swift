import AVFoundation
import CoreAudio
import Foundation
import QuartzCore

/// What the audio queue tells the session. Delivered on the main thread, in order.
enum AudioEvent: Sendable {
    /// A chunk began; speech from now on belongs to `target`. `captions`: this
    /// Mac's recognizer listens along, so its words will follow.
    case opened(seq: Int, target: UUID?, captions: Bool)
    /// A chunk ended. Nil `speech`: there was nothing but silence in it.
    case closed(seq: Int, speech: ClosedChunk?)
    case caption(seq: Int, text: String, isFinal: Bool)
    case level(Float)
    /// The microphone stopped by itself: it couldn't start, or went away.
    case lost(String)
}

/// A chunk's speech, trimmed and ready to send.
struct ClosedChunk: Sendable {
    var wav: Data
    /// Seconds that were clearly speech.
    var voiced: TimeInterval
}

/// Converts any microphone format to 16 kHz mono and to Int16.
final class Resampler {
    static let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(WAV.sampleRate),
                                      channels: 1, interleaved: false)!
    let input: AVAudioFormat
    private let converter: AVAudioConverter

    init?(from input: AVAudioFormat) {
        guard input.sampleRate > 0, input.channelCount > 0,
              let converter = AVAudioConverter(from: input, to: Self.output) else { return nil }
        // Both channels of a stereo microphone, not just the left one.
        converter.downmix = true
        self.input = input
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        guard buffer.format == input, buffer.frameLength > 0 else { return [] }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.output.sampleRate / input.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.output, frameCapacity: capacity) else { return [] }
        var fed = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard let channel = out.floatChannelData?[0], out.frameLength > 0 else { return [] }
        return (0..<Int(out.frameLength)).map { Int16((channel[$0] * 32767).rounded().clamped(to: -32768...32767)) }
    }
}

/// The level shown while speaking: fast up, slow down, sent at most 30 times a second.
struct LevelMeter {
    private(set) var value: Float = 0
    private var lastSent: Float = 0
    private var lastSentAt: CFTimeInterval = 0

    /// `decibels` of a buffer lasting `duration`; returns a value worth sending, if any.
    mutating func feed(decibels: Float, duration: Double, now: CFTimeInterval) -> Float? {
        let target = ((decibels + 55) / 43).clamped(to: 0...1)
        if target > value {
            value += (target - value) * 0.6
        } else {
            value = max(target, value * Float(pow(0.86, duration / 0.021)))
        }
        guard now - lastSentAt >= 1.0 / 30, abs(value - lastSent) > 0.01 else { return nil }
        lastSent = value
        lastSentAt = now
        return value
    }

    mutating func reset() {
        value = 0
        lastSent = 0
    }
}

/// The microphone, on its own queue: converted to 16 kHz mono as it comes in
/// and cut into chunks. The engine only runs while listening, so the orange
/// microphone dot is off the rest of the time.
final class AudioInput: @unchecked Sendable {
    /// A long monologue is cut at the next pause after this long, so its first
    /// part is transcribed while the user goes on talking...
    static let softChunkLimit: Double = 25
    /// ...and anyway after this long.
    static let hardChunkLimit: Double = 60

    private let queue = DispatchQueue(label: "dev.levi.XNotch.lasso.voice", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private let emit: @Sendable (AudioEvent) -> Void
    private let language: String?
    /// Run this Mac's recognizer on every chunk. Its words may be needed for the
    /// note even when they aren't shown while speaking (see `VoiceCapture`).
    private let recognizes: Bool

    // Everything below belongs to `queue`.
    private var resampler: Resampler?
    private var captions: LiveCaptions?
    private var captionsTried = false
    private var running = false
    private var tapped = false
    private var seq = 0
    private var target: UUID?
    private var samples: [Int16] = []
    private var meter = LevelMeter()
    private var configObserver: NSObjectProtocol?

    init(language: String?, recognizes: Bool, emit: @escaping @Sendable (AudioEvent) -> Void) {
        self.language = language
        self.recognizes = recognizes
        // Main thread, in order: the session's bookkeeping relies on opened → captions → closed.
        self.emit = { event in DispatchQueue.main.async { emit(event) } }
    }

    /// Whether a microphone is plugged in at all, from Core Audio: cheap enough
    /// for the key-down path, unlike asking the engine.
    static var hasInputDevice: Bool {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }

    /// Starts the engine off the main thread (it can take a tenth of a second) and opens a chunk.
    func start(target: UUID?) {
        queue.async { [self] in
            guard !running else { return }
            self.target = target
            if recognizes, !captionsTried {
                captionsTried = true
                let emit = self.emit
                captions = LiveCaptions(language: language) { seq, text, isFinal in
                    emit(.caption(seq: seq, text: text, isFinal: isFinal))
                }
            }
            do {
                try tapAndStart()
            } catch {
                teardownEngine()
                emit(.lost("The microphone couldn't start."))
                return
            }
            running = true
            openChunk()
            watchConfiguration()
        }
    }

    /// Ends the current chunk and starts one for `target`.
    func retarget(_ target: UUID?) {
        queue.async { [self] in
            self.target = target
            guard running else { return }
            closeChunk()
            openChunk()
        }
    }

    /// Ends the last chunk and turns the microphone off.
    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            teardownEngine()
            closeChunk()
            meter.reset()
            emit(.level(0))
        }
    }

    /// Turns the microphone off and forgets everything.
    func cancel() {
        queue.async { [self] in
            running = false
            teardownEngine()
            samples = []
            captions?.cancel()
            captions = nil
        }
    }

    /// Runs `body` on the audio queue after everything sent before it.
    func flush(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    // MARK: Engine

    private func tapAndStart() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let resampler = Resampler(from: format) else { throw TranscriptionError.notConnected("No microphone") }
        self.resampler = resampler
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
            self.queue.async { self.process(copy) }
        }
        tapped = true
        engine.prepare()
        try engine.start()
    }

    private func teardownEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if tapped { engine.inputNode.removeTap(onBus: 0) }
        tapped = false
        engine.stop()
    }

    /// AirPods switching to their headset mode, a microphone plugged in or chosen:
    /// the engine stops and its format changes. Pick the new one up and go on.
    private func watchConfiguration() {
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.running else { return }
                if self.tapped { self.engine.inputNode.removeTap(onBus: 0) }
                self.tapped = false
                self.engine.stop()
                do {
                    try self.tapAndStart()
                } catch {
                    self.running = false
                    self.teardownEngine()
                    self.closeChunk()
                    self.emit(.lost("The microphone went away."))
                }
            }
        }
    }

    // MARK: Chunks

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard running, let resampler else { return }
        // A buffer from before a device change has the old format: the resampler skips it.
        let converted = resampler.convert(buffer)
        guard !converted.isEmpty else { return }
        captions?.append(buffer)
        samples.append(contentsOf: converted)
        let duration = Double(converted.count) / Double(WAV.sampleRate)
        if let level = meter.feed(decibels: SilenceGate.decibels(converted), duration: duration, now: CACurrentMediaTime()) {
            emit(.level(level))
        }
        splitLongChunk()
    }

    private func splitLongChunk() {
        let seconds = Double(samples.count) / Double(WAV.sampleRate)
        guard seconds >= Self.softChunkLimit else { return }
        let tail = samples.suffix(WAV.sampleRate * 3 / 10)
        guard seconds >= Self.hardChunkLimit || SilenceGate.decibels(tail) < -42 else { return }
        closeChunk()
        openChunk()
    }

    private func openChunk() {
        seq += 1
        samples = []
        samples.reserveCapacity(WAV.sampleRate * 10)
        emit(.opened(seq: seq, target: target, captions: captions != nil))
        captions?.begin(seq: seq)
    }

    private func closeChunk() {
        captions?.end()
        let recorded = samples
        samples = []
        let speech = SilenceGate.speech(in: recorded).map {
            ClosedChunk(wav: WAV.encode(Array($0.samples)), voiced: $0.voiced)
        }
        emit(.closed(seq: seq, speech: speech))
    }
}
