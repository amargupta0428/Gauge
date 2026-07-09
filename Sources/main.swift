import Cocoa
import ServiceManagement

// MARK: - System metrics

/// The kernel's own memory-pressure verdict — a truer "are we in trouble"
/// signal than percent-used, since it reflects actual compression/swapping.
enum MemoryPressure: Int {
    case normal = 1, warning = 2, critical = 4

    var label: String {
        switch self {
        case .normal:   return "Normal"
        case .warning:  return "Elevated"
        case .critical: return "Critical"
        }
    }

    /// Menu-bar tint, or nil to keep the default adaptive color when all is well.
    var tint: NSColor? {
        switch self {
        case .normal:   return nil
        case .warning:  return .systemOrange
        case .critical: return .systemRed
        }
    }
}

/// Reads live CPU and memory usage straight from the Mach kernel — no shelling
/// out to `top`, no polling `ps`. Cheap enough to run every couple seconds.
final class SystemMonitor {

    /// Previous cumulative CPU ticks, so we can measure usage *between* samples.
    private var previousCPUTicks: (used: UInt64, total: UInt64)?
    private let pageSize: UInt64
    let totalMemory: UInt64

    init() {
        var size = vm_size_t()
        host_page_size(mach_host_self(), &size)
        pageSize = UInt64(size)
        totalMemory = ProcessInfo.processInfo.physicalMemory
    }

    /// Overall CPU busy percentage (0...100) across all cores, computed from the
    /// delta in kernel tick counters since the last call.
    func cpuUsage() -> Double {
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var load = host_cpu_load_info_data_t()

        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        // cpu_ticks is (USER, SYSTEM, IDLE, NICE)
        let user   = UInt64(load.cpu_ticks.0)
        let system = UInt64(load.cpu_ticks.1)
        let idle   = UInt64(load.cpu_ticks.2)
        let nice   = UInt64(load.cpu_ticks.3)

        let used  = user + system + nice
        let total = used + idle

        defer { previousCPUTicks = (used, total) }
        guard let prev = previousCPUTicks else { return 0 } // first sample = baseline

        let deltaUsed  = Double(used  &- prev.used)
        let deltaTotal = Double(total &- prev.total)
        guard deltaTotal > 0 else { return 0 }
        return min(100, max(0, deltaUsed / deltaTotal * 100))
    }

    /// Full memory picture. `used` mirrors Activity Monitor's "Memory Used"
    /// (app + wired + compressed), and those three sum back to it exactly so the
    /// breakdown genuinely accounts for every byte — unlike a per-process list.
    struct MemoryStats {
        let total: UInt64
        let app: UInt64        // active pages (Activity Monitor "App Memory")
        let wired: UInt64      // kernel / drivers, non-pageable
        let compressed: UInt64 // squeezed pages
        let cached: UInt64     // file-backed cache — reclaimable, ~available
        let swap: UInt64       // on-disk swap in use
        let pressure: MemoryPressure
        var used: UInt64 { app + wired + compressed }
        var usedPercent: Double { total > 0 ? Double(used) / Double(total) * 100 : 0 }
    }

    func memoryUsage() -> MemoryStats {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)

        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return MemoryStats(total: totalMemory, app: 0, wired: 0, compressed: 0,
                               cached: 0, swap: 0, pressure: .normal)
        }

        let app        = UInt64(stats.active_count) * pageSize
        let wired      = UInt64(stats.wire_count) * pageSize
        let compressed = UInt64(stats.compressor_page_count) * pageSize
        let cached     = UInt64(stats.external_page_count) * pageSize
        return MemoryStats(total: totalMemory, app: app, wired: wired, compressed: compressed,
                           cached: cached, swap: swapUsed(), pressure: memoryPressure())
    }

    /// Bytes of swap currently in use, via the `vm.swapusage` sysctl.
    private func swapUsed() -> UInt64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.stride
        return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? usage.xsu_used : 0
    }

    /// The kernel's current memory-pressure level.
    private func memoryPressure() -> MemoryPressure {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.stride
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return MemoryPressure(rawValue: Int(level)) ?? .normal
    }

    /// Number of logical CPU cores.
    var coreCount: Int { ProcessInfo.processInfo.processorCount }

    /// The classic 1 / 5 / 15-minute load averages (runnable threads).
    func loadAverage() -> (Double, Double, Double) {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        return (loads[0], loads[1], loads[2])
    }
}

