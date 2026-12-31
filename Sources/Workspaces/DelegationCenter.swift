import AppKit
import Foundation
import Observation
import WorkspacesCore

/// The tasks sessions handed to other sessions: starts them two at a time in copies of the code, reads how
/// each turn ended, asks the parent's agent to look at the result, and brings accepted changes back.
@MainActor
@Observable
final class DelegationCenter {
    private(set) var all: [Delegation] = [] {
        didSet {
            guard all != oldValue else { return }
            save()
            watchInterruptions()
        }
    }
    /// Being accepted right now.
    private(set) var accepting: Set<UUID> = []
    /// Being looked at by the parent's agent.
    private(set) var reviewing: Set<UUID> = []
    /// What the window says when closing a session left work outside every screen.
    private(set) var notice: Notice?
    struct Notice: Equatable { let id = UUID(); let workspace: UUID?; let text: String }

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var interruptions: Timer?
    private var git: TaskCopy { TaskCopy(path: model.toolEnvironment["PATH"]) }

    private static var file: URL { AppPaths.supportDirectory.appendingPathComponent("delegations.json") }

    init(model: AppModel) {
        self.model = model
        guard let data = try? Data(contentsOf: Self.file) else { return }
        do {
            let saved = try JSONDecoder().decode([Delegation].self, from: data)
            all = saved.filter { !$0.folded }.map { $0.afterRestart() }
        } catch {
            // Never written over: the copies of the code it points to may hold work.
            let aside = Self.file.deletingPathExtension().appendingPathExtension("\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: Self.file, to: aside)
            NSLog("delegations.json could not be read (%@); kept as %@", "\(error)", aside.path)
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(all)
            try data.write(to: Self.file, options: .atomic)
            chmod(Self.file.path, 0o600)
        } catch {
            NSLog("delegations.json not saved: %@", "\(error)")
        }
    }

    func shutdown() { closing = true }

    // MARK: Lookup

    func delegation(_ id: UUID?) -> Delegation? { all.first { $0.id == id } }
    /// The task a session is doing, when it was opened for one.
    func of(child id: UUID?) -> Delegation? { id.flatMap { id in all.first { $0.child == id } } }
    func of(parent id: UUID?) -> [Delegation] { all.filter { $0.parent == id && !$0.folded } }
    /// The session at the top: the parent of a child, or the session itself.
    func root(_ id: UUID?) -> UUID? { of(child: id)?.parent ?? id }

    /// The parent on screen for a child; nil when it was closed, and the child stands by itself.
    func parent(of session: SessionRuntime) -> SessionRuntime? { of(child: session.id).flatMap { model.session($0.parent) } }

    func parentName(_ d: Delegation) -> String { model.session(d.parent).map(model.displayLabel) ?? d.parentName ?? "sessão fechada" }
    func parentSide(_ d: Delegation) -> AgentSide { model.session(d.parent)?.agent ?? d.side.other }

    // MARK: Delegating

    /// Queues the tasks and starts what fits. `context` and `attachments` are files the children read.
    func delegate(_ tasks: [Delegation], from parent: SessionRuntime) {
        let origin = parent.cwd ?? model.project(parent.projectId)?.project.path
        change { all in
            all += tasks.map { task in
                var task = task
                task.origin = origin
                task.parentName = model.displayLabel(parent)
                return task
            }
        }
        pump()
    }

    /// Starts or resumes what the queue allows. Tasks whose sessions are not open yet wait for them.
    func pump() {
        guard !closing else { return }
        let ready = all.filter { model.session($0.parent) != nil || model.session($0.child) != nil }
        for id in DelegationQueue.next(ready) {
            guard let d = delegation(id) else { continue }
            if d.child != nil, model.session(d.child) == nil { continue }
            clearResult(id)
            change { all in
                guard let i = all.firstIndex(where: { $0.id == id }) else { return }
                all[i].state = .working
                all[i].startedAt = Date()
                all[i].question = nil
                all[i].options = []
                all[i].needsPermission = false
                all[i].problem = nil
            }
            if let child = model.session(d.child), let reply = d.reply {
                update(id) { $0.reply = nil }
                // A session that ended before its first turn never got the task.
                model.send(reply, after: child.hasConversation ? nil : firstMessage(d), to: child)
            } else {
                begin(d)
            }
        }
    }

    /// Makes the copy of the code, off the main thread, and opens the session in it.
    private func begin(_ d: Delegation) {
        guard let origin = d.origin else { return stop(d.id, "Não sei em que pasta esta tarefa começa.") }
        let slug = ContextPackage.slug(d.name, limit: 32)
        let name = (slug.isEmpty ? "tarefa" : slug) + "-" + d.id.uuidString.prefix(4).lowercased()
        let git = git
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let made = Result { () throws -> (folder: String, base: String, work: String) in
                let prefix = try git.prefix(of: origin)
                let copy: (folder: String, base: String)
                // A task corrected after its session was closed goes on in the copy it had.
                if let folder = d.folder, let base = d.base, FileManager.default.fileExists(atPath: folder) { copy = (folder, base) }
                else { copy = try git.create(name: name, from: origin) }
                let work = (copy.folder as NSString).appendingPathComponent(prefix)
                return (copy.folder, copy.base, FileManager.default.fileExists(atPath: work) ? work : copy.folder)
            }
            DispatchQueue.main.async {
                guard let self, !self.closing, let now = self.delegation(d.id), now.state == .working, now.child == nil else { return }
                switch made {
                case .failure(let error):
                    let text = (error as? TaskCopy.Failure)?.message ?? error.localizedDescription
                    self.stop(d.id, text.contains("not a git repository")
                              ? "Esta pasta não é um repositório git, e cada tarefa precisa de uma cópia do código."
                              : "Não consegui copiar o código: \(text)")
                case .success(let copy):
                    self.open(now, copy)
                }
            }
        }
    }

