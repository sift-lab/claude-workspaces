import Foundation

/// Where a new session runs and which CLI it starts: the four choices of the ⇧⌘T picker.
public enum SessionTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case claudeLocal, claudeRemote, astraLocal, astraRemote

    public enum Tool: Sendable { case claude, astra }

    public var id: String { rawValue }

    public var tool: Tool {
        switch self {
        case .claudeLocal, .claudeRemote: return .claude
        case .astraLocal, .astraRemote: return .astra
        }
    }

    /// The side of the window its tab is listed in.
    public var side: AgentSide { tool == .astra ? .codex : .claude }

    public var isRemote: Bool { self == .claudeRemote || self == .astraRemote }

    /// Claude on this Mac is the app's own session (hooks, MCP, tokens, resume); the other three are
    /// terminals that run a command.
    public var isNativeSession: Bool { self == .claudeLocal }

    public var toolName: String { tool == .claude ? "Claude" : "Astra" }
    public var machineName: String { isRemote ? "Mac alugado" : "Mac Air" }
    /// What the picker shows.
    public var title: String { "\(toolName) · \(machineName)" }
    /// The start of the tab's name, before where it works.
    public var tabName: String { "\(toolName) · \(isRemote ? "alugado" : "Air")" }

    /// The GPT model "Astra" means, pinned so a new default in Codex's catalog never changes what the option opens.
    public static let astraModel = "gpt-6.3-astra"
    /// The `ssh` host of the rented Mac, when the configuration does not say another.
    public static let defaultRemoteHost = "rentamac"
    /// Where the projects live on the rented Mac: `<root>/<name of the project's folder>`.
    public static let remoteRoot = "~/src"

    /// The command that starts the CLI. Claude runs without the app's hooks and MCP: a terminal has no socket to them.
    public var command: String {
        switch tool {
        case .claude: return "claude"
        case .astra: return "codex -m \(SessionTarget.astraModel)"
        }
    }

    /// The line the login shell runs in a terminal tab, or nil for the app's own session. Whatever the
    /// command ends with (the CLI quits, `ssh` fails), the tab stays a plain shell, so the error is
    /// still on screen. `folder` is the local folder; on the rented Mac the project is `remoteRoot`
    /// plus the name of `project`'s folder, or the home folder when that one is not there.
    public func script(folder: String, project: String, remoteHost: String) -> String? {
        guard !isNativeSession else { return nil }
        let tail = "; exec \"${SHELL:-/bin/zsh}\" -l"
        guard isRemote else {
            return "cd \(ClaudeLaunch.shellQuote(folder)) && \(command)" + tail
        }
        let name = URL(fileURLWithPath: project).lastPathComponent
        // A login, interactive shell on the other side: `ssh host cmd` runs a bare shell that has not read
        // the profile, so `claude` and `codex` would not be on its PATH.
        let remote = "cd \(SessionTarget.remoteRoot)/\(ClaudeLaunch.shellQuote(name)) 2>/dev/null || cd ~; "
            + "exec \"$SHELL\" -l -i -c \(ClaudeLaunch.shellQuote(command))"
        let host = SessionTarget.validHost(remoteHost)
        return "ssh -t -- \(ClaudeLaunch.shellQuote(host)) \(ClaudeLaunch.shellQuote(remote))" + tail
    }

    /// A host that is empty or starts with a dash (an `ssh` option) falls back to the default.
    public static func validHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("-") ? defaultRemoteHost : trimmed
    }
}