// MARK: - Per-process breakdown

struct ProcessInfoRow {
    let name: String
    let cpu: Double   // percent (can exceed 100 across cores)
    let mem: Double   // percent of physical RAM
}

/// Fetches the running process list via `ps` and aggregates it by app. Called
/// only when the menu opens, so it never runs on the 2-second refresh loop.
enum ProcessLister {
    static func snapshot() -> [ProcessInfoRow] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        // %cpu, %mem, command — no headers.
        task.arguments = ["-axo", "%cpu=,%mem=,comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            return aggregate(parse(text))
        } catch {
            return []
        }
    }

    private static func parse(_ text: String) -> [ProcessInfoRow] {
        var rows: [ProcessInfoRow] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // First two whitespace-delimited fields are %cpu and %mem; the rest
            // (which may contain spaces / a full path) is the command.
            let parts = trimmed.split(separator: " ", maxSplits: 2,
                                      omittingEmptySubsequences: true)
            guard parts.count == 3,
                  let cpu = Double(parts[0]),
                  let mem = Double(parts[1]) else { continue }
            let name = URL(fileURLWithPath: String(parts[2])).lastPathComponent
            // `ps` reports %cpu per-core (100% = one full core). Normalize by the
            // core count so the list matches the menu bar's whole-machine scale.
            let cpuOfMachine = cpu / Double(max(1, ProcessInfo.processInfo.processorCount))
            rows.append(ProcessInfoRow(name: appName(for: name), cpu: cpuOfMachine, mem: mem))
        }
        return rows
    }

    /// Collapses helper/renderer processes and repeated instances under one app
    /// name, so a multi-process app (Chrome, the Claude desktop app, several
    /// `claude` CLI sessions) shows as a single combined row.
    private static func aggregate(_ rows: [ProcessInfoRow]) -> [ProcessInfoRow] {
        var totals: [String: (cpu: Double, mem: Double)] = [:]
        for row in rows {
            var t = totals[row.name] ?? (0, 0)
            t.cpu += row.cpu
            t.mem += row.mem
            totals[row.name] = t
        }
        return totals.map { ProcessInfoRow(name: $0.key, cpu: $0.value.cpu, mem: $0.value.mem) }
    }

    /// Normalizes a process name to its owning app by trimming the Electron/
    /// Chromium helper suffixes, e.g. "Claude Helper (Renderer)" -> "Claude".
    private static func appName(for raw: String) -> String {
        // Distinguish the Claude Code CLI (lowercase `claude`, run in a terminal)
        // from the Claude desktop app (`Claude`).
        if raw == "claude" { return "Claude Code" }
        var name = raw
        for suffix in [" (Renderer)", " (GPU)", " (Plugin)", " (Cache)"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        if name.hasSuffix(" Helper") {
            name = String(name.dropLast(" Helper".count))
        }
        return name
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor = SystemMonitor()
    private var timer: Timer?

    private var cpuMenuItem: NSMenuItem!
    private var cpuDetailItem: NSMenuItem!
    private var ramMenuItem: NSMenuItem!
    private var ramBreakdownItem: NSMenuItem!
    private var pressureItem: NSMenuItem!
    private var launchItem: NSMenuItem!
    private var cpuRows: [NSMenuItem] = []
    private var memRows: [NSMenuItem] = []

    private let topCount = 5

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "…"
        buildMenu()

        _ = monitor.cpuUsage() // prime the CPU baseline so the first reading is real

        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.update() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        update()
    }

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        cpuMenuItem = disabledItem("CPU: …")
        cpuDetailItem = disabledItem("")
        ramMenuItem = disabledItem("RAM: …")
        ramBreakdownItem = disabledItem("")
        pressureItem = disabledItem("")
        menu.addItem(cpuMenuItem)
        menu.addItem(cpuDetailItem)
        menu.addItem(ramMenuItem)
        menu.addItem(ramBreakdownItem)
        menu.addItem(pressureItem)

        // Hover any detail row to reveal what its terms mean.
        cpuDetailItem.submenu = definitionSubmenu([
            ("Cores", "Logical CPU cores available to run work."),
            ("Load", "Avg threads wanting to run over 1/5/15 min. Above the core count = tasks queuing."),
            ("Thermal", "How hot the Mac is. Serious/Critical means macOS is throttling the CPU."),
        ])
        cpuDetailItem.isEnabled = true
        ramBreakdownItem.submenu = definitionSubmenu([
            ("App", "RAM apps are actively using for their working data."),
            ("Wired", "Locked memory the kernel and drivers can't page out."),
            ("Compressed", "Inactive data macOS zipped in place to save room."),
        ])
        ramBreakdownItem.isEnabled = true
        pressureItem.submenu = definitionSubmenu([
            ("Pressure", "The kernel's verdict on memory strain. Elevated/Critical = struggling."),
            ("Cached", "Disk files kept in RAM for speed. Reclaimable, so effectively available."),
            ("Swap", "Data pushed out to disk when RAM ran out. Slow — high swap means pressure."),
        ])
        pressureItem.isEnabled = true
        menu.addItem(.separator())

        menu.addItem(sectionHeader("Top by CPU"))
        for _ in 0..<topCount {
            let item = disabledItem("—")
            cpuRows.append(item)
            menu.addItem(item)
        }
        menu.addItem(.separator())

        menu.addItem(sectionHeader("Top by Memory"))
        for _ in 0..<topCount {
            let item = disabledItem("—")
            memRows.append(item)
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let activityItem = NSMenuItem(title: "Open Activity Monitor",
                                      action: #selector(openActivityMonitor),
                                      keyEquivalent: "")
        activityItem.target = self
        menu.addItem(activityItem)

        launchItem = NSMenuItem(title: "Launch at Login",
                                action: #selector(toggleLaunchAtLogin),
                                keyEquivalent: "")
        launchItem.target = self
        launchItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit Gauge",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// A hover-to-reveal submenu of plain-English definitions. Hovering the row
    /// opens it; each entry reads "Term — meaning".
    private func definitionSubmenu(_ entries: [(term: String, meaning: String)]) -> NSMenu {
        let submenu = NSMenu()
        for entry in entries {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            let text = NSMutableAttributedString(
                string: entry.term, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)])
            text.append(NSAttributedString(
                string: "  —  \(entry.meaning)",
                attributes: [.font: NSFont.systemFont(ofSize: 11),
                             .foregroundColor: NSColor.secondaryLabelColor]))
            item.attributedTitle = text
            item.isEnabled = false
            submenu.addItem(item)
        }
        return submenu
    }

    private func secondaryText(_ title: String) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                         .foregroundColor: NSColor.secondaryLabelColor])
        return item
    }

    // Refresh the process breakdown right before the menu is shown, so the `ps`
    // call happens on demand rather than on the 2-second loop.
    func menuWillOpen(_ menu: NSMenu) {
        update() // freshen the CPU/RAM summary too
        let procs = ProcessLister.snapshot()
        let totalGB = Double(monitor.totalMemory) / 1_073_741_824

        let byCPU = procs.sorted { $0.cpu > $1.cpu }.prefix(topCount)
        fill(cpuRows, with: byCPU.map { ($0.name, String(format: "%.0f%%", $0.cpu)) })

        let byMem = procs.sorted { $0.mem > $1.mem }.prefix(topCount)
        fill(memRows, with: byMem.map {
            ($0.name, String(format: "%.1f GB", $0.mem / 100 * totalGB))
        })
    }

    private func fill(_ rows: [NSMenuItem], with values: [(String, String)]) {
        for (index, item) in rows.enumerated() {
            if index < values.count {
                let (name, value) = values[index]
                let shortName = name.count > 22 ? String(name.prefix(21)) + "…" : name
                item.title = "\(shortName)  —  \(value)"
                item.isHidden = false
            } else {
                item.isHidden = true
            }
        }
    }

    @objc private func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                launchItem.state = .off
            } else {
                try SMAppService.mainApp.register()
                launchItem.state = .on
            }
        } catch {
            NSLog("PulseBar: launch-at-login toggle failed: \(error)")
        }
    }

    private func update() {
        let cpu = monitor.cpuUsage()
        let mem = monitor.memoryUsage()
        let load = monitor.loadAverage()
        let thermal = thermalInfo()

        statusItem.button?.attributedTitle = makeTitle(cpu: cpu, memPercent: mem.usedPercent,
                                                       cpuTint: thermal.tint,
                                                       ramTint: mem.pressure.tint)
        statusItem.button?.toolTip = String(format: "CPU %.0f%% (thermal %@)  ·  RAM %.0f%% (pressure %@)",
                                            cpu, thermal.label, mem.usedPercent, mem.pressure.label)

        func gb(_ bytes: UInt64) -> Double { Double(bytes) / 1_073_741_824 }

        cpuMenuItem.title = String(format: "CPU: %.0f%%", cpu)
        cpuDetailItem.attributedTitle = secondaryText(String(
            format: "%d cores · load 1m %.2f · 5m %.2f · 15m %.2f · Thermal: %@",
            monitor.coreCount, load.0, load.1, load.2, thermal.label))
        ramMenuItem.title = String(format: "RAM: %.1f / %.0f GB  (%.0f%%)",
                                   gb(mem.used), gb(mem.total), mem.usedPercent)
        ramBreakdownItem.attributedTitle = secondaryText(String(
            format: "App %.1f GB · Wired %.1f GB · Compressed %.1f GB",
            gb(mem.app), gb(mem.wired), gb(mem.compressed)))
        pressureItem.attributedTitle = NSAttributedString(
            string: String(format: "Memory pressure: %@ · Cached %.1f GB free · Swap %.1f GB",
                           mem.pressure.label, gb(mem.cached), gb(mem.swap)),
            attributes: [.font: NSFont.systemFont(ofSize: 11),
                         .foregroundColor: mem.pressure.tint ?? NSColor.secondaryLabelColor])
    }

    /// CPU's closest analog to memory pressure: the thermal state, which is what
    /// actually throttles the cores when the Mac gets hot.
    private func thermalInfo() -> (label: String, tint: NSColor?) {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:    return ("Nominal", nil)
        case .fair:       return ("Fair", nil)
        case .serious:    return ("Serious", .systemOrange)
        case .critical:   return ("Critical", .systemRed)
        @unknown default: return ("Nominal", nil)
        }
    }

    /// Builds a compact "⚙ 12%  ▤ 61%" style title using SF Symbols, falling
    /// back to plain letters if the symbols aren't available.
    private func makeTitle(cpu: Double, memPercent: Double,
                           cpuTint: NSColor?, ramTint: NSColor?) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var cpuAttrs = attrs
        if let cpuTint { cpuAttrs[.foregroundColor] = cpuTint }
        var ramAttrs = attrs
        if let ramTint { ramAttrs[.foregroundColor] = ramTint }
        let out = NSMutableAttributedString()

        func appendSymbol(_ name: String, fallback: String) {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                image.isTemplate = true // tints correctly in light/dark menu bars
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = CGRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                           width: image.size.width, height: image.size.height)
                out.append(NSAttributedString(attachment: attachment))
                out.append(NSAttributedString(string: " ", attributes: attrs))
            } else {
                out.append(NSAttributedString(string: fallback, attributes: attrs))
            }
        }

        appendSymbol("cpu", fallback: "C ")
        out.append(NSAttributedString(string: String(format: "%.0f%%   ", cpu), attributes: cpuAttrs))
        appendSymbol("memorychip", fallback: "M ")
        out.append(NSAttributedString(string: String(format: "%.0f%%", memPercent), attributes: ramAttrs))
        return out
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
