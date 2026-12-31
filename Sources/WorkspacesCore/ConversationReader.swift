import Foundation

// Reads the conversations of both agents from their .jsonl files: what the person asked and what the
// agent answered. A Codex file can pass 1 GB, almost all of it tool output, so nothing loads a whole file.

/// A conversation on disk that context can be pulled from.
public struct ConversationFile: Identifiable, Hashable, Sendable {
    public var side: AgentSide
    /// The agent's own id for it.
    public var id: String
    public var path: String
    public var cwd: String?
    public var title: String
    public var modified: Date

    public init(side: AgentSide, id: String, path: String, cwd: String?, title: String, modified: Date) {
        self.side = side
        self.id = id
        self.path = path
        self.cwd = cwd
        self.title = title
        self.modified = modified
    }
}

public struct ConversationTurn: Equatable, Sendable {
    public enum Role: String, Sendable { case person, agent }
    public var role: Role
    public var text: String

    public init(_ role: Role, _ text: String) {
        self.role = role
        self.text = text
    }
}

/// Something the person attached: a file still on disk, or an image pasted into the conversation.
public struct ConversationAttachment: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case file(String)
        case pasted(mediaType: String, base64: String)
    }
    public var name: String
    public var source: Source
    public var id: String { if case .file(let path) = source { return path } else { return name } }

    /// Codex reads text and images; a video or audio handed to it is only a path.
    public func unreadable(by side: AgentSide) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        let who = side == .codex ? "o Codex" : "o Claude"
        if ["mov", "mp4", "m4v", "webm", "avi", "mkv"].contains(ext) { return "\(who) não lê vídeo" }
        if ["mp3", "wav", "m4a", "aac", "ogg", "flac"].contains(ext) { return "\(who) não lê áudio" }
        return nil
    }

    public var isImage: Bool { ["png", "jpg", "jpeg", "gif", "webp"].contains((name as NSString).pathExtension.lowercased()) }
}

public struct ConversationContent: Equatable, Sendable {
    public var turns: [ConversationTurn] = []
    public var attachments: [ConversationAttachment] = []
}

public enum ConversationReader {
    /// Pasted images kept from one conversation, the latest ones.
    static let pastedLimit = 12

