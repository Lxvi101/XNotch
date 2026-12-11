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
                         source: TranscriptionSource = .automatic) -> (VoiceCapture, () -> [NoteUpdate]) {
        let transcriber: ChunkTranscribing? = source == .onDevice ? nil : FakeTranscriber(script: script.mapValues { ($0.0, $0.1) })
        let capture = VoiceCapture(config: TranscriptionConfig(source: source, language: nil, liveCaptions: true),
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
}
