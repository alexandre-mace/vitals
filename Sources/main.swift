// Vitals : CPU, mémoire et température du Mac dans un seul élément de la barre des menus, en
// remplacement de Stats qui en prenait trois. CPU et RAM sur deux lignes, la température du cœur
// le plus chaud à côté ; un clic donne le détail.
import AppKit
import IOKit
import ServiceManagement

let refreshInterval: TimeInterval = 2

// MARK: - Mesures

enum Metrics {
    private static var previousTicks: (used: UInt64, total: UInt64)?

    /// Charge CPU de tous les cœurs depuis la mesure précédente, de 0 à 1.
    static func cpuLoad() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let used = user + system + nice, total = used + idle
        defer { previousTicks = (used, total) }
        guard let previous = previousTicks, total > previous.total else { return nil }
        return Double(used - previous.used) / Double(total - previous.total)
    }

    /// Mémoire utilisée, calculée comme Stats (actives, inactives, câblées et compressées, moins ce
    /// que le système peut reprendre tout de suite).
    static func memory() -> (used: Double, total: Double)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = Double(stats.active_count) + Double(stats.inactive_count) + Double(stats.speculative_count)
            + Double(stats.wire_count) + Double(stats.compressor_page_count)
            - Double(stats.purgeable_count) - Double(stats.external_page_count)
        return (pages * Double(vm_kernel_page_size), Double(ProcessInfo.processInfo.physicalMemory))
    }
}

/// Lecture des capteurs par AppleSMC, comme Stats : sans droits administrateur, mais par une
/// interface qu'Apple ne documente pas.
final class SMC {
    // SMCKeyData_t, 80 octets : les octets de remplissage sont explicites, Swift ne les ajoute pas
    // à l'intérieur d'une structure imbriquée.
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0, release: UInt16 = 0 }
    private struct PLimit { var version: UInt16 = 0, length: UInt16 = 0, cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct KeyInfo { var dataSize: UInt32 = 0, dataType: UInt32 = 0, attributes: UInt8 = 0, pad: (UInt8, UInt8, UInt8) = (0, 0, 0) }
    private struct Param {
        var key: UInt32 = 0
        var version = Version()
        var pLimit = PLimit()
        var keyInfo = KeyInfo()
        var result: UInt8 = 0, status: UInt8 = 0, selector: UInt8 = 0
        var index: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }

    private var connection: io_connect_t = 0
    /// Clés des cœurs (Tp : performance, Te : efficacité), trouvées une fois au lancement.
    private(set) var cpuKeys: [UInt32] = []

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        defer { IOObjectRelease(service) }
        guard service != 0, IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        cpuKeys = allKeys().filter {
            let name = SMC.name($0)
            return (name.hasPrefix("Tp") || name.hasPrefix("Te")) && temperature($0) != nil
        }
    }

    deinit { IOServiceClose(connection) }

    /// Température du cœur le plus chaud, en °C.
    func hottestCPU() -> Double? { cpuKeys.compactMap(temperature).max() }

    func temperature(_ key: String) -> Double? { temperature(SMC.code(key)) }

    private func temperature(_ key: UInt32) -> Double? {
        guard let (type, bytes) = read(key), type == SMC.code("flt "), bytes.count == 4 else { return nil }
        let value = Double(bytes.withUnsafeBytes { $0.load(as: Float.self) })
        return value > 0 && value < 130 ? value : nil
    }

    private func allKeys() -> [UInt32] {
        guard let (_, bytes) = read(SMC.code("#KEY")) else { return [] }
        let count = bytes.reduce(0) { $0 << 8 | UInt32($1) }
        return (0..<count).compactMap { index in
            var input = Param()
            input.selector = 8
            input.index = index
            return call(&input)?.key
        }
    }

    private func read(_ key: UInt32) -> (type: UInt32, bytes: [UInt8])? {
        var infoInput = Param()
        infoInput.key = key
        infoInput.selector = 9
        guard let info = call(&infoInput)?.keyInfo else { return nil }
        var input = Param()
        input.key = key
        input.keyInfo.dataSize = info.dataSize
        input.selector = 5
        guard let output = call(&input) else { return nil }
        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(min(info.dataSize, 32)))) }
        return (info.dataType, bytes)
    }

    private func call(_ input: inout Param) -> Param? {
        var output = Param()
        var size = MemoryLayout<Param>.stride
        let result = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        return result == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    static func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    static func name(_ code: UInt32) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(code >> $0 & 0xff) }, as: UTF8.self)
    }
}

