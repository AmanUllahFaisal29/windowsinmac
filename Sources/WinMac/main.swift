import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let maximizer = AutoMaximizer()
    private lazy var minimizeButton = MinimizeButton(maximizer: maximizer)
    private lazy var dockClick = DockClickMinimize(maximizer: maximizer)

    func applicationDidFinishLaunching(_ notification: Notification) {
        maximizer.start()
        minimizeButton.start()
        dockClick.start()
        buildStatusItem()
    }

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
        let slideToggle = menu.addItem(withTitle: "Full screen minimize: slide to desktop", action: #selector(toggleSlide(_:)), keyEquivalent: "")
        slideToggle.target = self
        slideToggle.state = .on
        let dockToggle = menu.addItem(withTitle: "Dock icon click minimizes active app", action: #selector(toggleDock(_:)), keyEquivalent: "")
        dockToggle.target = self
        dockToggle.state = .on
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
    @objc private func toggleDock(_ sender: NSMenuItem) {
        dockClick.enabled.toggle()
        sender.state = dockClick.enabled ? .on : .off
    }
    @objc private func toggleSlide(_ sender: NSMenuItem) {
        maximizer.slideAway.toggle()
        sender.state = maximizer.slideAway ? .on : .off
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon; lives in the menu bar
let delegate = AppDelegate()
app.delegate = delegate
app.run()
