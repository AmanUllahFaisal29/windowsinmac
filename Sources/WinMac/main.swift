import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let maximizer = AutoMaximizer()
    private let clipboardNotch = ClipboardNotch()
    private let batteryHealth = BatteryHealth()

    func applicationDidFinishLaunching(_ notification: Notification) {
        maximizer.start()
        clipboardNotch.start()
        batteryHealth.start()
        buildStatusItem()
    }

    func applicationWillTerminate(_ notification: Notification) { clipboardNotch.flush() }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "WinMac")
        let menu = NSMenu()
        let toggle = menu.addItem(withTitle: "Open windows in full screen", action: #selector(toggleMaximize(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = .on
        let quitToggle = menu.addItem(withTitle: "Quit app when last window closes", action: #selector(toggleQuit(_:)), keyEquivalent: "")
        quitToggle.target = self
        quitToggle.state = .on
        let clipToggle = menu.addItem(withTitle: "Clipboard history tab on the right edge", action: #selector(toggleClipboard(_:)), keyEquivalent: "")
        clipToggle.target = self
        clipToggle.state = .on
        let batteryToggle = menu.addItem(withTitle: "Battery health in the menu bar", action: #selector(toggleBattery(_:)), keyEquivalent: "")
        batteryToggle.target = self
        batteryToggle.state = batteryHealth.enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit WinMac", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleMaximize(_ sender: NSMenuItem) {
        maximizer.enabled.toggle()
        sender.state = maximizer.enabled ? .on : .off
    }
    @objc private func toggleQuit(_ sender: NSMenuItem) {
        maximizer.quitOnLastClose.toggle()
        sender.state = maximizer.quitOnLastClose ? .on : .off
    }
    @objc private func toggleClipboard(_ sender: NSMenuItem) {
        clipboardNotch.enabled.toggle()
        sender.state = clipboardNotch.enabled ? .on : .off
    }
    @objc private func toggleBattery(_ sender: NSMenuItem) {
        batteryHealth.enabled.toggle()
        sender.state = batteryHealth.enabled ? .on : .off
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon; lives in the menu bar
let delegate = AppDelegate()
app.delegate = delegate
app.run()