// MARK: - Affichage

struct Snapshot {
    var cpu: Double?
    var memory: (used: Double, total: Double)?
    var cpuTemperature: Double?
    var batteryTemperature: Double?

    var memoryRatio: Double? { memory.map { $0.used / $0.total } }
}

enum MenuBarText {
    /// CPU et RAM sur deux lignes, libellés estompés ; la température à droite, plus grande.
    /// Image modèle : macOS la teinte en blanc ou en noir selon la barre.
    static func image(_ snapshot: Snapshot) -> NSImage {
        let label: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .semibold),
            .foregroundColor: NSColor.black.withAlphaComponent(0.55),
        ]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)]
        let big: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)]
        let cpu = percent(snapshot.cpu), ram = percent(snapshot.memoryRatio)
        let temperature = snapshot.cpuTemperature.map { "\(Int($0.rounded()))°" } ?? "–°"
        // Largeurs fixes, pour que l'élément ne bouge pas quand les chiffres changent.
        let labelWidth: CGFloat = 20, valueWidth = ("100%" as NSString).size(withAttributes: value).width
        let tempWidth = ("100°" as NSString).size(withAttributes: big).width
        let width = ceil(labelWidth + valueWidth + 4 + tempWidth)
        let image = NSImage(size: NSSize(width: width, height: 22), flipped: false) { _ in
            ("CPU" as NSString).draw(at: NSPoint(x: 0, y: 11.5), withAttributes: label)
            ("RAM" as NSString).draw(at: NSPoint(x: 0, y: 1.5), withAttributes: label)
            (cpu as NSString).draw(at: NSPoint(x: labelWidth, y: 11), withAttributes: value)
            (ram as NSString).draw(at: NSPoint(x: labelWidth, y: 1), withAttributes: value)
            (temperature as NSString).draw(at: NSPoint(x: labelWidth + valueWidth + 4, y: 3.5), withAttributes: big)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "CPU \(cpu), RAM \(ram), \(temperature)"
        return image
    }

    static func percent(_ ratio: Double?) -> String {
        ratio.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let smc = SMC()
    private var snapshot = Snapshot()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        statusItem.menu = menu
        _ = Metrics.cpuLoad()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = 0.5
    }

    private func refresh() {
        snapshot = Snapshot(
            cpu: Metrics.cpuLoad() ?? snapshot.cpu,
            memory: Metrics.memory(),
            cpuTemperature: smc?.hottestCPU(),
            batteryTemperature: smc?.temperature("TB0T") ?? smc?.temperature("TB1T"))
        statusItem.button?.image = MenuBarText.image(snapshot)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let gb = { (bytes: Double) in String(format: "%.1f", bytes / 1_073_741_824).replacingOccurrences(of: ".", with: ",") }
        info("Processeur : \(MenuBarText.percent(snapshot.cpu))")
        if let memory = snapshot.memory {
            info("Mémoire : \(gb(memory.used)) Go sur \(gb(memory.total)) Go (\(MenuBarText.percent(snapshot.memoryRatio)))")
        }
        if let value = snapshot.cpuTemperature { info("Cœur le plus chaud : \(Int(value.rounded())) °C") }
        if let value = snapshot.batteryTemperature { info("Batterie : \(Int(value.rounded())) °C") }

        menu.addItem(.separator())
        menu.addItem(item("Ouvrir le Moniteur d'activité", #selector(openActivityMonitor)))
        let login = item("Ouvrir à la connexion", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quitter Vitals", #selector(quitClicked)))
    }

    private func info(_ title: String) {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        menu.addItem(entry)
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Impossible de changer l'ouverture à la connexion"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func quitClicked() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
