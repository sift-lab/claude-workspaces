import AppKit
import SwiftUI
import WorkspacesCore

enum DetailMode: Hashable { case single, grid }

/// What a workspace window can open, for the ⌘T, ⌥⌘T, ⇧⌘T and ⌃⌘T menu items.
struct WorkspaceActions {
    var workspaceId: UUID
    var newSession: () -> Void
    var newSessionInProjectFolder: () -> Void
    var newTerminal: () -> Void
    /// Opens the picker, or closes it when it is already open.
    var togglePicker: () -> Void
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
    /// ⇧⌘T: the card that asks where the new session runs.
    @State private var picking = false

    var body: some View {
        layout
        .onAppear {
            model.startWorkspace(workspaceId)
            if selection == nil { selection = preferredSelection() }
            reportVisible()
        }
        .onChange(of: model.sessions.map(\.id)) { _, ids in
            if let current = selection, ids.contains(current) { return }
            selection = preferredSelection()
        }
        .onChange(of: selection) { _, id in
            if let id { model.markSeen(id) }
            reportVisible()
        }
        .onChange(of: mode) { _, _ in reportVisible() }
        .onChange(of: model.requestedMode) { _, requested in if let requested { mode = requested } }
        .onDisappear { model.setVisible(window: windowToken, session: nil) }
        // The terminal (an AppKit view) holds the keyboard focus, so SwiftUI's focused values never
        // reach the menu; the window registers itself and the menu asks for the key window instead.
        .background(WindowReader { window in
            model.register(WorkspaceActions(workspaceId: workspaceId, newSession: openSession,
                                            newSessionInProjectFolder: openSessionInProjectFolder, newTerminal: openTerminal,
                                            togglePicker: togglePicker), for: window)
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
            Sidebar(workspaceId: workspaceId, selection: $selection, mode: $mode)
                .frame(width: 260)
            Rectangle().fill(Theme.divider).frame(width: 1)
            VStack(spacing: 0) {
                DetailToolbar(workspaceId: workspaceId, selection: selection, mode: $mode)
                Rectangle().fill(Theme.divider).frame(height: 1)
                switch mode {
                case .single: SingleSession(session: model.session(selection), workspaceId: workspaceId)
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
        .overlay { pickerOverlay }
    }

    @ViewBuilder private var pickerOverlay: some View {
        if picking, let project = currentProject.flatMap({ model.project($0)?.project }) {
            NewSessionPicker(project: project.name, folderName: URL(fileURLWithPath: project.path).lastPathComponent,
                             remoteHost: model.config.remoteHost, choose: pick, dismiss: closePicker)
                .transition(.opacity)
        }
    }

    private func reportVisible() {
        model.setVisible(window: windowToken, session: mode == .single ? selection : nil)
    }

    /// The project of the session on screen, or the workspace's first project.
    private var currentProject: UUID? {
        model.session(selection)?.projectId ?? model.workspace(workspaceId)?.projects.first?.id
    }

    /// ⌘T: a new Claude session where the shown one works (its worktree included), shown right away.
    private func openSession() {
        let shown = model.session(selection)
        guard let runtime = shown.map(model.newSession(besides:)) ?? currentProject.flatMap({ model.newSession(projectId: $0) }) else { return }
        selection = runtime.id
        mode = .single
    }

    /// ⌥⌘T: a new Claude session in the project folder itself, whatever the shown one is on.
    private func openSessionInProjectFolder() {
        guard let project = currentProject, let runtime = model.newSession(projectId: project, mode: .folder) else { return }
        selection = runtime.id
        mode = .single
    }

    /// ⌃⌘T: a plain terminal where the shown session works (its worktree included), like the toolbar button.
    private func openTerminal() {
        guard let project = currentProject else { return }
        let folder = model.session(selection).flatMap { $0.projectId == project ? $0.cwd : nil }
        guard let runtime = model.newTerminal(projectId: project, folder: folder) else { return }
        selection = runtime.id
        mode = .single
    }

    // MARK: ⇧⌘T picker

    /// ⇧⌘T again closes it. A workspace with no project has nowhere to open a session.
    private func togglePicker() {
        if picking { closePicker() } else if currentProject != nil { withAnimation(.easeOut(duration: 0.12)) { picking = true } }
    }

    /// The card takes the keyboard from the terminal; on the way out the terminal gets it back.
    private func closePicker() {
        withAnimation(.easeOut(duration: 0.12)) { picking = false }
        DispatchQueue.main.async {
            guard mode == .single, let view = model.session(selection)?.host.view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }

    private func pick(_ target: SessionTarget) {
        let folderOfShown = currentProject.flatMap { project in
            model.session(selection).flatMap { $0.projectId == project ? $0.cwd : nil }
        }
        closePicker()
        if target.isNativeSession {
            openSession()
        } else if let project = currentProject,
                  let runtime = model.newTargetSession(projectId: project, target: target, folder: folderOfShown) {
            selection = runtime.id
            mode = .single
        }
    }

    private func preferredSelection() -> UUID? {
        let sessions = model.sessions(inWorkspace: workspaceId)
        return (sessions.first(where: \.needsYou) ?? sessions.first)?.id
    }
}

// MARK: Sidebar

private struct Sidebar: View {
    let workspaceId: UUID
    @Binding var selection: UUID?
    @Binding var mode: DetailMode
    @Environment(AppModel.self) private var model
    @State private var collapsed: Set<UUID> = []
    @State private var renaming: SessionRuntime?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 44)
            WorkspaceSwitcher(workspaceId: workspaceId)
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            SectionLabel(text: "Projetos")
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.workspace(workspaceId)?.projects ?? []) { project in
                        projectHeader(project)
                        if !collapsed.contains(project.id) {
                            ForEach(model.sessions(inProject: project.id)) { session in
                                sessionRow(session)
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

    private func projectHeader(_ project: Project) -> some View {
        let sessions = model.sessions(inProject: project.id)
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
                if sessions.contains(where: \.needsYou) {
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
                StatusGlyph(status: session.status, attention: session.attention, terminal: session.isTerminal)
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
            Button("Nova sessão aqui") { select(model.newSession(besides: session)) }
            Button("Nova sessão neste projeto") { newSession(in: session.projectId) }
            if !session.isTerminal {
                Button("Abrir terminal na pasta desta sessão") { newTerminal(in: session.projectId, folder: session.cwd) }
            }
            Divider()
            Button("Fechar sessão") { model.closeSession(session.id) }
        }
    }

    private func newSession(in projectId: UUID) {
        select(model.newSession(projectId: projectId))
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
    let selection: UUID?
    @Binding var mode: DetailMode
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if mode == .grid {
                    Text(model.workspace(workspaceId)?.name ?? "").font(.system(size: 13, weight: .semibold))
                    Text(gridSummary).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                } else if let session = model.session(selection) {
                    HStack(spacing: 6) {
                        Text(model.project(session.projectId)?.project.name ?? "").foregroundStyle(Theme.tertiary)
                        Text("/").foregroundStyle(Theme.faint)
                        // A Claude session's name is its title, right below; here goes where it works.
                        if session.isTerminal {
                            Text(model.displayLabel(session)).fontWeight(.semibold).foregroundStyle(Theme.primary)
                        } else {
                            Text(session.label).foregroundStyle(Theme.support)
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
                SegmentedSwitch(options: [("Uma", DetailMode.single), ("Grade", DetailMode.grid)], selection: $mode)
                LimitButton()
                NewTerminalMenu(workspaceId: workspaceId, selection: model.session(selection)) { id in
                    show(id)
                }
                NewSessionMenu(workspaceId: workspaceId, selection: model.session(selection)) { id in
                    show(id)
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 16)
            .frame(height: 52)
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

private struct StatusPill: View {
    let session: SessionRuntime

    var body: some View {
        HStack(spacing: 6) {
            StatusGlyph(status: session.status, attention: session.attention, size: 8)
            Text(pillText)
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
        .help("Memória e CPU do Claude e dos servidores MCP desta sessão")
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
/// worktree and the other projects.
private struct NewSessionMenu: View {
    let workspaceId: UUID
    let selection: SessionRuntime?
    let opened: (UUID) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let projects = model.workspace(workspaceId)?.projects ?? []
        let current = selection?.projectId ?? projects.first?.id
        Menu {
            if let selection {
                Button("Nova sessão aqui (\(selection.label))") { open(model.newSession(besides: selection)) }
            }
            if let current {
                Button("Nova sessão na pasta do projeto") { open(model.newSession(projectId: current, mode: .folder)) }
                Button("Nova sessão em worktree novo") { open(model.newSession(projectId: current, mode: .worktree)) }
                Divider()
            }
            ForEach(projects) { project in
                Button("Nova sessão em \(project.name)") { open(model.newSession(projectId: project.id)) }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.support)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        } primaryAction: {
            if let selection { open(model.newSession(besides: selection)) }
            else if let current { open(model.newSession(projectId: current)) }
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
    @Environment(AppModel.self) private var model

    var body: some View {
        if let session {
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
        } else {
            EmptyWorkspace(workspaceId: workspaceId)
        }
    }
}

private struct EmptyWorkspace: View {
    let workspaceId: UUID
    @Environment(AppModel.self) private var model

    var body: some View {
        let projects = model.workspace(workspaceId)?.projects ?? []
        VStack(spacing: 8) {
            Text(projects.isEmpty ? "Nenhum projeto neste workspace" : "Nenhuma sessão aberta")
                .font(.system(size: 15, weight: .semibold))
            Text(projects.isEmpty ? "Adicione uma pasta pela barra lateral." : "Abra uma sessão pelo botão + ou pelo menu de um projeto.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondary)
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
