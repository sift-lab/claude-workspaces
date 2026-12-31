import Foundation
import Observation
import WorkspacesCore

/// A live session: its terminal plus what the hooks and MCP calls have told us.
@Observable
final class SessionRuntime: Identifiable {
    let id: UUID
    let workspaceId: UUID
    let projectId: UUID
    /// A plain shell opened by the person, not an agent's session.
    let isTerminal: Bool
    /// The agent of the app's own sessions; meaningless in a terminal.
    let agent: AgentSide
    /// For a terminal that runs a CLI (Astra, or a CLI on the rented Mac); nil for a plain shell.
    let target: SessionTarget?
    var label: String
    var status: SessionStatus = .working
    /// Phrase from `set_status`, or what the last tool did (PostToolUse).
    private(set) var activity: String?
    /// When `activity` was last set.
    private(set) var activityAt: Date?
    /// When the session last set its phrase with `set_status`; for a while the tools do not replace it.
    @ObservationIgnored var statusPhraseAt: Date?
    /// What the current task is about; nil until its first prompt and again after a /clear.
    var title: SessionTitle?
    /// Tab names of the tasks before a /clear, newest first.
    var titleHistory: [String] = []
    /// The prompt being named right now; shown in place of the title meanwhile.
    var titlePending: String?
    /// The last name the app gave the conversation inside Claude Code, or took from it.
    @ObservationIgnored var conversationName: String?
    /// After a /clear Claude Code gives the new conversation the old one's name, until its first prompt.
    @ObservationIgnored var carriesOldName = false
    /// The first prompt of the conversation and the latest ones, for naming it again.
    @ObservationIgnored var prompts: [String] = []
    /// Increases with every naming, so an answer for a task that was cleared is dropped.
    @ObservationIgnored var titleRequest = 0
    /// The branch at the last look, to tell a name that follows the branch from one given by hand.
    @ObservationIgnored var branchSeen: String?
    /// Text from the last Notification hook (what Claude is waiting for).
    var message: String?
    /// Set by `notify` or an incoming `send_message`; cleared when the person opens the session.
    var attention = false
    var lastChange = Date()
    /// Last time it was on screen or woken; rest is counted from the later of this and lastChange.
    @ObservationIgnored var lastSeen = Date()
    /// Increases on every launch; hooks from an older process carry an older number.
    @ObservationIgnored var launch = 0
    /// A hook of this launch arrived: the agent is up, not just its process.
    @ObservationIgnored var heardFrom = false
    /// The account the running Claude was started in; nil before the first launch.
    @ObservationIgnored var account: String?
    /// Which conversation Claude is in, and which one `claude --resume` opens; fed by every hook.
    var conversation = ConversationTracker(saved: nil)
    var claudeSessionId: String? { conversation.current }
    /// True once the conversation has a message; before that Claude has nothing to resume.
    var hasConversation: Bool { conversation.resumable != nil }
    var worktree: String?
    /// The folder was made by the app for a delegated task, so Codex does not ask whether to trust it.
    @ObservationIgnored var trustsFolder = false
    var cwd: String?
    var snapshot: [String] = []
    /// Frozen or hibernated while nobody looks at it; opening it wakes it.
    var sleep: SleepState = .awake
    /// Claude exited and the person opened a plain shell in its place; never put to sleep.
    var shellOnly = false
    /// Memory and CPU of Claude and everything under it; refreshed while a window is open.
    var usage: Usage = .zero
    /// What the session held when it went to hibernate: what hibernating gave back.
    var freedByHibernation: UInt64 = 0
    /// The conversation's .jsonl, from the hooks.
    @ObservationIgnored var transcriptPath: String?
    /// How full a Codex conversation is, read from its file; Claude's comes from the status line.
    var codexContext: CodexContext?

    @ObservationIgnored let host = TerminalHost()

    init(id: UUID, workspaceId: UUID, projectId: UUID, label: String, worktree: String?, isTerminal: Bool = false,
         agent: AgentSide = .claude, target: SessionTarget? = nil) {
        self.id = id
        self.workspaceId = workspaceId
        self.projectId = projectId
        self.isTerminal = isTerminal
        self.agent = agent
        self.target = target
        self.label = label
        self.worktree = worktree
    }

    /// Claude or Codex; nil for a plain terminal, which is listed on both sides.
    var side: AgentSide? { isTerminal ? target?.side : agent }
    var isCodex: Bool { !isTerminal && agent == .codex }
    var sideEntry: SideMemory.Entry { SideMemory.Entry(id: id, project: projectId, side: side, needsYou: needsYou) }

    var needsYou: Bool { status == .waiting || attention }

    func setActivity(_ phrase: String?) {
        activity = phrase
        activityAt = phrase == nil ? nil : Date()
    }

    /// Remembers a prompt: the first one of the conversation stays, then the latest three.
    func remember(prompt: String) {
        prompts.append(prompt)
        if prompts.count > 4 { prompts.remove(at: 1) }
    }

    /// Shown under the name: why it waits, or what it is doing.
    var detail: String {
        if sleep != .awake { return sleep == .frozen ? "Congelada, volta na hora ao abrir" : "Hibernando, retoma ao abrir" }
        if isTerminal {
            let name = target?.title ?? "Terminal"
            return status == .ended ? "\(name) encerrado" : name
        }
        if status == .waiting, let message { return message }
        if status == .working, let activity { return activity }
        return status.label
    }

    var shortId: String { String(id.uuidString.lowercased().prefix(8)) }
}
