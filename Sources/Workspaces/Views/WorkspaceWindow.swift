import AppKit
import SwiftUI
import WorkspacesCore

enum DetailMode: Hashable { case single, grid }

/// What a workspace window can do, for the ⌘T, ⌥⌘T, ⇧⌘T, ⌃⌘T, ⌘E, ⌘P, ⌘D and ⇧⌘D menu items.
struct WorkspaceActions {
    var workspaceId: UUID
    var newSession: () -> Void
    var newSessionInProjectFolder: () -> Void
    var newTerminal: () -> Void
    /// Opens the picker, or closes it when it is already open.
    var togglePicker: () -> Void
    /// Goes from Claude to Codex or back.
    var toggleSide: () -> Void
    /// ⌘P, ⌘D and ⇧⌘D: each opens its panel, or closes it.
    var pullContext: () -> Void
    var delegate: () -> Void
    var follow: () -> Void
}

/// The card over the window, one at a time.
private enum WindowPanel: Equatable {
    /// ⇧⌘T: where the new session runs.
    case picker
    case pull
    case delegate
    /// The task to show first; nil goes to the one that needs the person.
    case follow(UUID?)
}

/// Hands back the NSWindow a view lives in.
private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Reader(found: found) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        let found: (NSWindow) -> Void
        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}

struct WorkspaceWindow: View {
    let workspaceId: UUID
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var mode: DetailMode = .single
    /// Identifies this window to the model, which never puts the shown session to sleep.
    @State private var windowToken = UUID()
    @State private var panel: WindowPanel?
    /// What a panel just did, said for a few seconds over the terminal.
    @State private var note: String?
    /// Claude or Codex, and what each one last showed.
    @State private var sides = SideMemory()

    var body: some View {
        layout
        .onAppear {
            model.startWorkspace(workspaceId)
            if selection == nil { selection = sides.replacement(in: entries, closed: false) }
            remember(selection)
            reportVisible()
        }
        .onChange(of: model.sessions.map(\.id)) { _, ids in
            if let current = selection, ids.contains(current) { return }
            selection = sides.replacement(in: entries, closed: selection != nil)
        }
        .onChange(of: selection) { old, id in
            remember(id)
            // Leaving a session and its tasks puts the accepted ones away.
            if let left = model.delegations.root(old), left != model.delegations.root(id) { model.delegations.left(left) }
            if let id { model.markSeen(id) }
            reportVisible()
        }
        .onChange(of: mode) { _, _ in reportVisible() }
        .onChange(of: model.delegations.notice) { _, notice in
            if let notice, notice.workspace == workspaceId { say(notice.text) }
        }
        .onChange(of: model.requestedMode) { _, requested in if let requested { mode = requested } }
        .onDisappear { model.setVisible(window: windowToken, session: nil) }
        // The terminal (an AppKit view) holds the keyboard focus, so SwiftUI's focused values never
        // reach the menu; the window registers itself and the menu asks for the key window instead.
        .background(WindowReader { window in
            model.register(WorkspaceActions(workspaceId: workspaceId, newSession: openSession,
                                            newSessionInProjectFolder: openSessionInProjectFolder, newTerminal: openTerminal,
                                            togglePicker: togglePicker, toggleSide: { goTo(sides.side.other) },
                                            pullContext: { toggle(.pull) }, delegate: { toggle(.delegate) }, follow: { follow(nil) }), for: window)
        })
        .onChange(of: model.focusRequest?.session) { _, _ in
            guard let request = model.focusRequest, request.workspace == workspaceId else { return }
            selection = request.session
            mode = .single
            model.focusRequest = nil
        }
    }

    /// The window's contents; the behaviour (selection, focus, menu actions) hangs on it in `body`.
    private var layout: some View {
        HStack(spacing: 0) {
            Sidebar(workspaceId: workspaceId, side: sides.side, goTo: goTo, selection: $selection, mode: $mode, follow: follow)
                .frame(width: 260)
            Rectangle().fill(Theme.divider).frame(width: 1)
            VStack(spacing: 0) {
                DetailToolbar(workspaceId: workspaceId, side: sides.side, project: currentProject, selection: selection, mode: $mode,
                              pull: { toggle(.pull) }, delegate: { toggle(.delegate) }, open: { selection = $0 })
                Rectangle().fill(Theme.divider).frame(height: 1)
                switch mode {
                case .single: SingleSession(session: model.session(selection), workspaceId: workspaceId, side: sides.side,
                                           project: shownProject, newSession: openSession, pull: { toggle(.pull) }, follow: follow)
                                           .overlay(alignment: .bottom) { noteOverlay }
                case .grid: SessionGrid(workspaceId: workspaceId) { id in
                    selection = id
                    mode = .single
                }
                }
            }
        }
        .background(Theme.background)
        .ignoresSafeArea()
        .navigationTitle(model.workspace(workspaceId)?.name ?? "Workspace")
        .frame(minWidth: 860, minHeight: 520)
        .overlay { panelOverlay }
    }

