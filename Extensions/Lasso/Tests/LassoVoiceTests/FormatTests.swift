import AVFoundation
import XCTest
@testable import LassoVoice

final class MultipartTests: XCTestCase {
    func testBodyBytes() {
        var form = Multipart(boundary: "BOUNDARY")
        form.addFile(name: "file", filename: "lasso.wav", contentType: "audio/wav", data: Data([0x00, 0xFF, 0x41]))
        form.addField(name: "language", value: "en")
        let expected = Data("--BOUNDARY\r\nContent-Disposition: form-data; name=\"file\"; filename=\"lasso.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
            + Data([0x00, 0xFF, 0x41])
            + Data("\r\n--BOUNDARY\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nen\r\n--BOUNDARY--\r\n".utf8)
        XCTAssertEqual(form.finished(), expected)
        XCTAssertEqual(form.contentType, "multipart/form-data; boundary=BOUNDARY")
    }

    func testLanguageCode() {
        XCTAssertEqual(AudioUpload.languageCode("en-US"), "en")
        XCTAssertEqual(AudioUpload.languageCode("de"), "de")
        XCTAssertEqual(AudioUpload.languageCode("pt_BR"), "pt")
        XCTAssertNil(AudioUpload.languageCode(nil))
        XCTAssertNil(AudioUpload.languageCode(" "))
    }
}

final class WAVTests: XCTestCase {
    func testHeader() {
        let data = WAV.encode([1, -1, 256])
        XCTAssertEqual(data.count, 44 + 6)
        XCTAssertEqual([UInt8](data.prefix(44)), [
            0x52, 0x49, 0x46, 0x46, 42, 0, 0, 0,               // "RIFF", 36 + 6
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,     // "WAVEfmt "
            16, 0, 0, 0, 1, 0, 1, 0,                            // fmt size, PCM, mono
            0x80, 0x3E, 0, 0, 0x00, 0x7D, 0, 0,                 // 16000 Hz, 32000 B/s
            2, 0, 16, 0,                                        // block align, bits
            0x64, 0x61, 0x74, 0x61, 6, 0, 0, 0,                 // "data", 6 bytes
        ])
        XCTAssertEqual([UInt8](data.suffix(6)), [1, 0, 0xFF, 0xFF, 0, 1])
    }

    func testDecodeRoundTripAndSkipsUnknownChunks() {
        let samples: [Int16] = [0, 1000, -1000, 32767, -32768]
        XCTAssertEqual(WAV.decode(WAV.encode(samples)), WAV.PCM(sampleRate: 16_000, samples: samples))

        // afconvert puts a FLLR chunk before the data.
        var wav = WAV.encode(samples)
        let filler = Data("FLLR".utf8) + Data([4, 0, 0, 0, 0, 0, 0, 0])
        wav.insert(contentsOf: filler, at: 36)
        XCTAssertEqual(WAV.decode(wav)?.samples, samples)
        XCTAssertNil(WAV.decode(Data("not a wav".utf8)))
    }

    func testASCIISafeSurvivesJSON() throws {
        let pcm = WAV.PCM(sampleRate: 16_000, samples: tone(0.5, amplitude: 0.8) + silence(0.1) + [32767, -32768])
        let safe = WAV.asciiSafe(pcm)
        XCTAssertTrue(safe.allSatisfy { $0 < 0x80 }, "every byte must survive as one UTF-8 code unit")
        // 16 kHz isn't ASCII-safe (0x80 0x3E); the nearest rate that is.
        XCTAssertEqual(WAV.asciiSafeRate(near: 16_000), 15_999)
        XCTAssertEqual(safe.subdata(in: 24..<28), Data([0x7F, 0x3E, 0, 0]))
        XCTAssertEqual(safe[34], 8, "8-bit samples")

        // Through the relay request's JSON and back, byte for byte.
        let body = ChatGPTViaHub.multipart(audio: safe, filename: "lasso.wav", language: "en")
        let request = ChatGPTViaHub(hub: HubConnection(origin: URL(string: "https://hub.test:8317")!, managementKey: "k"))
            .request(body, authIndex: "7")
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let text = try XCTUnwrap(decoded["data"] as? String)
        XCTAssertTrue(Data(text.utf8).range(of: safe) != nil)
        XCTAssertEqual(decoded["auth_index"] as? String, "7")
        XCTAssertEqual(decoded["url"] as? String, "https://chatgpt.com/backend-api/transcribe")
        XCTAssertEqual((decoded["header"] as? [String: String])?["Authorization"], "Bearer $TOKEN$")
    }

