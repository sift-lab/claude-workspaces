import SwiftUI
import WorkspacesCore

/// ⌘D: hands tasks from the session on screen to new sessions. Return adds a task, ⌘Return sends them all,
/// Tab chooses what goes along and ⌘E who does it.
struct DelegatePanel: View {
    let parent: SessionRuntime
    let sent: (Int, AgentSide) -> Void
    let dismiss: () -> Void
    @Environment(AppModel.self) private var model
    @State private var source = ContextSource(model: .shared)
    @State private var text = ""
    @State private var tasks: [String] = []
    @State private var target: AgentSide
    @State private var chosen: Delegation.Context = .summary
    @State private var doneWhen = Delegation.defaultDoneWhen
    @State private var suggestions: [String] = []
    @FocusState private var editingDone: Bool

    init(parent: SessionRuntime, sent: @escaping (Int, AgentSide) -> Void, dismiss: @escaping () -> Void) {
        self.parent = parent
        self.sent = sent
        self.dismiss = dismiss
        _target = State(initialValue: parent.agent.other)
    }

    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var all: [String] { typed.isEmpty ? tasks : tasks + [typed] }
    /// A session with nothing said has nothing to send along.
    private var canCarry: Bool { parent.hasConversation && (source.reading || source.content != nil) }
    private var context: Delegation.Context { canCarry ? chosen : .none }

    var body: some View {
        PanelFrame(dismiss: escape, onKey: handle) {
            PanelHeader(placeholder: all.isEmpty ? "O que delegar?" : "Mais uma tarefa?", text: $text) {
                SegmentedSwitch(options: AgentSide.allCases.map { ($0.name, $0) }, selection: $target)
            }
            HStack(spacing: 0) {
                ScrollView { list.padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 10) }.frame(width: 320)
                Rectangle().fill(Theme.divider).frame(width: 1)
                details.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
            PanelFooter {
                Text("De ") + Text(model.displayLabel(parent)).fontWeight(.medium).foregroundStyle(Theme.primary) + Text(" para o \(target.name)")
            } actions: {
                KeyHint(keys: "⏎", text: "outra tarefa")
                if canCarry { KeyHint(keys: "tab", text: "contexto") }
                KeyHint(keys: "⌘ E", text: "destino")
                PrimaryButton(title: source.writing ? "Resumindo…" : all.count > 1 ? "Delegar \(all.count)" : "Delegar",
                              keys: source.writing ? "esc cancela" : "⌘ ⏎", busy: source.writing,
                              disabled: all.isEmpty || (context != .none && source.content == nil), action: send)
            }
        }
        .onAppear { source.open(session: parent) }
        .onDisappear { source.close() }
        .onChange(of: source.content?.turns.count) { _, _ in
            suggestions = source.content?.turns.last { $0.role == .agent }.map { DelegationMessage.suggestions($0.text) } ?? []
        }
    }

    // MARK: Tasks

    private var list: some View {
        let offered = suggestions.filter { !all.contains($0) }
        return VStack(alignment: .leading, spacing: 0) {
            if all.isEmpty {
                Text("Cada tarefa vira uma sessão. Enter adiciona outra.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 4)
            } else {
                label(all.count == 1 ? "1 sessão nova" : "\(all.count) sessões novas")
                ForEach(Array(tasks.enumerated()), id: \.offset) { index, task in
                    HStack(alignment: .top, spacing: 8) {
                        words(task)
                        Button { tasks.remove(at: index) } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.tertiary)
                                .frame(width: 24, height: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Tirar \(task)")
                    }
                    .padding(.vertical, 8).padding(.horizontal, 10)
                }
                if !typed.isEmpty {
                    words(typed).padding(.vertical, 8).padding(.horizontal, 10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.rowSelected))
                }
            }
            if !offered.isEmpty {
                label("Sugestões desta sessão")
                ForEach(offered, id: \.self) { task in
                    Button { tasks.append(task) } label: {
                        words(task).padding(.vertical, 8).padding(.horizontal, 10)
                    }
                    .buttonStyle(RowButtonStyle())
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        SectionLabel(text: text).padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 5)
    }

    private func words(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Theme.support)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: What goes along

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            if canCarry {
                SegmentedSwitch(options: Delegation.Context.allCases.map { ($0.name, $0) }, selection: $chosen).padding(.bottom, 12)
            }
            ScrollView {
                Group {
                    if let form = context.form {
                        ContextPreview(source: source, form: form, moment: "de delegar")
                    } else {
                        Text("Vai só o texto da tarefa.").font(.system(size: 13)).foregroundStyle(Theme.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let problem = source.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(Theme.primary).padding(.vertical, 8)
            }
            if context != .none, let count = source.content?.attachments.count, count > 0 {
                Rectangle().fill(Theme.divider).frame(height: 1)
                ScrollView { AttachmentList(source: source, side: target) }
                    .frame(height: min(108, CGFloat(count) * 27))
                    .padding(.vertical, 8)
            }
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 10) {
                Text("Pronto quando").foregroundStyle(Theme.tertiary)
                TextField("Pronto quando", text: $doneWhen, prompt: Text(Delegation.defaultDoneWhen))
                    .textFieldStyle(.plain).foregroundStyle(Theme.primary).focused($editingDone)
            }
            .font(.system(size: 13))
            .padding(.vertical, 12)
            Rectangle().fill(Theme.divider).frame(height: 1)
            Text(cost).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 12)
        }
        .padding(.horizontal, 20).padding(.top, 14)
    }

    private var cost: String {
        let copies = "Cada uma trabalha na própria cópia do código, \(DelegationQueue.limit) por vez."
        guard let form = context.form, source.content != nil else { return copies }
        let thousands = max(1, Int((Double(source.tokens(form)) / 1000).rounded()))
        return "Cerca de \(thousands) mil tokens em cada sessão. " + copies
    }

    // MARK: Keys

    private func handle(_ key: PanelKey) -> Bool {
        switch key {
        case .confirm:
            if editingDone { return false }
            add()
        case .commandConfirm: send()
        case .tab:
            guard canCarry else { return true }
            let options = Delegation.Context.allCases
            chosen = options[((options.firstIndex(of: chosen) ?? 0) + 1) % options.count]
        case .side: target = target.other
        case .erase:
            // On an empty field, the last task comes back to be corrected.
            guard text.isEmpty, !editingDone, let last = tasks.popLast() else { return false }
            text = last
        default: return false
        }
        return true
    }

    private func add() {
        guard !typed.isEmpty else { return }
        tasks.append(typed)
        text = ""
    }

    private func escape() {
        if source.writing { source.cancelSummary() } else { dismiss() }
    }

    private func send() {
        let list = all, side = target, context = context
        guard !list.isEmpty, !source.writing, context == .none || source.content != nil else { return }
        guard let form = context.form else { return hand(list, side, context, nil) }
        source.package(form, for: side) { package in if let package { hand(list, side, context, package) } }
    }

    private func hand(_ list: [String], _ side: AgentSide, _ context: Delegation.Context, _ package: ContextSource.Package?) {
        let done = doneWhen.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        model.delegations.delegate(list.map {
            Delegation(parent: parent.id, side: side, task: $0, doneWhen: done.isEmpty ? Delegation.defaultDoneWhen : done,
                       context: context, attachments: package?.attachments ?? [], contextFile: package?.context)
        }, from: parent)
        sent(list.count, side)
    }
}
