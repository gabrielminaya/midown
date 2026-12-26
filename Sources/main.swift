import AppKit

if NativeHost.isInvocation(CommandLine.arguments) {
    NativeHost.run()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
