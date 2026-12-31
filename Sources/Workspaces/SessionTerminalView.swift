import AppKit
import SwiftTerm

/// SwiftTerm's LocalProcessTerminalView, with a new LocalProcess for each start. That one reuses the
/// same object, and a process that takes a while to die after `terminate()` then closes the channel
/// of the one started in its place: the screen looks alive and nothing typed reaches it.
final class SessionTerminalView: TerminalView, TerminalViewDelegate {
    private(set) var process: LocalProcess?
    var onExit: (() -> Void)?
    /// LocalProcess holds its delegate weakly.
    private var link: ProcessLink?

    override init(frame: NSRect) {
        super.init(frame: frame)
        terminalDelegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        terminalDelegate = self
    }

    func startProcess(executable: String, args: [String], environment: [String], currentDirectory: String? = nil) {
        // Same rule as LocalProcess: a second start while one runs does nothing.
        guard process?.running != true else { return }
        let link = ProcessLink(view: self)
        let process = LocalProcess(delegate: link)
        self.link = link
        self.process = process
        process.startProcess(executable: executable, args: args, environment: environment, execName: nil,
                             currentDirectory: currentDirectory)
    }

    func terminate() { process?.terminate() }

    fileprivate func received(_ slice: ArraySlice<UInt8>, from link: ProcessLink) {
        guard link === self.link else { return }
        feed(byteArray: slice)
    }

    fileprivate func exited(_ link: ProcessLink) {
        guard link === self.link else { return }
        onExit?()
    }

    fileprivate func windowSize() -> winsize {
        let terminal = getTerminal()
        let cell = cellSizeInPixels(source: terminal) ?? (width: 0, height: 0)
        return winsize(ws_row: UInt16(terminal.rows), ws_col: UInt16(terminal.cols),
                       ws_xpixel: UInt16(cell.width * terminal.cols), ws_ypixel: UInt16(cell.height * terminal.rows))
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) { process?.send(data: data) }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard let process, process.running else { return }
        var size = windowSize()
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(bytes: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([text as NSString])
    }

    func clipboardRead(source: TerminalView) -> Data? {
        NSPasteboard.general.string(forType: .string)?.data(using: .utf8)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

private final class ProcessLink: LocalProcessDelegate {
    private weak var view: SessionTerminalView?

    init(view: SessionTerminalView) { self.view = view }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) { view?.exited(self) }
    func dataReceived(slice: ArraySlice<UInt8>) { view?.received(slice, from: self) }
    func getWindowSize() -> winsize { view?.windowSize() ?? winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
}