    private func open(_ d: Delegation, _ copy: (folder: String, base: String, work: String)) {
        guard let project = model.session(d.parent)?.projectId ?? d.project, model.project(project) != nil else {
            return stop(d.id, "O projeto desta tarefa não está mais no app.")
        }
        let child = UUID()
        update(d.id) {
            $0.child = child
            $0.folder = copy.folder
            $0.base = copy.base
            $0.project = project
            $0.reply = nil
        }
        var text = firstMessage(d)
        if let reply = d.reply { text += "\n\nEsta tarefa já foi começada nesta cópia. Correção pedida: \(reply)" }
        model.newDelegatedSession(id: child, side: d.side, projectId: project, folder: copy.work,
                                  worktree: URL(fileURLWithPath: copy.folder).lastPathComponent, title: SessionTitle.given(d.task), prompt: text)
    }

    private func firstMessage(_ d: Delegation) -> String {
        DelegationMessage.first(d, parentName: parentName(d), parentSide: parentSide(d), contextFile: d.contextFile)
    }

    /// Something only the person can sort out, asked like any other question.
    private func stop(_ id: UUID, _ problem: String, options: [String] = ["Tentar de novo"]) {
        update(id) {
            $0.state = .asking
            $0.question = problem
            $0.options = options
            $0.needsPermission = false
        }
        settled(id)
    }

    // MARK: What the children say

