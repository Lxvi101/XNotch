import Foundation

// MARK: Silence

/// Finds the speech in a chunk. Whisper-style models invent words ("Thank you.")
/// when handed silence, so silence is never sent: a chunk without speech is
/// dropped, and the quiet before and after the words is trimmed off.
enum SilenceGate {
    /// 20 ms frames.
    static let frameDuration = 0.02
    /// Shorter chunks are a tap of the key or a breath, not a note.
    static let minimumDuration = 0.4
    /// Frames above the speech threshold a chunk needs, in seconds: a click or a
    /// bump of the desk is shorter.
    static let minimumSpeech = 0.12
    /// Kept around the words so their first and last sounds aren't clipped.
    static let padding = 0.25

    struct Speech: Equatable {
        var samples: ArraySlice<Int16>
        /// Seconds of frames above the threshold.
        var voiced: TimeInterval
    }

    static func speech(in samples: [Int16], sampleRate: Int = WAV.sampleRate) -> Speech? {
        guard Double(samples.count) / Double(sampleRate) >= minimumDuration else { return nil }
        let frame = max(1, Int(Double(sampleRate) * frameDuration))
        let levels = frameLevels(samples, frame: frame)
        let threshold = self.threshold(levels)
        let loud = levels.indices.filter { levels[$0] >= threshold }
        guard let first = loud.first, let last = loud.last,
              Double(loud.count) * frameDuration >= minimumSpeech else { return nil }
        let pad = Int(padding / frameDuration)
        let start = max(0, first - pad) * frame
        let end = min(samples.count, (last + 1 + pad) * frame)
        return Speech(samples: samples[start..<end], voiced: Double(loud.count) * frameDuration)
    }

    /// RMS of each frame in dBFS (-100 for digital silence).
    static func frameLevels(_ samples: [Int16], frame: Int) -> [Float] {
        stride(from: 0, to: samples.count, by: frame).map { start in
            decibels(samples[start..<min(samples.count, start + frame)])
        }
    }

    static func decibels<C: Collection>(_ samples: C) -> Float where C.Element == Int16 {
        guard !samples.isEmpty else { return -100 }
        var sum: Double = 0
        for sample in samples {
            let value = Double(sample) / 32768
            sum += value * value
        }
        let rms = (sum / Double(samples.count)).squareRoot()
        return rms > 0 ? max(-100, Float(20 * log10(rms))) : -100
    }

    /// 12 dB over the chunk's own noise floor (its quietest 15% of frames), but
    /// never below -50 dBFS (a quiet room) or above -30 dBFS (so a chunk that is
    /// all talking still counts as talking).
    static func threshold(_ levels: [Float]) -> Float {
        guard !levels.isEmpty else { return -50 }
        let sorted = levels.sorted()
        let floor = sorted[min(sorted.count - 1, sorted.count * 15 / 100)]
        return min(-30, max(-50, floor + 12))
    }

    /// What these models say when there was nothing to hear. Dropped when the
    /// chunk was barely voiced and this Mac heard no words either.
    static let phantoms: Set<String> = [
        "thank you", "thanks", "thank you very much", "thanks for watching", "thank you for watching",
        "you", "bye", "okay", "so", "subtitles by the amara.org community", "vielen dank", "danke",
        "untertitel im auftrag des zdf", "merci", "gracias",
    ]

    static func isPhantom(_ text: String, voiced: TimeInterval, heardOnDevice: String) -> Bool {
        guard voiced < 1.0, heardOnDevice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let normalized = text.lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        return phantoms.contains(normalized)
    }
}

// MARK: Notes

/// Puts the chunks back together per target. Chunks are transcribed at the same
/// time and finish in any order; a target's text is always its chunks in the
/// order they were spoken.
struct NoteBook {
    enum Remote: Equatable {
        /// Still being spoken.
        case recording
        /// Sent off for transcription.
        case sending
        /// The service's text.
        case done(String)
        /// No service: this Mac's words are the note, once its recognizer is done.
        case local
        /// The service failed; this Mac's words stand in, once its recognizer is done.
        case failed
    }