    /// Calls `body` with each line of a file, reading in pieces. Stops when `body` answers false.
    static func eachLine(of path: String, from offset: UInt64 = 0, chunk: Int = 4 << 20, _ body: (Data) -> Bool) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        var rest = Data()
        var open = true
        while open {
            // The pieces come from Foundation as autoreleased buffers: without a pool a 1 GB file stays in memory.
            pool {
                guard let piece = try? handle.read(upToCount: chunk), !piece.isEmpty else { open = false; return }
                var start = piece.startIndex
                while let end = piece[start...].firstIndex(of: 0x0A) {
                    let line = rest.isEmpty ? Data(piece[start..<end]) : rest + piece[start..<end]
                    rest = Data()
                    start = piece.index(after: end)
                    if !line.isEmpty, !body(line) { open = false; return }
                }
                rest += piece[start...]
            }
            if !open, !rest.isEmpty { _ = body(rest) }
        }
    }

    private static func pool(_ body: () -> Void) {
        #if canImport(ObjectiveC)
        autoreleasepool(invoking: body)
        #else
        body()
        #endif
    }

    /// The lines worth decoding say what they are near the start; the rest (tool output) is skipped unread.
    static func isMessage(_ line: Data, side: AgentSide) -> Bool {
        switch side {
        case .codex:
            let head = line.prefix(400)
            return head.range(of: Data("\"response_item\"".utf8)) != nil && head.range(of: Data("\"message\"".utf8)) != nil
        case .claude:
            return line.range(of: Data("\"type\":\"user\"".utf8)) != nil || line.range(of: Data("\"type\":\"assistant\"".utf8)) != nil
        }
    }

    /// Everything said in a conversation. `cancelled` is asked between lines.
    public static func read(_ file: ConversationFile, cancelled: () -> Bool = { false }) -> ConversationContent {
        var content = ConversationContent()
        var seen = Set<String>()
        var pasted = 0
        eachLine(of: file.path) { line in
            guard !cancelled() else { return false }
            guard isMessage(line, side: file.side), let entry = JSONValue.parse(line),
                  let (turn, images) = parse(entry, side: file.side) else { return true }
            for (type, base64) in images {
                pasted += 1
                let ext = type.split(separator: "/").last.map { $0 == "jpeg" ? "jpg" : String($0) } ?? "png"
                content.attachments.append(ConversationAttachment(name: "imagem-\(pasted).\(ext)", source: .pasted(mediaType: type, base64: base64)))
                let held = content.attachments.indices.filter { if case .pasted = content.attachments[$0].source { return true } else { return false } }
                if held.count > pastedLimit { content.attachments.remove(at: held[0]) }
            }
            guard !turn.text.isEmpty else { return true }
            if turn.role == .person {
                for path in paths(in: turn.text, cwd: file.cwd) where seen.insert(path).inserted {
                    content.attachments.append(ConversationAttachment(name: (path as NSString).lastPathComponent, source: .file(path)))
                }
            }
            // An agent answers in several blocks; together they are one turn.
            if let last = content.turns.last, last.role == .agent, turn.role == .agent {
                content.turns[content.turns.count - 1].text += "\n\n" + turn.text
            } else {
                content.turns.append(turn)
            }
            return true
        }
        return content
    }

    static func parse(_ entry: JSONValue, side: AgentSide) -> (ConversationTurn, [(String, String)])? {
        let message: JSONValue?
        switch side {
        case .codex:
            message = entry["payload"]
            guard entry["type"]?.stringValue == "response_item", message?["type"]?.stringValue == "message" else { return nil }
        case .claude:
            message = entry["message"]
            guard entry["isSidechain"] != .bool(true), entry["isMeta"] != .bool(true), entry["isCompactSummary"] != .bool(true) else { return nil }
        }
        guard let message, let role = message["role"]?.stringValue, role == "user" || role == "assistant" else { return nil }
        var texts: [String] = []
        var images: [(String, String)] = []
        if let text = message["content"]?.stringValue { texts = [text] }
        if case .array(let blocks)? = message["content"] {
            for block in blocks {
                switch block["type"]?.stringValue {
                case "text", "input_text", "output_text":
                    if let text = block["text"]?.stringValue { texts.append(text) }
                case "image":
                    if let type = block["source"]?["media_type"]?.stringValue, let data = block["source"]?["data"]?.stringValue { images.append((type, data)) }
                case "input_image":
                    // "data:image/png;base64,...."
                    if let url = block["image_url"]?.stringValue, url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") {
                        let type = url.dropFirst(5).prefix { $0 != ";" }
                        images.append((String(type), String(url[url.index(after: comma)...])))
                    }
                default: break
                }
            }
        }
        let text = texts.filter { role == "assistant" || !isInjected($0) }.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (ConversationTurn(role == "user" ? .person : .agent, text), images)
    }

    private static let injected = ["<environment_context", "<user_instructions", "<permissions", "<turn_aborted", "<system-reminder", "<command-",
                                   "<local-command", "<task-notification", "<skill", "<INSTRUCTIONS", "<image", "</image", "<recommended_plugins",
                                   "# AGENTS.md instructions", "[Request interrupted", "Caveat: The messages below"]

    /// Text the agents add to the conversation in the person's name.
    static func isInjected(_ text: String) -> Bool {
        let head = text.drop { $0.isWhitespace }
        return injected.contains { head.hasPrefix($0) }
    }

    /// Files named in a message, as a path dropped into the terminal ("/a/b\ c.png", '/a/b c.png') or an @mention.
    static func paths(in text: String, cwd: String?, exists: (String) -> Bool = isFile) -> [String] {
        guard text.contains("/") || text.contains("@") else { return [] }
        let pattern = #"'(/[^'\n]+)'|"(/[^"\n]+)"|(?<![\w/:.<])(/(?:\\ |[^\s'"`<>])+)|(?<!\S)@((?:\\ |[^\s'"`<>])+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let all = text as NSString
        var found: [String] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: all.length)) {
            guard let group = (1...4).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
            var path = all.substring(with: match.range(at: group)).replacingOccurrences(of: "\\ ", with: " ")
            while let last = path.last, ",.;:)]".contains(last), !exists(path) { path.removeLast() }
            if !path.hasPrefix("/") {
                guard let cwd else { continue }
                path = (cwd as NSString).appendingPathComponent(path)
            }
            if !found.contains(path), exists(path) { found.append(path) }
        }
        return found
    }

    private static func isFile(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && !folder.boolValue
    }
}

