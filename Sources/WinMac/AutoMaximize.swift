import AppKit
import ApplicationServices

/// Makes every new standard window fill the screen (like Windows), using the Accessibility API.
/// Logging happens off the main thread with one open file handle; the file is trimmed past 1 MB.
private let logQueue = DispatchQueue(label: "local.winmac.log", qos: .utility)
private let logPath = NSHomeDirectory() + "/Library/Logs/WinMac.log"
private var logHandle: FileHandle?
func dlog(_ m: String) {
    let line = "\(Date()) \(m)\n"
    logQueue.async {
        if logHandle == nil {
            if !FileManager.default.fileExists(atPath: logPath) { FileManager.default.createFile(atPath: logPath, contents: nil) }
            logHandle = FileHandle(forWritingAtPath: logPath)
        }
        guard let h = logHandle else { return }
        if h.seekToEndOfFile() > 1_000_000 { h.truncateFile(atOffset: 0) }
        h.write(Data(line.utf8))
    }
}

final class AutoMaximizer {
    var enabled = true
    var quitOnLastClose = true
    var slideAway = true     // full-screen "minimize" = slide to the desktop instead of exit full screen + minimize
    private var suppressUntil: [pid_t: Date] = [:]
    private let neverQuit: Set<String> = ["com.apple.finder"]
    private var observers: [pid_t: AXObserver] = [:]
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    func start() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        dlog("trusted=\(AXIsProcessTrustedWithOptions(opts))")
        // A busy or hung app must not freeze WinMac: cap every AX call at 0.5 s (default is 6 s).
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