    @ViewBuilder private var panelOverlay: some View {
        switch panel {
        case .picker:
            if let project = shownProject {
                NewSessionPicker(project: project.name, folderName: URL(fileURLWithPath: project.path).lastPathComponent,
                                 remoteHost: model.config.remoteHost, choose: pick, dismiss: closePanel)
                    .transition(.opacity)
            }
        case .pull:
            if let project = shownProject {
                PullContextPanel(target: shownAgent, side: shownAgent?.agent ?? sides.side, project: project, pulled: receive, dismiss: closePanel)
                    .transition(.opacity)
            }
        case .delegate:
            if let parent = delegating {
                DelegatePanel(parent: parent, sent: { count, side in
                    closePanel()
                    say(count == 1 ? "1 tarefa foi para o \(side.name)." : "\(count) tarefas foram para o \(side.name).")
                }, dismiss: closePanel)
                .transition(.opacity)
            }
        case .follow(let first):
            if let parent = model.delegations.root(selection) {
                FollowPanel(parent: parent, first: first, open: { id in
                    selection = id
                    mode = .single
                    closePanel()
                }, dismiss: closePanel)
                .transition(.opacity)
            }
        case nil: EmptyView()
        }
    }

    @ViewBuilder private var noteOverlay: some View {
        if let note {
            Text(note)
                .font(.system(size: 12)).foregroundStyle(Theme.support)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Theme.surface))
                .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                // Above the prompt, where the text it talks about is.
                .padding(.bottom, 96)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    private func reportVisible() {
        model.setVisible(window: windowToken, session: mode == .single ? selection : nil)
    }

    /// The project of the session on screen (or of the last one, on a side with none), or the workspace's first.
    private var currentProject: UUID? {
        let projects = model.workspace(workspaceId)?.projects ?? []
        return model.session(selection)?.projectId ?? projects.first { $0.id == sides.project }?.id ?? projects.first?.id
    }

    private var shownProject: Project? { currentProject.flatMap { model.project($0)?.project } }

    /// The Claude or Codex session on screen; nil on an empty side or a plain terminal.
    private var shownAgent: SessionRuntime? { model.session(selection).flatMap { $0.side == nil ? nil : $0 } }

    /// Who delegates: a task's tasks belong to the session at the top.
    private var delegating: SessionRuntime? { shownAgent.map { model.delegations.parent(of: $0) ?? $0 } }

    // MARK: Claude and Codex

    private var entries: [SideMemory.Entry] { model.sessions(inWorkspace: workspaceId).map(\.sideEntry) }

    private func remember(_ id: UUID?) {
        guard let session = model.session(id) else { return }
        // A task opened from its parent stays under it: the sidebar does not go to the other side.
        if let parent = model.delegations.parent(of: session), parent.agent == sides.side { return }
        sides.shown(session.sideEntry)
    }

    /// ⌘E and the switch in the sidebar: the same project, in the session that side last showed.
    private func goTo(_ side: AgentSide) {
        panel = nil
        mode = .single
        if let shown = shownAgent, shown.agent == side, sides.side != side {
            // A task of the other side, seen under its parent: it is already the one to show there.
            sides.shown(shown.sideEntry)
            return
        }
        selection = sides.go(to: side, in: entries)
    }

    /// ⌘T: a new session of the side on screen, where the shown one works (its worktree included).
    private func openSession() { openSession(sides.side) }

    private func openSession(_ side: AgentSide) {
        guard let project = currentProject,
              let runtime = model.newSession(side: side, projectId: project, besides: delegating ?? model.session(selection)) else { return }
        panel = nil
        selection = runtime.id
        mode = .single
    }

    /// ⌥⌘T: a new session of the side on screen in the project folder itself, whatever the shown one is on.
    private func openSessionInProjectFolder() {
        guard let project = currentProject, let runtime = model.newSession(side: sides.side, projectId: project, mode: .folder) else { return }
        panel = nil
        selection = runtime.id
        mode = .single
    }