/// What the end of a Codex file says about its context window.
public struct CodexContext: Equatable, Sendable {
    public var tokens: Int
    public var limit: Int

    public static func read(path: String?) -> CodexContext? {
        guard let path, let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else { return nil }
        var found: CodexContext?
        ConversationReader.eachLine(of: path, from: UInt64(max(0, size - (1 << 20)))) { line in
            if line.prefix(400).range(of: Data("token_count".utf8)) != nil, let entry = JSONValue.parse(line), let value = parse(entry) { found = value }
            return true
        }
        return found
    }

    static func parse(_ entry: JSONValue) -> CodexContext? {
        guard let info = entry["payload"]?["info"], let used = info["last_token_usage"]?["total_tokens"]?.numberValue else { return nil }
        return CodexContext(tokens: Int(used), limit: Int(info["model_context_window"]?.numberValue ?? 0))
    }
}

/// A turn the person cut short (Esc, or refusing what it asked to run). Neither agent has to send a hook for it,
/// but both write it in the conversation.
public enum Interruption {
    /// When the last turn was interrupted; nil when something came after, or it was not.
    public static func last(path: String, side: AgentSide) -> Date? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else { return nil }
        var found: Date?
        ConversationReader.eachLine(of: path, from: UInt64(max(0, size - (256 << 10)))) { line in
            switch side {
            case .codex:
                let head = line.prefix(400)
                if head.range(of: Data("\"turn_aborted\"".utf8)) != nil, let entry = JSONValue.parse(line),
                   entry["payload"]?["type"]?.stringValue == "turn_aborted" {
                    found = date(entry)
                } else if head.range(of: Data("\"task_started\"".utf8)) != nil {
                    found = nil
                }
            case .claude:
                guard ConversationReader.isMessage(line, side: .claude), let entry = JSONValue.parse(line),
                      entry["isSidechain"] != .bool(true), entry["isMeta"] != .bool(true) else { break }
                var text = entry["message"]?["content"]?.stringValue
                if case .array(let blocks)? = entry["message"]?["content"] { text = blocks.first?["text"]?.stringValue }
                found = entry["type"]?.stringValue == "user" && text?.hasPrefix("[Request interrupted by user") == true ? date(entry) : nil
            }
            return true
        }
        return found
    }

    private static func date(_ entry: JSONValue) -> Date? {
        guard let text = entry["timestamp"]?.stringValue else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// Finds the conversations of each agent, newest first.
public enum ConversationIndex {
    static let headBytes = 256 * 1024

    private static func recent(_ urls: [URL], limit: Int) -> [(URL, Date)] {
        urls.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "jsonl",
                  let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }.prefix(limit).map { $0 }
    }

    /// `root` is `~/.codex`. Codex's own reviews and subagents are conversations too, and are left out.
    public static func codex(root: URL, limit: Int = 150) -> [ConversationFile] {
        let sessions = root.appendingPathComponent("sessions")
        guard let all = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var names: [String: String] = [:]
        ConversationReader.eachLine(of: root.appendingPathComponent("session_index.jsonl").path) { line in
            if let e = JSONValue.parse(line), let id = e["id"]?.stringValue, let name = e["thread_name"]?.stringValue, !name.isEmpty { names[id] = name }
            return true
        }
        return recent(all.compactMap { $0 as? URL }, limit: limit).compactMap { url, date in
            guard let (id, cwd) = codexMeta(url.path) else { return nil }
            guard let title = names[id] ?? firstPrompt(url.path, side: .codex) else { return nil }
            return ConversationFile(side: .codex, id: id, path: url.path, cwd: cwd, title: SessionTitle.clean(title, limit: 90), modified: date)
        }
    }

    static func codexMeta(_ path: String) -> (id: String, cwd: String?)? {
        var meta: JSONValue?
        ConversationReader.eachLine(of: path, chunk: 64 << 10) { line in
            meta = JSONValue.parse(line)?["payload"]
            return false
        }
        guard let meta, let id = meta["id"]?.stringValue else { return nil }
        if meta["source"]?.objectValue != nil { return nil }
        if let parent = meta["parent_thread_id"], parent != .null { return nil }
        if let kind = meta["thread_source"]?.stringValue, kind != "user" { return nil }
        return (id, meta["cwd"]?.stringValue)
    }

    /// `roots` are the `projects` folders of the Claude accounts.
    public static func claude(roots: [URL], limit: Int = 150) -> [ConversationFile] {
        let fm = FileManager.default
        var urls: [URL] = []
        var seen = Set<String>()
        for root in roots where seen.insert(root.resolvingSymlinksInPath().path).inserted {
            for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                urls += (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            }
        }
        return recent(urls, limit: limit).compactMap { url, date in
            var cwd: String?
            var title = lastTitle(url.path)
            var left = headBytes
            ConversationReader.eachLine(of: url.path, chunk: 64 << 10) { line in
                left -= line.count
                guard let entry = JSONValue.parse(line) else { return left > 0 }
                if cwd == nil { cwd = entry["cwd"]?.stringValue }
                if title == nil, ConversationReader.isMessage(line, side: .claude), let (turn, _) = ConversationReader.parse(entry, side: .claude),
                   turn.role == .person, !turn.text.isEmpty { title = turn.text }
                return left > 0 && (cwd == nil || title == nil)
            }
            guard let title else { return nil }
            return ConversationFile(side: .claude, id: url.deletingPathExtension().lastPathComponent, path: url.path, cwd: cwd,
                                    title: SessionTitle.clean(title, limit: 90), modified: date)
        }
    }

    /// The last name Claude Code wrote down; one given by the person wins over a generated one.
    static func lastTitle(_ path: String) -> String? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int else { return nil }
        var custom: String?
        var generated: String?
        ConversationReader.eachLine(of: path, from: UInt64(max(0, size - headBytes))) { line in
            guard line.prefix(200).range(of: Data("-title\"".utf8)) != nil, let entry = JSONValue.parse(line) else { return true }
            if let name = entry["customTitle"]?.stringValue, !name.isEmpty { custom = name }
            if let name = entry["aiTitle"]?.stringValue, !name.isEmpty { generated = name }
            return true
        }
        return custom ?? generated
    }

    static func firstPrompt(_ path: String, side: AgentSide) -> String? {
        var found: String?
        var left = 2 << 20
        ConversationReader.eachLine(of: path, chunk: 128 << 10) { line in
            left -= line.count
            if ConversationReader.isMessage(line, side: side), let entry = JSONValue.parse(line), let (turn, _) = ConversationReader.parse(entry, side: side),
               turn.role == .person, !turn.text.isEmpty { found = turn.text }
            return found == nil && left > 0
        }
        return found
    }
}