        // Just after the Mac starts, macOS reopens Finder's last window: close it so you land on the desktop.
        if ProcessInfo.processInfo.systemUptime < 300 {
            startupUntil = Date().addingTimeInterval(30)
            for delay in [0.5, 2, 5, 10] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.closeStartupFinderWindows() }
            }
        }

        watchAll()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.watch(app)
            // The first window can appear before the observer is attached.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self?.maximizeAllWindows(of: app) }
        }
        // Clicking an app (Dock, Cmd+Tab, taskbar) brings it to the front: fill the screen then too.
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.maximizeFrontWindows(of: app) }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.observers[app.processIdentifier] = nil
        }
        // Picks up apps once Accessibility permission is granted.
        Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.watchAll() }
    }

    private var startupUntil = Date.distantPast
    private var inStartup: Bool { Date() < startupUntil }

    private func isFinder(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder"
    }

    private func closeWindow(_ window: AXUIElement) {
        var btn: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &btn) == .success, let btn {
            AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
        }
    }

    private func closeStartupFinderWindows() {
        guard inStartup, AXIsProcessTrusted(),
              let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(finder.processIdentifier),
                                            kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        let standard = windows.filter { string($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String }
        if !standard.isEmpty { dlog("startup: closing \(standard.count) Finder window(s)") }
        standard.forEach(closeWindow)
    }

    private func watchAll() {
        guard AXIsProcessTrusted() else { return }
        for app in NSWorkspace.shared.runningApplications { watch(app) }
    }

    private func watch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard app.activationPolicy == .regular, pid != ownPID, observers[pid] == nil else { return }

        let callback: AXObserverCallback = { observer, element, notification, refcon in
            guard let refcon else { return }
            let me = Unmanaged<AutoMaximizer>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            if name == kAXUIElementDestroyedNotification as String {
                me.windowDestroyed(observer: observer)
            } else if name == kAXWindowDeminiaturizedNotification as String {
                me.windowRestored(element)
            } else {
                me.watchDestroy(element, observer: observer)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { me.maximize(element) }
            }
        }
        var created: AXObserver?
        guard AXObserverCreate(pid, callback, &created) == .success, let obs = created else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let result = AXObserverAddNotification(
            obs, appElement, kAXWindowCreatedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque())
        dlog("watch \(app.localizedName ?? "?") -> \(result.rawValue)")
        guard result == .success else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
        var existing: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &existing) == .success,
           let windows = existing as? [AXUIElement] {
            windows.forEach { watchDestroy($0, observer: obs) }
        }
    }

    private func frontFocusedWindow() -> (pid: pid_t, window: AXUIElement)? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ownPID else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &value) == .success, let value {
                return (app.processIdentifier, value as! AXUIElement)
            }
        }
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
           let list = value as? [AXUIElement], let first = list.first {
            return (app.processIdentifier, first)
        }
        return nil
    }

    func frontWindowIsFullScreen() -> Bool {
        guard let f = frontFocusedWindow() else { return false }
        return bool(f.window, "AXFullScreen")
    }

    func minimizeFrontWindow() {
        guard let f = frontFocusedWindow() else { return }
        minimize(pid: f.pid, window: f.window)
    }

    /// For testing: minimize the main window of a given app, front or not.
    func minimizeApp(bundleID: String) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v {
                minimize(pid: app.processIdentifier, window: v as! AXUIElement); return
            }
        }
    }

    /// macOS cannot minimize a full-screen window, so: leave full screen, wait for the transition to finish,
    /// then minimize. The Dock icon brings it back (and it re-enters full screen on its own).
    /// Sends Ctrl+Left / Ctrl+Right, the macOS shortcuts for moving one Space.
    func switchSpace(left: Bool) {
        let key: CGKeyCode = left ? 0x7B : 0x7C
        let flags: CGEventFlags = [.maskControl, .maskSecondaryFn]
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: key, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
        dlog("switched space \(left ? "left" : "right")")
    }

    private struct SpaceInfo { let display: String; let current: Int; let ids: [Int]; let isDesktop: [Bool] }

    private static let mainConnection: Int32? =
        dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self)() }
    private static let copySpaces: (@convention(c) (Int32) -> Unmanaged<CFArray>)? =
        dlsym(skyLight, "SLSCopyManagedDisplaySpaces").map { unsafeBitCast($0, to: (@convention(c) (Int32) -> Unmanaged<CFArray>).self) }

    private func spaceInfo() -> SpaceInfo? {
        guard let cid = Self.mainConnection, let copy = Self.copySpaces,
              let displays = copy(cid).takeRetainedValue() as? [[String: Any]],
              let d = displays.first,
              let uuid = d["Display Identifier"] as? String,
              let cur = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int,
              let spaces = d["Spaces"] as? [[String: Any]] else { return nil }
        return SpaceInfo(display: uuid, current: cur,
                         ids: spaces.map { $0["ManagedSpaceID"] as? Int ?? -1 },
                         isDesktop: spaces.map { ($0["type"] as? Int) == 0 })
    }

    /// How many Spaces left (negative) or right (positive) the nearest regular desktop is from the current Space.
    private func stepsToNearestDesktop(_ info: SpaceInfo?) -> Int? {
        guard let info, let i = info.ids.firstIndex(of: info.current) else { return nil }
        var best: Int?
        for j in info.ids.indices where info.isDesktop[j] {
            if best == nil || abs(j - i) < abs(best! - i) { best = j }
        }
        return best.map { $0 - i }
    }

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let hotKeyEnabled: (@convention(c) (Int32) -> Bool)? =
        dlsym(skyLight, "CGSIsSymbolicHotKeyEnabled").map { unsafeBitCast($0, to: (@convention(c) (Int32) -> Bool).self) }
    private static let setHotKeyEnabled: (@convention(c) (Int32, Bool) -> Int32)? =
        dlsym(skyLight, "CGSSetSymbolicHotKeyEnabled").map { unsafeBitCast($0, to: (@convention(c) (Int32, Bool) -> Int32).self) }

    /// Plist values here may come back as numbers or strings.
    private static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    /// The "Switch to Desktop N" shortcut (System Settings › Keyboard Shortcuts › Mission Control), if enabled.
    private func desktopHotKey(_ n: Int) -> (key: CGKeyCode, flags: CGEventFlags)? {
        guard (1...16).contains(n),
              let all = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
                  .dictionary(forKey: "AppleSymbolicHotKeys"),
              let entry = all[String(117 + n)] as? [String: Any],
              Self.int(entry["enabled"]) == 1,
              let raw = (entry["value"] as? [String: Any])?["parameters"] as? [Any], raw.count >= 3
        else { return nil }
        let params = raw.map { Self.int($0) ?? 0 }
        return (CGKeyCode(params[1]), CGEventFlags(rawValue: UInt64(params[2])))
    }

    /// Slide to the nearest desktop with the native Space animation.
    private func slideToDesktop(_ info: SpaceInfo) {
        guard let steps = stepsToNearestDesktop(info), steps != 0 else { return }
        // Jump straight there with the "Switch to Desktop N" shortcut, so the other
        // full-screen apps in between don't flash past.
        if let i = info.ids.firstIndex(of: info.current) {
            let target = i + steps
            let n = info.isDesktop[0...target].filter { $0 }.count
            if let hk = desktopHotKey(n) {
                // The window server can have the shortcut off even when the prefs say on:
                // turn it on just for this press, then restore it.
                let id = Int32(117 + n)
                let wasOn = Self.hotKeyEnabled?(id) ?? true
                if !wasOn { _ = Self.setHotKeyEnabled?(id, true) }
                postHotKey(hk.key, flags: hk.flags)
                if !wasOn {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { _ = Self.setHotKeyEnabled?(id, false) }
                }
                dlog("jump to desktop \(n) (shortcut was \(wasOn ? "on" : "off"))")
                // If macOS ignored the shortcut, fall back to stepping so minimize never does nothing.
                let before = info.current
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self, self.spaceInfo()?.current == before else { return }
                    dlog("desktop shortcut ignored, stepping instead")
                    self.stepToDesktop(steps)
                }
                return
            }
        }
        stepToDesktop(steps)
    }

    /// Presses the modifier keys for real around the key, as system shortcuts expect.
    private func postHotKey(_ key: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        let mods: [(CGEventFlags, CGKeyCode)] = [(.maskControl, 0x3B), (.maskAlternate, 0x3A),
                                                 (.maskShift, 0x38), (.maskCommand, 0x37)]
        let held = mods.filter { flags.contains($0.0) }
        var cur: CGEventFlags = []
        for (f, code) in held {
            cur.insert(f)
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true); e?.flags = cur
            e?.post(tap: .cghidEventTap)
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down); e?.flags = cur
            e?.post(tap: .cghidEventTap)
        }
        for (f, code) in held.reversed() {
            cur.remove(f)
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false); e?.flags = cur
            e?.post(tap: .cghidEventTap)
        }
    }

    private func stepToDesktop(_ steps: Int) {
        for n in 0..<abs(steps) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 * Double(n)) { self.switchSpace(left: steps < 0) }
        }
    }

    private func minimize(pid: pid_t, window: AXUIElement) {
        if slideAway, bool(window, "AXFullScreen"), let info = spaceInfo(), stepsToNearestDesktop(info) != nil {
            // One native slide to the desktop; the app stays full screen and returns from its Dock icon.
            slideToDesktop(info)
            return
        }
        suppressUntil[pid] = Date().addingTimeInterval(6)
        let started = Date()
        if bool(window, "AXFullScreen") {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
        }
        // Keep asking to minimize while macOS is still leaving full screen; the first request it accepts
        // wins, so there is no fixed waiting time on top of the system animation.
        var tick = 0
        func attempt() {
            tick += 1
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            if tick % 3 == 0 {      // some apps (Teams) need their own yellow button pressed
                var btn: CFTypeRef?
                if AXUIElementCopyAttributeValue(window, kAXMinimizeButtonAttribute as CFString, &btn) == .success, let btn {
                    AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                if self.bool(window, kAXMinimizedAttribute) {
                    dlog("minimized after \(Int(Date().timeIntervalSince(started) * 1000)) ms (\(tick) tries)")
                } else if tick < 40 {
                    attempt()
                }
            }
        }
        attempt()
    }

    fileprivate func watchDestroy(_ window: AXUIElement, observer: AXObserver) {
        guard string(window, kAXSubroleAttribute) == kAXStandardWindowSubrole as String else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(observer, window, kAXUIElementDestroyedNotification as CFString, me)
        AXObserverAddNotification(observer, window, kAXWindowDeminiaturizedNotification as CFString, me)
    }

    /// A minimized window was restored from the Dock: go straight back to full screen like every other window.
    fileprivate func windowRestored(_ window: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)
        suppressUntil[pid] = nil
        dlog("window restored -> full screen")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.maximize(window) }
    }

    /// A window was closed: if the app has no windows left, quit it (Windows behaviour).
    fileprivate func windowDestroyed(observer: AXObserver) {
        guard quitOnLastClose, let pid = observers.first(where: { CFEqual($0.value, observer) })?.key else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.quitOnLastClose,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, !app.isTerminated,
                  !self.neverQuit.contains(app.bundleIdentifier ?? "") else { return }
            let appElement = AXUIElementCreateApplication(pid)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { return }
            let remaining = windows.filter { self.string($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String }
            dlog("window closed in \(app.localizedName ?? "?"): \(remaining.count) left")
            if remaining.isEmpty { app.terminate() }   // polite quit: unsaved-changes prompts still appear
        }
    }

    private func maximizeFrontWindows(of app: NSRunningApplication) {
        guard enabled, AXIsProcessTrusted(), app.processIdentifier != ownPID, app.activationPolicy == .regular else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var done: [AXUIElement] = []    // focused and main window are usually the same one
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &value) == .success, let value {
                let w = value as! AXUIElement
                guard !done.contains(where: { CFEqual($0, w) }) else { continue }
                done.append(w)
                maximize(w)
            }
        }
    }

    private func maximizeAllWindows(of app: NSRunningApplication) {
        guard AXIsProcessTrusted() else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        windows.forEach { maximize($0) }
    }

    private func string(_ element: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func bool(_ element: AXUIElement, _ attr: String) -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success else { return false }
        return (v as? Bool) ?? false
    }

    private func maximize(_ window: AXUIElement) {
        var wpid: pid_t = 0
        AXUIElementGetPid(window, &wpid)
        if let until = suppressUntil[wpid], until > Date() { return }
        guard enabled else { return }
        guard string(window, kAXSubroleAttribute) == kAXStandardWindowSubrole as String else { return }  // skip dialogs, sheets, popovers
        if inStartup, isFinder(wpid) {     // a Finder window restored at login: close it, stay on the desktop
            dlog("startup: closing restored Finder window")
            closeWindow(window)
            return
        }
        guard !bool(window, kAXMinimizedAttribute), !bool(window, "AXFullScreen") else { return }

        // Preferred: real macOS full screen, same as clicking the green button.
        var fsSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(window, "AXFullScreen" as CFString, &fsSettable) == .success, fsSettable.boolValue {
            let r = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanTrue)
            if r != .success { dlog("fullscreen set failed -> \(r.rawValue)") }
            return
        }

        // Fallback for windows without a full-screen button: fill the usable screen area.
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success,
              settable.boolValue else { return }

        // Pick the screen the window is on.
        var posRef: CFTypeRef?
        var current = CGPoint.zero
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
           let posRef { AXValueGetValue(posRef as! AXValue, .cgPoint, &current) }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let screen = NSScreen.screens.first { s in
            let axFrame = CGRect(x: s.frame.minX, y: primaryHeight - s.frame.maxY,
                                 width: s.frame.width, height: s.frame.height)
            return axFrame.contains(CGPoint(x: current.x + 1, y: current.y + 1))
        } ?? NSScreen.main ?? NSScreen.screens[0]

        let v = screen.visibleFrame   // excludes menu bar and Dock
        var origin = CGPoint(x: v.minX, y: primaryHeight - v.maxY)
        var size = CGSize(width: v.width, height: v.height)
        guard let posValue = AXValueCreate(.cgPoint, &origin),
              let sizeValue = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
    }
}