    /// ⌃⌘T: a plain terminal where the shown session works (its worktree included), like the toolbar button.
    private func openTerminal() {
        guard let project = currentProject else { return }
        let folder = model.session(selection).flatMap { $0.projectId == project ? $0.cwd : nil }
        guard let runtime = model.newTerminal(projectId: project, folder: folder) else { return }
        panel = nil
        selection = runtime.id
        mode = .single
    }

    // MARK: Panels

    /// ⇧⌘T again closes it. A workspace with no project has nowhere to open a session.
    private func togglePicker() { toggle(.picker) }

    private func toggle(_ next: WindowPanel) {
        if panel == next { return closePanel() }
        guard currentProject != nil else { return }
        if next == .delegate, delegating == nil {
            openSession(sides.side)
            guard delegating != nil else { return }
            // The new terminal takes the keyboard when it comes on screen; the panel's field comes after it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { show(next) }
        } else {
            show(next)
        }
    }

    private func show(_ next: WindowPanel) {
        note = nil
        withAnimation(.easeOut(duration: 0.12)) { panel = next }
    }

    /// ⇧⌘D and the rows of the tasks. With nothing delegated there is nothing to follow, so it offers to delegate.
    private func follow(_ task: UUID?) {
        if case .follow = panel, task == nil { return closePanel() }
        // A row in the sidebar may belong to a session that is not the one on screen.
        if let parent = model.delegations.delegation(task)?.parent, parent != model.delegations.root(selection) {
            selection = parent
            mode = .single
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { show(.follow(task)) }
        } else if model.delegations.of(parent: model.delegations.root(selection)).isEmpty {
            toggle(.delegate)
        } else {
            show(.follow(task))
        }
    }

    /// The card takes the keyboard from the terminal; on the way out the terminal gets it back.
    private func closePanel() {
        withAnimation(.easeOut(duration: 0.12)) { panel = nil }
        DispatchQueue.main.async {
            guard mode == .single, let view = model.session(selection)?.host.view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }

    private func say(_ text: String) {
        withAnimation(.easeOut(duration: 0.12)) { note = text }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            if note == text { withAnimation(.easeOut(duration: 0.2)) { note = nil } }
        }
    }

    /// The context is ready: its mention goes to the prompt of the session on screen, or of a new one.
    private func receive(_ package: ContextSource.Package, from file: ConversationFile) {
        if shownAgent == nil { openSession(sides.side) }
        guard let target = shownAgent else { return closePanel() }
        if !target.hasConversation, target.title == nil {
            model.titler.rename(target, tab: file.title, full: file.title, keep: false)
        }
        mode = .single
        model.prefill(ContextPackage.mention(package.paths), in: target)
        closePanel()
        say("Contexto de “\(file.title)” na caixa. Escreva o pedido e aperte Enter.")
    }

    private func pick(_ target: SessionTarget) {
        let folderOfShown = currentProject.flatMap { project in
            model.session(selection).flatMap { $0.projectId == project ? $0.cwd : nil }
        }
        closePanel()
        if target.isNativeSession {
            openSession(.claude)
        } else if let project = currentProject,
                  let runtime = model.newTargetSession(projectId: project, target: target, folder: folderOfShown) {
            selection = runtime.id
            mode = .single
        }
    }

}

// MARK: Sidebar

