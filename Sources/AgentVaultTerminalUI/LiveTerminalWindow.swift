import AgentVaultCore
import SwiftUI
@preconcurrency import SwiftTerm

// SwiftTerm sends its own device-query replies through this callback. User keyboard,
// mouse and paste events take the separate TerminalViewDelegate.send path.
final class ViewerTerminal: TerminalView {
    override func send(source: Terminal, data: ArraySlice<UInt8>) {}
    #if os(visionOS)
    override func isProcessTrusted(source: Terminal) -> Bool { false }
    #endif
}

#if os(macOS)
private struct TerminalCanvas: NSViewRepresentable {
    let terminal: ViewerTerminal
    func makeNSView(context: Context) -> ViewerTerminal { terminal }
    func updateNSView(_ view: ViewerTerminal, context: Context) {}
}
#else
private struct TerminalCanvas: UIViewRepresentable {
    let terminal: ViewerTerminal
    func makeUIView(context: Context) -> ViewerTerminal { terminal }
    func updateUIView(_ view: ViewerTerminal, context: Context) {}
}
#endif

struct TerminalInput {
    static func control(_ bytes: Data) -> Data? {
        guard bytes.count == 1, var ascii = bytes.first else { return nil }
        if (97...122).contains(ascii) { ascii -= 32 }
        if ascii == 32 { return Data([0]) }
        if ascii == 63 { return Data([127]) }
        guard (64...95).contains(ascii) else { return nil }
        return Data([ascii - 64])
    }

    static func requests(_ bytes: Data, lease: String) -> [TerminalRequest] {
        stride(from: 0, to: bytes.count, by: 32768).map { offset in
            var request = TerminalRequest("input")
            request.lease = lease
            request.data = Data(bytes.dropFirst(offset).prefix(32768))
            return request
        }
    }
}

@MainActor
final class TerminalAttachment: NSObject, ObservableObject, @preconcurrency TerminalViewDelegate {
    let terminal = ViewerTerminal(frame: CGRect(x: 0, y: 0, width: 800, height: 520))
    @Published var session: TerminalSession?
    @Published var lease: String?
    @Published var connecting = false
    @Published var connected = false
    @Published var mayControl = false
    @Published var changingControl = false
    @Published var controlNext = false
    @Published var message = ""
    private var queue: [TerminalRequest] = []
    private var measuredSize: (cols: Int, rows: Int)?
    private var feeding = false

    override init() {
        super.init()
        terminal.terminalDelegate = self
    }

