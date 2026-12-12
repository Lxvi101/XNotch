import LassoCore
import XCTest
@testable import LassoVoice

/// Answers each chunk after a delay chosen by its first sample, so tests decide
/// the order transcripts come back in.
struct FakeTranscriber: ChunkTranscribing {
    /// Sample value → (delay, outcome).
    var script: [Int16: (delay: Double, result: Result<String, TranscriptionError>)]

    func transcribe(wav: Data) async throws -> String {
        let key = WAV.decode(wav)?.samples.first ?? 0
        guard let (delay, result) = script[key] else { throw TranscriptionError.empty }
        try await Task.sleep(for: .seconds(delay))
        return try result.get()
    }
}

@MainActor
final class VoiceCaptureTests: XCTestCase {
    let markA = UUID()
    let markB = UUID()

    /// A chunk whose WAV starts with `key`, so the fake knows which it is.
    private func chunk(_ key: Int16) -> ClosedChunk {
        ClosedChunk(wav: WAV.encode([key] + tone(0.5, amplitude: 0.3)), voiced: 2)
    }

    private func capture(_ script: [Int16: (Double, Result<String, TranscriptionError>)],
                         source: TranscriptionSource = .automatic,
                         liveCaptions: Bool = true) -> (VoiceCapture, () -> [NoteUpdate]) {
        let transcriber: ChunkTranscribing? = source == .onDevice ? nil : FakeTranscriber(script: script.mapValues { ($0.0, $0.1) })
        let capture = VoiceCapture(config: TranscriptionConfig(source: source, language: nil, liveCaptions: liveCaptions),
                                   transcriber: transcriber)
        var updates: [NoteUpdate] = []
        capture.onUpdate = { updates.append($0) }
        return (capture, { updates })
    }