    func testResamplerMixesDownTo16kInt16() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let resampler = try XCTUnwrap(Resampler(from: format))
        var total: [Int16] = []
        for _ in 0..<20 {  // 20 × 4800 frames = 2 s
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            for channel in 0..<2 {
                for i in 0..<4800 { buffer.floatChannelData![channel][i] = channel == 0 ? 0.5 : 0.3 }
            }
            total += resampler.convert(buffer)
        }
        // The sample-rate filter holds back a few milliseconds; nothing goes missing per buffer.
        XCTAssertEqual(Double(total.count), 32_000, accuracy: 400)
        // Mixed down: the mean of both channels, not only the left one.
        let settled = total.suffix(4000).map(Double.init).reduce(0, +) / 4000 / 32767
        XCTAssertEqual(settled, 0.4, accuracy: 0.05)
    }
}

final class SilenceGateTests: XCTestCase {
    func testDropsSilenceAndShortChunks() {
        XCTAssertNil(SilenceGate.speech(in: silence(2)))
        XCTAssertNil(SilenceGate.speech(in: silence(2, noise: 40)), "room noise is not speech")
        XCTAssertNil(SilenceGate.speech(in: tone(0.3, amplitude: 0.5)), "shorter than 0.4 s")
        XCTAssertNil(SilenceGate.speech(in: silence(1, noise: 30) + tone(0.06, amplitude: 0.5) + silence(1, noise: 30)),
                     "a click is not speech")
    }

    func testTrimsLeadingAndTrailingSilence() throws {
        let samples = silence(1.5, noise: 30) + tone(1.0, amplitude: 0.3) + silence(2.0, noise: 30)
        let speech = try XCTUnwrap(SilenceGate.speech(in: samples))
        let seconds = Double(speech.samples.count) / 16_000
        XCTAssertEqual(seconds, 1.0 + 2 * SilenceGate.padding, accuracy: 0.05)
        XCTAssertEqual(speech.voiced, 1.0, accuracy: 0.05)
        XCTAssertEqual(Double(speech.samples.startIndex) / 16_000, 1.5 - SilenceGate.padding, accuracy: 0.03)
    }

    func testKeepsQuietSpeechInAQuietRoom() {
        XCTAssertNotNil(SilenceGate.speech(in: silence(0.5, noise: 5) + tone(0.8, amplitude: 0.01) + silence(0.5, noise: 5)))
    }

    func testPhantoms() {
        XCTAssertTrue(SilenceGate.isPhantom("Thank you.", voiced: 0.4, heardOnDevice: ""))
        XCTAssertFalse(SilenceGate.isPhantom("Thank you.", voiced: 0.4, heardOnDevice: "thank you"))
        XCTAssertFalse(SilenceGate.isPhantom("Thank you.", voiced: 2.0, heardOnDevice: ""))
        XCTAssertFalse(SilenceGate.isPhantom("Make it blue.", voiced: 0.4, heardOnDevice: ""))
    }
}

final class LevelMeterTests: XCTestCase {
    func testFastAttackSlowReleaseThrottled() {
        var meter = LevelMeter()
        let up = meter.feed(decibels: -12, duration: 0.02, now: 1)
        XCTAssertNotNil(up)
        XCTAssertGreaterThan(up ?? 0, 0.5)
        XCTAssertNil(meter.feed(decibels: -12, duration: 0.02, now: 1.01), "at most 30 updates a second")
        let down = meter.feed(decibels: -100, duration: 0.02, now: 1.1)
        XCTAssertNotNil(down)
        XCTAssertGreaterThan(down ?? 0, 0.4, "falls slowly")
    }
}
