import AppKit
import UserNotifications

struct Download: Identifiable, Equatable {
    static let keys = ["gid", "status", "totalLength", "completedLength", "downloadSpeed", "uploadSpeed",
                       "connections", "files", "dir", "errorMessage"]

    let id: String
    var status: String          // active, waiting, paused, error, complete, removed
    var total: Int64
    var done: Int64
    var speed: Int64
    var upSpeed: Int64
    var connections: Int
    var name: String
    var dir: String
    var path: String?           // file on disk
    var uri: String?
    var errorMessage: String?

    var progress: Double { total > 0 ? Double(done) / Double(total) : 0 }
    var isRunning: Bool { status == "active" || status == "waiting" }

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let gid = d["gid"] as? String else { return nil }
        func int(_ k: String) -> Int64 { Int64(d[k] as? String ?? "") ?? 0 }
        id = gid
        status = d["status"] as? String ?? ""
        total = int("totalLength")
        done = int("completedLength")
        speed = int("downloadSpeed")
        upSpeed = int("uploadSpeed")
        connections = Int(int("connections"))
        dir = d["dir"] as? String ?? ""
        errorMessage = d["errorMessage"] as? String

        let files = d["files"] as? [[String: Any]] ?? []
        let first = files.first
        let firstPath = (first?["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        uri = ((first?["uris"] as? [[String: Any]])?.first?["uri"] as? String)

        if let firstPath {
            name = (firstPath as NSString).lastPathComponent
            path = firstPath
        } else if let uri, let url = URL(string: uri) {
            name = (url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? (url.host ?? uri) : url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
            path = nil
        } else {
            name = "Descarga"
            path = nil
        }
    }
}

struct Finished: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var path: String?
    var size: Int64
    var date: Date
    var uri: String?

    /// `id` is aria2's gid, the same one the running download had. Rows need their own identity, or
    /// SwiftUI keeps showing the old progress row once the download moves to the finished list.
    var rowID: String { "finished-" + id }
}

final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var downloadDir: String {
        get { d.string(forKey: "downloadDir") ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].path }
        set { d.set(newValue, forKey: "downloadDir") }
    }
    /// Ask before starting downloads that come from the browser extension.
    var confirmBrowserDownloads: Bool {
        get { d.object(forKey: "confirmBrowserDownloads") as? Bool ?? true }
        set { d.set(newValue, forKey: "confirmBrowserDownloads") }
    }
    /// Bytes per second, 0 = unlimited.
    var speedLimit: Int {
        get { d.integer(forKey: "speedLimit") }
        set { d.set(newValue, forKey: "speedLimit") }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published private(set) var items: [Download] = []
    @Published private(set) var history: [Finished] = []
    @Published private(set) var downSpeed: Int64 = 0
    @Published private(set) var upSpeed: Int64 = 0
    @Published private(set) var engineError: String?
    @Published var message: String?

    var onUpdate: (() -> Void)?
    let settings = AppSettings.shared

    private let daemon = Aria2Daemon()
    private var client: Aria2Client { daemon.client }
    private var ready = false
    private var refreshing = false
    private var pending: [() async -> Void] = []
    private var restarts: [Date] = []

    // MARK: - Engine lifecycle

    func start() {
        loadHistory()
        daemon.onUnexpectedExit = { [weak self] in self?.engineDied() }
        launchEngine()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func launchEngine() {
        ready = false
        do {
            try daemon.start(dir: settings.downloadDir, speedLimit: settings.speedLimit)
        } catch {
            engineError = error.localizedDescription
            onUpdate?()
            return
        }
        Task {
            for _ in 0..<60 {
                if (try? await client.call("aria2.getVersion")) != nil {
                    ready = true
                    engineError = nil
                    let queued = pending
                    pending.removeAll()
                    for job in queued { await job() }
                    await refresh()
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            engineError = "aria2 no arrancó (¿el puerto \(daemon.config.port) está ocupado?). Revisa \(Paths.log.path)"
            onUpdate?()
        }
    }

    private func engineDied() {
        ready = false
        restarts = restarts.filter { $0.timeIntervalSinceNow > -60 } + [Date()]
        guard restarts.count <= 3 else {
            engineError = "aria2 se cerró varias veces seguidas. Revisa \(Paths.log.path)"
            onUpdate?()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.launchEngine() }
    }

    func shutdown() { daemon.stop() }

    /// Runs `job` now if aria2 is up, otherwise as soon as it is.
    private func whenReady(_ job: @escaping () async -> Void) {
        if ready { Task { await job() } } else { pending.append(job) }
    }

    private func run(_ method: String, _ params: [Any] = []) async {
        do {
            try await client.call(method, params)
        } catch {
            message = error.localizedDescription
        }
        await refresh()
    }

    // MARK: - Polling

    func refresh() async {
        guard ready, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let results: [Any?]
        do {
            results = try await client.multicall([
                ("aria2.tellActive", [Download.keys]),
                ("aria2.tellWaiting", [0, 1000, Download.keys]),
                ("aria2.tellStopped", [-1, 1000, Download.keys]),
            ])
        } catch {
            return // aria2 restarting; the termination handler deals with it
        }
        func parse(_ i: Int) -> [Download] {
            (results[i] as? [Any] ?? []).compactMap { Download($0) }
        }
        let running = parse(0) + parse(1)
        var keep: [Download] = []
        var purge: [String] = []
        for d in parse(2) {
            switch d.status {
            case "complete":
                finished(d)
                purge.append(d.id)
            case "error":
                keep.append(d)
            default:
                purge.append(d.id)
            }
        }
        items = running + keep
        downSpeed = running.reduce(0) { $0 + $1.speed }
        upSpeed = running.reduce(0) { $0 + $1.upSpeed }
        if !purge.isEmpty {
            _ = try? await client.multicall(purge.map { ("aria2.removeDownloadResult", [$0]) })
        }
        onUpdate?()
    }

    private func finished(_ d: Download) {
        guard !history.contains(where: { $0.id == d.id }) else { return }
        history.insert(Finished(id: d.id, name: d.name, path: d.path, size: d.total, date: Date(), uri: d.uri), at: 0)
        if history.count > 300 { history.removeLast(history.count - 300) }
        saveHistory()
        notify(title: "Descarga completada", body: d.name, path: d.path)
    }

    private func notify(title: String, body: String, path: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let path { content.userInfo = ["path": path] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: - Adding

    nonisolated static func isDownloadable(_ s: String) -> Bool {
        let lower = s.lowercased()
        return ["http://", "https://", "ftp://", "sftp://"].contains { lower.hasPrefix($0) }
    }

    /// Accepts one or more links separated by spaces or new lines. Returns how many were queued.
    @discardableResult
    func add(_ text: String) -> Int {
        let links = text.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter(Self.isDownloadable)
        for link in links { addURI(link) }
        if links.isEmpty { message = "No reconozco ese enlace" }
        return links.count
    }

    func addURI(_ uri: String, options: [String: Any] = [:]) {
        whenReady { [weak self] in await self?.run("aria2.addUri", [[uri], options]) }
    }

    // MARK: - Actions

    func togglePause(_ d: Download) {
        Task { await run(d.status == "paused" ? "aria2.unpause" : "aria2.pause", [d.id]) }
    }

    func pauseAll() { Task { await run("aria2.pauseAll") } }
    func resumeAll() { Task { await run("aria2.unpauseAll") } }

    /// Cancels a download and sends its partial files to the Trash.
    func cancel(_ d: Download) {
        Task {
            do {
                try await client.call(d.status == "error" ? "aria2.removeDownloadResult" : "aria2.forceRemove", [d.id])
            } catch {
                // It finished (or went away) before the click: never trash a complete file.
                await refresh()
                return
            }
            await refresh()
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !history.contains(where: { $0.id == d.id }) else { return }
            trashPartial(d)
        }
    }

    private func trashPartial(_ d: Download) {
        guard let path = d.path, isInside(path, d.dir) else { return }
        for p in [path, path + ".aria2"] where FileManager.default.fileExists(atPath: p) {
            try? FileManager.default.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
        }
    }

    /// Only touch files strictly inside the download folder (never the folder itself).
    private func isInside(_ path: String, _ dir: String) -> Bool {
        let p = (path as NSString).standardizingPath, base = (dir as NSString).standardizingPath
        return !base.isEmpty && p.hasPrefix(base + "/") && p != base
    }

    func retry(_ d: Download) {
        guard let uri = d.uri else { return }
        Task {
            _ = try? await client.call("aria2.removeDownloadResult", [d.id])
            addURI(uri, options: ["dir": d.dir])
        }
    }

    var hasRunning: Bool { items.contains { $0.isRunning } }
    var hasPaused: Bool { items.contains { $0.status == "paused" } }

    // MARK: - History

    func removeFromHistory(_ f: Finished) {
        history.removeAll { $0.id == f.id }
        saveHistory()
    }

    func trash(_ f: Finished) {
        if let path = f.path, FileManager.default.fileExists(atPath: path) {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            } catch {
                message = error.localizedDescription
                return
            }
        }
        removeFromHistory(f)
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    private func loadHistory() {
        guard let data = try? Data(contentsOf: Paths.history) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        history = (try? decoder.decode([Finished].self, from: data)) ?? []
    }

    private func saveHistory() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(history).write(to: Paths.history, options: .atomic)
    }

    // MARK: - Settings

    func setDownloadDir(_ path: String) {
        settings.downloadDir = path
        whenReady { [weak self] in await self?.run("aria2.changeGlobalOption", [["dir": path]]) }
    }

    func setSpeedLimit(_ bytes: Int) {
        settings.speedLimit = bytes
        whenReady { [weak self] in await self?.run("aria2.changeGlobalOption", [["max-overall-download-limit": String(bytes)]]) }
    }
}
