import AppKit
import SwiftUI
import WorkspacesCore

/// ⇧⌘T: a card in the middle of the window with the four places a new session can open.
/// 1 to 4 pick one at once; ↑ ↓ and Return pick the highlighted one; Esc or a click outside closes.
struct NewSessionPicker: View {
    /// The project the session opens in, shown in the heading.
    let project: String
    /// The name of the project's folder: where it lives on the rented Mac, under `~/src`.
    let folderName: String
    let remoteHost: String
    let choose: (SessionTarget) -> Void
    let dismiss: () -> Void
    @State private var highlighted: SessionTarget = .claudeLocal

    private let targets = SessionTarget.allCases

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
            card
        }
        .background(PickerKeys(onKey: handle))
        .accessibilityAddTraits(.isModal)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Nova sessão")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.primary)
                Text("em \(project)")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)
            VStack(spacing: 2) {
                ForEach(Array(targets.enumerated()), id: \.element) { index, target in
                    row(target, number: index + 1)
                }
            }
            .padding(.horizontal, 10)
            Rectangle().fill(Theme.divider).frame(height: 1).padding(.top, 12)
            HStack(spacing: 14) {
                hint("↑ ↓", "escolher")
                hint("⏎", "abrir")
                hint("esc", "fechar")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(height: 38)
        }
        .frame(width: 400)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    }

    private func row(_ target: SessionTarget, number: Int) -> some View {
        let isHighlighted = target == highlighted
        return Button { choose(target) } label: {
            HStack(spacing: 12) {
                Text("\(number)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(isHighlighted ? Theme.primary : Theme.tertiary)
                    .frame(width: 22, height: 22)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(isHighlighted ? Theme.secondary : Theme.border, lineWidth: 1))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(target.toolName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.primary)
                        Text(target.machineName)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondary)
                    }
                    Text(summary(target))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 8).fill(isHighlighted ? Theme.rowSelected : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { highlighted = target } }
        .accessibilityLabel(target.title)
        .accessibilityHint(summary(target))
    }

    private func summary(_ target: SessionTarget) -> String {
        switch target {
        case .claudeLocal: return "Sessão completa do app, com estado, tokens e retomada"
        case .astraLocal: return "Sessão completa do app no Codex, com estado, contexto e retomada"
        case .claudeRemote, .astraRemote:
            return "Terminal via ssh em \(SessionTarget.validHost(remoteHost)), pasta \(SessionTarget.remoteRoot)/\(folderName)"
        }
    }

    private func hint(_ keys: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Text(keys).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondary)
            Text(text).font(.system(size: 11)).foregroundStyle(Theme.tertiary)
        }
    }

    private func handle(_ key: PickerKeys.Key) {
        switch key {
        case .escape: dismiss()
        case .confirm: choose(highlighted)
        case .up: move(-1)
        case .down: move(1)
        case .number(let n): if targets.indices.contains(n - 1) { choose(targets[n - 1]) }
        }
    }

    private func move(_ step: Int) {
        guard let index = targets.firstIndex(of: highlighted) else { return }
        highlighted = targets[(index + step + targets.count) % targets.count]
    }
}

/// An invisible view that takes the keyboard while the picker is open: the terminal underneath is an
/// AppKit view that would otherwise get every key.
private struct PickerKeys: NSViewRepresentable {
    enum Key { case escape, confirm, up, down, number(Int) }

    let onKey: (Key) -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView(onKey: onKey) }
    func updateNSView(_ view: CatcherView, context: Context) { view.onKey = onKey }

    final class CatcherView: NSView {
        var onKey: (Key) -> Void
        init(onKey: @escaping (Key) -> Void) {
            self.onKey = onKey
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // After the view is in place; the window may still hold the terminal as first responder.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 53: onKey(.escape)
            case 36, 76: onKey(.confirm)
            case 126: onKey(.up)
            case 125, 48: onKey(event.modifierFlags.contains(.shift) && event.keyCode == 48 ? .up : .down)
            default:
                if let digit = event.charactersIgnoringModifiers.flatMap(Int.init) { onKey(.number(digit)) }
                // Anything else is swallowed: super would beep, and the terminal must not get it.
            }
        }
    }
}
