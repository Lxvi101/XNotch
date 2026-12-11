import LassoCore
import XCTest
@testable import LassoVoice

/// Sends real speech through the real services. Off unless asked for:
///
///     say -o /tmp/lasso-say.aiff "Make this button bigger and blue"
///     afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/lasso-say.aiff /tmp/lasso-say.wav
///     LASSO_LIVE=1 swift test --filter LiveTranscriptionTests
///
/// `LASSO_LIVE_WAV` picks another file. `LASSO_LIVE_CHATGPT_AUTH` names a file with a
/// ChatGPT login (Codex's auth.json, or a CLIProxyAPI auth file) to try the direct
/// route with; it is only read. Prints the route and the transcript, never a token.
final class LiveTranscriptionTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func speech() throws -> Data {
        try XCTSkipUnless(environment["LASSO_LIVE"] == "1", "Set LASSO_LIVE=1 to call the real services.")
        let path = environment["LASSO_LIVE_WAV"] ?? "/tmp/lasso-say.wav"
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    func testAutomaticChain() async throws {
        let wav = try speech()
        let service = TranscriptionService(config: TranscriptionConfig(source: .automatic, language: nil, liveCaptions: false))
        let status = await service.status()
        print("LASSO-LIVE route: \(status.title), \(status.detail), ready: \(status.isReady)")
        let started = Date()
        let text = try await service.transcribe(audio: wav, contentType: "audio/wav", filename: "lasso.wav")
        print("LASSO-LIVE transcript (\(String(format: "%.2f", Date().timeIntervalSince(started))) s): \(text)")
        XCTAssertTrue(text.lowercased().contains("button"))
    }

    func testDirectChatGPT() async throws {
        let wav = try speech()
        let path = try XCTUnwrap(environment["LASSO_LIVE_CHATGPT_AUTH"].map { ($0 as NSString).expandingTildeInPath },
                                 "Set LASSO_LIVE_CHATGPT_AUTH to try the direct route.")
        guard case let .chatGPT(login) = CodexAuth.parse(try Data(contentsOf: URL(fileURLWithPath: path))) else {
            return XCTFail("No ChatGPT login in that file.")
        }
        print("LASSO-LIVE direct: account id \(login.accountID == nil ? "missing" : "present"), expired: \(login.isExpired())")
        let started = Date()
        let text = try await ChatGPTDirect(login: login).transcribe(
            AudioUpload(audio: wav, contentType: "audio/wav", filename: "lasso.wav", language: "en"), http: URLSessionSender())
        print("LASSO-LIVE direct transcript (\(String(format: "%.2f", Date().timeIntervalSince(started))) s): \(text)")
        XCTAssertTrue(text.lowercased().contains("button"))
    }

    /// The chunk pipeline on a real recording, minus the microphone: resample, gate, encode, send.
    func testPipelineFromAIFF() async throws {
        _ = try speech()
        let url = URL(fileURLWithPath: environment["LASSO_LIVE_AIFF"] ?? "/tmp/lasso-say.aiff")
        let file = try AVAudioFileReader(url: url)
        let samples = try file.read16k()
        let padded = [Int16](repeating: 0, count: 16_000) + samples + [Int16](repeating: 0, count: 16_000)
        let speech = try XCTUnwrap(SilenceGate.speech(in: padded))
        print("LASSO-LIVE pipeline: \(padded.count) samples → \(speech.samples.count) after trimming, voiced \(speech.voiced) s")
        let service = TranscriptionService(config: TranscriptionConfig(source: .automatic, language: nil, liveCaptions: false))
        let text = try await service.transcribe(wav: WAV.encode(Array(speech.samples)))
        print("LASSO-LIVE pipeline transcript: \(text)")
        XCTAssertTrue(text.lowercased().contains("button"))
    }
}

import AVFoundation

/// Reads a file through the same resampler the microphone uses.
struct AVAudioFileReader {
    let file: AVAudioFile

    init(url: URL) throws { file = try AVAudioFile(forReading: url) }

    func read16k() throws -> [Int16] {
        let format = file.processingFormat
        let resampler = try XCTUnwrap(Resampler(from: format))
        var out: [Int16] = []
        while file.framePosition < file.length {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
            try file.read(into: buffer, frameCount: 2048)
            if buffer.frameLength == 0 { break }
            out += resampler.convert(buffer)
        }
        return out
    }
}
