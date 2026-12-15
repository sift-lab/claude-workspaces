import Foundation
import Testing
@testable import WorkspacesCore

@Suite struct SessionTargetTests {
    @Test func onlyClaudeOnThisMacIsTheAppsOwnSession() {
        #expect(SessionTarget.allCases.filter(\.isNativeSession) == [.claudeLocal])
        #expect(SessionTarget.claudeLocal.script(folder: "/p", project: "/p", remoteHost: "h") == nil)
        for target in SessionTarget.allCases where !target.isNativeSession {
            #expect(target.script(folder: "/p", project: "/p", remoteHost: "h") != nil)
        }
    }

    @Test func titlesNameToolAndMachine() {
        #expect(SessionTarget.claudeLocal.title == "Claude · Mac Air")
        #expect(SessionTarget.claudeRemote.title == "Claude · Mac alugado")
        #expect(SessionTarget.astraLocal.title == "Astra · Mac Air")
        #expect(SessionTarget.astraRemote.title == "Astra · Mac alugado")
        #expect(SessionTarget.astraRemote.tabName == "Astra · alugado")
    }

    @Test func astraLocalRunsCodexWithThePinnedModelInTheFolder() {
        let script = SessionTarget.astraLocal.script(folder: "/Users/x/my project", project: "/Users/x/my project", remoteHost: "h")
        #expect(script == "cd '/Users/x/my project' && codex -m gpt-6.3-astra; exec \"${SHELL:-/bin/zsh}\" -l")
    }

    @Test func aHostThatLooksLikeAnOptionFallsBackToTheDefault() {
        #expect(SessionTarget.validHost("-oProxyCommand=evil") == "rentamac")
        #expect(SessionTarget.validHost("  ") == "rentamac")
        #expect(SessionTarget.validHost(" box ") == "box")
        let script = SessionTarget.claudeRemote.script(folder: "/p", project: "/p", remoteHost: "-oProxyCommand=evil")
        #expect(script?.hasPrefix("ssh -t -- 'rentamac' ") == true)
    }

    // MARK: Running the generated line, with `ssh` and the shell replaced by recorders

    /// Runs `script` in `sh` with a fake `ssh` that writes its arguments, one per line, to `ssh.args`.
    private func runWithFakeSSH(_ script: String, in dir: URL) throws -> [String] {
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let ssh = bin.appendingPathComponent("ssh")
        try "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done > \"\(dir.path)/ssh.args\"\n".write(to: ssh, atomically: true, encoding: .utf8)
        chmod(ssh.path, 0o755)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        // The tail of the line (`exec $SHELL -l`) must run something that ends at once.
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "SHELL": "/usr/bin/true"]
        try process.run()
        process.waitUntilExit()
        let recorded = try String(contentsOfFile: dir.appendingPathComponent("ssh.args").path, encoding: .utf8)
        return recorded.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    /// What `pwd -P` prints. `URL.resolvingSymlinksInPath()` is not it: it drops the `/private` of `/private/var`.
    private func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("target-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func remoteLineHandsSshTheHostAndOneRemoteCommand() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try #require(SessionTarget.claudeRemote.script(folder: "/Users/x/web", project: "/Users/x/web", remoteHost: "box"))
        let args = try runWithFakeSSH(script, in: dir)
        let expected = ["-t", "--", "box", "cd ~/src/'web' 2>/dev/null || cd ~; exec \"$SHELL\" -l -i -c 'claude'"]
        #expect(args == expected)
    }

    @Test func remoteCommandLandsInTheProjectFolderThenStartsTheCLIInALoginShell() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The other Mac: a home with `src/<name>` (a name with a quote and a space) and a shell that records how it was called.
        let home = dir.appendingPathComponent("home")
        let project = home.appendingPathComponent("src/it's mine")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let shell = dir.appendingPathComponent("fakeshell")
        try "#!/bin/sh\npwd -P > \"\(dir.path)/where\"\nprintf '%s|' \"$@\" > \"\(dir.path)/how\"\n".write(to: shell, atomically: true, encoding: .utf8)
        chmod(shell.path, 0o755)

        let script = try #require(SessionTarget.astraRemote.script(folder: "/Users/x/it's mine", project: "/Users/x/it's mine", remoteHost: "box"))
        // The remote command is ssh's last argument.
        let remote = try #require(try runWithFakeSSH(script, in: dir).last)

        func runRemote() throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", remote]
            process.environment = ["HOME": home.path, "SHELL": shell.path, "PATH": "/usr/bin:/bin"]
            try process.run()
            process.waitUntilExit()
        }
        try runRemote()
        #expect(try String(contentsOfFile: dir.appendingPathComponent("where").path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) == realPath(project))
        #expect(try String(contentsOfFile: dir.appendingPathComponent("how").path, encoding: .utf8) == "-l|-i|-c|codex -m gpt-6.3-astra|")

        // A project the other Mac does not have: the home folder, not a failure.
        try FileManager.default.removeItem(at: project)
        try runRemote()
        #expect(try String(contentsOfFile: dir.appendingPathComponent("where").path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) == realPath(home))
    }

    @Test func savedSessionKeepsItsTargetAndIgnoresOneItDoesNotKnow() throws {
        let saved = SavedSession(id: UUID(), label: "Astra · Air · main", cwd: "/p", terminal: true, target: .astraLocal)
        let back = try JSONDecoder().decode(SavedSession.self, from: JSONEncoder().encode(saved))
        #expect(back.target == .astraLocal)

        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json["target"] = "gemini-somewhere"
        let unknown = try JSONDecoder().decode(SavedSession.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(unknown.target == nil)
        #expect(unknown.terminal)
    }

    @Test func configWithoutRemoteHostGetsTheDefault() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(config.remoteHost == "rentamac")
    }
}
