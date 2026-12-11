import AppKit
import Foundation

/// A shell script of your own on the wheel's outer ring, with its own icon.
/// It gets the files as arguments, and what it makes is the result.
struct CustomScript: Codable, Hashable, Sendable, Identifiable {
    enum Run: String, Codable, CaseIterable, Identifiable, Sendable {
        case eachFile, allFiles

        var id: String { rawValue }

        var title: String {
            switch self {
            case .eachFile: "Once for each file"
            case .allFiles: "Once with all the files"
            }
        }
    }

    enum Result: String, Codable, CaseIterable, Identifiable, Sendable {
        case files, clipboard

        var id: String { rawValue }

        var title: String {
            switch self {
            case .files: "The files it makes"
            case .clipboard: "Copy what it prints"
            }
        }
    }

    var id = UUID()
    var name: String
    var symbol: String
    var kinds: Set<FileKind>
    var source: String
    var run = Run.eachFile
    var result = Result.files

    static let fallbackSymbol = "terminal"

    static func new(for kind: FileKind) -> CustomScript {
        CustomScript(name: "", symbol: fallbackSymbol, kinds: [kind], source: "")
    }

    var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Script" : trimmed
    }

    var ringID: String { "script:" + id.uuidString }

    /// The chosen symbol if macOS has it, so a typo never leaves a blank slice.
    var displaySymbol: String {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? Self.fallbackSymbol : symbol
    }

    var isRunnable: Bool {
        !kinds.isEmpty && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Decoded leniently, so a script saved by a later version still loads.
    private enum CodingKeys: String, CodingKey { case id, name, symbol, kinds, source, run, result }

    init(id: UUID = UUID(), name: String, symbol: String, kinds: Set<FileKind>, source: String,
         run: Run = .eachFile, result: Result = .files) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.kinds = kinds
        self.source = source
        self.run = run
        self.result = result
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        symbol = try container.decodeIfPresent(String.self, forKey: .symbol) ?? Self.fallbackSymbol
        let kindNames = try container.decodeIfPresent([String].self, forKey: .kinds) ?? []
        kinds = Set(kindNames.compactMap(FileKind.init(rawValue:)))
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
        run = (try? container.decodeIfPresent(Run.self, forKey: .run)) ?? .eachFile
        result = (try? container.decodeIfPresent(Result.self, forKey: .result)) ?? .files
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(symbol, forKey: .symbol)
        try container.encode(FileKind.allCases.filter(kinds.contains).map(\.rawValue), forKey: .kinds)
        try container.encode(source, forKey: .source)
        try container.encode(run, forKey: .run)
        try container.encode(result, forKey: .result)
    }
}

/// Runs a script in zsh as a login shell, so tools from Homebrew and the
/// PATH set up in ~/.zprofile are there, as in Terminal.
enum ScriptEngine {
    struct Outcome: Sendable {
        var status: Int32
        var output: String
        var error: String
    }

    static let shell = URL(fileURLWithPath: "/bin/zsh")

    static func run(_ script: CustomScript, files: [URL], directory: URL, kind: FileKind) async throws -> Outcome {
        let process = Process()
        process.executableURL = shell
        // zsh -c takes $0 next, then the arguments: "$@" is the files.
        process.arguments = ["-l", "-c", script.source, script.title] + files.map(\.path)
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.environment = ProcessInfo.processInfo.environment.merging([
            "XNOTCH_OUTPUT_DIR": directory.path,
            "XNOTCH_FILE_KIND": kind.rawValue,
        ]) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let state = State()
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { state.append(data, error: false) }
        }
        err.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { state.append(data, error: true) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, Error>) in
                process.terminationHandler = { process in
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    state.append(out.fileHandleForReading.readDataToEndOfFile(), error: false)
                    state.append(err.fileHandleForReading.readDataToEndOfFile(), error: true)
                    if state.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: Outcome(status: process.terminationStatus,
                                                               output: state.text(error: false),
                                                               error: state.text(error: true)))
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            state.cancel()
            guard process.isRunning else { return }
            // zsh doesn't pass SIGTERM on, so what the script started goes first.
            let children = Process()
            children.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            children.arguments = ["-TERM", "-P", String(process.processIdentifier)]
            try? children.run()
            children.waitUntilExit()
            process.terminate()
        }
    }

    /// The line that says what went wrong: the last thing the script complained about.
    static func failure(_ outcome: Outcome) -> String {
        func lines(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if let line = lines(outcome.error).last ?? lines(outcome.output).last { return String(line.prefix(160)) }
        return "The script stopped with code \(outcome.status)."
    }

    /// Paths the script printed, one a line, that are files now. Relative
    /// ones are from the folder it ran in.
    static func printedFiles(in output: String, directory: URL) -> [URL] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let path = (line.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
            guard !path.isEmpty else { return nil }
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
            return FileManager.default.fileExists(atPath: url.path) ? url.standardizedFileURL : nil
        }
    }

    /// What's in a folder, to tell afterwards what the script made there.
    static func contents(of directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.filter { !$0.hasPrefix(".") })
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var output = Data()
        private var error = Data()
        private var cancelled = false

        func append(_ data: Data, error isError: Bool) {
            guard !data.isEmpty else { return }
            lock.withLock {
                if isError {
                    error.append(data)
                    if error.count > 64_000 { error = error.suffix(16_000) }
                } else {
                    output.append(data)
                    // Enough for a lot of text to copy, not enough to fill memory.
                    if output.count > 4_000_000 { output = output.suffix(2_000_000) }
                }
            }
        }

        func text(error isError: Bool) -> String {
            lock.withLock { String(decoding: isError ? error : output, as: UTF8.self) }
        }

        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }
}