    func heard(_ event: HookUpdate, from runtime: SessionRuntime) {
        guard let d = of(child: runtime.id), d.state != .accepted else { return }
        if event.endsTurn {
            guard d.state != .queued else { return }
            if let failure = event.failure ?? (event.event == "StopFailure" ? "erro" : nil) {
                stop(d.id, "O turno parou por um erro do \(d.side.name) (\(failure)).", options: ["Continuar"])
                return
            }
            // Written while it worked: it goes now, before the result is taken as final.
            if d.reply != nil {
                update(d.id) { $0.state = .queued }
                pump()
                return
            }
            finish(d, reply: event.reply)
        } else if event.event == "UserPromptSubmit" {
            // Also when the person writes in the child's own terminal.
            clearResult(d.id)
            update(d.id) {
                $0.state = .working
                $0.startedAt = Date()
                $0.question = nil
                $0.options = []
                $0.needsPermission = false
            }
        } else if event.status == .waiting {
            update(d.id) {
                $0.state = .asking
                $0.question = event.message ?? "Pede permissão"
                $0.options = []
                $0.needsPermission = true
            }
            settled(d.id)
        } else if event.status == .working, d.state == .asking, d.needsPermission {
            clearResult(d.id)
            update(d.id) {
                $0.state = .working
                $0.question = nil
                $0.needsPermission = false
            }
        }
    }

