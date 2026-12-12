import Foundation
import LassoCore
import Observation

public enum TranscriptPhase: String, Sendable, Hashable {
    /// On-device words while speaking.
    case live
    /// Audio for this target was sent off.
    case transcribing
    /// The finished text for this target (all its chunks, in order).
    case final
    /// Transcription failed; `text` is the best on-device text, maybe empty.
    case failed
}

/// A change to what one target (a mark, or nil for the general note) says.
public struct NoteUpdate: Sendable, Hashable {
    public var target: UUID?
    public var text: String
    public var phase: TranscriptPhase

    public init(target: UUID?, text: String, phase: TranscriptPhase) {
        self.target = target
        self.text = text
        self.phase = phase
    }
}

/// What everything said during a session came to.
public struct SpokenNotes: Sendable, Hashable {
    /// Said while no mark was the target (before the first mark).
    public var general: String
    public var marks: [UUID: String]

    public init(general: String = "", marks: [UUID: String] = [:]) {
        self.general = general
        self.marks = marks
    }
}

public struct TranscriptionConfig: Sendable, Hashable {
    public var source: TranscriptionSource
    /// BCP-47 like "en"; nil detects it.
    public var language: String?
    /// Show this Mac's words while speaking. Only what is shown: the recognizer
    /// still runs when its words are needed for the note (see `runsLocalRecognition`).
    public var liveCaptions: Bool

    public init(source: TranscriptionSource, language: String?, liveCaptions: Bool) {
        self.source = source
        self.language = language
        self.liveCaptions = liveCaptions
    }

    /// Whether this Mac's recognizer listens along. Always for "This Mac" (its
    /// words are the note) and for Automatic (its words are the last fallback);
    /// for a chosen service only to show live captions.
    var runsLocalRecognition: Bool {
        switch source {
        case .onDevice, .automatic: true
        case .chatGPT, .openAIKey: liveCaptions
        }
    }
}

/// Why the microphone couldn't open, or why what it heard couldn't be written down.
public enum VoiceCaptureError: Error, Sendable, LocalizedError {
    case microphoneNotAllowed
    case noMicrophone
    /// Speech is to be written down on this Mac, and Speech Recognition isn't allowed.
    case speechRecognitionNotAllowed
    /// Speech is to be written down on this Mac, and it can't recognize the language on-device.
    case speechRecognitionUnavailable

    public var errorDescription: String? {
        switch self {
        case .microphoneNotAllowed: "XNotch isn't allowed to use the microphone."
        case .noMicrophone: "No microphone is connected."
        case .speechRecognitionNotAllowed: "XNotch isn't allowed to use Speech Recognition."
        case .speechRecognitionUnavailable: "This Mac can't recognize speech in this language on-device."
        }
    }

    /// Throws when nothing would write speech down: this Mac's recognizer can't
    /// run, and it is the only way (`.onDevice`, or `.automatic` with no service ready).
    /// Checked before recording, so a session never records notes that come back empty.
    static func checkRecognition(source: TranscriptionSource, speechAuthorized: Bool,
                                 speechSupported: () -> Bool, serviceReady: () -> Bool) throws {
        switch source {
        case .chatGPT, .openAIKey: return
        case .onDevice, .automatic: break
        }
        if speechAuthorized, speechSupported() { return }
        if source == .automatic, serviceReady() { return }
        throw speechAuthorized ? VoiceCaptureError.speechRecognitionUnavailable : .speechRecognitionNotAllowed
    }
}

/// Writes a chunk's speech down; `TranscriptionService` in the app, a fake in tests.
protocol ChunkTranscribing: Sendable {
    func transcribe(wav: Data) async throws -> String
}

extension TranscriptionService: ChunkTranscribing {
    func transcribe(wav: Data) async throws -> String {
        try await transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
    }
}

/// The microphone for one session. Speech is cut into chunks: a chunk ends when
/// the target changes or listening stops, and is transcribed right away, so by
/// the time the user lets go most of it is already written down.
@MainActor
@Observable
public final class VoiceCapture {
    /// 0…1, smoothed, updated ~30 times a second while listening.
    public private(set) var level: Float = 0
    public private(set) var isListening = false
    /// Called on the main actor for every live/transcribing/final change.
    @ObservationIgnored public var onUpdate: ((NoteUpdate) -> Void)?

    @ObservationIgnored private let config: TranscriptionConfig
    /// Nil: on-device only.
    @ObservationIgnored private let transcriber: ChunkTranscribing?
    @ObservationIgnored private var input: AudioInput?
    @ObservationIgnored private let makeInput: (@escaping @Sendable (AudioEvent) -> Void) -> AudioInput?
    @ObservationIgnored private let micReady: () throws -> Void
    @ObservationIgnored private var target: UUID?
    @ObservationIgnored private var book = NoteBook()
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    /// Chunks the audio queue hasn't closed yet; finishing waits for them.
    @ObservationIgnored private var unclosed: Set<Int> = []
    @ObservationIgnored private var voiced: [Int: TimeInterval] = [:]
    @ObservationIgnored private var ended = false

    /// How long a chunk without (or failed by) a service waits for this Mac's final words.
    static let captionGrace: Duration = .milliseconds(1500)

