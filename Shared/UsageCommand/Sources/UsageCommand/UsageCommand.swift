import Foundation

/// Run a noninteractive quota command off the main actor. Never forward diagnostics (login URLs).
public enum UsageCommand {
    public enum Failure: Error { case unavailable }

    public static func run(_ path: String, _ arguments: [String], home: URL? = nil,
                           environment: [String: String] = [:], input: Data? = nil, timeout: Double = 25) async throws -> Data {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        if let home {
            task.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"]
                .merging(environment) { $1 }
        }
        let output = Pipe(), stdin = Pipe()
        task.standardInput = input == nil ? FileHandle.nullDevice : stdin.fileHandleForReading
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try task.run()
                        let stop = DispatchWorkItem { if task.isRunning { task.terminate() } }
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
                        defer { stop.cancel() }
                        if let input {
                            try stdin.fileHandleForWriting.write(contentsOf: input)
                            try stdin.fileHandleForWriting.close()
                        }
                        let data = output.fileHandleForReading.readDataToEndOfFile()
                        task.waitUntilExit()
                        guard task.terminationStatus == 0 else { throw Failure.unavailable }
                        continuation.resume(returning: data)
                    } catch {
                        if task.isRunning { task.terminate() }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            if task.isRunning { task.terminate() }
        }
    }
}
