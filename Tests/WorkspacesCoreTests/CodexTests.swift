import XCTest
@testable import WorkspacesCore

final class CodexTests: XCTestCase {
    func testSHA256() {
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(Data(repeating: 0x61, count: 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testArgumentsOfANewAndAResumedSession() throws {
        var o = CodexLaunch.Options(hookCommand: "'/a b/hook' hook", helperPath: "/a b/App", mcpEnvironment: ["WORKSPACES_SESSION": "x\"y"],
                                    model: "m1", prompt: "-oi")
        let new = try XCTUnwrap(CodexLaunch.argv(o))
        XCTAssertEqual(new.first, "codex")
        XCTAssertEqual(Array(new.suffix(4)), ["-m", "m1", "--", "-oi"])
        XCTAssertTrue(new.contains(#"mcp_servers.workspaces.env={WORKSPACES_SESSION="x\"y"}"#))
        let tools = new.first { $0.hasPrefix("mcp_servers.workspaces.tools=") } ?? ""
        XCTAssertTrue(tools.contains(#"set_status={approval_mode="approve"}"#))
        for asks in ["close_session", "open_session", "send_message", "reply_delegation", "delegate="] { XCTAssertFalse(tools.contains(asks), asks) }
        XCTAssertTrue(Set(CodexLaunch.harmlessTools).isSubset(of: WorkspaceTools.all.map(\.name)))
        XCTAssertTrue(new.contains(#"hooks.Stop=[{hooks=[{type="command",command="'/a b/hook' hook",timeout=5}]}]"#))
        XCTAssertEqual(new.filter { $0.hasPrefix("hooks.state=") }.count, 1)
        XCTAssertFalse(new.contains { $0.contains("bypass") })
        o.resumeId = "abc"
        o.prompt = nil
        let resumed = try XCTUnwrap(CodexLaunch.argv(o))
        XCTAssertEqual(Array(resumed.suffix(2)), ["resume", "abc"])
        XCTAssertFalse(resumed.contains("-m"))
    }

    func testPermissionRequestWaitsAndStopCarriesTheReply() {
        let ask = HookEvent.update(from: .object(["hook_event_name": .string("PermissionRequest"), "tool_name": .string("Bash"),
                                                  "tool_input": .object(["command": .string("git push")])]))
        XCTAssertEqual(ask?.status, .waiting)
        XCTAssertEqual(ask?.message, "Pede permissão: git push")
        let stop = HookEvent.update(from: .object(["hook_event_name": .string("Stop"), "last_assistant_message": .string("feito")]))
        XCTAssertEqual(stop?.reply, "feito")
    }
}

final class ConversationReaderTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func codexMessage(_ role: String, _ text: String) -> String {
        #"{"timestamp":"t","type":"response_item","payload":{"type":"message","role":"\#(role)","content":[{"type":"\#(role == "user" ? "input_text" : "output_text")","text":"\#(text)"}]}}"#
    }

    @discardableResult
    private func rollout(_ name: String, meta: String, _ lines: [String]) throws -> URL {
        let folder = dir.appendingPathComponent("sessions/2026/12/31")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name + ".jsonl")
        try (([#"{"type":"session_meta","payload":{\#(meta)}}"#] + lines).joined(separator: "\n")).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testCodexListLeavesOutReviewsAndSubagents() throws {
        let said = [codexMessage("user", "<environment_context>x"), codexMessage("user", "Arrumar o login")]
        try rollout("a", meta: #""id":"a","cwd":"/p","source":"cli""#, said)
        try rollout("b", meta: #""id":"b","cwd":"/p","source":{"subagent":"review"}"#, said)
        try rollout("c", meta: #""id":"c","cwd":"/p","source":"cli","parent_thread_id":"a""#, said)
        try rollout("d", meta: #""id":"d","cwd":"/p","source":"cli","thread_source":"guardian_review""#, said)
        let list = ConversationIndex.codex(root: dir)
        XCTAssertEqual(list.map(\.id), ["a"])
        XCTAssertEqual(list.first?.title, "Arrumar o login")
        XCTAssertEqual(list.first?.cwd, "/p")
    }

    func testReadJoinsAnswersAndSkipsToolsAcrossChunks() throws {
        let tool = #"{"type":"response_item","payload":{"type":"function_call_output","output":"\#(String(repeating: "x", count: 5000))"}}"#
        let url = try rollout("a", meta: #""id":"a""#, [codexMessage("user", "um"), tool, codexMessage("assistant", "dois"), tool,
                                                       codexMessage("assistant", "três"), codexMessage("user", "quatro")])
        let file = ConversationFile(side: .codex, id: "a", path: url.path, cwd: nil, title: "t", modified: Date())
        XCTAssertEqual(ConversationReader.read(file).turns, [.init(.person, "um"), .init(.agent, "dois\n\ntrês"), .init(.person, "quatro")])
        var lines = 0
        ConversationReader.eachLine(of: url.path, chunk: 7) { _ in lines += 1; return true }
        XCTAssertEqual(lines, 7)
    }

    func testClaudeConversation() throws {
        let folder = dir.appendingPathComponent("projects/-p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"user","isMeta":true,"cwd":"/p","message":{"role":"user","content":"meta"}}"#,
            #"{"type":"user","cwd":"/p","message":{"role":"user","content":[{"type":"text","text":"oi"},{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"QUJD"}}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"olá"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"saída"}]}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":"sub"}}"#,
            #"{"type":"ai-title","aiTitle":"Gerado"}"#, #"{"type":"custom-title","customTitle":"Dado"}"#, #"{"type":"ai-title","aiTitle":"Outro"}"#,
        ]
        try lines.joined(separator: "\n").write(to: folder.appendingPathComponent("id1.jsonl"), atomically: true, encoding: .utf8)
        let root = dir.appendingPathComponent("projects")
        let list = ConversationIndex.claude(roots: [root, root])
        XCTAssertEqual(list.map(\.title), ["Dado"])
        let content = ConversationReader.read(list[0])
        XCTAssertEqual(content.turns, [.init(.person, "oi"), .init(.agent, "olá")])
        XCTAssertEqual(content.attachments, [.init(name: "imagem-1.jpg", source: .pasted(mediaType: "image/jpeg", base64: "QUJD"))])
    }

    func testPaths() {
        let real: Set<String> = ["/a/b c.png", "/a/d.mov", "/p/src/x.swift"]
        let found = ConversationReader.paths(in: "veja '/a/b c.png' e /a/b\\ c.png, /a/d.mov. @src/x.swift https://a.com/a/d.mov eu@x", cwd: "/p") { real.contains($0) }
        XCTAssertEqual(found, ["/a/b c.png", "/a/d.mov", "/p/src/x.swift"])
        XCTAssertEqual(ConversationAttachment(name: "d.mov", source: .file("/a/d.mov")).unreadable(by: .codex), "o Codex não lê vídeo")
    }

    func testCodexContext() throws {
        let url = try rollout("a", meta: #""id":"a""#, [#"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":5000},"model_context_window":200000}}}"#])
        XCTAssertEqual(CodexContext.read(path: url.path), CodexContext(tokens: 5000, limit: 200000))
    }
}

final class ContextPackageTests: XCTestCase {
    func testNames() {
        XCTAssertEqual(ContextPackage.fileName(title: "Corrigir ação no iOS!", form: .summary), "corrigir-acao-no-ios-resumo.md")
        XCTAssertEqual(ContextPackage.slug("../..//"), "conversa")
        XCTAssertEqual(ContextPackage.mention(["/a b/c.md"]), "@/a\\ b/c.md ")
    }

    func testMaskHidesSecretsAndKeepsText() {
        let secrets = ["sk-abcdefghijklmnop1234", "ghp_abcdefghijklmnopqrstuv12", "AKIAABCDEFGHIJKLMNOP", "hunter2hunter2", "s3nh4forte", "abc123def456ghi789"]
        let text = """
        chave \(secrets[0]) e \(secrets[1]) e \(secrets[2]); DB_PASSWORD=\(secrets[3])
        postgres://u:\(secrets[4])@host/db  Authorization: Bearer \(secrets[5])
        o token: expira amanhã, cerca de 12000 tokens de texto
        """
        let masked = ContextPackage.mask(text)
        for secret in secrets { XCTAssertFalse(masked.contains(secret), secret) }
        XCTAssertTrue(masked.contains("o token: expira amanhã, cerca de 12000 tokens de texto"))
        XCTAssertTrue(masked.contains("@host/db"))
    }

    func testLongConversationKeepsStartAndEnd() {
        let input = ContextPackage.summaryInput([.init(.person, "COMECO"), .init(.agent, String(repeating: "x", count: 5000)), .init(.person, "FIM")], limit: 1000)
        XCTAssertTrue(input.contains("COMECO") && input.hasSuffix("FIM") && input.contains("omitido"))
        XCTAssertLessThan(input.count, 1100)
    }
}

final class DelegationTests: XCTestCase {
    private let parent = UUID()
    private func make(_ state: Delegation.State, reply: String? = nil, parent: UUID? = nil) -> Delegation {
        var d = Delegation(parent: parent ?? self.parent, side: .codex, task: "Tarefa")
        d.state = state
        d.reply = reply
        return d
    }

    func testQueueRunsTwoAndPutsAnswersFirst() {
        let working = make(.working), first = make(.queued), answered = make(.queued, reply: "sim"), other = make(.queued, parent: UUID())
        XCTAssertEqual(DelegationQueue.next([working, first, answered, other]), [answered.id, other.id])
        XCTAssertEqual(DelegationQueue.next([working, working, first]), [])
        XCTAssertEqual(DelegationQueue.next([make(.asking), make(.ready), first]), [first.id])
    }

    func testMessagesWaitForTheTurnAndSurviveARestart() {
        var d = Delegation(parent: UUID(), side: .codex, task: "t")
        d.child = UUID()
        d.state = .working
        d.hold("um")
        d.hold("dois")
        XCTAssertEqual(d.reply, "um\n\ndois")
        let back = d.afterRestart()
        XCTAssertEqual(back.state, .queued)
        XCTAssertTrue(back.reply?.hasSuffix("Continue de onde parou.\n\num\n\ndois") == true)
        d.state = .asking
        d.options = ["Tentar de novo"]
        d.hold("Tentar de novo")
        XCTAssertEqual(d.reply, "um\n\ndois")
    }

    func testInterruptedTurn() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func last(_ side: AgentSide, _ lines: [String]) throws -> Date? {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
            return Interruption.last(path: file.path, side: side)
        }
        let at = Date(timeIntervalSince1970: 1_798_634_442.772)
        let started = #"{"timestamp":"2026-12-30T12:40:41.000Z","type":"event_msg","payload":{"type":"task_started"}}"#
        let aborted = #"{"timestamp":"2026-12-30T12:40:42.772Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#
        XCTAssertEqual(try XCTUnwrap(last(.codex, [started, aborted])).timeIntervalSince(at), 0, accuracy: 0.01)
        XCTAssertNil(try last(.codex, [started, aborted, started]))
        // The words alone, in what someone said, are not an interruption.
        XCTAssertNil(try last(.codex, [#"{"timestamp":"2026-12-30T12:40:42.772Z","type":"response_item","payload":{"type":"message","content":"turn_aborted"}}"#]))

        func user(_ text: String) -> String {
            #"{"type":"user","timestamp":"2026-12-30T12:40:42.772Z","message":{"role":"user","content":[{"type":"text","text":"\#(text)"}]}}"#
        }
        XCTAssertEqual(try XCTUnwrap(last(.claude, [user("oi"), user("[Request interrupted by user]"), #"{"type":"file-history-snapshot"}"#])).timeIntervalSince(at), 0, accuracy: 0.01)
        XCTAssertNotNil(try last(.claude, [user("[Request interrupted by user for tool use]")]))
        XCTAssertNil(try last(.claude, [user("[Request interrupted by user]"), user("continue")]))
    }

    /// A session that dies on its way up asks to continue; what it was going to get comes along.
    func testAMessageTheSessionNeverTookGoesWhenItContinues() {
        var d = Delegation(parent: UUID(), side: .codex, task: "x")
        d.state = .asking
        d.options = ["Continuar"]
        d.returned("com vírgula")
        d.hold("Continuar")
        XCTAssertEqual(d.reply, "com vírgula")
        d.hold("e o rodapé")
        XCTAssertEqual(d.reply, "com vírgula\n\ne o rodapé")
        d.returned("antes")
        XCTAssertEqual(d.reply, "antes\n\ncom vírgula\n\ne o rodapé")
    }

    func testHeadlineNextAndNotice() {
        let ready = make(.ready), ask = make(.asking), work = make(.working)
        XCTAssertEqual(DelegationQueue.headline([ready, ask, work, make(.queued)]), "1 espera você, 1 pronta, 1 trabalhando, 1 na fila")
        XCTAssertEqual(DelegationQueue.nextNeedingYou([ready, ask]), ask.id)
        XCTAssertEqual(DelegationQueue.nextNeedingYou([ready, ask], after: ask.id), ready.id)
        var done = work
        done.state = .ready
        XCTAssertNil(DelegationQueue.notice(before: [work, make(.working)], after: [done, make(.working)]))
        XCTAssertEqual(DelegationQueue.notice(before: [work], after: [done]), "A tarefa delegada está pronta")
        XCTAssertNil(DelegationQueue.notice(before: [done], after: [done]))
        var asking = work
        asking.state = .asking
        asking.question = "Qual?"
        XCTAssertEqual(DelegationQueue.notice(before: [work], after: [asking]), "Tarefa: Qual?")
    }

    func testOutcome() {
        XCTAssertEqual(DelegationMessage.outcome("Vi duas saídas.\n\n**PERGUNTA:** Manter o v1?\n- Manter\n- **Remover**"),
                       .asking(question: "Manter o v1?", options: ["Manter", "Remover"]))
        XCTAssertEqual(DelegationMessage.outcome("PRONTO: Troquei a rota.\nTESTES: 12 passaram"), .ready(report: "Troquei a rota.", tests: "12 passaram"))
        XCTAssertEqual(DelegationMessage.outcome("Terminei."), .ready(report: "Terminei.", tests: nil))
        XCTAssertEqual(DelegationMessage.outcome("PERGUNTA: a?\nPRONTO: b"), .ready(report: "b", tests: nil))
    }
}

final class DelegationTextTests: XCTestCase {
    func testSuggestionsComeFromTheLastList() {
        let text = """
        Fiz isto:
        - item antigo da primeira lista
        - outro item da primeira lista

        O que falta:
        1. **Corrigir a soma** do carrinho
        2. Cobrir o `frete` com testes
        3. Quer que eu publique agora?
        - [ ] Atualizar a documentação da API
        4. Uma quarta tarefa bem escrita aqui

        Me diga por onde começo.
        """
        XCTAssertEqual(DelegationMessage.suggestions(text),
                       ["Corrigir a soma do carrinho", "Cobrir o frete com testes", "Atualizar a documentação da API"])
        XCTAssertEqual(DelegationMessage.suggestions("Tudo certo, sem nada pendente."), [])
        XCTAssertEqual(DelegationMessage.suggestions("- um item só não é uma lista"), [])
    }

    func testPromptIsNotAChoice() {
        XCTAssertTrue(CodexLaunch.isPrompt("› "))
        XCTAssertTrue(CodexLaunch.isPrompt("  › Escreva aqui"))
        XCTAssertFalse(CodexLaunch.isPrompt("› 1. Yes, continue"))
        XCTAssertFalse(CodexLaunch.isPrompt("  2. No"))
    }
}

#if os(macOS)
final class TaskCopyTests: XCTestCase {
    private var repo: String!
    private let copies = TaskCopy()
    private func git(_ args: String...) throws -> String { String(decoding: try copies.run(args, in: repo), as: UTF8.self) }
    private func write(_ text: String, _ path: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }
    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        repo = dir.path
        _ = try git("init", "-q", "-b", "main")
        try write("um\n", repo + "/a.txt")
        try write("x\n", repo + "/b.txt")
        _ = try git("add", "-A")
        _ = try git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c")
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: repo) }

    func testRoundTripKeepsWhatWasNotCommitted() throws {
        try write("um\nmeu\n", repo + "/a.txt")
        try write("solto\n", repo + "/novo.txt")
        let status = try git("status", "--porcelain")
        let head = try git("rev-parse", "HEAD")
        let made = try copies.create(name: "t1", from: repo)
        XCTAssertEqual(read(made.folder + "/a.txt"), "um\nmeu\n")
        XCTAssertEqual(read(made.folder + "/novo.txt"), "solto\n")
        XCTAssertEqual(try git("status", "--porcelain"), status, "criar a cópia não muda o projeto")

        try write("y\n", made.folder + "/b.txt")
        try write("dela\n", made.folder + "/criado.txt")
        XCTAssertEqual(try copies.changes(copy: made.folder, base: made.base).map(\.path), ["b.txt", "criado.txt"])
        try write("um\nmeu\nmais\n", repo + "/a.txt")
        try copies.accept(copy: made.folder, base: made.base, into: repo)
        XCTAssertEqual(read(repo + "/a.txt"), "um\nmeu\nmais\n")
        XCTAssertEqual(read(repo + "/b.txt"), "y\n")
        XCTAssertEqual(read(repo + "/criado.txt"), "dela\n")
        XCTAssertEqual(try git("rev-parse", "HEAD"), head)
        XCTAssertEqual(try git("diff", "--cached", "--name-only"), "")
        XCTAssertEqual(try git("stash", "list"), "")

        try copies.retire(copy: made.folder, base: made.base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.folder))
        XCTAssertEqual(try git("show", "workspaces/t1:criado.txt"), "dela\n")
    }

    /// From the second task on, the folder of the copies is there and already ignored.
    func testSecondCopyAndAFolderTheProjectIgnores() throws {
        let first = try copies.create(name: "p1", from: repo)
        try write("na primeira\n", first.folder + "/a.txt")
        let second = try copies.create(name: "p2", from: repo)
        XCTAssertEqual(try copies.changes(copy: second.folder, base: second.base), [])
        XCTAssertEqual(try copies.changes(copy: first.folder, base: first.base).map(\.path), ["a.txt"])
        // The project asks for the opposite in its own .gitignore: the copies still stay out.
        try write("!.claude/\n!.claude/worktrees/\n", repo + "/.gitignore")
        let third = try copies.create(name: "p3", from: repo)
        XCTAssertFalse(try git("ls-tree", "-r", "--name-only", third.base).contains(".claude"))
    }

    /// What git ignores is shown before accepting and never thrown away with the copy; what a build makes again is.
    func testIgnoredFilesKeepTheCopy() throws {
        try write(".env.local\nnode_modules/\n", repo + "/.gitignore")
        let kept = try copies.create(name: "i1", from: repo), gone = try copies.create(name: "i2", from: repo)
        for copy in [kept.folder, gone.folder] {
            try FileManager.default.createDirectory(atPath: copy + "/node_modules/x", withIntermediateDirectories: true)
            try write("x", copy + "/node_modules/x/i.js")
        }
        try write("A=1\n", kept.folder + "/.env.local")
        XCTAssertEqual(try copies.leftOut(copy: kept.folder), [".env.local"])
        XCTAssertEqual(try copies.leftOut(copy: gone.folder), [])
        XCTAssertThrowsError(try copies.retire(copy: kept.folder, base: kept.base))
        XCTAssertEqual(read(kept.folder + "/.env.local"), "A=1\n")
        try copies.retire(copy: gone.folder, base: gone.base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.folder))
    }

    /// The person's git may drop the a/ and b/ of patches; a branch left by an interrupted copy is not touched.
    func testNoPrefixConfigAndALeftoverBranch() throws {
        _ = try git("config", "diff.noprefix", "true")
        _ = try git("branch", "workspaces/n1")
        let made = try copies.create(name: "n1", from: repo)
        XCTAssertTrue(made.folder.hasSuffix("/n1-2"), made.folder)
        try FileManager.default.createDirectory(atPath: made.folder + "/src", withIntermediateDirectories: true)
        try write("novo\n", made.folder + "/src/n.txt")
        try copies.accept(copy: made.folder, base: made.base, into: repo)
        XCTAssertEqual(read(repo + "/src/n.txt"), "novo\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/n.txt"))
    }

    /// A session in a worktree delegates from a subfolder: the copy stays in the main checkout, and the changes
    /// go to the worktree, not to the main one.
    func testCopyFromAWorktreeSubfolder() throws {
        try FileManager.default.createDirectory(atPath: repo + "/app/web", withIntermediateDirectories: true)
        try write("w\n", repo + "/app/web/c.txt")
        _ = try git("add", "-A")
        _ = try git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "d")
        let tree = repo + "/.claude/worktrees/mae"
        _ = try git("worktree", "add", "-q", "-b", "mae", tree)
        XCTAssertEqual(try copies.prefix(of: tree + "/app/web"), "app/web/")
        XCTAssertEqual(try copies.prefix(of: tree), "")

        let made = try copies.create(name: "t9", from: tree + "/app/web")
        // git answers with /private/var where the test has /var: the same folder.
        XCTAssertTrue(made.folder.hasSuffix(repo + "/.claude/worktrees/t9"), made.folder)
        try write("nova\n", made.folder + "/app/web/c.txt")
        try copies.accept(copy: made.folder, base: made.base, into: tree + "/app/web")
        XCTAssertEqual(read(tree + "/app/web/c.txt"), "nova\n")
        XCTAssertEqual(read(repo + "/app/web/c.txt"), "w\n")
    }

    func testConflictChangesNothing() throws {
        let made = try copies.create(name: "t2", from: repo)
        try write("dela\n", made.folder + "/a.txt")
        try write("y\n", made.folder + "/b.txt")
        try write("minha\n", repo + "/a.txt")
        XCTAssertThrowsError(try copies.accept(copy: made.folder, base: made.base, into: repo)) {
            XCTAssertTrue((($0 as? TaskCopy.Failure)?.message ?? "").contains("a.txt"))
        }
        XCTAssertEqual(read(repo + "/a.txt"), "minha\n")
        XCTAssertEqual(read(repo + "/b.txt"), "x\n")
    }
}
#endif
