import Foundation
import WorkspacesCore

/// Runs the MCP tools for one calling session.
@MainActor
struct ToolRunner {
    let model: AppModel
    let caller: SessionRuntime?

    func run(_ name: String, _ args: JSONValue) -> ToolResult {
        switch name {
        case "list_sessions": return listSessions(all: args["all_workspaces"] == .bool(true))
        case "set_status": return setStatus(args["text"]?.stringValue)
        case "open_session": return openSession(args)
        case "send_message": return sendMessage(to: args["session"]?.stringValue, text: args["text"]?.stringValue)
        case "notify": return notify(args["text"]?.stringValue)
        case "close_session": return closeSession(args)
        case "delegate": return delegate(args)
        case "delegations": return delegations()
        case "reply_delegation": return replyDelegation(args)
        default: return ToolResult(text: "Ferramenta desconhecida: \(name)", isError: true)
        }
    }

    private var noCaller: ToolResult {
        ToolResult(text: "Esta sessão não foi aberta pelo app Workspaces.", isError: true)
    }

    private func listSessions(all: Bool) -> ToolResult {
        let workspaces = model.config.workspaces.filter { all || caller == nil || $0.id == caller?.workspaceId }
        var lines: [String] = []
        for workspace in workspaces {
            lines.append("Workspace \(workspace.name)")
            for project in workspace.projects {
                lines.append("  Project \(project.name) (\(project.path))")
                let sessions = model.sessions(inProject: project.id)
                if sessions.isEmpty { lines.append("    (no sessions)") }
                for s in sessions {
                    var line = "    - \(s.label) | \(s.status.rawValue) | id \(s.shortId)"
                    if let title = s.title { line += " | \(title.full)" }
                    if s.isTerminal { line += " | terminal (shell, not an agent)" }
                    if s.isCodex { line += " | Codex" }
                    if let activity = s.activity, s.status == .working { line += " | \(activity)" }
                    if let message = s.message, s.status == .waiting { line += " | \(message)" }
                    if s.sleep != .awake { line += " | \(s.sleep.rawValue), wakes when opened or messaged" }
                    else if s.host.isRunning { line += " | \(ByteFormat.short(model.currentUsage(s).memory))" }
                    if !s.isTerminal, let context = model.tokens.context(s) { line += " | contexto \(ContextFormat.short(context))" }
                    if s.id == caller?.id { line += " (this session)" }
                    lines.append(line)
                }
            }
        }
        return ToolResult(text: lines.isEmpty ? "No workspaces configured." : lines.joined(separator: "\n"))
    }

    private func setStatus(_ text: String?) -> ToolResult {
        guard let caller else { return noCaller }
        let phrase = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        caller.setActivity(phrase.isEmpty ? nil : String(phrase.prefix(80)))
        caller.statusPhraseAt = phrase.isEmpty ? nil : Date()
        return ToolResult(text: "ok")
    }