private struct Sidebar: View {
    let workspaceId: UUID
    let side: AgentSide
    let goTo: (AgentSide) -> Void
    @Binding var selection: UUID?
    @Binding var mode: DetailMode
    let follow: (UUID?) -> Void
    @Environment(AppModel.self) private var model
    @State private var collapsed: Set<UUID> = []
    @State private var renaming: SessionRuntime?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 44)
            WorkspaceSwitcher(workspaceId: workspaceId)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            SideSwitch(side: side, waiting: waitingElsewhere, goTo: goTo)
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
            SectionLabel(text: "Projetos")
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.workspace(workspaceId)?.projects ?? []) { project in
                        projectHeader(project)
                        if !collapsed.contains(project.id) {
                            ForEach(listed(project.id)) { session in
                                sessionRow(session)
                                ForEach(tasks(of: session)) { taskRow($0) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
            Rectangle().fill(Theme.divider).frame(height: 1)
            Button(action: addProject) {
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .medium))
                    Text("Adicionar projeto").font(.system(size: 12))
                    Spacer()
                }
                .foregroundStyle(Theme.secondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
            }
            .buttonStyle(RowButtonStyle())
            .padding(10)
        }
        .background(Theme.sidebar)
        .sheet(item: $renaming) { session in
            RenameSessionForm(session: session) { renaming = nil }
        }
    }

    /// The sessions of this side, and the plain terminals, which belong to both. A task goes under its
    /// parent when the parent is on this side too.
    private func listed(_ projectId: UUID) -> [SessionRuntime] {
        model.sessions(inProject: projectId).filter { ($0.side == nil || $0.side == side) && !isUnderParent($0) }
    }

    private func isUnderParent(_ session: SessionRuntime) -> Bool { model.delegations.parent(of: session)?.agent == side }

    /// Once all were accepted they show only while the person is in the family.
    private func tasks(of session: SessionRuntime) -> [Delegation] {
        let all = model.delegations.of(parent: session.id)
        return model.delegations.root(selection) == session.id || all.contains { $0.state != .accepted } ? all : []
    }

    private func asks(_ session: SessionRuntime) -> Bool {
        session.needsYou || model.delegations.of(parent: session.id).contains { $0.state == .asking }
    }

    private func taskRow(_ task: Delegation) -> some View {
        let selected = task.child != nil && selection == task.child && mode == .single
        return Button {
            if let child = task.child, model.session(child) != nil {
                selection = child
                mode = .single
            } else {
                follow(task.id)
            }
        } label: {
            HStack(spacing: 8) {
                DelegationGlyph(state: task.state)
                Text(task.name)
                    .font(.system(size: 13, weight: task.state == .asking ? .semibold : selected ? .medium : .regular))
                    .foregroundStyle(task.state == .asking || selected ? Theme.primary : task.state == .accepted ? Theme.tertiary : Theme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if task.state == .working, let at = task.startedAt {
                    Text(RelativeTime.short(since: at, now: model.now)).font(.system(size: 11)).foregroundStyle(Theme.tertiary).fixedSize()
                }
            }
            .padding(.leading, 47)
            .padding(.trailing, 10)
            .frame(height: 28)
        }
        .buttonStyle(RowButtonStyle(selected: selected))
        .help("\(task.task)\n\(task.line(now: model.now))")
        .contextMenu {
            Button("Acompanhar") { follow(task.id) }
            if let child = task.child, model.session(child) != nil {
                Button("Fechar sessão") { model.closeSession(child) }
            }
        }
        .accessibilityLabel("\(task.name), \(task.state.label)")
    }

    private var waitingElsewhere: Bool {
        model.sessions(inWorkspace: workspaceId).contains { $0.side == side.other && $0.needsYou && !isUnderParent($0) }
    }

    private func projectHeader(_ project: Project) -> some View {
        let sessions = listed(project.id)
        let isCollapsed = collapsed.contains(project.id)
        return Button {
            if isCollapsed { collapsed.remove(project.id) } else { collapsed.insert(project.id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.tertiary)
                    .frame(width: 10)
                Text(project.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if sessions.contains(where: asks) {
                    Circle().fill(Theme.primary).frame(width: 6, height: 6)
                }
                Text("\(sessions.count)").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .buttonStyle(RowButtonStyle())
        .padding(.top, 6)
        .contextMenu {
            Button("Nova sessão em \(project.name)") { newSession(in: project.id) }
            Button("Novo terminal em \(project.name)") { newTerminal(in: project.id) }
            Button("Mostrar no Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path) }
        }
        .accessibilityLabel("\(project.name), \(sessions.count) sessões")
    }

    private func sessionRow(_ session: SessionRuntime) -> some View {
        let selected = selection == session.id && mode == .single
        return Button {
            selection = session.id
            mode = .single
        } label: {
            // The name gets the whole first line; where it works, the context and the sleep go below.
            let branch = session.isTerminal || model.tabName(session) == session.label ? nil : session.label
            HStack(alignment: .top, spacing: 8) {
                StatusGlyph(status: session.status, attention: asks(session), terminal: session.isTerminal)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    // The title gets the whole width and two lines; everything else goes on the line below.
                    Text(model.displayLabel(session))
                        .font(.system(size: 13, weight: session.needsYou ? .semibold : (selected ? .medium : .regular)))
                        .foregroundStyle(session.needsYou || selected ? Theme.primary : (session.status == .working ? Theme.support : Theme.secondary))
                        // A branch keeps its end ("feat/q…-email"); a title reads from the start.
                        .lineLimit(session.title == nil ? 1 : 2)
                        .truncationMode(session.title == nil ? .middle : .tail)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(branch ?? "")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        TokenMark(session: session)
                        if session.sleep != .awake {
                            Image(systemName: "moon")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(Theme.faint)
                                .accessibilityLabel(session.sleep == .frozen ? "Congelada" : "Hibernando")
                        }
                        Text(RelativeTime.short(since: session.lastChange, now: model.now))
                            .font(.system(size: 11))
                            .foregroundStyle(session.needsYou ? Theme.secondary : Theme.tertiary)
                            .fixedSize()
                    }
                }
            }
            .padding(.leading, 28)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 28)
        }
        .buttonStyle(RowButtonStyle(selected: selected))
        .help(model.tooltip(session))
        .contextMenu {
            if !session.isTerminal {
                Button("Renomear…") { renaming = session }
                Button("Gerar título de novo") { model.titler.regenerate(session) }
                    .disabled(!session.hasConversation)
                if let title = session.title {
                    Toggle("Manter este título", isOn: Binding(get: { title.pinned }, set: { model.titler.setKept(session, $0) }))
                }
                Divider()
            }
            if !session.host.isRunning, session.sleep != .hibernated { Button("Abrir de novo") { model.restart(session.id) } }
            if session.sleep != .awake {
                Button("Acordar") { model.wake(session.id) }
            } else if session.host.isRunning, !model.isOnScreen(session.id) {
                Button(session.hasConversation ? "Hibernar agora" : "Congelar agora") { model.sleepNow(session.id) }
            }
            Button("Nova sessão aqui") { select(model.newSession(side: side, projectId: session.projectId, besides: session)) }
            Button("Nova sessão neste projeto") { newSession(in: session.projectId) }
            if !session.isTerminal {
                Button("Abrir terminal na pasta desta sessão") { newTerminal(in: session.projectId, folder: session.cwd) }
            }
            Divider()
            Button("Fechar sessão") { model.closeSession(session.id) }
        }
    }

    private func newSession(in projectId: UUID) {
        select(model.newSession(side: side, projectId: projectId))
    }

    private func select(_ runtime: SessionRuntime?) {
        guard let runtime else { return }
        selection = runtime.id
        mode = .single
    }

    private func newTerminal(in projectId: UUID, folder: String? = nil) {
        if let runtime = model.newTerminal(projectId: projectId, folder: folder) {
            selection = runtime.id
            mode = .single
        }
    }

    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Adicionar"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { model.addProject(path: url.path, to: workspaceId) }
    }
}