    func run(key: TerminalWindowKey, connect: () async throws -> LiveTerminalConnection) async {
        guard !connecting && !connected else { return }
        connecting = true
        defer { connecting = false }
        do {
            let connection = try await connect()
            do {
                try await withTaskCancellationHandler {
                    _ = try await connection.identify(expected: key.host)
                    mayControl = await connection.grants.contains("control")
                    var attach = TerminalRequest("attach")
                    attach.sessionId = key.session
                    attach.generation = key.generation
                    attach.label = "\(ProcessInfo.processInfo.hostName) · \(UUID().uuidString.prefix(4))"
                    let checkpoint = try await connection.exchange(attach)
                    try Task.checkCancellation()
                    try render(checkpoint, key: key, reset: true)
                    connected = true
                    message = ""
                    while session?.running == true {
                        try Task.checkCancellation()
                        // Drain a bounded batch before polling so busy keyboards cannot starve output.
                        for _ in 0..<8 where !queue.isEmpty {
                            let request = queue.removeFirst()
                            if let token = request.lease, token != lease { continue }
                            do {
                                let reply = try await connection.exchange(request)
                                if request.op == "take_control" {
                                    guard let token = reply.lease else { throw TerminalFailure("Missing writer lease") }
                                    lease = token
                                    changingControl = false
                                    if let size = measuredSize { enqueueResize(cols: size.cols, rows: size.rows) }
                                    focus()
                                } else if request.op == "release" { clearLease() }
                            } catch let refusal as TerminalFailure where refusal.code != nil {
                                clearLease()
                                message = refusal.localizedDescription
                            }
                        }
                        let reply = try await connection.exchange(.init("read"))
                        try Task.checkCancellation()
                        try render(reply, key: key, reset: reply.reset == true)
                        if lease != nil && reply.controls == false { clearLease() }
                        if queue.isEmpty { try await Task.sleep(for: .milliseconds(35)) }
                    }
                } onCancel: { Task { await connection.close() } }
                await connection.close()
            } catch {
                await connection.close()
                throw error
            }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
        connected = false
        clearLease()
    }

    private func render(_ reply: TerminalReply, key: TerminalWindowKey, reset: Bool) throws {
        guard let current = reply.session, current.key == key, let data = reply.data,
              (1...240).contains(current.cols), (1...100).contains(current.rows) else { throw TerminalFailure("Invalid terminal checkpoint") }
        feeding = true
        defer { feeding = false }
        let emulator = terminal.getTerminal()
        if reset { emulator.resetToInitialState() }
        if emulator.cols != current.cols || emulator.rows != current.rows {
            emulator.resize(cols: current.cols, rows: current.rows)
        }
        if !data.isEmpty { terminal.feed(byteArray: Array(data)[...]) }
        if session != current { session = current }
    }

    private func clearLease() {
        lease = nil
        controlNext = false
        changingControl = false
        queue.removeAll()
    }

    func toggleControl() {
        guard connected, mayControl, !changingControl else { return }
        changingControl = true
        var request = TerminalRequest(lease == nil ? "take_control" : "release")
        request.lease = lease
        queue.append(request)
    }

    @discardableResult
    func input(_ data: Data) -> Bool {
        guard connected, !changingControl, let lease else { return false }
        var bytes = data
        if controlNext {
            controlNext = false
            guard let ctrl = TerminalInput.control(bytes) else { message = "Ctrl requires one ASCII key."; return false }
            bytes = ctrl
        }
        guard bytes.count <= 512 * 1024, queue.count + max(1, (bytes.count + 32767) / 32768) <= 256 else {
            message = "Input queue full. Wait for the host before sending again."
            return false
        }
        queue += TerminalInput.requests(bytes, lease: lease)
        return true
    }

    func focus() {
        #if os(macOS)
        terminal.window?.makeFirstResponder(terminal)
        #else
        terminal.becomeFirstResponder()
        #endif
    }

    func zoom(_ delta: CGFloat) {
        let size = min(32, max(9, terminal.font.pointSize + delta))
        terminal.font = .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard !feeding, newCols > 0, newRows > 0 else { return }
        measuredSize = (cols: newCols, rows: newRows)
        enqueueResize(cols: newCols, rows: newRows)
    }

    private func enqueueResize(cols: Int, rows: Int) {
        guard let lease, connected, !changingControl else { return }
        if queue.last?.op == "resize" { queue.removeLast() }
        var request = TerminalRequest("resize")
        request.lease = lease
        request.cols = min(240, cols)
        request.rows = min(100, rows)
        queue.append(request)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !feeding { input(Data(data)) }
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

public struct LiveTerminalWindow: View {
    private let key: TerminalWindowKey
    @StateObject private var attachment = TerminalAttachment()
    @State private var draft = ""
    @State private var attempt = 0
    public init(key: TerminalWindowKey) { self.key = key }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            identity
            #endif
            if !attachment.message.isEmpty { Text(attachment.message).foregroundStyle(.secondary) }
            TerminalCanvas(terminal: attachment.terminal).frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(macOS)
            controls
            #endif
            HStack {
                TextField("Type or dictate a draft", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                Button("Send") {
                    if attachment.input(Data((draft + "\r").utf8)) { draft = "" }
                }.disabled(draft.isEmpty || attachment.lease == nil || attachment.changingControl)
            }
        }
        .padding()
        .frame(minWidth: 520, minHeight: 360)
        #if os(visionOS)
        .ornament(attachmentAnchor: .scene(.bottom)) {
            VStack(spacing: 6) { identity; controls }.padding().glassBackgroundEffect()
        }
        #endif
        .task(id: attempt) {
            guard let endpoint = TerminalDirectory.shared.endpoint(for: key.host) else {
                attachment.message = "Pair this host and refresh its sessions to reconnect."
                return
            }
            await attachment.run(key: key, connect: endpoint.connect)
        }
    }

    private var identity: some View {
        HStack {
            Text(attachment.session?.title ?? "Terminal").bold()
            Text(TerminalDirectory.shared.endpoint(for: key.host)?.title ?? key.host)
            Spacer()
            if let session = attachment.session {
                Text(session.running ? (session.controller ?? "No controller") : session.status)
            }
        }
    }

    private var controls: some View {
        HStack {
            if attachment.connected {
                Button(attachment.lease == nil ? "Take Control" : "Release") { attachment.toggleControl() }
                    .disabled(!attachment.mayControl || attachment.changingControl)
            } else if attachment.connecting {
                ProgressView()
            } else {
                Button("Reattach") { attempt += 1 }
            }
            Group {
                Button("Esc") { attachment.input(Data([27])) }
                Button("Tab") { attachment.input(Data([9])) }
                Toggle("Ctrl", isOn: $attachment.controlNext).toggleStyle(.button)
                    .onChange(of: attachment.controlNext) { _, active in if active { attachment.focus() } }
            }.disabled(attachment.lease == nil || attachment.changingControl)
            Button("Smaller", systemImage: "textformat.size.smaller") { attachment.zoom(-1) }
            Button("Larger", systemImage: "textformat.size.larger") { attachment.zoom(1) }
        }
    }
}