    public init(config: TranscriptionConfig) {
        self.config = config
        let service = TranscriptionService(config: config)
        transcriber = config.source == .onDevice ? nil : service
        makeInput = { emit in AudioInput(language: config.language, recognizes: config.runsLocalRecognition, emit: emit) }
        micReady = {
            guard VoicePermissions.micAuthorized else { throw VoiceCaptureError.microphoneNotAllowed }
            guard AudioInput.hasInputDevice else { throw VoiceCaptureError.noMicrophone }
            try VoiceCaptureError.checkRecognition(
                source: config.source, speechAuthorized: VoicePermissions.speechAuthorized,
                speechSupported: { LiveCaptions.recognizer(for: config.language)?.supportsOnDeviceRecognition == true },
                serviceReady: { service.resolveChatGPT().status.isReady || service.resolveOpenAI().status.isReady })
        }
        book.showsLive = config.liveCaptions
    }

    /// For tests: no microphone; feed `handle(_:)` instead.
    init(config: TranscriptionConfig, transcriber: ChunkTranscribing?) {
        self.config = config
        self.transcriber = transcriber
        makeInput = { _ in nil }
        micReady = {}
        book.showsLive = config.liveCaptions
    }

    /// Opens the microphone (or closes it). Throws when there is no microphone
    /// or no permission; the session then goes on without voice.
    public func setListening(_ on: Bool) throws {
        guard on != isListening, !ended else { return }
        if on {
            try micReady()
            if input == nil {
                input = makeInput { [weak self] event in
                    MainActor.assumeIsolated { self?.handle(event) }
                }
            }
            input?.start(target: target)
            isListening = true
        } else {
            input?.stop()
            isListening = false
            level = 0
        }
    }

    /// Speech from now on belongs to `id` (nil: the general note).
    public func setTarget(_ id: UUID?) {
        guard id != target else { return }
        target = id
        input?.retarget(id)
    }

    /// Stops listening and waits up to `timeout` for every chunk's transcript.
    /// Chunks still pending fall back to their on-device text.
    public func finish(timeout: TimeInterval) async -> SpokenNotes {
        try? setListening(false)
        ended = true
        // Everything the audio queue still holds reaches the main thread first.
        if let input {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                input.flush { DispatchQueue.main.async { done.resume() } }
            }
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !(unclosed.isEmpty && book.isSettled), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
        // Out of time: whatever this Mac heard stands in.
        for task in tasks.values { task.cancel() }
        tasks = [:]
        for chunk in book.chunks where !chunk.isComplete {
            book.setRemote(seq: chunk.seq, chunk.remote == .local ? .local : .failed)
            book.setLive(seq: chunk.seq, text: chunk.live, isFinal: true)
            publish(chunk.target)
        }
        let notes = book.notes
        input?.cancel()
        input = nil
        return notes
    }

    /// Stops and discards everything.
    public func cancel() {
        ended = true
        isListening = false
        level = 0
        input?.cancel()
        input = nil
        for task in tasks.values { task.cancel() }
        tasks = [:]
        book = NoteBook()
        book.showsLive = config.liveCaptions
        unclosed = []
        onUpdate = nil
    }

    // MARK: Events

    func handle(_ event: AudioEvent) {
        switch event {
        case let .opened(seq, target, captions):
            unclosed.insert(seq)
            book.open(seq: seq, target: target, captions: captions)
        case let .caption(seq, text, isFinal):
            book.setLive(seq: seq, text: text, isFinal: isFinal)
            if let target = book.target(of: seq) { publish(target) }
        case let .closed(seq, speech):
            unclosed.remove(seq)
            guard let target = book.target(of: seq) else { return }
            if let speech {
                closed(seq: seq, target: target, speech: speech)
            } else {
                book.drop(seq: seq)
                publish(target)
            }
        case let .level(value):
            if isListening || value == 0 { level = value }
        case .lost:
            isListening = false
            level = 0
        }
    }

    private func closed(seq: Int, target: UUID?, speech: ClosedChunk) {
        voiced[seq] = speech.voiced
        guard let transcriber else {
            settleLocally(seq: seq, target: target)
            return
        }
        book.setRemote(seq: seq, .sending)
        publish(target)
        tasks[seq] = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<String, Error>
            do { result = .success(try await transcriber.transcribe(wav: speech.wav)) } catch { result = .failure(error) }
            await self?.transcribed(seq: seq, result: result)
        }
    }

    private func transcribed(seq: Int, result: Result<String, Error>) {
        tasks[seq] = nil
        guard let chunk = book.chunk(seq), !chunk.isComplete else { return }
        switch result {
        case let .success(text) where !SilenceGate.isPhantom(text, voiced: voiced[seq] ?? 0, heardOnDevice: chunk.live):
            book.setRemote(seq: seq, .done(text))
            publish(chunk.target)
        case .success:
            book.setRemote(seq: seq, .done(""))
            publish(chunk.target)
        case .failure(TranscriptionError.notConnected), .failure(TranscriptionError.empty):
            // No service, or it heard nothing: this Mac's words are the note.
            settleLocally(seq: seq, target: chunk.target)
        case .failure(is CancellationError):
            return
        case .failure:
            // This Mac's words stand in, once its recognizer has finished the chunk.
            settleLocally(seq: seq, target: chunk.target, failed: true)
        }
    }

    /// The note is this Mac's words, once its recognizer has finished the chunk
    /// (or `captionGrace` has passed). `failed`: the service failed, and the note
    /// says so once settled.
    private func settleLocally(seq: Int, target: UUID?, failed: Bool = false) {
        book.setRemote(seq: seq, failed ? .failed : .local)
        publish(target)
        guard book.chunk(seq)?.isComplete == false else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.captionGrace)
            guard let self, let chunk = self.book.chunk(seq), !chunk.isComplete else { return }
            self.book.setLive(seq: seq, text: chunk.live, isFinal: true)
            self.publish(target)
        }
    }

    private func publish(_ target: UUID?) {
        guard let update = book.update(for: target) else { return }
        onUpdate?(update)
    }
}
