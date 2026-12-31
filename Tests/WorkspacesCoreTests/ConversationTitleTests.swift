import Foundation
import Testing
@testable import WorkspacesCore

@Suite struct ConversationTitleTests {
    private let title = SessionTitle(tab: "Fila offline", full: "Fila offline de revisões")

    private func step(_ title: SessionTitle?, current: String?, sent: String?) -> ConversationTitle.Step {
        ConversationTitle.step(title: title, current: current, sent: sent, generic: "app")
    }

    @Test func namesAConversationThatHasNoNameOrTheOldGenericOne() {
        #expect(step(title, current: nil, sent: nil) == .send(title.full))
        #expect(step(title, current: "app dev", sent: nil) == .send(title.full))
        #expect(step(nil, current: "app dev", sent: nil) == .keep)
    }

    @Test func sendsANewTitleOverTheOneItSentBefore() {
        #expect(step(title, current: "Nome antigo", sent: "Nome antigo") == .send(title.full))
        #expect(step(title, current: title.full, sent: title.full) == .keep)
        #expect(step(title, current: nil, sent: title.full) == .keep)
    }

    @Test func aRenameByThePersonWins() {
        #expect(step(title, current: "Meu nome", sent: title.full) == .adopt("Meu nome"))
        #expect(step(nil, current: "Meu nome", sent: nil) == .adopt("Meu nome"))
    }

    @Test func theReplyReachesClaudeCodeAndTheNameIsRead() {
        let text = ConversationTitle.reply(event: "SessionStart", name: "Diz \"oi\"")
        let output = JSONValue.parse(Data(text.utf8))?["hookSpecificOutput"]
        #expect(output?["hookEventName"] == .string("SessionStart"))
        #expect(output?["sessionTitle"] == .string("Diz \"oi\""))
        #expect(HookReply.stdout(IPCResponse(ok: true, text: text)) != nil)
        let update = HookEvent.update(from: .object(["hook_event_name": .string("UserPromptSubmit"), "session_title": .string("X")]))
        #expect(update?.sessionTitle == "X")
    }

    @Test func theNameSurvivesARelaunch() throws {
        let saved = SavedSession(id: UUID(), label: "dev", conversationName: "X")
        #expect(try JSONDecoder().decode(SavedSession.self, from: JSONEncoder().encode(saved)).conversationName == "X")
    }
}
