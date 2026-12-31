import SwiftUI
import WorkspacesCore

struct DelegationGlyph: View {
    let state: Delegation.State
    var size: CGFloat = 12

    var body: some View {
        Group {
            switch state {
            case .asking: StatusGlyph(status: .waiting, size: size)
            case .working: WorkingArc()
            case .queued: Circle().stroke(Theme.faint, style: StrokeStyle(lineWidth: 1.5, dash: [2.2, 2.2])).padding(size * 0.1)
            case .ready: check(Theme.primary)
            case .accepted: check(Theme.faint)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(state.label)
    }

    private func check(_ color: Color) -> some View {
        CheckShape().stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
    }
}

extension Delegation.State {
    var label: String {
        switch self {
        case .queued: return "Na fila"
        case .working: return "Trabalhando"
        case .asking: return "Esperando você"
        case .ready: return "Pronta para revisar"
        case .accepted: return "Aceita"
        }
    }
}

extension Delegation {
    /// Where it stands, in one line.
    func line(now: Date) -> String {
        switch state {
        case .asking: return question ?? "espera você"
        case .working: return elapsed(now).map { "trabalhando, \($0)" } ?? "começou agora"
        case .queued: return "na fila"
        case .ready:
            if let problem { return problem }
            let files = changes.isEmpty ? "nada mudou" : changes.count == 1 ? "1 arquivo" : "\(changes.count) arquivos"
            return tests.map { "\(files), \($0)" } ?? files
        case .accepted: return "aceita"
        }
    }

    func elapsed(_ now: Date) -> String? {
        guard let startedAt, now.timeIntervalSince(startedAt) >= 60 else { return nil }
        return RelativeTime.short(since: startedAt, now: now)
    }
}

/// Under the terminal of a session that delegated: one row per task, until all of them are accepted.
struct DelegatedStrip: View {
    let mine: [Delegation]
    let follow: (UUID?) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Delegadas").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.primary)
                Text(DelegationQueue.headline(mine)).font(.system(size: 13)).foregroundStyle(Theme.tertiary).lineLimit(1)
                Spacer(minLength: 8)
                Button { follow(nil) } label: {
                    HStack(spacing: 8) {
                        Text("Acompanhar").foregroundStyle(Theme.support)
                        Text("⇧ ⌘ D").foregroundStyle(Theme.tertiary)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                }
                .buttonStyle(RowButtonStyle())
            }
            .padding(.leading, 10)
            // More than five scroll: the terminal keeps its room.
            ScrollView {
                VStack(spacing: 0) { ForEach(mine) { row($0) } }
            }
            .frame(height: CGFloat(min(5, mine.count)) * 32)
        }
        .padding(6)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
    }

    private func row(_ d: Delegation) -> some View {
        Button { follow(d.id) } label: {
            HStack(spacing: 10) {
                DelegationGlyph(state: d.state)
                Text(d.name).font(.system(size: 13)).foregroundStyle(d.state == .accepted ? Theme.tertiary : Theme.support)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(d.line(now: model.now)).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(d.state == .asking ? "Responder" : d.state == .ready ? "Ver" : "")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.primary)
                    .frame(width: 74, alignment: .trailing)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 32)
        }
        .buttonStyle(RowButtonStyle())
    }
}

/// ⇧⌘D: answers, corrects or accepts what was delegated, one task after the other, without leaving the parent.
struct FollowPanel: View {
    let parent: UUID
    let open: (UUID) -> Void
    let dismiss: () -> Void
    @Environment(AppModel.self) private var model
    @State private var state: Place
    /// The branch the changes of the task on screen go to.
    @State private var destination: String?

    /// An object, not plain view state: accepting with a Return right after the panel opens moved the
    /// selection while SwiftUI was still settling the view, and the move was lost.
    @Observable final class Place {
        /// Fixed from the start: a task that starts to need the person does not take the place of the one being read.
        var selected: UUID?
        /// What was being written to each task: going to look at another one does not lose it.
        var drafts: [UUID: String] = [:]
        init(_ selected: UUID?) { self.selected = selected }
    }