    func testChunksOfOneTargetJoinInSpokenOrder() async {
        let (capture, updates) = capture([1: (0.3, .success("Make the button")), 2: (0.05, .success("bigger and blue.")),
                                          3: (0.1, .success("Remove this."))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make the", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        capture.handle(.opened(seq: 2, target: markB, captions: true))
        capture.handle(.closed(seq: 2, speech: chunk(3)))
        // Back to A (the user undid B): A's second chunk finishes first, but stays second.
        capture.handle(.opened(seq: 3, target: markA, captions: true))
        capture.handle(.closed(seq: 3, speech: chunk(2)))

        let notes = await capture.finish(timeout: 3)
        XCTAssertEqual(notes.marks[markA], "Make the button bigger and blue.")
        XCTAssertEqual(notes.marks[markB], "Remove this.")
        XCTAssertEqual(notes.general, "")

        let forA = updates().filter { $0.target == markA }
        XCTAssertEqual(forA.first, NoteUpdate(target: markA, text: "make the", phase: .live))
        XCTAssertTrue(forA.contains { $0.phase == .transcribing })
        XCTAssertEqual(forA.last, NoteUpdate(target: markA, text: "Make the button bigger and blue.", phase: .final))
        // Never final while one of its chunks was still out.
        XCTAssertFalse(forA.dropLast().contains { $0.phase == .final })
    }

    func testGeneralNoteBeforeTheFirstMark() async {
        let (capture, _) = capture([5: (0.01, .success("On the pricing page"))])
        capture.handle(.opened(seq: 1, target: nil, captions: false))
        capture.handle(.closed(seq: 1, speech: chunk(5)))
        capture.handle(.opened(seq: 2, target: markA, captions: false))
        capture.handle(.closed(seq: 2, speech: nil))
        let notes = await capture.finish(timeout: 2)
        XCTAssertEqual(notes, SpokenNotes(general: "On the pricing page", marks: [:]))
    }

    func testSilenceIsDroppedAndClearsWhatWasShown() async {
        let (capture, updates) = capture([:])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "uh", isFinal: false))
        capture.handle(.closed(seq: 1, speech: nil))
        let notes = await capture.finish(timeout: 1)
        XCTAssertNil(notes.marks[markA])
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "", phase: .final))
    }

    func testFailureFallsBackToOnDeviceWords() async {
        let (capture, updates) = capture([1: (0.01, .failure(.rejected(status: 500, message: "boom")))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make it red", isFinal: true))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        let notes = await capture.finish(timeout: 2)
        XCTAssertEqual(notes.marks[markA], "make it red")
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "make it red", phase: .failed))
    }

    func testNoServiceUsesOnDeviceWordsAsFinal() async {
        let (capture, updates) = capture([1: (0.01, .failure(.notConnected("no login")))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make it", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNotEqual(updates().last?.phase, .final, "waits for this Mac's last words")
        capture.handle(.caption(seq: 1, text: "make it green", isFinal: true))
        let notes = await capture.finish(timeout: 2)
        XCTAssertEqual(notes.marks[markA], "make it green")
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "make it green", phase: .final))
    }

    func testOnDeviceSource() async {
        let (capture, updates) = capture([:], source: .onDevice)
        capture.handle(.opened(seq: 1, target: nil, captions: true))
        capture.handle(.caption(seq: 1, text: "hello", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        capture.handle(.caption(seq: 1, text: "Hello there.", isFinal: true))
        let notes = await capture.finish(timeout: 1)
        XCTAssertEqual(notes.general, "Hello there.")
        XCTAssertEqual(updates().last?.phase, .final)
    }

    func testFinishTimesOutWithBestText() async {
        let (capture, updates) = capture([1: (5, .success("too late"))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "on device", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        let started = Date()
        let notes = await capture.finish(timeout: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertEqual(notes.marks[markA], "on device")
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "on device", phase: .failed))
    }

    func testPhantomThankYouIsDropped() async {
        let (capture, _) = capture([1: (0.01, .success("Thank you."))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.closed(seq: 1, speech: ClosedChunk(wav: WAV.encode([1] + tone(0.5, amplitude: 0.1)), voiced: 0.3)))
        capture.handle(.caption(seq: 1, text: "", isFinal: true))
        let notes = await capture.finish(timeout: 1)
        XCTAssertNil(notes.marks[markA])
    }

    func testCancelDiscards() async {
        let (capture, updates) = capture([1: (0.05, .success("never"))])
        capture.handle(.opened(seq: 1, target: markA, captions: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        let before = updates().count
        capture.cancel()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(updates().count, before)
    }

    // MARK: Live captions off

    func testLocalRecognitionRunsWhenItsWordsAreNeeded() {
        func runs(_ source: TranscriptionSource, captions: Bool) -> Bool {
            TranscriptionConfig(source: source, language: nil, liveCaptions: captions).runsLocalRecognition
        }
        // Its words are the note, or Automatic's last fallback: captions or not.
        XCTAssertTrue(runs(.onDevice, captions: false))
        XCTAssertTrue(runs(.automatic, captions: false))
        XCTAssertTrue(runs(.onDevice, captions: true))
        // A chosen service: only to show captions.
        XCTAssertFalse(runs(.chatGPT, captions: false))
        XCTAssertFalse(runs(.openAIKey, captions: false))
        XCTAssertTrue(runs(.chatGPT, captions: true))
    }

    func testOnDeviceWithoutCaptionsStillWritesTheNote() async {
        let (capture, updates) = capture([:], source: .onDevice, liveCaptions: false)
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make it", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        capture.handle(.caption(seq: 1, text: "Make it green.", isFinal: true))
        let notes = await capture.finish(timeout: 2)
        XCTAssertEqual(notes.marks[markA], "Make it green.")
        // Nothing shown while speaking; the words arrive as the final note.
        XCTAssertFalse(updates().contains { $0.phase != .final && !$0.text.isEmpty })
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "Make it green.", phase: .final))
    }

    func testAutomaticFallbackWithoutCaptionsUsesThisMacsWords() async {
        let (capture, updates) = capture([1: (0.01, .failure(.notConnected("no login")))], liveCaptions: false)
        capture.handle(.opened(seq: 1, target: nil, captions: true))
        capture.handle(.caption(seq: 1, text: "on the", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(updates().last?.text ?? "", "", "live words stay hidden with captions off")
        capture.handle(.caption(seq: 1, text: "On the pricing page", isFinal: true))
        let notes = await capture.finish(timeout: 2)
        XCTAssertEqual(notes.general, "On the pricing page")
        XCTAssertEqual(updates().last, NoteUpdate(target: nil, text: "On the pricing page", phase: .final))
    }

    func testRecognitionCheckBeforeRecording() {
        func check(_ source: TranscriptionSource, authorized: Bool, supported: Bool, service: Bool) -> VoiceCaptureError? {
            do {
                try VoiceCaptureError.checkRecognition(source: source, speechAuthorized: authorized,
                                                       speechSupported: { supported }, serviceReady: { service })
                return nil
            } catch {
                return error as? VoiceCaptureError
            }
        }
        XCTAssertNil(check(.onDevice, authorized: true, supported: true, service: false))
        XCTAssertEqual(check(.onDevice, authorized: false, supported: true, service: true), .speechRecognitionNotAllowed)
        XCTAssertEqual(check(.onDevice, authorized: true, supported: false, service: true), .speechRecognitionUnavailable)
        // Automatic: fine as long as a service can write it down.
        XCTAssertNil(check(.automatic, authorized: false, supported: false, service: true))
        XCTAssertEqual(check(.automatic, authorized: false, supported: true, service: false), .speechRecognitionNotAllowed)
        // A chosen service doesn't need this Mac.
        XCTAssertNil(check(.chatGPT, authorized: false, supported: false, service: false))
        XCTAssertNil(check(.openAIKey, authorized: false, supported: false, service: false))
    }

    // MARK: Service failure keeps this Mac's last words

    func testFailureWaitsForThisMacsFinalWords() async {
        let (capture, updates) = capture([1: (0.01, .failure(.rejected(status: 500, message: "boom")))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make it", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNotEqual(updates().last?.phase, .failed, "waits for this Mac's last words")
        // The recognizer finishes while the session is already finishing.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            capture.handle(.caption(seq: 1, text: "make it red", isFinal: true))
        }
        let notes = await capture.finish(timeout: 3)
        XCTAssertEqual(notes.marks[markA], "make it red")
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "make it red", phase: .failed))
    }

    func testFailureWaitIsBounded() async {
        let (capture, updates) = capture([1: (0.01, .failure(.rejected(status: 500, message: "boom")))])
        capture.handle(.opened(seq: 1, target: markA, captions: true))
        capture.handle(.caption(seq: 1, text: "make it", isFinal: false))
        capture.handle(.closed(seq: 1, speech: chunk(1)))
        let started = Date()
        let notes = await capture.finish(timeout: 10)
        let grace = Double(VoiceCapture.captionGrace.components.seconds)
            + Double(VoiceCapture.captionGrace.components.attoseconds) / 1e18
        XCTAssertLessThan(Date().timeIntervalSince(started), grace + 1)
        XCTAssertEqual(notes.marks[markA], "make it")
        XCTAssertEqual(updates().last, NoteUpdate(target: markA, text: "make it", phase: .failed))
    }

    func testNoteBookFailedChunkSettlesWithThisMacsWords() {
        var book = NoteBook()
        book.open(seq: 1, target: nil, captions: true)
        book.setLive(seq: 1, text: "half", isFinal: false)
        book.setRemote(seq: 1, .failed)
        XCTAssertFalse(book.isSettled)
        XCTAssertEqual(book.phase(for: nil), .transcribing)
        book.setLive(seq: 1, text: "half done", isFinal: true)
        XCTAssertTrue(book.isSettled)
        XCTAssertEqual(book.phase(for: nil), .failed)
        XCTAssertEqual(book.text(for: nil), "half done")
    }
}
