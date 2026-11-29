import AppKit

/// A real menu-bar icon (same kind as Wi-Fi, battery, clock) that minimizes the front full-screen window.
/// Always present, so it is always there to click.
final class MinimizeButton {
    private var item: NSStatusItem?
    private let maximizer: AutoMaximizer

    init(maximizer: AutoMaximizer) { self.maximizer = maximizer }

    func start() {
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        it.button?.image = NSImage(systemSymbolName: "minus.rectangle", accessibilityDescription: "Minimize")
        it.button?.toolTip = "Minimize"
        it.button?.target = self
        it.button?.action = #selector(clicked)
        item = it
        // Test hook: post "local.winmac.minimize" with {bundle: "<bundle id>"} to minimize that app's window.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.winmac.minimize"), object: nil, queue: .main) { [weak self] n in
            if let id = n.userInfo?["bundle"] as? String { self?.maximizer.minimizeApp(bundleID: id) }

        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.winmac.space"), object: nil, queue: .main) { [weak self] n in
            self?.maximizer.switchSpace(left: (n.userInfo?["left"] as? Bool) ?? true)
        }
    }

    @objc private func clicked() { maximizer.minimizeFrontWindow() }
}
