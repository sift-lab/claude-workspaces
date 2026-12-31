import Foundation
import WorkspacesCore

/// One question to an agent outside any session (`claude -p` or `codex exec`): the summary of a
/// conversation and the review of a delegated task. It answers in text and touches nothing.
@MainActor
enum AgentCall {
    /// Lets go of a call: its process ends and its answer never comes.
    final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            lock.withLock {
                cancelled = true
                if process?.isRunning == true { process?.terminate() }
            }
        }

        /// False when it was cancelled before the process existed.
        fileprivate func start(_ process: Process) throws -> Bool {
            try lock.withLock {
                guard !cancelled else { return false }
                try process.run()
                self.process = process
                return true
            }
        }
    }

    static let claudeModel = "sonnet"

    /// Calls back on the main thread with nil on any failure, and never after a `cancel`.
    @discardableResult
    static func run(_ model: AppModel, side: AgentSide, instructions: String, input: String,
                    timeout: TimeInterval = 240, completion: @escaping @MainActor (String?) -> Void) -> Handle {
        let handle = Handle()
        var env = side == .claude ? model.activeAccount.environment(model.toolEnvironment) : model.toolEnvironment
        env[ClaudeLaunch.sessionEnvKey] = nil
        env[ClaudeLaunch.launchEnvKey] = nil
        let words = side == .claude ? ShellSupport.words(model.config.claudeCommand) ?? [] : ["codex"]
        guard let first = words.first, let executable = ShellSupport.resolve(first, path: env["PATH"]) else {
            DispatchQueue.main.async { if !handle.isCancelled { completion(nil) } }
            return handle
        }
        let answer = FileManager.default.temporaryDirectory.appendingPathComponent("workspaces-\(UUID().uuidString).txt")
        var arguments = Array(words.dropFirst())
        var text = input
        switch side {
        case .claude:
            arguments += ["-p", "--safe-mode", "--model", claudeModel, "--tools", "", "--strict-mcp-config",
                          "--no-session-persistence", "--output-format", "text", "--system-prompt", instructions]
        case .codex:
            // Without the person's hooks and MCP servers: it only reads what goes in and answers.
            arguments += ["exec", "--ephemeral", "--ignore-user-config", "-s", "read-only", "--skip-git-repo-check",
                          "--color", "never", "-m", SessionTarget.astraModel, "-o", answer.path, "-"]
            text = instructions + "\n\n---\n\n" + input
        }
        let environment = env
        let finalArguments = arguments
        let finalText = text
        DispatchQueue.global(qos: .userInitiated).async {
            let result = call(handle, executable: executable, arguments: finalArguments, input: finalText, environment: environment,
                              answer: side == .codex ? answer : nil, timeout: timeout)
            DispatchQueue.main.async { if !handle.isCancelled { completion(result) } }
        }
        return handle
    }

    nonisolated private static func call(_ handle: Handle, executable: String, arguments: [String], input: String,
                                         environment: [String: String], answer: URL?, timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = AppPaths.supportDirectory
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        defer { if let answer { try? FileManager.default.removeItem(at: answer) } }
        guard (try? handle.start(process)) == true else { return nil }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        // On its own thread: a long input and a long answer would block each other.
        DispatchQueue.global(qos: .userInitiated).async {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationStatus == 0 else { return nil }
        let data = answer.map { FileManager.default.contents(atPath: $0.path) ?? Data() } ?? output
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
