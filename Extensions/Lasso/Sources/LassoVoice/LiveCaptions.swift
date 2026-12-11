import AVFoundation
import Foundation
import Speech

/// On-device words while the user speaks, restarted for every chunk so the
/// words land on the mark being talked about. Only ever on this Mac: where the
/// recognizer can't run on-device there are no live captions at all, rather than
/// audio going to Apple's servers.
///
/// `begin`, `append` and `end` are called on the audio queue only.
final class LiveCaptions: @unchecked Sendable {
    /// Text for a chunk; `isFinal` once the recognizer is done with it.
    typealias Handler = @Sendable (_ seq: Int, _ text: String, _ isFinal: Bool) -> Void

    private let recognizer: SFSpeechRecognizer
    private let onText: Handler
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Ended chunks whose final words are still coming, held until the session ends.
    private var ending: [SFSpeechRecognitionTask] = []
    private var seq = 0

    /// Nil when Speech Recognition isn't allowed or can't run on this Mac for the language.
    init?(language: String?, onText: @escaping Handler) {
        guard VoicePermissions.speechAuthorized, let recognizer = Self.recognizer(for: language),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else { return nil }
        // Results arrive off the main thread; the handler hops to it itself.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        recognizer.queue = queue
        self.recognizer = recognizer
        self.onText = onText
    }

    /// The recognizer for a BCP-47 language like "de" or "en-GB", else the user's own
    /// locale. A bare language picks its region from the user's locale when it can.
    static func recognizer(for language: String?) -> SFSpeechRecognizer? {
        guard let language = language.nonEmpty else { return SFSpeechRecognizer() }
        let wanted = Locale(identifier: language)
        if wanted.region != nil, let exact = SFSpeechRecognizer(locale: wanted) { return exact }
        let code = wanted.language.languageCode?.identifier ?? language
        let supported = SFSpeechRecognizer.supportedLocales().filter { $0.language.languageCode?.identifier == code }
        let region = Locale.current.region
        let pick = supported.first { $0.region == region } ?? supported.sorted { $0.identifier < $1.identifier }.first
        return pick.flatMap(SFSpeechRecognizer.init(locale:))
    }

    func begin(seq: Int) {
        end()
        self.seq = seq
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        self.request = request
        let onText = self.onText
        task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let isFinal = result?.isFinal == true || error != nil
            // An error ("no speech detected") still ends this chunk's words.
            if result != nil || isFinal { onText(seq, text, isFinal) }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        request?.append(buffer)
    }

    /// No more audio for the current chunk; its final words follow shortly.
    func end() {
        request?.endAudio()
        if let task { ending.append(task) }
        request = nil
        task = nil
    }

    func cancel() {
        task?.cancel()
        ending.forEach { $0.cancel() }
        ending = []
        request = nil
        task = nil
    }
}