/// Claude Code or Codex, with ⌘E. The dot says that the side out of sight has a session waiting.
private struct SideSwitch: View {
    let side: AgentSide
    let waiting: Bool
    let goTo: (AgentSide) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AgentSide.allCases) { option in
                let current = option == side
                Button { if !current { goTo(option) } } label: {
                    HStack(spacing: 6) {
                        Text(option.name)
                            .font(.system(size: 12, weight: current ? .medium : .regular))
                            .foregroundStyle(current ? Theme.primary : Theme.secondary)
                        if !current, waiting { Circle().fill(Theme.primary).frame(width: 6, height: 6) }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5).fill(current ? Theme.selected : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(current ? option.name : "Ir para o \(option.name) (⌘E)")
                .accessibilityLabel(option.name + (!current && waiting ? ", esperando você" : ""))
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.control))
    }
}

private struct WorkspaceSwitcher: View {
    let workspaceId: UUID
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let index = model.config.workspaces.firstIndex { $0.id == workspaceId }
        Menu {
            ForEach(model.config.workspaces) { workspace in
                Button(workspace.name) { openWindow(id: "workspace", value: workspace.id) }
            }
            Divider()
            SettingsLink { Text("Editar workspaces") }
        } label: {
            HStack(spacing: 8) {
                Text(model.workspace(workspaceId)?.name ?? "")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.primary)
                Spacer()
                if let index, index < 9 {
                    Text("⌃\(index + 1)").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rowHover))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Trocar de workspace")
    }
}

// MARK: Toolbar