    private func openSession(_ args: JSONValue) -> ToolResult {
        guard let wanted = args["project"]?.stringValue?.lowercased() else {
            return ToolResult(text: "Informe o projeto.", isError: true)
        }
        // Prefer the caller's workspace when two workspaces share a project name.
        let all = model.config.workspaces
        let ordered = all.filter { $0.id == caller?.workspaceId } + all.filter { $0.id != caller?.workspaceId }
        guard let project = ordered.lazy.flatMap(\.projects).first(where: { $0.name.lowercased() == wanted }) else {
            return ToolResult(text: "Projeto \"\(wanted)\" não encontrado. Use list_sessions para ver os nomes.", isError: true)
        }
        let worktree = args["worktree"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        guard let runtime = model.newSession(projectId: project.id, worktree: worktree, prompt: args["prompt"]?.stringValue) else {
            return ToolResult(text: "Não consegui abrir a sessão.", isError: true)
        }
        return ToolResult(text: "Opened session \(runtime.label) (id \(runtime.shortId)) in \(project.name).")
    }

    private enum Target {
        case found(SessionRuntime)
        case failure(ToolResult)
    }

    /// One session of the caller's workspace: an id prefix of at least 4 characters, or a label
    /// that only one session has. Anything ambiguous is refused, never guessed.
    private func target(_ reference: String?) -> Target {
        guard let reference = reference?.lowercased().trimmingCharacters(in: .whitespaces), !reference.isEmpty else {
            return .failure(ToolResult(text: "Informe a sessão (id de list_sessions).", isError: true))
        }
        let scope = model.sessions.filter { caller == nil || $0.workspaceId == caller?.workspaceId }
        var matches = reference.count >= 4 ? scope.filter { $0.id.uuidString.lowercased().hasPrefix(reference) } : []
        if matches.isEmpty { matches = scope.filter { $0.label.lowercased() == reference || $0.title?.tab.lowercased() == reference } }
        switch matches.count {
        case 1: return .found(matches[0])
        case 0: return .failure(ToolResult(text: "Sessão não encontrada neste workspace.", isError: true))
        default:
            let ids = matches.map { "\($0.label) (id \($0.shortId))" }.joined(separator: ", ")
            return .failure(ToolResult(text: "Mais de uma sessão casa com \"\(reference)\": \(ids). Use o id.", isError: true))
        }
    }

    private func sendMessage(to reference: String?, text: String?) -> ToolResult {
        guard let text, !text.isEmpty else { return ToolResult(text: "Mensagem vazia.", isError: true) }
        guard case .found(let target) = target(reference) else {
            if case .failure(let result) = target(reference) { return result }
            return ToolResult(text: "Sessão não encontrada.", isError: true)
        }
        guard target.id != caller?.id else { return ToolResult(text: "Esta é a própria sessão.", isError: true) }
        guard !target.isTerminal else { return ToolResult(text: "\(target.label) é um terminal, não uma sessão de agente.", isError: true) }
        let from = caller.map { "[recado de \($0.label)] " } ?? ""
        guard model.deliver(from + text, to: target) else {
            return ToolResult(text: "\(target.label) está encerrada; o recado não foi entregue.", isError: true)
        }
        target.attention = true
        target.lastChange = Date()
        model.updateBadge()
        return ToolResult(text: "Message typed into \(target.label)'s prompt; the person decides when to send it.")
    }

    // MARK: Delegation

    private func delegate(_ args: JSONValue) -> ToolResult {
        guard let caller else { return noCaller }
        guard model.delegations.of(child: caller.id) == nil else {
            return ToolResult(text: "Esta sessão já é uma tarefa delegada e não delega outra.", isError: true)
        }
        guard case .array(let list)? = args["tasks"] else { return ToolResult(text: "Informe as tarefas.", isError: true) }
        let tasks = list.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !tasks.isEmpty, tasks.count <= 12 else { return ToolResult(text: "Informe de 1 a 12 tarefas.", isError: true) }
        let side = args["agent"]?.stringValue.map { AgentSide(rawValue: $0) } ?? caller.agent.other
        let context = args["context"]?.stringValue.map { Delegation.Context(rawValue: $0) } ?? Delegation.Context.none
        guard let side, let context else { return ToolResult(text: "agent ou context com valor desconhecido.", isError: true) }
        let done = args["done_when"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? Delegation.defaultDoneWhen
        let made = tasks.map { Delegation(parent: caller.id, side: side, task: $0, doneWhen: done, context: context) }
        if let form = context.form {
            // The summary takes a while: the answer does not wait for it. Without it the tasks still go, on their own text.
            let source = ContextSource(model: model)
            source.whenRead(caller) {
                source.package(form, for: side) { package in
                    // The answer is all that holds the source here; without it the tasks would never be queued.
                    defer { withExtendedLifetime(source) {} }
                    model.delegations.delegate(made.map { task in
                        var task = task
                        task.contextFile = package?.context
                        if package == nil { task.context = .none }
                        return task
                    }, from: caller)
                }
            }
        } else {
            model.delegations.delegate(made, from: caller)
        }
        let lines = made.map { task -> String in
            let file = ClaudeLaunch.shellQuote(DelegationCenter.resultFile(task.id).path)
            return "- \(task.name) (id \(task.id.uuidString.prefix(8).lowercased())). To wait for it, run in the background: until [ -f \(file) ]; do sleep 3; done; cat \(file)"
        }
        return ToolResult(text: "Delegated to \(side.name), two at a time. Results wait for the person to accept them in the app (⇧⌘D).\n" + lines.joined(separator: "\n"))
    }

    private func delegations() -> ToolResult {
        guard let caller else { return noCaller }
        let mine = model.delegations.of(parent: caller.id)
        return ToolResult(text: mine.isEmpty ? "Nenhuma tarefa delegada por esta sessão." : mine.map(DelegationMessage.status).joined(separator: "\n"))
    }

    private func replyDelegation(_ args: JSONValue) -> ToolResult {
        guard let caller else { return noCaller }
        let reference = args["delegation"]?.stringValue?.lowercased() ?? ""
        let mine = model.delegations.of(parent: caller.id).filter { reference.count >= 4 && $0.id.uuidString.lowercased().hasPrefix(reference) }
        guard mine.count == 1 else { return ToolResult(text: "Tarefa não encontrada. Use o id de delegations.", isError: true) }
        guard !mine[0].needsPermission else { return ToolResult(text: "A tarefa pede permissão: só a pessoa responde, na tela da sessão.", isError: true) }
        guard model.delegations.reply(mine[0].id, args["text"]?.stringValue ?? "") else {
            return ToolResult(text: "Não foi entregue: texto vazio, ou a tarefa já foi aceita.", isError: true)
        }
        if mine[0].state == .working { return ToolResult(text: "Kept. It is delivered when the current turn ends.") }
        return ToolResult(text: "Sent. It goes ahead of the tasks not started yet.")
    }

    private func notify(_ text: String?) -> ToolResult {
        guard let caller else { return noCaller }
        caller.attention = true
        model.updateBadge()
        model.announceWaiting(caller, text: text ?? "")
        return ToolResult(text: "ok")
    }

    /// close_session takes no free text: any argument beyond the allowed ones is refused.
    private func refuseExtra(_ args: JSONValue, allowed: Set<String>) -> ToolResult? {
        let extra = WorkspaceTools.unexpectedArguments(args, allowed: allowed)
        guard !extra.isEmpty else { return nil }
        return ToolResult(text: "Recusado: esta ferramenta não aceita \(extra.joined(separator: ", ")).", isError: true)
    }

    private static let projectsRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects", isDirectory: true)

    /// Refused while the session works or waits, or with changes not committed. Logged first.
    private func closeSession(_ args: JSONValue) -> ToolResult {
        if let refusal = refuseExtra(args, allowed: ["session"]) { return refusal }
        let session: SessionRuntime
        switch target(args["session"]?.stringValue) {
        case .failure(let result): return result
        case .found(let runtime): session = runtime
        }
        guard session.id != caller?.id else { return ToolResult(text: "Uma sessão não fecha a si mesma.", isError: true) }
        let folder = session.cwd ?? model.project(session.projectId)?.project.path
        let git = folder.map { GitState.read(cwd: $0) } ?? .failed("pasta da sessão desconhecida")
        if let refusal = CloseRefusal.check(status: session.status, git: git) {
            return ToolResult(text: refusal.message, isError: true)
        }
        let conversation = session.hasConversation ? session.claudeSessionId : nil
        let transcript = conversation.flatMap { TranscriptLocator.find(conversation: $0, hint: session.transcriptPath, root: Self.projectsRoot) }
        let label = model.displayLabel(session)
        let log = CloseLog()
        do {
            try log.append(CloseRecord(session: session.id.uuidString, label: label, cwd: folder, conversation: conversation,
                                       transcript: transcript, contextTokens: model.tokens.context(session)))
        } catch {
            return ToolResult(text: "Recusado: não consegui registrar em \(log.url.path) (\(error.localizedDescription)); nada foi fechado.", isError: true)
        }
        model.closeSession(session.id)
        let kept = transcript.map { " A conversa continua em \($0)." } ?? ""
        return ToolResult(text: "Fechei \(label) e registrei em closes.jsonl.\(kept)")
    }
}
