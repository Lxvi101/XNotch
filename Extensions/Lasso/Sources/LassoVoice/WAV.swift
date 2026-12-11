import Foundation

/// Mono 16-bit PCM WAV: every service takes it, and at 16 kHz it is small
/// enough (32 KB a second) to send while the user is still talking.
enum WAV {
    static let sampleRate = 16_000

    struct PCM: Equatable {
        var sampleRate: Int
        var samples: [Int16]
    }

    static func encode(_ samples: [Int16], sampleRate: Int = WAV.sampleRate) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        let dataSize = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLE(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.appendLE(UInt32(16))                  // fmt chunk size
        data.appendLE(UInt16(1))                   // PCM
        data.appendLE(UInt16(1))                   // mono
        data.appendLE(UInt32(sampleRate))
        data.appendLE(UInt32(sampleRate * 2))      // byte rate
        data.appendLE(UInt16(2))                   // block align
        data.appendLE(UInt16(16))                  // bits per sample
        data.append(contentsOf: Array("data".utf8))
        data.appendLE(dataSize)
        samples.withUnsafeBufferPointer { buffer in
            // Int16 is little-endian on every Mac.
            data.append(UnsafeBufferPointer(start: UnsafeRawPointer(buffer.baseAddress)?
                .assumingMemoryBound(to: UInt8.self), count: buffer.count * 2))
        }
        return data
    }

    /// The samples of a 16-bit PCM WAV (several channels are mixed down), or
    /// nil for anything else. Skips chunks it doesn't know, like `LIST` or `FLLR`.
    static func decode(_ data: Data) -> PCM? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0..<4] == [0x52, 0x49, 0x46, 0x46], bytes[8..<12] == [0x57, 0x41, 0x56, 0x45] else {
            return nil
        }
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        var offset = 12
        var rate = 0, channels = 0, bits = 0, format = 0
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
            let size = u32(offset + 4)
            let body = offset + 8
            if id == "fmt ", body + 16 <= bytes.count {
                format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
            } else if id == "data" {
                guard format == 1 || format == 0xFFFE, bits == 16, channels > 0, rate > 0 else { return nil }
                let end = min(bytes.count, body + size)
                let frames = (end - body) / (2 * channels)
                var samples = [Int16](repeating: 0, count: frames)
                for frame in 0..<frames {
                    var sum = 0
                    for channel in 0..<channels {
                        let at = body + (frame * channels + channel) * 2
                        sum += Int(Int16(bitPattern: UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8))
                    }
                    samples[frame] = Int16(sum / channels)
                }
                return PCM(sampleRate: rate, samples: samples)
            }
            offset = body + size + (size & 1)
        }
        return nil
    }

    /// The same speech as a WAV made only of bytes below 0x80.
    ///
    /// The CLIProxyAPI hub's relay carries a request body as JSON text, so any
    /// byte above 0x7F comes out the other side re-encoded as UTF-8 and the
    /// audio is ruined. Seven-bit unsigned samples (normalized to the loudest
    /// one, ~42 dB of range: plenty for speech) and a sample rate whose bytes
    /// are all below 0x80 (16 kHz → 15,999 Hz, 0.006% slow, far below what
    /// anyone or any model can hear) survive the trip byte for byte.
    static func asciiSafe(_ pcm: PCM) -> Data {
        let rate = asciiSafeRate(near: pcm.sampleRate)
        let peak = max(1, pcm.samples.lazy.map { abs(Int($0)) }.max() ?? 1)
        let gain = 63.0 / Double(peak)
        var body = [UInt8](repeating: 64, count: pcm.samples.count)
        for (index, sample) in pcm.samples.enumerated() {
            body[index] = UInt8(clamping: Int((64 + Double(sample) * gain).rounded()).clamped(to: 1...127))
        }
        // Sizes are bytes in the header too: pad with silence until they are safe.
        while !(isASCIISafe(UInt32(body.count)) && isASCIISafe(UInt32(body.count + 36)) && body.count.isMultiple(of: 2)) {
            body.append(64)
        }
        var data = Data(capacity: 44 + body.count)
        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLE(UInt32(36 + body.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.appendLE(UInt32(16))
        data.appendLE(UInt16(1))
        data.appendLE(UInt16(1))
        data.appendLE(UInt32(rate))
        data.appendLE(UInt32(rate))                // byte rate: one byte per sample
        data.appendLE(UInt16(1))
        data.appendLE(UInt16(8))
        data.append(contentsOf: Array("data".utf8))
        data.appendLE(UInt32(body.count))
        data.append(contentsOf: body)
        return data
    }

    static func asciiSafeRate(near rate: Int) -> Int {
        for delta in 0..<512 {
            if isASCIISafe(UInt32(rate - delta)) { return rate - delta }
            if isASCIISafe(UInt32(rate + delta)) { return rate + delta }
        }
        return 11_025
    }

    static func isASCIISafe(_ value: UInt32) -> Bool {
        withUnsafeBytes(of: value.littleEndian) { $0.allSatisfy { $0 < 0x80 } }
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