private struct DetailToolbar: View {
    let workspaceId: UUID
    let side: AgentSide
    let project: UUID?
    let selection: UUID?
    @Binding var mode: DetailMode
    let pull: () -> Void
    let delegate: () -> Void
    let open: (UUID) -> Void
    @Environment(AppModel.self) private var model
    @State private var width: CGFloat = 1000

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if mode == .grid {
                    Text(model.workspace(workspaceId)?.name ?? "").font(.system(size: 13, weight: .semibold))
                    Text(gridSummary).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                } else if let session = model.session(selection) {
                    HStack(spacing: 6) {
                        if let parent = model.delegations.parent(of: session) {
                            Button { open(parent.id) } label: { Text("‹ \(model.displayLabel(parent))").contentShape(Rectangle()) }
                                .buttonStyle(.plain).foregroundStyle(Theme.tertiary).help("Voltar para a sessão que delegou")
                        } else {
                            Text(model.project(session.projectId)?.project.name ?? "").foregroundStyle(Theme.tertiary)
                        }
                        Text("/").foregroundStyle(Theme.faint)
                        // A Claude session's name is its title, right below; here goes where it works.
                        if session.isTerminal {
                            Text(model.displayLabel(session)).fontWeight(.semibold).foregroundStyle(Theme.primary)
                        } else {
                            Text(model.delegations.of(child: session.id)?.name ?? session.label).foregroundStyle(Theme.support)
                        }
                    }
                    .font(.system(size: 13))
                    .lineLimit(1)
                    if !session.isTerminal { StatusPill(session: session) }
                    if session.sleep != .awake { SleepTag(sleep: session.sleep) }
                    ContextMeter(session: session)
                    UsageBadge(session: session)
                }
                Spacer(minLength: 8)
                if mode == .single, project != nil {
                    PanelButton(title: "Delegar", keys: "⌘ D", icon: "arrow.turn.down.right", width: width, action: delegate)
                    PanelButton(title: "Puxar contexto", keys: "⌘ P", icon: "arrow.down.to.line", width: width, action: pull)
                }
                SegmentedSwitch(options: [("Uma", DetailMode.single), ("Grade", DetailMode.grid)], selection: $mode)
                LimitButton()
                NewTerminalMenu(workspaceId: workspaceId, selection: model.session(selection)) { id in
                    show(id)
                }
                NewSessionMenu(workspaceId: workspaceId, side: side, current: project, selection: model.session(selection)) { id in
                    show(id)
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 16)
            .frame(height: 52)
            .background(GeometryReader { space in
                Color.clear.onAppear { width = space.size.width }.onChange(of: space.size.width) { _, now in width = now }
            })
            if mode == .single, let session = model.session(selection), !session.isTerminal {
                SessionHeading(session: session)
            }
        }
    }

    /// The window owns the selection; the toolbar asks it to show what it opened.
    private func show(_ id: UUID) {
        model.focusRequest = (workspaceId, id)
    }

    private var gridSummary: String {
        let sessions = model.sessions(inWorkspace: workspaceId)
        let projects = Set(sessions.map(\.projectId)).count
        return "\(sessions.count) \(sessions.count == 1 ? "sessão" : "sessões") em \(projects) \(projects == 1 ? "projeto" : "projetos")"
    }
}

/// A toolbar button with its name and keys, which go away as the window gets narrow.
private struct PanelButton: View {
    let title: String
    let keys: String
    let icon: String
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                if width >= 800 { Text(title) }
                if width >= 920 { Text(keys).foregroundStyle(Theme.tertiary) }
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.support)
            .padding(.horizontal, 7)
            .frame(height: 26)
        }
        .buttonStyle(RowButtonStyle())
        .fixedSize()
        .help("\(title) (\(keys))")
        .accessibilityLabel(title)
    }
}

private struct StatusPill: View {
    let session: SessionRuntime
    @Environment(AppModel.self) private var model

    var body: some View {
        let task = model.delegations.of(child: session.id)
        HStack(spacing: 6) {
            if let task { DelegationGlyph(state: task.state, size: 8) }
            else { StatusGlyph(status: session.status, attention: session.attention, size: 8) }
            Text(task?.state.label ?? pillText)
        }
        .font(.system(size: 11))
        .foregroundStyle(session.needsYou ? Theme.primary : Theme.secondary)
        .padding(.horizontal, 8)
        .frame(height: 20)
        .overlay(Capsule().stroke(session.needsYou ? Color.white.opacity(0.18) : Theme.border, lineWidth: 1))
        .help(session.detail)
    }

    private var pillText: String {
        if session.attention && session.status != .waiting { return "Pede sua atenção" }
        return session.status.label
    }
}

