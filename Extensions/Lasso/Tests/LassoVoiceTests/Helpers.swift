import Foundation
@testable import LassoVoice

/// Answers requests from a closure and remembers them.
final class FakeHTTP: HTTPSending, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: @Sendable (URLRequest, Int) throws -> (Int, Data)

    /// `handler` gets the request and how many came before it.
    init(_ handler: @escaping @Sendable (URLRequest, Int) throws -> (Int, Data)) {
        self.handler = handler
    }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        let count = lock.withLock { () -> Int in
            _requests.append(request)
            return _requests.count - 1
        }
        let (status, data) = try handler(request, count)
        return (status, data)
    }
}

func json(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

/// An unsigned JWT with these claims, like the tokens Codex keeps.
func makeJWT(_ claims: [String: Any]) -> String {
    func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return encode(json(["alg": "none"])) + "." + encode(json(claims)) + ".sig"
}

/// A temporary folder that is removed when the test ends.
final class TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("lasso-voice-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func write(_ name: String, _ text: String) {
        let file = url.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: file)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// `seconds` of a tone at `amplitude` (0…1), 16 kHz.
func tone(_ seconds: Double, amplitude: Double, frequency: Double = 220) -> [Int16] {
    let count = Int(seconds * Double(WAV.sampleRate))
    return (0..<count).map { Int16(sin(2 * .pi * frequency * Double($0) / Double(WAV.sampleRate)) * amplitude * 32767) }
}

func silence(_ seconds: Double, noise: Int16 = 0) -> [Int16] {
    var generator = SystemRandomNumberGenerator()
    return (0..<Int(seconds * Double(WAV.sampleRate))).map { _ in noise == 0 ? 0 : Int16.random(in: -noise...noise, using: &generator) }
}
