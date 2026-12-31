import Foundation
import Observation
import WorkspacesCore

/// Conversations context can come from, the one being looked at, and what goes along with it. The
/// panels of ⌘P and ⌘D show it; it reads off the main thread and lets go when they close.
@MainActor
@Observable
final class ContextSource {
    private(set) var files: [AgentSide: [ConversationFile]] = [:]
    private(set) var file: ConversationFile?
    private(set) var content: ConversationContent?
    private(set) var reading = false
    /// The summary of the open conversation, once it was written.
    private(set) var summary: String?
    private(set) var writing = false
    private(set) var problem: String?
    /// Attachments left out by hand.
    var left: Set<String> = []

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var reader: Flag?
    @ObservationIgnored private var call: AgentCall.Handle?
    @ObservationIgnored private var fullTokens = 0
    /// Kept for as long as the app runs: pulling the same conversation twice asks for its summary once.
    private static var summaries: [String: String] = [:]

    /// Written by the panel, read by the thread that goes through the file.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    init(model: AppModel) { self.model = model }

    // MARK: List

    func list(_ side: AgentSide) {
        guard files[side] == nil else { return }
        let roots = model.config.conversationRoots
        let home = codexHome
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = side == .codex ? ConversationIndex.codex(root: home) : ConversationIndex.claude(roots: roots)
            DispatchQueue.main.async { self?.files[side] = self?.named(found) }
        }
    }

    /// A conversation open in the app goes by the name it has there.
    private func named(_ found: [ConversationFile]) -> [ConversationFile] {
        let titles = Dictionary(model.sessions.compactMap { s in s.claudeSessionId.flatMap { id in s.title.map { (id, $0.full) } } },
                                uniquingKeysWith: { $1 })
        return found.map { file in
            var file = file
            if let title = titles[file.id] { file.title = title }
            return file
        }
    }

    /// Where a conversation happened, as the person calls it: the project of the app, or the folder's name.
    func place(_ file: ConversationFile) -> String {
        guard let cwd = file.cwd else { return "sem pasta" }
        let projects = model.config.workspaces.flatMap(\.projects)
        if let project = projects.filter({ Self.inside(cwd, $0.path) }).max(by: { $0.path.count < $1.path.count }) { return project.name }
        let root = cwd.components(separatedBy: "/.claude/worktrees/")[0]
        return URL(fileURLWithPath: root).lastPathComponent
    }

    static func inside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }

    // MARK: One conversation

    func open(_ next: ConversationFile?) {
        guard next != file else { return }
        close()
        file = next
        content = nil
        left = []
        problem = nil
        summary = next.flatMap { Self.summaries[Self.key($0)] }
        guard let next else { return }
        let flag = Flag()
        reader = flag
        reading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A quick walk down the list opens only the one it stops at.
            Thread.sleep(forTimeInterval: 0.12)
            guard !flag.isSet else { return }
            let content = ConversationReader.read(next, cancelled: { flag.isSet })
            let tokens = flag.isSet ? 0 : ContextPackage.tokens(ContextPackage.full(next, turns: content.turns))
            DispatchQueue.main.async {
                guard let self, !flag.isSet else { return }
                self.content = content
                self.fullTokens = tokens
                self.reading = false
            }
        }
    }

    /// The conversation a session of the app is in now. Nil hands back nothing when it has not said anything yet.
    func open(session: SessionRuntime) {
        // Already on its way: whoever sends now waits for it, instead of going without the context.
        reading = true
        locate(session) { [weak self] file in
            self?.reading = false
            self?.open(file)
        }
    }

    /// For the `delegate` tool, which has no panel: calls back once the conversation was read, or could not be.
    func whenRead(_ session: SessionRuntime, _ done: @escaping () -> Void) {
        locate(session) { file in
            guard let file else { return done() }
            DispatchQueue.global(qos: .userInitiated).async {
                let content = ConversationReader.read(file)
                // Holds itself until here: nothing else does.
                DispatchQueue.main.async {
                    self.file = file
                    self.content = content
                    done()
                }
            }
        }
    }

    private func locate(_ session: SessionRuntime, _ done: @escaping (ConversationFile?) -> Void) {
        guard session.hasConversation, let id = session.claudeSessionId else { return done(nil) }
        let side = session.agent, hint = session.transcriptPath, cwd = session.cwd, title = model.displayLabel(session)
        let roots = model.config.conversationRoots
        let home = codexHome
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var path = hint.flatMap { fm.fileExists(atPath: $0) ? $0 : nil }
            if path == nil {
                path = side == .codex
                    ? ConversationIndex.codex(root: home, limit: 2000).first { $0.id == id }?.path
                    : roots.lazy.compactMap { TranscriptLocator.find(conversation: id, hint: nil, root: $0) }.first
            }
            let file = path.map { path in
                ConversationFile(side: side, id: id, path: path, cwd: cwd, title: title,
                                 modified: ((try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? Date())
            }
            DispatchQueue.main.async { done(file) }
        }
    }

    private var codexHome: URL {
        model.toolEnvironment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    /// Lets go of what is running: the panel closed, or another conversation was chosen.
    func close() {
        reader?.set()
        reader = nil
        reading = false
        cancelSummary()
    }

    func cancelSummary() {
        call?.cancel()
        call = nil
        writing = false
    }

    private static func key(_ file: ConversationFile) -> String { "\(file.path)|\(file.modified.timeIntervalSince1970)" }

    /// About how much text goes along. A summary not written yet counts as its usual size.
    func tokens(_ form: ContextForm) -> Int {
        guard let file else { return 0 }
        if form == .full { return fullTokens }
        return summary.map { ContextPackage.tokens(ContextPackage.summary(file, text: $0)) } ?? 1000
    }

    // MARK: Attachments

    func usable(_ attachment: ConversationAttachment, by side: AgentSide) -> Bool {
        guard attachment.unreadable(by: side) == nil else { return false }
        if case .file(let path) = attachment.source { return FileManager.default.fileExists(atPath: path) }
        return true
    }

    func chosen(for side: AgentSide) -> [ConversationAttachment] {
        (content?.attachments ?? []).filter { !left.contains($0.id) && usable($0, by: side) }
    }

    // MARK: Handing over

    struct Package {
        var context: String?
        var attachments: [String]
        var paths: [String] { [context].compactMap { $0 } + attachments }
    }

    /// Writes the files the other agent will read. `form` nil takes only the attachments. The summary is asked
    /// for here, of the agent that has the conversation. Calls back with nil when it failed (`problem` says how).
    func package(_ form: ContextForm?, for side: AgentSide, done: @escaping (Package?) -> Void) {
        guard let file, let content else { return done(nil) }
        problem = nil
        let picked = chosen(for: side)
        if form == .summary, summary == nil {
            writing = true
            let turns = content.turns
            guard !turns.isEmpty else {
                writing = false
                problem = "Esta conversa ainda não tem mensagens."
                return done(nil)
            }
            call = AgentCall.run(model, side: file.side, instructions: ContextPackage.summaryInstructions,
                                 input: ContextPackage.summaryInput(turns)) { [weak self] text in
                guard let self else { return }
                self.call = nil
                self.writing = false
                guard let text else {
                    self.problem = "Não consegui resumir com o \(file.side.name). Tente de novo ou leve a conversa inteira."
                    return done(nil)
                }
                Self.summaries[Self.key(file)] = text
                self.summary = text
                self.package(form, for: side, done: done)
            }
            return
        }
        let summary = summary
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Self.write(file, turns: content.turns, form: form, summary: summary, attachments: picked) }
            DispatchQueue.main.async {
                switch result {
                case .success(let package): done(package)
                case .failure(let error):
                    self?.problem = "Não consegui gravar o contexto: \(error.localizedDescription)"
                    done(nil)
                }
            }
        }
    }

    /// Outside the projects, so nothing shows in their `git status`; without a space in the path, which an
    /// @mention does not take. Only the person's account can read it.
    nonisolated static var folder: URL {
        if let home = ProcessInfo.processInfo.environment["WORKSPACES_HOME"] {
            return URL(fileURLWithPath: home).appendingPathComponent("contexto", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".workspaces/contexto", isDirectory: true)
    }

    nonisolated private static func write(_ file: ConversationFile, turns: [ConversationTurn], form: ContextForm?, summary: String?,
                                          attachments: [ConversationAttachment]) throws -> Package {
        let fm = FileManager.default
        let folder = folder.appendingPathComponent(String(ContextPackage.slug(file.id).suffix(12)), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func save(_ data: Data, _ name: String) throws -> String {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url.path
        }
        var package = Package(context: nil, attachments: [])
        if let form {
            let text = form == .full ? ContextPackage.full(file, turns: turns) : ContextPackage.summary(file, text: summary ?? "")
            package.context = try save(Data(text.utf8), ContextPackage.fileName(title: file.title, form: form))
        }
        for attachment in attachments {
            switch attachment.source {
            case .file(let path): package.attachments.append(path)
            case .pasted(_, let base64):
                guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { continue }
                package.attachments.append(try save(data, URL(fileURLWithPath: attachment.name).lastPathComponent.replacingOccurrences(of: " ", with: "-")))
            }
        }
        return package
    }
}