/// Beside the state: tells that the session is resting and what opening it does.
struct SleepTag: View {
    let sleep: SleepState

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "moon").font(.system(size: 9, weight: .medium))
            Text(sleep == .frozen ? "Congelada" : "Hibernando")
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.secondary)
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(Capsule().fill(Theme.control))
        .help(sleep == .frozen
              ? "Parada para não gastar CPU. Volta na hora quando você interage."
              : "O processo foi encerrado para liberar memória. A conversa volta sozinha em cerca de 2 s.")
    }
}

/// Memory and CPU of the session, next to its state.
struct UsageBadge: View {
    let session: SessionRuntime

    var body: some View {
        Group {
            if session.sleep == .hibernated {
                Text(session.freedByHibernation > 0 ? "\(ByteFormat.short(session.freedByHibernation)) liberados" : "0 MB")
            } else if session.usage.memory > 0 {
                Text("\(ByteFormat.short(session.usage.memory))  \(ByteFormat.cpu(session.usage.cpu)) CPU")
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Theme.tertiary)
        .help("Memória e CPU do agente e dos servidores MCP desta sessão")
    }
}

/// Opens a plain shell: where the shown session works (its worktree included), or in a chosen project.
private struct NewTerminalMenu: View {
    let workspaceId: UUID
    let selection: SessionRuntime?
    let opened: (UUID) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let projects = model.workspace(workspaceId)?.projects ?? []
        Menu {
            ForEach(projects) { project in
                Button("Novo terminal em \(project.name)") { open(project.id, folder: nil) }
            }
        } label: {
            Image(systemName: "terminal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.support)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        } primaryAction: {
            if let selection { open(selection.projectId, folder: selection.cwd) }
            else if let id = projects.first?.id { open(id, folder: nil) }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(projects.isEmpty)
        .help("Novo terminal na pasta da sessão aberta (clique longo para escolher o projeto)")
        .accessibilityLabel("Novo terminal")
    }

    private func open(_ projectId: UUID, folder: String?) {
        if let runtime = model.newTerminal(projectId: projectId, folder: folder) { opened(runtime.id) }
    }
}

/// Where the shown session works, like ⌘T; the long click also offers the project folder, a new
/// worktree (Claude only) and the other projects.
private struct NewSessionMenu: View {
    let workspaceId: UUID
    let side: AgentSide
    let current: UUID?
    let selection: SessionRuntime?
    let opened: (UUID) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let projects = model.workspace(workspaceId)?.projects ?? []
        Menu {
            if let selection {
                Button("Nova sessão aqui (\(selection.label))") { open(model.newSession(side: side, projectId: selection.projectId, besides: selection)) }
            }
            if let current {
                Button("Nova sessão na pasta do projeto") { open(model.newSession(side: side, projectId: current, mode: .folder)) }
                if side == .claude {
                    Button("Nova sessão em worktree novo") { open(model.newSession(projectId: current, mode: .worktree)) }
                }
                Divider()
            }
            ForEach(projects) { project in
                Button("Nova sessão em \(project.name)") { open(model.newSession(side: side, projectId: project.id)) }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.support)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        } primaryAction: {
            if let current { open(model.newSession(side: side, projectId: current, besides: selection)) }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(projects.isEmpty)
        .help("Nova sessão onde está a sessão aberta (clique longo para outras opções)")
        .accessibilityLabel("Nova sessão")
    }

    private func open(_ runtime: SessionRuntime?) {
        if let runtime { opened(runtime.id) }
    }
}

/// Below the toolbar: what the task is about and what the session is doing now.
private struct SessionHeading: View {
    let session: SessionRuntime
    @Environment(AppModel.self) private var model
    @State private var renaming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(session.title == nil ? Theme.secondary : Theme.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(session.title?.full ?? "")
                if session.titlePending != nil { GeneratingTag() }
                if session.title?.pinned == true {
                    Image(systemName: "pin")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .help("Título mantido: não é gerado de novo")
                }
                Button { renaming = true } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Renomear")
                .accessibilityLabel("Renomear sessão")
                .popover(isPresented: $renaming, arrowEdge: .bottom) {
                    RenameSessionForm(session: session) { renaming = false }
                }
            }
            HStack(spacing: 7) {
                StatusGlyph(status: session.status, attention: session.attention, size: 10)
                Text(now)
                    .foregroundStyle(session.needsYou ? Theme.primary : Theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let at = session.activityAt, session.activity != nil, session.status != .waiting {
                    Text(ago(at)).foregroundStyle(Theme.tertiary).fixedSize()
                }
                Spacer(minLength: 8)
                if session.title == nil, let previous = session.titleHistory.first {
                    Label("Antes: \(previous)", systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 12))
        }
        .padding(.leading, 24)
        .padding(.trailing, 16)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        if let title = session.title { return title.full }
        if let pending = session.titlePending, !pending.isEmpty { return SessionTitle.clean(pending, limit: 200) }
        return session.hasConversation ? "Sem título" : "Nova sessão"
    }