    init(parent: UUID, first: UUID?, open: @escaping (UUID) -> Void, dismiss: @escaping () -> Void) {
        self.parent = parent
        self.open = open
        self.dismiss = dismiss
        let mine = AppModel.shared.delegations.of(parent: parent)
        _state = State(initialValue: Place(first ?? DelegationQueue.nextNeedingYou(mine) ?? mine.first?.id))
    }

    private var selected: UUID? { state.selected }
    private var center: DelegationCenter { model.delegations }
    private var mine: [Delegation] { center.of(parent: parent) }
    private var current: Delegation? {
        let mine = mine
        return mine.first { $0.id == selected } ?? mine.first { $0.id == DelegationQueue.nextNeedingYou(mine) } ?? mine.first
    }
    private var text: Binding<String> {
        let id = current?.id
        return Binding(get: { id.flatMap { state.drafts[$0] } ?? "" }, set: { if let id { state.drafts[id] = $0 } })
    }
    private var typed: String { text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        PanelFrame(dismiss: dismiss, onKey: handle) {
            if let d = current {
                PanelHeader(placeholder: placeholder(d), text: text) { EmptyView() }
                HStack(spacing: 0) {
                    list(d).frame(width: 320)
                    Rectangle().fill(Theme.divider).frame(width: 1)
                    ScrollView {
                        details(d).padding(.horizontal, 20).padding(.vertical, 18)
                    }
                    .id(d.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
                PanelFooter {
                    if d.state == .ready, typed.isEmpty {
                        Text("Aceitar junta as mudanças em ") + Text(destination ?? "").fontWeight(.medium).foregroundStyle(Theme.primary)
                    } else {
                        Text("No \(d.side.name)")
                    }
                } actions: {
                    KeyHint(keys: "↑↓", text: "tarefa")
                    if model.session(d.child) != nil { QuietButton(title: "Abrir sessão", keys: "⌘ ⏎") { enter(d) } }
                    if let action = action(d) {
                        PrimaryButton(title: action, keys: "⏎", busy: center.accepting.contains(d.id)) { confirm(d) }
                    }
                }
            }
        }
        .onChange(of: mine.isEmpty) { _, empty in if empty { dismiss() } }
        // Never in the body: waiting for git runs the main loop, which draws again in the middle of drawing and crashes.
        .task(id: current?.origin) {
            guard let folder = current?.origin else { return }
            destination = await Task.detached { Git.branch(at: folder) ?? URL(fileURLWithPath: folder).lastPathComponent }.value
        }
    }

    private func placeholder(_ d: Delegation) -> String {
        if d.needsPermission { return "Responda na tela da sessão" }
        switch d.state {
        case .asking: return "Responda aqui"
        case .ready: return "Algo para corrigir?"
        case .accepted: return "Tarefa aceita"
        default: return "Mandar uma mensagem"
        }
    }

    private func action(_ d: Delegation) -> String? {
        if d.needsPermission || d.state == .accepted { return nil }
        if typed.isEmpty { return d.state == .ready ? "Aceitar" : nil }
        return d.state == .ready ? "Devolver" : d.state == .asking ? "Responder" : "Enviar"
    }

    // MARK: Tasks

    private func list(_ shown: Delegation) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLabel(text: center.parentName(shown)).lineLimit(1)
                        .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 5)
                    ForEach(mine) { d in
                        Button { state.selected = d.id } label: {
                            HStack(spacing: 10) {
                                DelegationGlyph(state: d.state)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.name).font(.system(size: 13, weight: .medium)).foregroundStyle(d.id == shown.id ? Theme.primary : Theme.support)
                                    Text(d.state == .asking ? "esperando você" : d.state == .ready ? "pronta" : d.line(now: model.now))
                                        .font(.system(size: 11.5)).foregroundStyle(Theme.tertiary)
                                }
                                .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 8).padding(.horizontal, 10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(d.id == shown.id ? Theme.rowSelected : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(d.id)
                        .accessibilityAddTraits(d.id == shown.id ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
            .onChange(of: selected) { _, id in if let id { scroll.scrollTo(id) } }
        }
    }

    // MARK: One task

    private func details(_ d: Delegation) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(d.state == .asking ? d.question ?? "Espera uma resposta" : d.name)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let problem = d.problem { PanelSection(label: "Não deu certo", text: problem) }
            switch d.state {
            case .asking:
                if d.needsPermission {
                    PanelSection(label: "Permissão", text: "Só a tela da sessão aceita esta resposta.")
                } else if !d.options.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(d.options, id: \.self) { option in
                            Button { answer(d, option) } label: {
                                Text(option).font(.system(size: 13)).foregroundStyle(Theme.primary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.control))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let reply = d.reply { PanelSection(label: "Sua mensagem, vai quando a tarefa continuar", text: reply) }
            case .working:
                PanelSection(label: "Agora", text: model.session(d.child)?.activity ?? "Trabalhando")
                PanelSection(label: "Tempo", text: d.elapsed(model.now) ?? "começou agora")
                if let reply = d.reply { PanelSection(label: "Sua mensagem, vai quando este turno terminar", text: reply) }
            case .queued:
                PanelSection(label: "Na fila", text: "Começa quando uma das que estão trabalhando terminar.")
            case .ready, .accepted:
                if let report = d.report, !report.isEmpty { PanelSection(label: "O que mudou", text: report) }
                if center.reviewing.contains(d.id) {
                    PanelSection(label: "Revisão do \(center.parentSide(d).name)", text: "Lendo as mudanças…")
                } else if let review = d.review {
                    PanelSection(label: "Revisão do \(center.parentSide(d).name)", text: review)
                }
                PanelSection(label: "Testes", text: d.tests ?? "Não disse se testou.")
                changes(d)
                if let left = d.leftOut, !left.isEmpty {
                    PanelSection(label: "Ignorados pelo git", text: "\(left.joined(separator: ", "))\nNão entram ao aceitar. Ficam em \(TaskCopy.folderName)/\(URL(fileURLWithPath: d.folder ?? "").lastPathComponent)")
                }
            }
            if d.state != .ready, d.state != .accepted {
                PanelSection(label: "Tarefa", text: d.task + "\nPronto quando \(d.doneWhen).")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func changes(_ d: Delegation) -> some View {
        LazyVStack(spacing: 0) {
            if d.changes.isEmpty {
                Text("Nenhum arquivo mudou.").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(d.changes, id: \.path) { change in
                HStack(spacing: 12) {
                    Text(change.path).foregroundStyle(Theme.support).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("+\(change.added)").foregroundStyle(Theme.support)
                    Text("-\(change.removed)").foregroundStyle(Theme.tertiary)
                }
                .font(Theme.mono)
                .frame(height: 24)
            }
        }
    }

    // MARK: Keys

    private func handle(_ key: PanelKey) -> Bool {
        guard let d = current else { return false }
        switch key {
        case .confirm: confirm(d)
        case .commandConfirm: enter(d)
        case .up: move(-1, from: d)
        case .down: move(1, from: d)
        // ⌘E would change the side behind the panel.
        case .side, .tab: break
        default: return false
        }
        return true
    }

    private func move(_ step: Int, from d: Delegation) {
        let all = mine
        guard let index = all.firstIndex(where: { $0.id == d.id }) else { return }
        state.selected = all[(index + step + all.count) % all.count].id
    }

    private func enter(_ d: Delegation) {
        if let child = d.child, model.session(child) != nil { open(child) }
    }

    private func confirm(_ d: Delegation) {
        guard action(d) != nil, !center.accepting.contains(d.id) else { return }
        guard typed.isEmpty else { return answer(d, typed) }
        center.accept(d.id) { accepted in
            // Looking at another one by now: stay there.
            if accepted, selected == d.id { advance(after: d.id) }
        }
    }

    private func answer(_ d: Delegation, _ text: String) {
        guard center.reply(d.id, text) else { return }
        state.drafts[d.id] = nil
        advance(after: d.id)
    }

    /// To the next one that needs the person, or out when none does.
    private func advance(after id: UUID) {
        if let next = DelegationQueue.nextNeedingYou(mine, after: id) { state.selected = next } else { dismiss() }
    }
}
