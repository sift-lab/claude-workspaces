import Foundation

/// The CLI a workspace window works with. ⌘E goes from one to the other; ⌘T opens a session of the one on screen.
public enum AgentSide: String, CaseIterable, Identifiable, Sendable {
    case claude, codex

    public var id: String { rawValue }
    public var other: AgentSide { self == .claude ? .codex : .claude }
    public var name: String { self == .claude ? "Claude Code" : "Codex" }
}

/// What a window remembers to go from one side to the other: the project stays, and each side
/// comes back to the session it last showed in that project.
public struct SideMemory: Sendable {
    /// A session as the choice sees it. A plain terminal has no side: it is listed in both.
    public struct Entry: Sendable {
        public var id: UUID
        public var project: UUID
        public var side: AgentSide?
        public var needsYou: Bool

        public init(id: UUID, project: UUID, side: AgentSide?, needsYou: Bool = false) {
            self.id = id
            self.project = project
            self.side = side
            self.needsYou = needsYou
        }
    }

    public private(set) var side: AgentSide = .claude
    /// The project of the last session shown; it stays when the other side has nothing open there.
    public private(set) var project: UUID?
    private var last: [AgentSide: [UUID: UUID]] = [:]

    public init() {}

    /// A session came on screen, whoever chose it (the sidebar, a notification, the grid): its side comes along.
    public mutating func shown(_ entry: Entry) {
        project = entry.project
        guard let side = entry.side else { return }
        self.side = side
        last[side, default: [:]][entry.project] = entry.id
    }

    /// Goes to `side` and answers the session to show there, or nil when it has none in this project.
    public mutating func go(to side: AgentSide, in entries: [Entry]) -> UUID? {
        self.side = side
        let here = entries.filter { $0.side == side && (project == nil || $0.project == project) }
        if let project, let id = last[side]?[project], here.contains(where: { $0.id == id }) { return id }
        return (here.first(where: \.needsYou) ?? here.first)?.id
    }

    /// The session to show when none is, or when the one on screen was closed (`closed`). An empty side the
    /// person went to stays empty: it does not jump to another project because some session changed.
    public func replacement(in entries: [Entry], closed: Bool) -> UUID? {
        guard let project else { return (entries.first(where: \.needsYou) ?? entries.first)?.id }
        let agents = entries.filter { $0.side == side }
        let here = agents.filter { $0.project == project }
        if let found = here.first(where: \.needsYou) ?? here.first { return found.id }
        guard closed else { return nil }
        return (agents.first(where: \.needsYou) ?? agents.first ?? entries.first { $0.side == nil })?.id
    }
}
