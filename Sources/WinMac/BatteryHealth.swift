import AppKit
import IOKit
import SQLite3

struct BatteryReading {
    let health: Double      // %, same figure as "Maximum Capacity" in System Settings
    let condition: String?
    let fullCharge: Int     // mAh
    let design: Int         // mAh
    let cycles: Int

    /// nil on Macs without a battery. Runs system_profiler (~0.1 s), so call it off the main thread.
    static func current() -> BatteryReading? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func int(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
        }
        guard let full = int("NominalChargeCapacity") ?? int("AppleRawMaxCapacity"),
              let design = int("DesignCapacity"), full > 0, design > 0,
              let cycles = int("CycleCount") else { return nil }

        // The raw capacity swings by a few percent within a day; Apple's own figure is smoothed. Intel Macs don't report one.
        let info = profilerHealth()
        let official = (info?["sppower_battery_health_maximum_capacity"] as? String)
            .flatMap { Double($0.filter(\.isNumber)) }
        return BatteryReading(health: official ?? min(100, Double(full) / Double(design) * 100),
                              condition: info?["sppower_battery_health"] as? String,
                              fullCharge: full, design: design, cycles: cycles)
    }

    private static func profilerHealth() -> [String: Any]? {
        guard let data = run("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPPowerDataType"] as? [[String: Any]] else { return nil }
        return sections.lazy.compactMap { $0["sppower_battery_health_info"] as? [String: Any] }.first
    }
}

private func run(_ tool: String, _ arguments: [String]) -> Data? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0 ? data : nil
}

/// Day ("yyyy-MM-dd") -> [health %, cycle count].
typealias BatteryDays = [String: [Double]]

/// Past readings from macOS's power log, which keeps roughly the last two weeks. The format is
/// undocumented, so anything unexpected just yields no readings.
enum PowerLog {
    private static let folder = URL(fileURLWithPath: "/var/db/powerlog/Library/BatteryLife")

    static func days(includingArchives: Bool) -> BatteryDays {
        var days: BatteryDays = [:]
        if includingArchives {
            let archives = (try? FileManager.default.contentsOfDirectory(
                at: folder.appendingPathComponent("Archives"), includingPropertiesForKeys: nil)) ?? []
            for archive in archives.sorted(by: { $0.path < $1.path }) where archive.pathExtension == "gz" {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent("winmac-\(UUID().uuidString).db")
                defer { try? FileManager.default.removeItem(at: copy) }
                guard let data = run("/usr/bin/gunzip", ["-c", archive.path]),
                      (try? data.write(to: copy)) != nil else { continue }
                days.merge(read(copy, immutable: true)) { $1 }
            }
        }
        return days.merging(read(folder.appendingPathComponent("CurrentPowerlog.PLSQL"))) { $1 }
    }

    /// immutable: needed for unpacked archives, which are in WAL mode but come without their WAL files.
    private static func read(_ file: URL, immutable: Bool = false) -> BatteryDays {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.absoluteString + (immutable ? "?immutable=1" : ""), &db,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [:] }
        let sql = """
            SELECT date(timestamp, 'unixepoch', 'localtime'), MaximumCapacityPercent, CycleCount
            FROM PLBatteryAgent_EventNone_BatteryConfig
            WHERE MaximumCapacityPercent BETWEEN 1 AND 100 AND CycleCount IS NOT NULL ORDER BY timestamp
            """
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return [:] }
        var days: BatteryDays = [:]
        while sqlite3_step(query) == SQLITE_ROW {
            guard let day = sqlite3_column_text(query, 0) else { continue }
            days[String(cString: day)] = [sqlite3_column_double(query, 1), sqlite3_column_double(query, 2)]
        }
        return days
    }
}

/// Battery health % in the menu bar with a details menu, backed by one saved reading per day so the wear over time is visible.
final class BatteryHealth: NSObject, NSMenuDelegate {
    private static let historyKey = "batteryHistory"
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "local.winmac.battery", qos: .utility)
    private var timer: Timer?
    private var reading: BatteryReading?
    private var statusItem: NSStatusItem?
    /// Shows or hides the menu bar item (hidden by default, remembered); readings are recorded either way.
    var enabled: Bool {
        get { defaults.bool(forKey: "showBatteryHealth") }
        set {
            defaults.set(newValue, forKey: "showBatteryHealth")
            updateStatusItem()
        }
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    func start() {
        refresh()
        // Hourly, so every day the Mac is used gets a reading.
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private var history: BatteryDays {
        get { (defaults.dictionary(forKey: Self.historyKey) as? BatteryDays ?? [:]).filter { $0.value.count == 2 } }
        set { defaults.set(newValue, forKey: Self.historyKey) }
    }

    private var points: [BatteryPoint] {
        history.sorted { $0.key < $1.key }.compactMap { day, value in
            Self.dayFormat.date(from: day).map { BatteryPoint(date: $0, health: value[0], cycles: Int(value[1])) }
        }
    }

    private func refresh() {
        let firstRun = history.isEmpty
        queue.async { [weak self] in
            guard let reading = BatteryReading.current() else { return }
            let logged = PowerLog.days(includingArchives: firstRun)
            DispatchQueue.main.async { self?.record(reading, logged: logged) }
        }
    }

    private func record(_ reading: BatteryReading, logged: BatteryDays) {
        // The log only fills days WinMac has no reading of its own for; today's latest reading wins.
        var days = history.merging(logged) { saved, _ in saved }
        days[Self.dayFormat.string(from: Date())] = [reading.health, Double(reading.cycles)]
        history = days
        self.reading = reading
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard enabled, let reading else {   // no reading: a Mac without a battery
            statusItem.map(NSStatusBar.system.removeStatusItem)
            statusItem = nil
            return
        }
        let item = statusItem ?? makeStatusItem()
        statusItem = item
        item.button?.title = percent(reading.health)
        item.button?.toolTip = "Battery health: \(percent(reading.health)), \(reading.cycles) cycles"
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // The heart tells it apart from the system's charge percentage.
        item.button?.image = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: "Battery health")
        item.button?.imagePosition = .imageLeading
        item.button?.font = .menuBarFont(ofSize: 12)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let reading else { return }
        // Left enabled (they do nothing) because macOS dims disabled items until they are hard to read.
        func add(_ line: String) { menu.addItem(withTitle: line, action: nil, keyEquivalent: "") }

        let graph = NSMenuItem()
        graph.view = BatteryGraphView(points: points)
        menu.addItem(graph)
        menu.addItem(.separator())
        if reading.health < 80 { add("Below 80%: consider a battery service") }
        if let condition = reading.condition { add("Condition: \(condition)") }
        add("Full charge now: \(reading.fullCharge) of \(reading.design) mAh")
        add("Cycles: \(reading.cycles)")
    }

    private func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
}
