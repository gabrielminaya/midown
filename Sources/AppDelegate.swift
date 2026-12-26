import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate, AppActions {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var store: Store!
    private var confirmCenter: ConfirmCenter?
    private var lastTitle = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { setUp() }
    }

    @MainActor private func setUp() {
        store = Store()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover)
        }
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: ContentView(store: store, actions: self))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        store.onUpdate = { [weak self] in self?.updateButton() }
        updateButton()
        store.start()
        confirmCenter = ConfirmCenter(store: store)

        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        NativeHost.installManifests()
        firstRunSetup()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { store.shutdown() }
    }

    /// Opening MiDown again (Spotlight, Finder) shows the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return false
    }

    // MARK: - Status item

    @MainActor private func updateButton() {
        guard let button = statusItem.button else { return }
        let active = store.downSpeed > 0
        let symbol = store.engineError != nil ? "exclamationmark.arrow.circlepath"
            : active ? "arrow.down.circle.fill"
            : store.hasRunning ? "arrow.down.circle.dotted" : "arrow.down.circle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "MiDown")
        image?.isTemplate = true
        if button.image?.name() != symbol { image?.setName(symbol); button.image = image }
        let title = active ? " " + Fmt.speed(store.downSpeed) : ""
        if title != lastTitle { button.title = title; lastTitle = title }
    }

    @objc private func togglePopover() {
        popover.isShown ? popover.performClose(nil) : showPopover()
    }

    private func showPopover() {
        guard let button = statusItem.button, !popover.isShown else { return }
        NotificationCenter.default.post(name: .popoverWillShow, object: nil)
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() { popover.performClose(nil) }

    // MARK: - Actions from the popover

    func chooseDownloadFolder() {
        closePopover()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Usar esta carpeta"
        panel.directoryURL = URL(fileURLWithPath: AppSettings.shared.downloadDir)
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        MainActor.assumeIsolated { store.setDownloadDir(url.path) }
    }

    func installBrowserExtension() {
        closePopover()
        guard let source = Bundle.main.url(forResource: "extension", withExtension: nil) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: Paths.browserExtension)
        do {
            try fm.copyItem(at: source, to: Paths.browserExtension)
        } catch {
            NSApp.activate()
            NSAlert(error: error).runModal()
            return
        }
        NativeHost.installManifests()
        NSWorkspace.shared.activateFileViewerSelecting([Paths.browserExtension])

        let browser = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.brave.Browser")
        let page = browser != nil ? "brave://extensions" : "chrome://extensions"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(page, forType: .string)

        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Instalar la extensión de MiDown"
        alert.informativeText = """
        1. Abre \(page) (ya está copiado; pégalo en la barra de direcciones).
        2. Activa «Modo de desarrollador» arriba a la derecha.
        3. Pulsa «Cargar descomprimida» y elige la carpeta BrowserExtension que se abrió en Finder.

        Desde entonces las descargas del navegador irán a MiDown. Haz clic en el icono de la extensión para activarla o desactivarla.
        """
        alert.addButton(withTitle: "Abrir navegador")
        alert.addButton(withTitle: "Cerrar")
        if alert.runModal() == .alertFirstButtonReturn {
            if let browser { NSWorkspace.shared.openApplication(at: browser, configuration: .init()) }
        }
    }

    // MARK: - Notifications

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String,
           FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        completionHandler()
    }

    // MARK: - First run

    private func firstRunSetup() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "didFirstRunSetup") else { return }
        d.set(true, forKey: "didFirstRunSetup")
        try? SMAppService.mainApp.register()
    }
}
