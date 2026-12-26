import Foundation

enum Paths {
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiDown", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    static var rpcConfig: URL { support.appendingPathComponent("rpc.json") }
    static var session: URL { support.appendingPathComponent("session.txt") }
    static var log: URL { support.appendingPathComponent("aria2.log") }
    static var history: URL { support.appendingPathComponent("history.json") }
    static var browserExtension: URL { support.appendingPathComponent("BrowserExtension", isDirectory: true) }
}

enum Aria2Error: LocalizedError {
    case notInstalled
    case rpc(String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notInstalled: "No se encontró aria2. Instálalo con: brew install aria2"
        case .rpc(let message): message
        case .badResponse: "Respuesta inválida de aria2"
        }
    }
}

/// Port + secret of the local aria2 RPC server. Shared with the native-messaging host through rpc.json (0600).
struct RPCConfig: Codable {
    var port: Int
    var secret: String

    static func loadOrCreate() -> RPCConfig {
        if let data = try? Data(contentsOf: Paths.rpcConfig),
           let config = try? JSONDecoder().decode(RPCConfig.self, from: data) {
            return config
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let config = RPCConfig(port: 6810, secret: bytes.map { String(format: "%02x", $0) }.joined())
        if let data = try? JSONEncoder().encode(config) {
            FileManager.default.createFile(atPath: Paths.rpcConfig.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
        return config
    }

    static func load() -> RPCConfig? {
        guard let data = try? Data(contentsOf: Paths.rpcConfig) else { return nil }
        return try? JSONDecoder().decode(RPCConfig.self, from: data)
    }
}

final class Aria2Client {
    let config: RPCConfig
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = 5
        return URLSession(configuration: c)
    }()

    init(config: RPCConfig) { self.config = config }

    private var endpoint: URL { URL(string: "http://127.0.0.1:\(config.port)/jsonrpc")! }
    private var token: String { "token:\(config.secret)" }

    private func request(_ body: [String: Any]) throws -> URLRequest {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    private static func decode(_ data: Data) throws -> Any {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Aria2Error.badResponse }
        if let err = obj["error"] as? [String: Any] {
            throw Aria2Error.rpc(err["message"] as? String ?? "Error de aria2")
        }
        return obj["result"] ?? NSNull()
    }

    @discardableResult
    func call(_ method: String, _ params: [Any] = []) async throws -> Any {
        let req = try request(["jsonrpc": "2.0", "id": "m", "method": method, "params": [token] + params])
        let (data, _) = try await session.data(for: req)
        return try Self.decode(data)
    }

    /// Several calls in one round trip. Each element of the result is the method's result, or nil if it failed.
    func multicall(_ calls: [(String, [Any])]) async throws -> [Any?] {
        let list: [[String: Any]] = calls.map { ["methodName": $0.0, "params": [token] + $0.1] }
        let req = try request(["jsonrpc": "2.0", "id": "m", "method": "system.multicall", "params": [list]])
        let (data, _) = try await session.data(for: req)
        guard let results = try Self.decode(data) as? [Any] else { throw Aria2Error.badResponse }
        return results.map { ($0 as? [Any])?.first }
    }

    /// Blocking variant for the native-messaging host (which has no run loop of its own).
    func callSync(_ method: String, _ params: [Any] = [], timeout: TimeInterval = 5) throws -> Any {
        let req = try request(["jsonrpc": "2.0", "id": "m", "method": method, "params": [token] + params])
        let sem = DispatchSemaphore(value: 0)
        var result: Result<Any, Error> = .failure(Aria2Error.badResponse)
        session.dataTask(with: req) { data, _, error in
            if let error { result = .failure(error) }
            else if let data { result = Result { try Self.decode(data) } }
            sem.signal()
        }.resume()
        guard sem.wait(timeout: .now() + timeout) == .success else { throw Aria2Error.rpc("aria2 no respondió") }
        return try result.get()
    }
}

/// Runs the bundled-by-path aria2c as a child process. aria2 exits on its own if MiDown dies (--stop-with-process).
final class Aria2Daemon {
    static let candidates = ["/opt/homebrew/bin/aria2c", "/usr/local/bin/aria2c"]

    let config = RPCConfig.loadOrCreate()
    lazy var client = Aria2Client(config: config)
    var onUnexpectedExit: (() -> Void)?

    private var process: Process?
    private var stopping = false

    func start(dir: String, speedLimit: Int) throws {
        guard let bin = Self.candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw Aria2Error.notInstalled
        }
        if !FileManager.default.fileExists(atPath: Paths.session.path) {
            FileManager.default.createFile(atPath: Paths.session.path, contents: nil)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = [
            "--enable-rpc", "--rpc-listen-all=false", "--rpc-listen-port=\(config.port)",
            "--rpc-secret=\(config.secret)", "--rpc-max-request-size=16M",
            "--stop-with-process=\(ProcessInfo.processInfo.processIdentifier)",
            "--dir=\(dir)",
            "--input-file=\(Paths.session.path)", "--save-session=\(Paths.session.path)",
            "--save-session-interval=20", "--force-save=false",
            "--continue=true", "--auto-file-renaming=true", "--allow-overwrite=false",
            "--content-disposition-default-utf8=true",
            "--max-concurrent-downloads=5",
            "--split=16", "--max-connection-per-server=16", "--min-split-size=1M",
            "--max-tries=5", "--retry-wait=3", "--connect-timeout=30", "--timeout=60",
            "--file-allocation=none", "--disk-cache=32M",
            "--max-overall-download-limit=\(speedLimit)",
            // No BitTorrent/Metalink: .torrent and .metalink links are saved as plain files.
            "--follow-torrent=false", "--follow-metalink=false", "--enable-dht=false", "--enable-dht6=false",
            "--max-download-result=1000",
            "--log=\(Paths.log.path)", "--log-level=warn", "--console-log-level=error",
            "--summary-interval=0", "--quiet=true",
        ]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.stopping else { return }
                self.process = nil
                self.onUnexpectedExit?()
            }
        }
        // Start each run with a fresh log so it doesn't grow forever.
        try? FileManager.default.removeItem(at: Paths.log)
        try p.run()
        process = p
    }

    /// Asks aria2 to save the session and exit; kills it if it doesn't within a few seconds.
    func stop() {
        stopping = true
        guard let p = process, p.isRunning else { return }
        _ = try? client.callSync("aria2.saveSession", timeout: 2)
        p.terminate()
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}
