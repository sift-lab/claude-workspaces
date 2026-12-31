import Foundation

/// Builds the `codex` command of a session: the app's hooks and MCP go as `-c` overrides, for that
/// session only. The person's `~/.codex/config.toml` and `hooks.json` are never written.
public enum CodexLaunch {
    /// A line of the screen that is Codex's prompt ("›"), and not the marker of a numbered choice ("› 1. Yes").
    public static func isPrompt(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        return line.hasPrefix("›") && line.range(of: #"^›\s*\d+[.)]"#, options: .regularExpression) == nil
    }

    /// The hook events the app listens to, with the names Codex uses in the configuration and in its trust keys.
    public static let events: [(name: String, key: String)] = [
        ("SessionStart", "session_start"), ("UserPromptSubmit", "user_prompt_submit"), ("PostToolUse", "post_tool_use"),
        ("PermissionRequest", "permission_request"), ("Stop", "stop"),
    ]
    static let hookTimeout = 5

    /// In the arguments of every Codex the app starts, with the app's folder: how it finds the ones a crash left behind.
    public static let ownerKey = "WORKSPACES_OWNER"
    public static func ownerMark(_ folder: String) -> String { "\(ownerKey)=\(quoted(folder))" }

    public struct Options: Equatable, Sendable {
        public var codexCommand: String
        /// The exact command every hook runs.
        public var hookCommand: String
        /// The app's binary, run as `<helper> mcp` for the tools.
        public var helperPath: String
        /// What the MCP server needs to know whose session it serves; Codex does not hand it the whole environment.
        public var mcpEnvironment: [String: String]
        public var resumeId: String?
        public var model: String?
        public var prompt: String?
        /// A folder the app made for a delegated task, inside a project the person already works in.
        public var trustedFolder: String?

        public init(codexCommand: String = "codex", hookCommand: String, helperPath: String, mcpEnvironment: [String: String] = [:],
                    resumeId: String? = nil, model: String? = nil, prompt: String? = nil, trustedFolder: String? = nil) {
            self.codexCommand = codexCommand
            self.hookCommand = hookCommand
            self.helperPath = helperPath
            self.mcpEnvironment = mcpEnvironment
            self.resumeId = resumeId
            self.model = model
            self.prompt = prompt
            self.trustedFolder = trustedFolder
        }
    }

    /// The command and its arguments, unquoted; nil when the command needs a real shell to be understood.
    public static func argv(_ o: Options) -> [String]? {
        guard let command = ShellSupport.words(o.codexCommand), !command.isEmpty else { return nil }
        return command + arguments(o)
    }

    public static func arguments(_ o: Options) -> [String] {
        var args: [String] = []
        for override in hookOverrides(command: o.hookCommand) + mcpOverrides(o) { args += ["-c", override] }
        if let folder = o.trustedFolder { args += ["-c", "projects={\(quoted(folder))={trust_level=\"trusted\"}}"] }
        // A resumed conversation keeps the model it was using.
        if o.resumeId == nil, let model = o.model { args += ["-m", model] }
        if let resume = o.resumeId { args += ["resume", resume] }
        // "--" so a prompt that starts with a dash is never read as a flag.
        if let prompt = o.prompt, !prompt.isEmpty { args += ["--", prompt] }
        return args
    }

    static func hookOverrides(command: String) -> [String] {
        let hooks = events.map { event in
            "hooks.\(event.name)=[{hooks=[{type=\"command\",command=\(quoted(command)),timeout=\(hookTimeout)}]}]"
        }
        // Codex only runs a hook whose exact content was approved. This approves the app's five, by their
        // hash, and no other: the ones the person has keep the approval they had.
        let trust = events.map { event in
            "\(quoted("/<session-flags>/config.toml:\(event.key):0:0"))={trusted_hash=\"\(trustHash(event: event.key, command: command))\"}"
        }
        return hooks + ["hooks.state={\(trust.joined(separator: ","))}"]
    }

    /// The app's tools that only read or tell. Without this Codex stops every task to ask about them; the ones
    /// that open, close, delegate or write to a session still ask.
    static let harmlessTools = ["set_status", "list_sessions", "notify", "delegations"]

    static func mcpOverrides(_ o: Options) -> [String] {
        let env = o.mcpEnvironment.sorted { $0.key < $1.key }.map { "\($0.key)=\(quoted($0.value))" }.joined(separator: ",")
        return ["mcp_servers.workspaces.command=\(quoted(o.helperPath))", "mcp_servers.workspaces.args=[\"mcp\"]",
                "mcp_servers.workspaces.env={\(env)}",
                "mcp_servers.workspaces.tools={\(harmlessTools.map { "\($0)={approval_mode=\"approve\"}" }.joined(separator: ","))}"]
    }

    /// The hash Codex 0.179 gives a command hook: SHA-256 of its definition as compact JSON with sorted keys.
    static func trustHash(event: String, command: String) -> String {
        let definition = JSONValue.object([
            "event_name": .string(event),
            "hooks": .array([.object(["async": .bool(false), "command": .string(command),
                                      "timeout": .number(Double(hookTimeout)), "type": .string("command")])]),
        ])
        return "sha256:" + SHA256.hex(definition.encodedLine().dropLast())
    }

    /// A TOML basic string; JSON's escapes are valid in it.
    static func quoted(_ value: String) -> String {
        String(decoding: JSONValue.string(value).encodedLine().dropLast(), as: UTF8.self)
    }
}

/// SHA-256 in plain Swift: this module also builds on Linux, where CryptoKit does not exist.
enum SHA256 {
    private static let k: [UInt32] = {
        // The first 32 bits of the fractional parts of the cube roots of the first 64 primes.
        var primes: [Int] = []
        var n = 2
        while primes.count < 64 {
            if !primes.contains(where: { n % $0 == 0 }) { primes.append(n) }
            n += 1
        }
        return primes.map { fraction(cbrt(Double($0))) }
    }()

    private static func fraction(_ value: Double) -> UInt32 { UInt32((value - value.rounded(.down)) * 4_294_967_296) }

    static func hex(_ data: Data) -> String {
        var h: [UInt32] = [2, 3, 5, 7, 11, 13, 17, 19].map { fraction(Double($0).squareRoot()) }
        var message = [UInt8](data)
        let bits = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { message.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift))) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for start in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                w[i] = (0..<4).reduce(0) { $0 << 8 | UInt32(message[start + i * 4 + $1]) }
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var v = h
            for i in 0..<64 {
                let s1 = rotr(v[4], 6) ^ rotr(v[4], 11) ^ rotr(v[4], 25)
                let ch = (v[4] & v[5]) ^ (~v[4] & v[6])
                let t1 = v[7] &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(v[0], 2) ^ rotr(v[0], 13) ^ rotr(v[0], 22)
                let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
                let t2 = s0 &+ maj
                v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
