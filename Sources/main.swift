import Cocoa
import ServiceManagement

// MARK: - System metrics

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

    /// Returns (usedBytes, totalBytes). "Used" mirrors Activity Monitor's
    /// "Memory Used" figure: active + wired + compressed pages.
    func memoryUsage() -> (used: UInt64, total: UInt64) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)

        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, totalMemory) }

        let active     = UInt64(stats.active_count)
        let wired      = UInt64(stats.wire_count)
        let compressed = UInt64(stats.compressor_page_count)
        let used = (active + wired + compressed) * pageSize
        return (min(used, totalMemory), totalMemory)
    }
}

// MARK: - Per-process breakdown

struct ProcessInfoRow {
    let name: String
    let cpu: Double   // percent (can exceed 100 across cores)
    let mem: Double   // percent of physical RAM
}

/// Fetches the running process list via `ps`. Called only when the menu opens,
/// so it never runs on the 2-second refresh loop.
enum ProcessLister {
    static func snapshot() -> [ProcessInfoRow] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        // pid, %cpu, %mem, command — no headers.
        task.arguments = ["-axo", "%cpu=,%mem=,comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            return parse(text)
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
            rows.append(ProcessInfoRow(name: name, cpu: cpu, mem: mem))
        }
        return rows
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor = SystemMonitor()
    private var timer: Timer?

    private var cpuMenuItem: NSMenuItem!
    private var ramMenuItem: NSMenuItem!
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
        ramMenuItem = disabledItem("RAM: …")
        menu.addItem(cpuMenuItem)
        menu.addItem(ramMenuItem)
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

        menu.addItem(NSMenuItem(title: "Quit PulseBar",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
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
        let memPercent = mem.total > 0 ? Double(mem.used) / Double(mem.total) * 100 : 0

        statusItem.button?.attributedTitle = makeTitle(cpu: cpu, memPercent: memPercent)
        statusItem.button?.toolTip = String(format: "CPU %.0f%%  ·  RAM %.0f%%", cpu, memPercent)

        let usedGB  = Double(mem.used)  / 1_073_741_824
        let totalGB = Double(mem.total) / 1_073_741_824
        cpuMenuItem.title = String(format: "CPU: %.0f%%", cpu)
        ramMenuItem.title = String(format: "RAM: %.1f / %.0f GB  (%.0f%%)", usedGB, totalGB, memPercent)
    }

    /// Builds a compact "⚙ 12%  ▤ 61%" style title using SF Symbols, falling
    /// back to plain letters if the symbols aren't available.
    private func makeTitle(cpu: Double, memPercent: Double) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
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
        out.append(NSAttributedString(string: String(format: "%.0f%%   ", cpu), attributes: attrs))
        appendSymbol("memorychip", fallback: "M ")
        out.append(NSAttributedString(string: String(format: "%.0f%%", memPercent), attributes: attrs))
        return out
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
