import AppKit
import ApplicationServices

/// Windows-taskbar behaviour: clicking the Dock icon of the app you're already using minimizes it.
final class DockClickMinimize {
    var enabled = true
    private let maximizer: AutoMaximizer
    private var monitor: Any?
    private let axQueue = DispatchQueue(label: "local.winmac.dockclick", qos: .userInteractive)

    init(maximizer: AutoMaximizer) { self.maximizer = maximizer }

    func start() {
        // Act on a quick click (down + up in place), not on mouse-down: holding the Dock icon opens its
        // menu (Quit, Options…), and minimizing at that point would get in the way of the menu.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            if event.type == .leftMouseDown {
                self.down = event.modifierFlags.contains(.control) ? nil : (loc, event.timestamp)
                return
            }
            guard let d = self.down else { return }
            self.down = nil
            guard event.timestamp - d.time < 0.35, hypot(loc.x - d.loc.x, loc.y - d.loc.y) < 6 else { return }
            self.handleClick(at: loc)
        }
    }

    private var down: (loc: NSPoint, time: TimeInterval)?

    private func handleClick(at cocoa: NSPoint) {
        guard enabled, AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular,
              let primary = NSScreen.screens.first else { return }

        // Cheap pre-check: the Dock lives at a screen edge, outside the usable area.
        let screen = NSScreen.screens.first(where: { NSMouseInRect(cocoa, $0.frame, false) }) ?? primary
        guard !screen.visibleFrame.contains(cocoa) || cocoa.y < screen.visibleFrame.minY + 120 else { return }

        let x = Float(cocoa.x), y = Float(primary.frame.height - cocoa.y)       // AX uses top-left origin
        let frontName = front.localizedName
        // The hit test asks the Dock process over IPC: do it off the main thread so clicks never stutter.
        axQueue.async { [weak self] in
            var element: AXUIElement?
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), x, y, &element) == .success,
                  let element else { return }

            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role)
            guard (role as? String) == "AXApplicationDockItem" else { return }

            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title)
            let name = title as? String
            guard name == frontName else { return }
            dlog("dock click on active app '\(name ?? "?")' -> minimize")

            // Already the front app: minimize its window (instead of doing nothing).
            DispatchQueue.main.async { self?.maximizer.minimizeFrontWindow() }
        }
    }
}
