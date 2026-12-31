import Foundation
import Testing
@testable import WorkspacesCore

@Suite struct AgentSideTests {
    private let web = UUID(), api = UUID()
    private func entry(_ project: UUID, _ side: AgentSide?, needsYou: Bool = false) -> SideMemory.Entry {
        SideMemory.Entry(id: UUID(), project: project, side: side, needsYou: needsYou)
    }

    @Test func goingBackAndForthKeepsTheProjectAndTheLastSessionOfEachSide() {
        let first = entry(web, .claude), second = entry(web, .claude)
        let codexApi = entry(api, .codex), codexWeb = entry(web, .codex)
        let all = [first, second, codexApi, codexWeb]
        var memory = SideMemory()
        memory.shown(first)
        memory.shown(second)
        #expect(memory.go(to: .codex, in: all) == codexWeb.id)
        memory.shown(codexWeb)
        #expect(memory.go(to: .claude, in: all) == second.id)
        #expect(memory.side == .claude)
    }

    @Test func aSideWithNothingInTheProjectStaysEmptyThere() {
        let claude = entry(web, .claude), elsewhere = entry(api, .codex), terminal = entry(web, nil)
        let all = [claude, elsewhere, terminal]
        var memory = SideMemory()
        memory.shown(claude)
        #expect(memory.go(to: .codex, in: all) == nil)
        #expect(memory.side == .codex)
        #expect(memory.project == web)
        // Another session opening or closing does not pull the window away.
        #expect(memory.replacement(in: all, closed: false) == nil)
    }

    @Test func aTerminalKeepsTheSideItWasOpenedFrom() {
        let codex = entry(web, .codex), terminal = entry(web, nil)
        var memory = SideMemory()
        memory.shown(codex)
        memory.shown(terminal)
        #expect(memory.side == .codex)
        #expect(memory.go(to: .codex, in: [codex, terminal]) == codex.id)
    }

    @Test func aClosedSessionIsReplacedOnTheSameSideFirst() {
        let closed = entry(web, .codex), claude = entry(web, .claude), other = entry(api, .codex), terminal = entry(web, nil)
        var memory = SideMemory()
        memory.shown(closed)
        #expect(memory.replacement(in: [claude, terminal, other], closed: true) == other.id)
        #expect(memory.replacement(in: [claude, terminal], closed: true) == terminal.id)
        #expect(memory.replacement(in: [claude], closed: true) == nil)
        // A remembered session that is gone is not offered.
        #expect(memory.go(to: .codex, in: [claude]) == nil)
    }

    @Test func aNewWindowOpensOnWhoeverWaits() {
        let quiet = entry(web, .claude), waiting = entry(api, .claude, needsYou: true)
        #expect(SideMemory().replacement(in: [quiet, waiting], closed: false) == waiting.id)
    }

    @Test func eachPickerChoiceBelongsToTheSideOfItsTool() {
        #expect(SessionTarget.allCases.filter { $0.side == .codex } == [.astraLocal, .astraRemote])
        #expect(SessionTarget.allCases.filter { $0.side == .claude } == [.claudeLocal, .claudeRemote])
    }
}
