import SwiftUI
import WorkspacesCore

/// ⌘P: brings what another session knows to the one on screen. Type to find, ↑ ↓ to choose, Tab for the
/// summary or the whole conversation, Return to pull. The mention lands in the prompt, never sent.
struct PullContextPanel: View {
    /// Nil when nothing is open to receive it: pulling opens a session.
    let target: SessionRuntime?
    let side: AgentSide
    let project: Project
    let pulled: (ContextSource.Package, ConversationFile) -> Void
    let dismiss: () -> Void
    @Environment(AppModel.self) private var model
    @State private var source = ContextSource(model: .shared)
    @State private var origin: AgentSide
    @State private var search = ""
    @State private var form: ContextForm = .summary

    init(target: SessionRuntime?, side: AgentSide, project: Project,
         pulled: @escaping (ContextSource.Package, ConversationFile) -> Void, dismiss: @escaping () -> Void) {
        self.target = target
        self.side = side
        self.project = project
        self.pulled = pulled
        self.dismiss = dismiss
        _origin = State(initialValue: side.other)
    }

    var body: some View {
        PanelFrame(dismiss: escape, onKey: handle) {
            PanelHeader(placeholder: "Puxar contexto de qual sessão?", text: $search) {
                SegmentedSwitch(options: AgentSide.allCases.map { ($0.name, $0) }, selection: $origin)
            }
            HStack(spacing: 0) {
                list.frame(width: 320)
                Rectangle().fill(Theme.divider).frame(width: 1)
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
            PanelFooter {
                Text("Para ") + Text(target.map(model.displayLabel) ?? "uma sessão nova").fontWeight(.medium).foregroundStyle(Theme.primary)
                    + Text(", no \(side.name)")
            } actions: {
                KeyHint(keys: "↑↓", text: "sessão")
                KeyHint(keys: "tab", text: "resumo ou inteira")
                KeyHint(keys: "⌘ E", text: "origem")
                PrimaryButton(title: source.writing ? "Resumindo…" : "Puxar", keys: source.writing ? "esc cancela" : "⏎",
                              busy: source.writing, disabled: source.content == nil, action: pull)
            }
        }
        .onAppear { source.list(origin); selectFirst() }
        .onDisappear { source.close() }
        .onChange(of: origin) { _, side in source.list(side); selectFirst() }
        .onChange(of: search) { _, _ in selectFirst() }
        .onChange(of: source.files[origin]) { _, _ in selectFirst() }
    }

    // MARK: List

    private var found: (here: [ConversationFile], elsewhere: [ConversationFile]) {
        let words = search.folded.split(separator: " ")
        let all = (source.files[origin] ?? []).filter { file in
            guard file.id != target?.claudeSessionId else { return false }
            let text = (file.title + " " + source.place(file)).folded
            return words.allSatisfy { text.contains($0) }
        }
        return (all.filter { isHere($0) }, all.filter { !isHere($0) })
    }

    private func isHere(_ file: ConversationFile) -> Bool { file.cwd.map { ContextSource.inside($0, project.path) } ?? false }

    private var ordered: [ConversationFile] { let f = found; return f.here + f.elsewhere }

    private func selectFirst() { source.open(ordered.first) }

    private var list: some View {
        let found = found
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    group("Neste projeto", found.here)
                    group("Outros projetos", found.elsewhere)
                    if found.here.isEmpty, found.elsewhere.isEmpty {
                        Text(source.files[origin] == nil ? "Procurando sessões…" : "Nenhuma sessão encontrada")
                            .font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                            .padding(.horizontal, 10).padding(.top, 14)
                    }
                }
                .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 10)
            }
            .onChange(of: source.file?.path) { _, path in if let path { scroll.scrollTo(path) } }
        }
    }

    @ViewBuilder private func group(_ title: String, _ files: [ConversationFile]) -> some View {
        if !files.isEmpty {
            SectionLabel(text: title).padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 6)
            ForEach(files, id: \.path) { file in
                let selected = file == source.file
                Button { source.open(file) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.title).font(.system(size: 13, weight: .medium)).foregroundStyle(selected ? Theme.primary : Theme.support).lineLimit(1)
                        Text("\(source.place(file)) · \(when(file.modified))").font(.system(size: 11.5)).foregroundStyle(Theme.tertiary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8).padding(.horizontal, 10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.rowSelected : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(file.path)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func when(_ date: Date) -> String {
        let text = RelativeTime.short(since: date, now: model.now)
        return text == "agora" ? text : "há \(text)"
    }

    // MARK: Preview

    @ViewBuilder private var preview: some View {
        if source.file != nil {
            VStack(alignment: .leading, spacing: 0) {
                SegmentedSwitch(options: ContextForm.allCases.map { ($0.name, $0) }, selection: $form)
                    .padding(.bottom, 12)
                ScrollView {
                    ContextPreview(source: source, form: form, moment: "de puxar").padding(.bottom, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let problem = source.problem {
                    Text(problem).font(.system(size: 12)).foregroundStyle(Theme.primary).padding(.vertical, 8)
                }
                if source.content?.attachments.isEmpty == false {
                    Rectangle().fill(Theme.divider).frame(height: 1)
                    // Many attachments scroll; a few take only their own height.
                    ScrollView { AttachmentList(source: source, side: side) }
                        .frame(height: min(108, CGFloat(source.content?.attachments.count ?? 0) * 27))
                        .padding(.vertical, 8)
                }
                Rectangle().fill(Theme.divider).frame(height: 1)
                cost.padding(.vertical, 12)
            }
            .padding(.horizontal, 20).padding(.top, 14)
        } else {
            Color.clear
        }
    }

    private var cost: some View {
        let added = source.tokens(form)
        let limit = Double(max(1, target.map(model.tokens.contextLimit) ?? TokenMonitor.contextDefault))
        let now = target.flatMap(model.tokens.context)
        let before = Double(now ?? 0) / limit, after = before + Double(added) / limit
        let size = "Cerca de \(max(1, Int((Double(added) / 1000).rounded()))) mil tokens de texto."
        return VStack(alignment: .leading, spacing: 8) {
            Text(source.content == nil ? "Calculando o tamanho…"
                 : now == nil ? size + " Ocupa \(percent(after)) do contexto."
                 : size + " A sessão atual vai de \(percent(before)) para \(percent(after)) do contexto.")
                .font(.system(size: 12)).foregroundStyle(after > 1 ? Theme.primary : Theme.tertiary)
            GeometryReader { space in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.selected)
                    if source.content != nil {
                        Capsule().fill(Theme.primary).frame(width: max(2, space.size.width * min(1, after)))
                    }
                    Capsule().fill(Color(white: 0.42)).frame(width: space.size.width * min(1, before))
                }
            }
            .frame(height: 4)
        }
    }

    private func percent(_ part: Double) -> String { part > 0 && part < 0.01 ? "menos de 1%" : "\(Int((part * 100).rounded()))%" }

    // MARK: Keys

    private func handle(_ key: PanelKey) -> Bool {
        switch key {
        case .confirm: pull()
        case .up: move(-1)
        case .down: move(1)
        case .tab: form = form == .summary ? .full : .summary
        case .side: origin = origin.other
        default: return false
        }
        return true
    }

    private func move(_ step: Int) {
        let all = ordered
        guard !all.isEmpty else { return }
        let index = all.firstIndex { $0 == source.file } ?? 0
        source.open(all[(index + step + all.count) % all.count])
    }

    /// Esc while the summary is being written only gives that up.
    private func escape() {
        if source.writing { source.cancelSummary() } else { dismiss() }
    }

    private func pull() {
        guard let file = source.file, source.content != nil, !source.writing else { return }
        source.package(form, for: side) { package in if let package { pulled(package, file) } }
    }
}

extension String {
    /// Without case or accents, for searching.
    var folded: String { folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
}
