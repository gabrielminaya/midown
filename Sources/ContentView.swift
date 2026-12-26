import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum Fmt {
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func speed(_ n: Int64) -> String { bytes(n) + "/s" }

    static func eta(_ seconds: Int64) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute, .second]
        return f.string(from: TimeInterval(seconds)) ?? ""
    }

    static func date(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }

    static func icon(name: String, path: String?) -> NSImage {
        if let path, FileManager.default.fileExists(atPath: path) { return NSWorkspace.shared.icon(forFile: path) }
        let ext = (name as NSString).pathExtension
        if let type = UTType(filenameExtension: ext), !ext.isEmpty { return NSWorkspace.shared.icon(for: type) }
        return NSWorkspace.shared.icon(for: .data)
    }
}

/// Things the popover asks the app delegate to do (windows, panels, quitting).
protocol AppActions: AnyObject {
    func chooseDownloadFolder()
    func installBrowserExtension()
    func closePopover()
}

struct ContentView: View {
    @ObservedObject var store: Store
    weak var actions: AppActions?
    @State private var link = ""
    @State private var dropTarget = false
    @FocusState private var linkFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            addBar
            Divider()
            if let error = store.engineError {
                banner(error, color: .red)
            }
            if let message = store.message {
                banner(message, color: .orange)
                    .onTapGesture { store.message = nil }
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if store.message == message { store.message = nil }
                    }
            }
            list
        }
        .frame(width: 440)
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
            }
        }
        .onDrop(of: [.url, .plainText], isTargeted: $dropTarget, perform: drop)
        .onReceive(NotificationCenter.default.publisher(for: .popoverWillShow)) { _ in prefillFromClipboard() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("MiDown").font(.headline)
            if store.downSpeed > 0 || store.upSpeed > 0 {
                Label(Fmt.speed(store.downSpeed), systemImage: "arrow.down")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if store.upSpeed > 0 {
                    Label(Fmt.speed(store.upSpeed), systemImage: "arrow.up")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.hasRunning {
                iconButton("pause.fill", "Pausar todas") { store.pauseAll() }
            } else if store.hasPaused {
                iconButton("play.fill", "Reanudar todas") { store.resumeAll() }
            }
            settingsMenu
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var settingsMenu: some View {
        Menu {
            Button("Abrir carpeta de descargas") {
                NSWorkspace.shared.open(URL(fileURLWithPath: store.settings.downloadDir))
            }
            Button("Cambiar carpeta… (\((store.settings.downloadDir as NSString).abbreviatingWithTildeInPath))") {
                actions?.chooseDownloadFolder()
            }
            Menu("Límite de velocidad") {
                ForEach([(0, "Sin límite"), (512 << 10, "512 KB/s"), (1 << 20, "1 MB/s"), (5 << 20, "5 MB/s"), (10 << 20, "10 MB/s"), (25 << 20, "25 MB/s")], id: \.0) { value, label in
                    Button {
                        store.setSpeedLimit(value)
                    } label: {
                        if store.settings.speedLimit == value { Label(label, systemImage: "checkmark") } else { Text(label) }
                    }
                }
            }
            Divider()
            Button("Instalar extensión del navegador…") { actions?.installBrowserExtension() }
            Toggle("Confirmar descargas del navegador", isOn: Binding(
                get: { AppSettings.shared.confirmBrowserDownloads },
                set: { AppSettings.shared.confirmBrowserDownloads = $0 }
            ))
            Toggle("Abrir al iniciar sesión", isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { on in
                    if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                }
            ))
            Divider()
            Button("Salir de MiDown") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Ajustes")
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            TextField("Pega uno o varios enlaces…", text: $link)
                .textFieldStyle(.roundedBorder)
                .focused($linkFocused)
                .onSubmit(submit)
            Button("Descargar", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private func banner(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(color.opacity(0.08))
            .textSelection(.enabled)
    }

    // MARK: List

    private var list: some View {
        Group {
            if store.items.isEmpty && store.history.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 36)).foregroundStyle(.tertiary)
                    Text("Sin descargas").foregroundStyle(.secondary)
                    Text("Pega un enlace arriba o arrástralo aquí").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.items) { d in
                            DownloadRow(d: d, store: store)
                            if d.id != store.items.last?.id { Divider().padding(.leading, 52) }
                        }
                        if !store.history.isEmpty {
                            HStack {
                                Text("Completadas").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Button("Limpiar lista") { store.clearHistory() }
                                    .buttonStyle(.link).font(.caption)
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                            ForEach(store.history, id: \.rowID) { f in
                                FinishedRow(f: f, store: store)
                                if f.id != store.history.last?.id { Divider().padding(.leading, 52) }
                            }
                        }
                    }
                    .padding(.bottom, 6)
                }
                // As tall as its rows, up to a limit; then it scrolls.
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Input

    private func submit() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if store.add(text) > 0 { link = "" }
    }

    private func prefillFromClipboard() {
        guard link.isEmpty, let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Store.isDownloadable(s), s != UserDefaults.standard.string(forKey: "lastPrefill") else { return }
        UserDefaults.standard.set(s, forKey: "lastPrefill")
        link = s
        linkFocused = true
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, !url.isFileURL else { return }
                    Task { @MainActor in store.add(url.absoluteString) }
                }
            } else {
                _ = p.loadObject(ofClass: String.self) { s, _ in
                    guard let s else { return }
                    Task { @MainActor in store.add(s) }
                }
            }
        }
        return true
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(help)
    }
}