    private func finish(_ d: Delegation, reply: String?) {
        guard let reply, !reply.isEmpty else {
            // Older Claude Code versions do not send the last message with Stop: it is in the conversation.
            let file = model.session(d.child).flatMap { s in
                s.transcriptPath.map { ConversationFile(side: d.side, id: s.claudeSessionId ?? "", path: $0, cwd: s.cwd, title: d.name, modified: Date()) }
            }
            guard let file else { return conclude(d.id, .ready(report: "Terminou sem dizer o que fez.", tests: nil)) }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let last = ConversationReader.read(file).turns.last { $0.role == .agent }?.text ?? "Terminou sem dizer o que fez."
                DispatchQueue.main.async {
                    guard let self, self.delegation(d.id)?.startedAt == d.startedAt else { return }
                    self.conclude(d.id, DelegationMessage.outcome(last))
                }
            }
            return
        }
        conclude(d.id, DelegationMessage.outcome(reply))
    }

    private func conclude(_ id: UUID, _ outcome: DelegationMessage.Outcome) {
        switch outcome {
        case .asking(let question, let options):
            update(id) {
                $0.state = .asking
                $0.question = question
                $0.options = options
                $0.needsPermission = false
            }
            settled(id)
        case .ready(let report, let tests):
            update(id) {
                $0.state = .ready
                $0.report = report
                $0.tests = tests
                $0.review = nil
                $0.question = nil
                $0.options = []
                $0.needsPermission = false
            }
            measure(id)
        }
    }

    /// Reads what changed, then lets everyone know and asks for the review.
    private func measure(_ id: UUID) {
        guard let d = delegation(id), let folder = d.folder, let base = d.base else { return settled(id) }
        let git = git
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let changes = Result { try git.changes(copy: folder, base: base) }
            let left = (try? git.leftOut(copy: folder)) ?? []
            let diff = (try? git.diff(copy: folder, base: base)).map { String(decoding: $0.prefix(1 << 20), as: UTF8.self) } ?? ""
            DispatchQueue.main.async {
                guard let self, let now = self.delegation(id), now.state == .ready, now.startedAt == d.startedAt else { return }
                self.update(id) {
                    $0.leftOut = left
                    switch changes {
                    case .success(let found): $0.changes = found
                    case .failure(let error): $0.problem = "Não consegui ler o que mudou: \((error as? TaskCopy.Failure)?.message ?? "\(error)")"
                    }
                }
                self.settled(id)
                if !diff.isEmpty { self.review(id, diff: diff) }
            }
        }
    }

    private func review(_ id: UUID, diff: String) {
        guard let d = delegation(id) else { return }
        reviewing.insert(id)
        AgentCall.run(model, side: parentSide(d), instructions: DelegationMessage.reviewInstructions,
                      input: DelegationMessage.reviewInput(d, diff: diff)) { [weak self] text in
            guard let self else { return }
            // A correction may have started, and even ended, meanwhile: that result has a review of its own.
            guard let now = self.delegation(id), now.startedAt == d.startedAt else { return }
            self.reviewing.remove(id)
            guard now.state == .ready else { return }
            self.update(id) { $0.review = text ?? "Não consegui a revisão. Olhe as mudanças antes de aceitar." }
        }
    }

    /// A child process that ended by itself, in the middle of its task.
    func ended(_ session: UUID) {
        guard !closing, let d = of(child: session), d.state == .working || (d.state == .asking && d.needsPermission) else { return }
        stop(d.id, "A sessão terminou antes da tarefa.", options: ["Continuar"])
        pump()
    }

    /// Looks for interrupted turns only while a task is in one.
    private func watchInterruptions() {
        guard !closing, all.contains(where: inTurn) else {
            interruptions?.invalidate()
            interruptions = nil
            return
        }
        guard interruptions == nil else { return }
        interruptions = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.findInterruptions() }
        }
        interruptions?.tolerance = 1
    }

    private func inTurn(_ d: Delegation) -> Bool { d.child != nil && (d.state == .working || (d.state == .asking && d.needsPermission)) }

    private func findInterruptions() {
        for d in all where inTurn(d) {
            guard let path = model.session(d.child)?.transcriptPath, let started = d.startedAt else { continue }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let at = Interruption.last(path: path, side: d.side), at > started else { return }
                DispatchQueue.main.async {
                    guard let self, let now = self.delegation(d.id), self.inTurn(now), now.startedAt == started else { return }
                    self.model.session(now.child)?.status = .idle
                    // What was waiting for the turn is not typed now: the person may be writing there.
                    self.stop(now.id, "O turno foi interrompido.", options: ["Continuar"])
                    self.pump()
                }
            }
        }
    }

    func closed(_ session: UUID) {
        if let d = of(child: session) {
            // A finished task can still be accepted: its changes are in the copy, not in the session.
            if d.state == .ready || d.state == .accepted { update(d.id) { $0.child = nil } }
            else {
                write("cancelada: a pessoa fechou a sessão da tarefa." + (d.folder.map { " O que foi feito está em \($0)" } ?? ""), for: d.id)
                change { all in all.removeAll { $0.id == d.id } }
                tell(d, "Tarefa cancelada.")
            }
        }
        // A finished task with neither session open is on no screen.
        for d in all where d.state == .ready && !d.folded && (d.parent == session || model.session(d.parent) == nil) && d.child == nil {
            tell(d, "Tarefa pronta e não aceita.")
        }
        // Tasks not started have nobody left to answer to.
        change { all in all.removeAll { $0.parent == session && $0.child == nil && $0.state == .queued } }
        pump()
    }

    private func tell(_ d: Delegation, _ what: String) {
        guard let folder = d.folder else { return }
        notice = Notice(workspace: d.project.flatMap { model.project($0)?.workspace.id },
                        text: "\(what) O trabalho ficou em \(TaskCopy.folderName)/\(URL(fileURLWithPath: folder).lastPathComponent)")
    }

    /// The session did not come back in time to get a message: it is kept, and the task stops asking for another try.
    func undelivered(_ session: UUID, _ text: String, _ problem: String = "A sessão não ficou pronta para receber a mensagem.") {
        guard let d = of(child: session), d.state != .accepted else { return }
        update(d.id) { $0.returned(text) }
        // Already stopped (the session died on its way up) or back in the queue: only the message was missing.
        // When the app is closing, the task picks up from the queue at the next opening (`afterRestart`).
        guard !closing, d.state != .asking, d.state != .queued else { return }
        stop(d.id, problem)
        pump()
    }

    // MARK: What the person does

    /// An answer, a correction or a message. False when only the child's own screen can take it.
    @discardableResult
    func reply(_ id: UUID, _ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = delegation(id), !text.isEmpty, !d.needsPermission, d.state != .accepted, !accepting.contains(id) else { return false }
        if d.state == .working {
            // Typed in the middle of a turn, its Return could land on a permission request: it goes when the turn ends.
            guard model.session(d.child) != nil else { return false }
            update(id) { $0.hold(text) }
            return true
        }
        update(id) {
            // Never opened: there is nobody to answer yet, so what was written joins the task.
            if $0.child == nil, $0.folder == nil {
                if !d.options.contains(text) { $0.task += "\n\n" + text }
                $0.reply = nil
            } else {
                $0.hold(text)
            }
            $0.state = .queued
        }
        clearResult(id)
        pump()
        return true
    }

    /// Brings the changes to the parent's folder. Nothing changes there when one of them does not fit.
    func accept(_ id: UUID, done: @escaping (Bool) -> Void = { _ in }) {
        guard let d = delegation(id), d.state == .ready, !accepting.contains(id),
              let folder = d.folder, let base = d.base, let origin = d.origin else { return done(false) }
        accepting.insert(id)
        update(id) { $0.problem = nil }
        let git = git
        // One at a time: two patches on the same files would each check against what the other is writing.
        Self.accepts.async { [weak self] in
            let result = Result { try git.accept(copy: folder, base: base, into: origin) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.accepting.remove(id)
                switch result {
                case .success:
                    self.update(id) { $0.state = .accepted }
                    self.clearResult(id)
                    self.write("aceita pela pessoa: as mudanças já estão em \(origin)", for: id)
                    done(true)
                case .failure(let error):
                    self.update(id) { $0.problem = (error as? TaskCopy.Failure)?.message ?? error.localizedDescription }
                    done(false)
                }
            }
        }
    }

    private static let accepts = DispatchQueue(label: "workspaces.accept", qos: .userInitiated)

    /// The person left the parent and its children: the accepted ones are put away. Their final state stays in the branch.
    func left(_ parent: UUID) {
        for d in of(parent: parent) where d.state == .accepted {
            let child = d.child
            update(d.id) {
                $0.folded = true
                $0.child = nil
            }
            if let child { model.closeSession(child) }
            guard let folder = d.folder, let base = d.base else { continue }
            let git = git
            // The agent's process gets a moment to leave the folder.
            Self.accepts.asyncAfter(deadline: .now() + 3) {
                do { try git.retire(copy: folder, base: base) } catch { NSLog("copy kept at %@: %@", folder, "\(error)") }
            }
        }
    }

    // MARK: Telling

    /// A task stopped, asking or done: the agent waiting for it gets a file, the person one notice, the queue moves.
    private func settled(_ id: UUID) {
        guard let d = delegation(id) else { return }
        write(DelegationMessage.status(d), for: id)
        pump()
    }

    /// Where the parent's agent waits for the end of a task without asking over and over.
    static func resultFile(_ id: UUID) -> URL {
        ContextSource.folder.deletingLastPathComponent().appendingPathComponent("delegadas", isDirectory: true)
            .appendingPathComponent("\(id.uuidString.lowercased()).txt")
    }

    private func write(_ text: String, for id: UUID) {
        let file = Self.resultFile(id)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? Data((text + "\n").utf8).write(to: file, options: .atomic)
        chmod(file.path, 0o600)
    }

    private func clearResult(_ id: UUID) { try? FileManager.default.removeItem(at: Self.resultFile(id)) }

    private func update(_ id: UUID, _ body: (inout Delegation) -> Void) {
        change { all in if let i = all.firstIndex(where: { $0.id == id }) { body(&all[i]) } }
    }

    private func change(_ body: (inout [Delegation]) -> Void) {
        var next = all
        body(&next)
        guard next != all else { return }
        let before = all
        all = next
        guard model.config.notifyWhenWaiting, !NSApp.isActive else { return }
        for parent in Set(next.map(\.parent)) {
            guard let text = DelegationQueue.notice(before: before.filter { $0.parent == parent }, after: next.filter { $0.parent == parent }),
                  let session = model.session(parent) else { continue }
            Notifier.shared.post(title: model.displayLabel(session), body: text, sessionId: parent)
        }
    }
}
