import AppKit
import SwiftUI

/// A download sent by the browser extension, waiting for the user to confirm it.
/// The native-messaging host writes it to Application Support/MiDown/pending (0600, it carries cookies)
/// and pings the app with a distributed notification; the app shows the confirmation window.
struct PendingDownload: Codable {
    var url: String
    var name: String
    var referer: String
    var cookie: String
    var userAgent: String

    static let notification = Notification.Name("com.gminaya.midown.pending")

    static var directory: URL {
        let dir = Paths.support.appendingPathComponent("pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    init(message msg: [String: Any]) {
        url = msg["url"] as? String ?? ""
        let raw = msg["filename"] as? String ?? ""
        name = raw.contains("/") ? "" : raw
        referer = msg["referer"] as? String ?? ""
        cookie = msg["cookie"] as? String ?? ""
        userAgent = msg["userAgent"] as? String ?? ""
    }

    /// aria2 options for this download.
    func options(name: String? = nil, dir: String? = nil) -> [String: Any] {
        var o: [String: Any] = [:]
        if !cookie.isEmpty { o["header"] = ["Cookie: \(cookie)"] }
        if !referer.isEmpty { o["referer"] = referer }
        if !userAgent.isEmpty { o["user-agent"] = userAgent }
        let out = (name ?? self.name).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        if !out.isEmpty { o["out"] = out }
        if let dir { o["dir"] = dir }
        return o
    }

    /// Saves the request for the app and wakes it up. Called from the native-messaging host process.
    @discardableResult
    func enqueue() throws -> URL {
        let file = Self.directory.appendingPathComponent(UUID().uuidString + ".json")
        let data = try JSONEncoder().encode(self)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        DistributedNotificationCenter.default().postNotificationName(Self.notification, object: nil, userInfo: nil, deliverImmediately: true)
        return file
    }

    /// Reads and removes all queued requests. Called from the app.
    static func takeAll() -> [PendingDownload] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                defer { try? fm.removeItem(at: file) }
                guard let data = try? Data(contentsOf: file) else { return nil }
                return try? JSONDecoder().decode(PendingDownload.self, from: data)
            }
    }

    /// Asks the server for the size (and a file name if the browser didn't give one) without downloading the body.
    func probe() async -> (size: Int64?, name: String?) {
        guard let url = URL(string: url) else { return (nil, nil) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func request(_ method: String) -> URLRequest {
            var r = URLRequest(url: url)
            r.httpMethod = method
            if !cookie.isEmpty { r.setValue(cookie, forHTTPHeaderField: "Cookie") }
            if !referer.isEmpty { r.setValue(referer, forHTTPHeaderField: "Referer") }
            if !userAgent.isEmpty { r.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
            return r
        }
        // HEAD first; some servers reject it, so fall back to a one-byte ranged GET.
        if let (_, resp) = try? await session.data(for: request("HEAD")), let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode), resp.expectedContentLength > 0 {
            return (resp.expectedContentLength, resp.suggestedFilename)
        }
        var get = request("GET")
        get.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (bytes, resp) = try? await session.bytes(for: get), let http = resp as? HTTPURLResponse else { return (nil, nil) }
        bytes.task.cancel()
        if let range = http.value(forHTTPHeaderField: "Content-Range"), let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
            return (total, resp.suggestedFilename)
        }
        return (http.statusCode == 200 && resp.expectedContentLength > 0 ? resp.expectedContentLength : nil, resp.suggestedFilename)
    }
}

/// Shows one confirmation window per pending browser download.
@MainActor
final class ConfirmCenter {
    private let store: Store
    private var panels: [NSPanel] = []

    init(store: Store) {
        self.store = store
        DistributedNotificationCenter.default().addObserver(forName: PendingDownload.notification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showPending() }
        }
        showPending()
    }

    func showPending() {
        for p in PendingDownload.takeAll() where Store.isDownloadable(p.url) {
            if AppSettings.shared.confirmBrowserDownloads {
                show(p)
            } else {
                store.addURI(p.url, options: p.options())
            }
        }
    }

    private func show(_ p: PendingDownload) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Nueva descarga"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let view = ConfirmView(pending: p, dir: AppSettings.shared.downloadDir) { [weak self, weak panel] result in
            guard let self, let panel else { return }
            if let result {
                if result.dontAskAgain { AppSettings.shared.confirmBrowserDownloads = false }
                self.store.addURI(p.url, options: p.options(name: result.name, dir: result.dir))
            }
            panel.close()
            self.panels.removeAll { $0 === panel }
        }
        let host = NSHostingController(rootView: view)
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        if let last = panels.last {
            panel.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        }
        panels.append(panel)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }
}

struct ConfirmView: View {
    struct Result {
        var name: String
        var dir: String
        var dontAskAgain: Bool
    }

    let pending: PendingDownload
    let done: (Result?) -> Void

    @State private var name: String
    @State private var dir: String
    @State private var size = "Calculando tamaño…"
    @State private var dontAsk = false

    init(pending: PendingDownload, dir: String, done: @escaping (Result?) -> Void) {
        self.pending = pending
        self.done = done
        _name = State(initialValue: pending.name)
        _dir = State(initialValue: dir)
    }

    private var host: String { URL(string: pending.url)?.host ?? pending.url }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: Fmt.icon(name: name, path: nil))
                    .resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Nombre del archivo", text: $name)
                        .textFieldStyle(.roundedBorder)
                    Text("\(host) · \(size)")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(pending.url)
                }
            }
            HStack(spacing: 6) {
                Text("Guardar en").foregroundStyle(.secondary)
                Image(nsImage: NSWorkspace.shared.icon(forFile: dir)).resizable().frame(width: 16, height: 16)
                Text((dir as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Cambiar…", action: chooseFolder)
            }
            HStack {
                Toggle("No volver a preguntar", isOn: $dontAsk).toggleStyle(.checkbox)
                Spacer()
                Button("Cancelar") { done(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Descargar") { done(Result(name: name, dir: dir, dontAskAgain: dontAsk)) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            let info = await pending.probe()
            size = info.size.map(Fmt.bytes) ?? "tamaño desconocido"
            if name.isEmpty, let suggested = info.name { name = suggested }
            if name.isEmpty, let last = URL(string: pending.url)?.lastPathComponent, last != "/" { name = last }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Usar esta carpeta"
        panel.directoryURL = URL(fileURLWithPath: dir)
        if panel.runModal() == .OK, let url = panel.url { dir = url.path }
    }
}