extension Notification.Name {
    static let popoverWillShow = Notification.Name("MiDownPopoverWillShow")
}

// MARK: - Rows

struct DownloadRow: View {
    let d: Download
    @ObservedObject var store: Store

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: Fmt.icon(name: d.name, path: nil))
                .resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(d.name).lineLimit(1).truncationMode(.middle)
                ProgressView(value: d.total > 0 ? d.progress : nil)
                    .progressViewStyle(.linear)
                    .tint(d.status == "error" ? .red : d.status == "active" ? .accentColor : .gray)
                    .controlSize(.small)
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(d.status == "error" ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if d.status == "error" {
                rowButton("arrow.clockwise", "Reintentar") { store.retry(d) }
            } else {
                rowButton(d.status == "paused" ? "play.fill" : "pause.fill", d.status == "paused" ? "Reanudar" : "Pausar") { store.togglePause(d) }
            }
            rowButton("xmark", "Cancelar (los archivos parciales van a la Papelera)") { store.cancel(d) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu {
            if let uri = d.uri { Button("Copiar enlace") { copy(uri) } }
            Button("Abrir carpeta") { NSWorkspace.shared.open(URL(fileURLWithPath: d.dir)) }
        }
    }

    private var detail: String {
        if d.status == "error" { return d.errorMessage ?? "Error" }
        let size = d.total > 0 ? "\(Fmt.bytes(d.done)) de \(Fmt.bytes(d.total))" : Fmt.bytes(d.done)
        switch d.status {
        case "paused": return "En pausa · \(size)"
        case "waiting": return "En cola · \(size)"
        default:
            var parts = [size, Fmt.speed(d.speed)]
            if d.speed > 0 && d.total > d.done { parts.append("quedan \(Fmt.eta((d.total - d.done) / d.speed))") }
            if d.connections > 1 { parts.append("\(d.connections) conexiones") }
            return parts.joined(separator: " · ")
        }
    }
}

struct FinishedRow: View {
    let f: Finished
    @ObservedObject var store: Store

    private var exists: Bool { f.path.map { FileManager.default.fileExists(atPath: $0) } ?? false }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: Fmt.icon(name: f.name, path: f.path))
                .resizable().frame(width: 32, height: 32)
                .opacity(exists ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.name).lineLimit(1).truncationMode(.middle)
                Text(exists ? "\(Fmt.bytes(f.size)) · \(Fmt.date(f.date))" : "Archivo movido o eliminado")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if exists { rowButton("magnifyingglass", "Mostrar en Finder") { reveal() } }
            rowButton("xmark", "Quitar de la lista") { store.removeFromHistory(f) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if exists, let p = f.path { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }
        .contextMenu {
            if exists, let p = f.path {
                Button("Abrir") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                Button("Mostrar en Finder") { reveal() }
            }
            if let uri = f.uri { Button("Copiar enlace") { copy(uri) } }
            Divider()
            Button("Quitar de la lista") { store.removeFromHistory(f) }
            if exists { Button("Mover a la Papelera") { store.trash(f) } }
        }
    }

    private func reveal() {
        guard let p = f.path else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }
}

private func rowButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: symbol).frame(width: 18, height: 18) }
        .buttonStyle(.borderless)
        .help(help)
}

private func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}