    /// What it is doing, what it waits for, or where it stands.
    private var now: String {
        if session.status == .waiting { return session.message ?? "Esperando você" }
        if session.attention { return "Pede sua atenção" }
        if let activity = session.activity { return activity }
        if session.status == .ended { return "A sessão terminou" }
        return session.hasConversation ? session.status.label : "Aguardando o primeiro pedido"
    }

    private func ago(_ date: Date) -> String {
        let text = RelativeTime.short(since: date, now: model.now)
        return text == "agora" ? text : "há \(text)"
    }
}

private struct GeneratingTag: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Gerando título")
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.secondary)
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(Capsule().fill(Theme.control))
    }
}

/// Renomear: the tab, the title, and whether to keep them from being generated again.
struct RenameSessionForm: View {
    let session: SessionRuntime
    let done: () -> Void
    @Environment(AppModel.self) private var model
    @State private var tab = ""
    @State private var full = ""
    @State private var keep = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            field("Aba", text: $tab)
            field("Título", text: $full)
            Toggle("Manter este título", isOn: $keep).toggleStyle(.checkbox)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancelar", action: done).keyboardShortcut(.cancelAction)
                Button("Salvar") {
                    model.titler.rename(session, tab: tab, full: full, keep: keep)
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(tab.trimmingCharacters(in: .whitespaces).isEmpty && full.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            tab = session.title?.tab ?? ""
            full = session.title?.full ?? ""
            keep = session.title?.pinned ?? true
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            TextField(label, text: text).textFieldStyle(.roundedBorder).labelsHidden()
        }
    }
}

// MARK: Single session

private struct SingleSession: View {
    let session: SessionRuntime?
    let workspaceId: UUID
    let side: AgentSide
    let project: Project?
    let newSession: () -> Void
    let pull: () -> Void
    let follow: (UUID?) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        if let session {
            let tasks = model.delegations.of(parent: session.id)
            VStack(spacing: 0) {
                terminal(session)
                if tasks.contains(where: { $0.state != .accepted }) {
                    DelegatedStrip(mine: tasks, follow: follow).padding(.horizontal, 20).padding(.bottom, 14)
                }
            }
        } else {
            EmptySide(side: side, project: project, newSession: newSession, pull: pull)
        }
    }

    private func terminal(_ session: SessionRuntime) -> some View {
        ZStack(alignment: .bottom) {
            TerminalContainer(host: session.host)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            if session.status == .ended {
                HStack(spacing: 12) {
                    Text(session.isTerminal ? "O terminal foi encerrado." : "A sessão terminou.")
                        .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    Button("Abrir de novo") { model.restart(session.id) }
                    if !session.isTerminal { Button("Abrir shell aqui") { model.openShell(session.id) } }
                    Button("Fechar") { model.closeSession(session.id) }
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border))
                .padding(20)
            }
        }
    }
}

private struct EmptySide: View {
    let side: AgentSide
    let project: Project?
    let newSession: () -> Void
    let pull: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let project {
                Text("Nenhuma sessão do \(side.name) em \(project.name)")
                    .font(.system(size: 15, weight: .semibold))
                Text("Comece do zero ou leve o que já foi feito no \(side.other.name).")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                HStack(spacing: 8) {
                    QuietButton(title: "Nova sessão", keys: "⌘ T", action: newSession)
                    PrimaryButton(title: "Continuar com contexto", keys: "⌘ P", action: pull)
                }
                .padding(.top, 8)
            } else {
                Text("Nenhum projeto neste workspace").font(.system(size: 15, weight: .semibold))
                Text("Adicione uma pasta pela barra lateral.").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Hosts the session's long-lived terminal view; swapping sessions moves views, never restarts them.
struct TerminalContainer: NSViewRepresentable {
    let host: TerminalHost

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let view = host.view
        guard view.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        DispatchQueue.main.async { container.window?.makeFirstResponder(view) }
    }
}
