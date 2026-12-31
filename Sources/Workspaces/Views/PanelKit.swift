import AppKit
import SwiftUI
import WorkspacesCore

/// The frame the panels of ⌘P, ⌘D and ⇧⌘D share: the veil, the card, and the keys, which the panel
/// sees before the text field and the menu do.
struct PanelFrame<Content: View>: View {
    let dismiss: () -> Void
    /// True when the panel used the key; the others go on their way.
    let onKey: (PanelKey) -> Bool
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { space in
            ZStack {
                Color.black.opacity(0.6)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(width: min(860, space.size.width - 32), height: min(560, space.size.height - 32))
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
                    .shadow(color: .black.opacity(0.7), radius: 35, y: 24)
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .ignoresSafeArea()
        .background(PanelKeys(onKey: { key in
            if key == .escape { dismiss(); return true }
            return onKey(key)
        }))
        .accessibilityAddTraits(.isModal)
    }
}

enum PanelKey { case escape, confirm, commandConfirm, up, down, tab, side, erase }

private struct PanelKeys: NSViewRepresentable {
    let onKey: (PanelKey) -> Bool

    func makeNSView(context: Context) -> Watcher { Watcher(onKey: onKey) }
    func updateNSView(_ view: Watcher, context: Context) { view.onKey = onKey }
    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }

    final class Watcher: NSView {
        var onKey: (PanelKey) -> Bool
        private var monitor: Any?

        init(onKey: @escaping (PanelKey) -> Bool) {
            self.onKey = onKey
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window || event.windowNumber == 0, let key = self.key(event),
                      // An accent being composed owns the keys until it is done.
                      (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                // Holding Return down must not confirm the next thing that comes on screen.
                if event.isARepeat, key == .confirm || key == .commandConfirm { return nil }
                return self.onKey(key) ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func key(_ event: NSEvent) -> PanelKey? {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch (event.keyCode, flags) {
            case (53, []): return .escape
            case (36, []), (76, []): return .confirm
            case (36, .command), (76, .command): return .commandConfirm
            case (126, []): return .up
            case (125, []): return .down
            case (48, []), (48, .shift): return .tab
            case (51, []): return .erase
            case (_, .command) where event.charactersIgnoringModifiers?.lowercased() == "e": return .side
            default: return nil
            }
        }
    }
}

/// The field at the top of a panel and the switch beside it.
struct PanelHeader<Accessory: View>: View {
    let placeholder: String
    @Binding var text: String
    @ViewBuilder let accessory: Accessory
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.primary)
                    .focused($focused)
                    .frame(height: 32)
                accessory
            }
            .padding(.leading, 20)
            .padding([.trailing, .vertical], 12)
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

struct PanelFooter<Lead: View, Actions: View>: View {
    @ViewBuilder let lead: Lead
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 14) {
                lead.font(.system(size: 12)).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                actions
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .frame(height: 52)
        }
    }
}

struct KeyHint: View {
    let keys: String
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(keys).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondary)
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.tertiary)
        }
        .fixedSize()
    }
}

/// The one white button of a panel.
struct PrimaryButton: View {
    let title: String
    var keys: String?
    var busy = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.mini).environment(\.colorScheme, .light) }
                Text(title)
                if let keys { Text(keys).opacity(0.55) }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.primary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.35 : 1)
        .disabled(disabled || busy)
        .fixedSize()
    }
}

struct QuietButton: View {
    let title: String
    var keys: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(Theme.primary)
                if let keys { Text(keys).foregroundStyle(Theme.tertiary) }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.selected))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// The attachments of a conversation, with what the agent on the other end cannot read turned off.
struct AttachmentList: View {
    let source: ContextSource
    let side: AgentSide

    var body: some View {
        let all = source.content?.attachments ?? []
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(all) { item in
                    let usable = source.usable(item, by: side)
                    let on = usable && !source.left.contains(item.id)
                    Button { if on { source.left.insert(item.id) } else { source.left.remove(item.id) } } label: {
                        HStack(spacing: 9) {
                            Image(systemName: on ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13)).foregroundStyle(on ? Theme.primary : Theme.faint)
                            Text(item.name).font(.system(size: 12)).foregroundStyle(on ? Theme.support : Theme.tertiary)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(item.unreadable(by: side) ?? (usable ? (item.isImage ? "imagem" : "texto") : "não existe mais"))
                                .font(.system(size: 11)).foregroundStyle(Theme.tertiary)
                        }
                        .frame(height: 27)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!usable)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
}

/// A label over its text, as the details of the panels are written.
struct PanelSection: View {
    let label: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
            Text(Self.styled(text))
                .font(.system(size: 13))
                .foregroundStyle(Theme.support)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func styled(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// "## Objetivo" and what is under it, as the summary comes.
    static func split(_ markdown: String) -> [(label: String, text: String)] {
        var out: [(label: String, text: String)] = []
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("## ") { out.append((String(line.dropFirst(3)), "")) }
            else if out.isEmpty { if !line.trimmingCharacters(in: .whitespaces).isEmpty { out.append(("Resumo", line)) } }
            else { out[out.count - 1].text += (out[out.count - 1].text.isEmpty ? "" : "\n") + line }
        }
        return out.map { ($0.label, $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// What goes along from a conversation: its summary, or all that was said.
struct ContextPreview: View {
    let source: ContextSource
    let form: ContextForm
    /// "de puxar", "de delegar": when the summary gets written.
    let moment: String

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            if let content = source.content, let file = source.file {
                if form == .summary, let summary = source.summary {
                    ForEach(Array(PanelSection.split(summary).enumerated()), id: \.offset) { PanelSection(label: $1.label, text: $1.text) }
                } else if form == .summary {
                    note("O resumo é escrito na hora \(moment), pelo \(file.side.name): objetivo, estado, decisões, o que já falhou e o próximo passo.")
                    let asked = content.turns.filter { $0.role == .person }
                    ForEach(Array(asked.suffix(3).enumerated()), id: \.offset) { index, turn in
                        PanelSection(label: index == min(asked.count, 3) - 1 ? "Último pedido" : "Pedido anterior", text: clipped(turn.text, 400))
                    }
                } else {
                    note("Todos os pedidos e respostas. As saídas de comandos ficam de fora.")
                    ForEach(Array(content.turns.enumerated()), id: \.offset) { _, turn in
                        PanelSection(label: turn.role == .person ? "Você" : file.side.name, text: clipped(turn.text, 3000))
                    }
                }
            } else if source.reading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Lendo a conversa…").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true)
    }

    private func clipped(_ text: String, _ limit: Int) -> String { text.count > limit ? text.prefix(limit) + "…" : text }
}