    struct Chunk: Equatable {
        let seq: Int
        let target: UUID?
        var live = ""
        /// The on-device recognizer is done with this chunk (or isn't running).
        var liveFinal = false
        var remote = Remote.recording

        var text: String {
            if case let .done(text) = remote { return text }
            return live
        }

        var isComplete: Bool {
            switch remote {
            case .done: true
            case .local, .failed: liveFinal
            case .recording, .sending: false
            }
        }

        /// What is shown while the chunk is still going: this Mac's words only
        /// when live captions are on.
        func shownText(showsLive: Bool) -> String {
            if case let .done(text) = remote { return text }
            return showsLive || isComplete ? live : ""
        }
    }

    private(set) var chunks: [Chunk] = []
    /// Live captions on: this Mac's words are shown while speaking. Off, they
    /// only show once they are a chunk's settled text.
    var showsLive = true
    /// Last update sent per target, so an unchanged one isn't sent again.
    private var sent: [UUID?: NoteUpdate] = [:]

    var isSettled: Bool { chunks.allSatisfy(\.isComplete) }

    /// `captions`: this Mac's recognizer listens to the chunk, so its words are worth waiting for.
    mutating func open(seq: Int, target: UUID?, captions: Bool) {
        guard index(seq) == nil else { return }
        let at = chunks.firstIndex { $0.seq > seq } ?? chunks.count
        chunks.insert(Chunk(seq: seq, target: target, liveFinal: !captions), at: at)
    }

    /// Silence: as if it was never said.
    mutating func drop(seq: Int) {
        chunks.removeAll { $0.seq == seq }
    }

    mutating func setLive(seq: Int, text: String, isFinal: Bool) {
        guard let i = index(seq) else { return }
        chunks[i].live = text
        if isFinal { chunks[i].liveFinal = true }
    }

    mutating func setRemote(seq: Int, _ remote: Remote) {
        guard let i = index(seq) else { return }
        chunks[i].remote = remote
    }

    func chunk(_ seq: Int) -> Chunk? { index(seq).map { chunks[$0] } }

    func target(of seq: Int) -> UUID?? { chunk(seq).map(\.target) }

    func text(for target: UUID?) -> String {
        joined(chunks.filter { $0.target == target }.map(\.text))
    }

    /// What updates show for `target` (see `showsLive`).
    func shownText(for target: UUID?) -> String {
        joined(chunks.filter { $0.target == target }.map { $0.shownText(showsLive: showsLive) })
    }

    private func joined(_ texts: [String]) -> String {
        texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func phase(for target: UUID?) -> TranscriptPhase {
        let mine = chunks.filter { $0.target == target }
        if mine.contains(where: { $0.remote == .recording }) { return .live }
        if mine.contains(where: { !$0.isComplete }) { return .transcribing }
        if mine.contains(where: { $0.remote == .failed }) { return .failed }
        return .final
    }

    /// The update for `target` if it differs from the last one sent. A target whose
    /// chunks were all dropped gets an empty final, but only if it showed something.
    mutating func update(for target: UUID?) -> NoteUpdate? {
        let hasChunks = chunks.contains { $0.target == target }
        let next: NoteUpdate
        if hasChunks {
            next = NoteUpdate(target: target, text: shownText(for: target), phase: phase(for: target))
        } else {
            guard let last = sent[target], !(last.text.isEmpty && last.phase == .final) else { return nil }
            next = NoteUpdate(target: target, text: "", phase: .final)
        }
        // Nothing heard yet: no point telling anyone.
        if sent[target] == nil, next.text.isEmpty, next.phase == .live { return nil }
        guard sent[target] != next else { return nil }
        sent[target] = next
        return next
    }

    var notes: SpokenNotes {
        var notes = SpokenNotes(general: text(for: nil))
        for target in Set(chunks.compactMap(\.target)) {
            let text = self.text(for: target)
            if !text.isEmpty { notes.marks[target] = text }
        }
        return notes
    }

    private func index(_ seq: Int) -> Int? { chunks.firstIndex { $0.seq == seq } }
}
