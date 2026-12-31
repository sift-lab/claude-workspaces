import Foundation

/// The copy of the code a delegated task works in: a git worktree that starts from the project as it is
/// now, with what is not committed yet. Its result comes back as changes to the project's files; nothing here commits,
/// stages, stashes or moves a branch of the project.
public struct TaskCopy: Sendable {
    public struct Failure: Error, Equatable, Sendable {
        public var message: String
        public init(_ message: String) { self.message = message }
    }

    public static let folderName = ".claude/worktrees"
    let git: String
    /// The person's PATH: filters such as Git LFS live outside the one an app gets.
    let path: String?

    public init(git: String = "/usr/bin/git", path: String? = nil) {
        self.git = git
        self.path = path
    }

    @discardableResult
    func run(_ args: [String], in folder: String, input: Data? = nil, environment: [String: String] = [:]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["-C", folder] + args
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        if let path { env["PATH"] = path }
        for (key, value) in environment { env[key] = value }
        process.environment = env
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("workspaces-git-\(UUID().uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        // Files, not pipes: a diff larger than a pipe's buffer would block both sides.
        let out = scratch.appendingPathComponent("out"), err = scratch.appendingPathComponent("err"), into = scratch.appendingPathComponent("in")
        guard fm.createFile(atPath: out.path, contents: nil), fm.createFile(atPath: err.path, contents: nil) else { throw Failure("sem espaço em disco") }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        if let input {
            try input.write(to: into)
            process.standardInput = try FileHandle(forReadingFrom: into)
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = (try? String(contentsOf: err, encoding: .utf8)) ?? ""
            throw Failure(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try Data(contentsOf: out)
    }

    private func line(_ args: [String], in folder: String, environment: [String: String] = [:]) throws -> String {
        String(decoding: try run(args, in: folder, environment: environment), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The folder as a git tree, untracked files included, written through an index of its own.
    func snapshot(of folder: String) throws -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("workspaces-index-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: index) }
        let env = ["GIT_INDEX_FILE": index]
        try run(["read-tree", "HEAD"], in: folder, environment: env)
        try run(["-c", "advice.addEmbeddedRepo=false", "add", "-A", "--", ":/"], in: folder, environment: env)
        // Taken out afterwards: git refuses to exclude by name a folder that is already ignored, as this one is
        // from the second task on. Only the index of this snapshot is touched, never a file.
        try run(["rm", "-r", "-f", "-q", "--cached", "--ignore-unmatch", "--", ":(top)\(Self.folderName)"], in: folder, environment: env)
        return try line(["write-tree"], in: folder, environment: env)
    }

    /// Where `folder` is inside its repository ("app/web/"), empty at the root.
    public func prefix(of folder: String) throws -> String { try line(["rev-parse", "--show-prefix"], in: folder) }

    /// Makes the copy for `name` and answers its folder and the commit it starts from.
    public func create(name: String, from folder: String) throws -> (folder: String, base: String) {
        let root = try line(["rev-parse", "--show-toplevel"], in: folder)
        let name = try free(name, in: root)
        let tree = try snapshot(of: root)
        let who = ["GIT_AUTHOR_NAME": "Workspaces", "GIT_AUTHOR_EMAIL": "workspaces@localhost",
                   "GIT_COMMITTER_NAME": "Workspaces", "GIT_COMMITTER_EMAIL": "workspaces@localhost"]
        let base = try line(["commit-tree", tree, "-p", "HEAD", "-m", "Ponto de partida da tarefa \(name)"], in: root, environment: who)
        // In the main checkout even when the session works in a worktree: removing that worktree must not take the copy along.
        let common = try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: root)
        let home = common.hasSuffix("/.git") ? (common as NSString).deletingLastPathComponent : root
        let copy = (home as NSString).appendingPathComponent("\(Self.folderName)/\(name)")
        try ignoreCopies(in: root)
        try run(["worktree", "add", "-b", "workspaces/\(name)", copy, base], in: root)
        return (copy, base)
    }

    /// The name, or the next one when a copy interrupted halfway left its branch behind: it may hold work.
    private func free(_ name: String, in root: String) throws -> String {
        let taken = Set(try line(["for-each-ref", "--format=%(refname)", "refs/heads/workspaces/"], in: root).components(separatedBy: "\n"))
        var next = name, n = 2
        while taken.contains("refs/heads/workspaces/\(next)") { next = "\(name)-\(n)"; n += 1 }
        return next
    }

    /// What installing and building leave behind, made again by the same commands.
    static let rebuilt: Set<String> = ["node_modules", ".build", "build", "dist", "out", "target", "DerivedData", "Pods", ".gradle", ".dart_tool",
                                       ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".next", ".nuxt", ".turbo",
                                       ".vite", ".cache", "coverage", ".DS_Store", "settings.local.json"]

    /// Files of the copy that git ignores and nothing makes again. The copy starts with none, so the task made them.
    public func leftOut(copy: String) throws -> [String] {
        let text = String(decoding: try run(["ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory"], in: copy), as: UTF8.self)
        return text.split(separator: "\0").map(String.init).filter { path in
            !path.split(separator: "/").contains { Self.rebuilt.contains(String($0)) }
        }
    }

    /// Keeps the copies out of the project's `git status`, in the clone's own exclude file.
    private func ignoreCopies(in root: String) throws {
        let entry = "/\(Self.folderName)/"
        let path = try line(["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"], in: root)
        let current = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        guard !current.components(separatedBy: "\n").contains(entry) else { return }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (current + (current.isEmpty || current.hasSuffix("\n") ? "" : "\n") + entry + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    public func diff(copy: String, base: String) throws -> Data {
        try run(["diff", "--binary", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", base, try snapshot(of: copy)], in: copy)
    }

    public func changes(copy: String, base: String) throws -> [Delegation.Change] {
        let text = String(decoding: try run(["diff", "--numstat", "-z", "--no-renames", base, try snapshot(of: copy)], in: copy), as: UTF8.self)
        return text.split(separator: "\0").compactMap { entry in
            let parts = entry.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { return nil }
            return Delegation.Change(path: String(parts[2]), added: Int(parts[0]) ?? 0, removed: Int(parts[1]) ?? 0)
        }
    }

    /// Brings the copy's changes to the project's files: all of them, or none when one does not fit.
    public func accept(copy: String, base: String, into folder: String) throws {
        let root = try line(["rev-parse", "--show-toplevel"], in: folder)
        let patch = try diff(copy: copy, base: base)
        guard !patch.isEmpty else { return }
        do {
            try run(["apply", "--check", "--whitespace=nowarn", "-"], in: root, input: patch)
        } catch let failure as Failure {
            let files = failure.message.components(separatedBy: "\n").compactMap { line -> String? in
                guard line.hasSuffix("patch does not apply") || line.contains("already exists") || line.contains("No such file") else { return nil }
                return line.components(separatedBy: ": ").dropFirst().first
            }
            throw Failure(files.isEmpty ? failure.message : "Mudou aqui também desde o início da tarefa: \(files.joined(separator: ", ")). Nada foi alterado.")
        }
        try run(["apply", "--whitespace=nowarn", "-"], in: root, input: patch)
    }

    /// Puts away an accepted copy. Its final state stays in the branch `workspaces/<name>`, so the folder can go.
    public func retire(copy: String, base: String) throws {
        let who = ["GIT_AUTHOR_NAME": "Workspaces", "GIT_AUTHOR_EMAIL": "workspaces@localhost",
                   "GIT_COMMITTER_NAME": "Workspaces", "GIT_COMMITTER_EMAIL": "workspaces@localhost"]
        let head = try line(["rev-parse", "HEAD"], in: copy)
        let tree = try snapshot(of: copy)
        let final = try line(["commit-tree", tree, "-p", head, "-m", "Resultado da tarefa"], in: copy, environment: who)
        let branch = try line(["symbolic-ref", "HEAD"], in: copy)
        guard branch.hasPrefix("refs/heads/workspaces/") else { throw Failure("a cópia está em outra branch") }
        let project = try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: copy)
        try run(["update-ref", branch, final, head], in: copy)
        // The branch does not have these: the folder is the only place they are in.
        let left = try leftOut(copy: copy)
        guard left.isEmpty else { throw Failure("tem arquivos que o git ignora: \(left.joined(separator: ", "))") }
        try run(["--git-dir", project, "worktree", "remove", "--force", copy], in: (copy as NSString).deletingLastPathComponent)
    }
}
