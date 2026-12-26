import AppKit

/// Chrome/Brave native-messaging host. The browser launches the MiDown executable with the extension
/// origin as an argument, writes one length-prefixed JSON message to stdin and reads one reply.
enum NativeHost {
    static let name = "com.gminaya.midown"
    static let extensionID = "pnaogamffengapdeafihicdklcloaghf"

    static func isInvocation(_ args: [String]) -> Bool {
        args.dropFirst().contains { $0.hasPrefix("chrome-extension://") }
    }

    static func installManifests() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let browsers = ["BraveSoftware/Brave-Browser", "Google/Chrome", "Microsoft Edge", "Chromium", "Arc/User Data"]
        guard let exe = Bundle.main.executablePath else { return }
        let manifest: [String: Any] = [
            "name": name,
            "description": "MiDown download manager",
            "path": exe,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        for browser in browsers {
            let root = support.appendingPathComponent(browser)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let dir = root.appendingPathComponent("NativeMessagingHosts")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("\(name).json"))
        }
    }

    /// Appends a line to host.log (kept short) so browser-side problems can be diagnosed.
    static func log(_ line: String) {
        let url = Paths.support.appendingPathComponent("host.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        text += "\(stamp) \(line)\n"
        try? String(text.suffix(20_000)).write(to: url, atomically: true, encoding: .utf8)
    }

    static func run() -> Never {
        log("invoked args=\(CommandLine.arguments.dropFirst().joined(separator: " "))")
        let input = FileHandle.standardInput
        guard let header = try? input.read(upToCount: 4), header.count == 4 else { exit(0) }
        let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard length > 0, length < 1 << 20, let body = try? input.read(upToCount: length),
              let msg = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            reply(["ok": false, "error": "Mensaje inválido"])
        }
        switch msg["type"] as? String {
        case "ping":
            reply(["ok": true, "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?"])
        case "add":
            reply(add(msg))
        default:
            reply(["ok": false, "error": "Tipo de mensaje desconocido"])
        }
    }

    private static func add(_ msg: [String: Any]) -> [String: Any] {
        guard let url = msg["url"] as? String, Store.isDownloadable(url) else {
            return ["ok": false, "error": "Enlace no válido"]
        }
        // The app picks the request up (on launch or via the notification) and either asks for
        // confirmation or starts it right away, depending on its settings.
        let file: URL
        do {
            file = try PendingDownload(message: msg).enqueue()
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        guard connect() != nil else {
            try? FileManager.default.removeItem(at: file) // the browser falls back to downloading it itself
            return ["ok": false, "error": "No pude abrir MiDown"]
        }
        return ["ok": true]
    }

    /// Returns a client for the running app's aria2, launching MiDown if needed.
    private static func connect() -> Aria2Client? {
        func probe() -> Aria2Client? {
            guard let config = RPCConfig.load() else { return nil }
            let client = Aria2Client(config: config)
            return (try? client.callSync("aria2.getVersion", timeout: 1)) != nil ? client : nil
        }
        if let client = probe() { return client }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", Bundle.main.bundlePath]
        try? open.run()
        open.waitUntilExit()
        for _ in 0..<40 {
            usleep(250_000)
            if let client = probe() { return client }
        }
        return nil
    }

    private static func reply(_ obj: [String: Any]) -> Never {
        log("reply \(obj)")
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        var length = UInt32(data.count).littleEndian
        let out = FileHandle.standardOutput
        out.write(Data(bytes: &length, count: 4))
        out.write(data)
        exit(0)
    }
}
