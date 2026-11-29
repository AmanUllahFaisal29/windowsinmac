import AppKit
import ApplicationServices

/// Windows-taskbar behaviour: clicking the Dock icon of the app you're already using minimizes it.
final class DockClickMinimize {
    var enabled = true
    private let maximizer: AutoMaximizer
    private var monitor: Any?

    init(maximizer: AutoMaximizer) { self.maximizer = maximizer }

    func start() {
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleClick(at: NSEvent.mouseLocation)
        }
    }

    private func handleClick(at cocoa: NSPoint) {
        guard enabled, AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular,
              let primary = NSScreen.screens.first else { return }

        // Cheap pre-check: the Dock lives at a screen edge, outside the usable area.
        let screen = NSScreen.screens.first(where: { NSMouseInRect(cocoa, $0.frame, false) }) ?? primary
        guard !screen.visibleFrame.insetBy(dx: 0, dy: 0).contains(cocoa) || cocoa.y < screen.visibleFrame.minY + 120 else { return }

        var element: AXUIElement?
        let x = Float(cocoa.x), y = Float(primary.frame.height - cocoa.y)       // AX uses top-left origin
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), x, y, &element) == .success,
              let element else { return }

        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role)
        guard (role as? String) == "AXApplicationDockItem" else { return }

        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title)
        let name = title as? String
        dlog("dock click on '\(name ?? "?")', front app = '\(front.localizedName ?? "?")'")
        guard name == front.localizedName else { return }

        // Already the front app: minimize its window (instead of doing nothing).
        maximizer.minimizeFrontWindow()
    }
}
