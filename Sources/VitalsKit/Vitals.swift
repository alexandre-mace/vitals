// Vitals : CPU, mémoire et température du Mac dans un seul élément de la barre des menus, en
// remplacement de Stats qui en prenait trois. CPU, RAM et température du cœur le plus chaud sur
// trois lignes empilées ; un clic donne le détail. Le module sert l'app autonome et l'app Tray,
// qui regroupe les outils sous une seule icône.
import AppKit
import IOKit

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
    /// Trois lignes empilées, CPU, RAM et température, chacune précédée de sa lettre estompée
    /// (C, R, T). Image modèle : macOS la teinte en blanc ou en noir selon la barre.
    static func image(_ snapshot: Snapshot) -> NSImage {
        let height = NSStatusBar.system.thickness
        let label: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 7, weight: .bold),
            .foregroundColor: NSColor.black.withAlphaComponent(0.5),
        ]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold)]
        let rows = [
            ("C", percent(snapshot.cpu)),
            ("R", percent(snapshot.memoryRatio)),
            ("T", snapshot.cpuTemperature.map { "\(Int($0.rounded()))°" } ?? "–"),
        ]
        // Largeur fixe, calée sur la valeur la plus longue possible, pour que l'élément ne bouge pas.
        let labelWidth = ("C" as NSString).size(withAttributes: label).width + 1.5
        let width = ceil(labelWidth + ("100%" as NSString).size(withAttributes: value).width)
        let lineHeight = (value[.font] as! NSFont).boundingRectForFont.height
        let step = min(lineHeight - 1, height / 3)
        let top = (height + step * 3) / 2 - step
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            for (index, (letter, text)) in rows.enumerated() {
                let y = top - CGFloat(index) * step - 1
                (letter as NSString).draw(at: NSPoint(x: 0, y: y + 0.5), withAttributes: label)
                (text as NSString).draw(at: NSPoint(x: labelWidth, y: y), withAttributes: value)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = rows.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        return image
    }

    static func percent(_ ratio: Double?) -> String {
        ratio.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
    }
}

/// L'outil, sans élément de barre des menus : l'app qui l'accueille affiche `image` et ajoute
/// `menuItems()` à son menu.
public final class VitalsTool: NSObject {
    /// Appelé à chaque nouvelle mesure, pour redessiner l'icône.
    public var onChange: (() -> Void)?
    private let smc = SMC()
    private var snapshot = Snapshot()
    private var timer: Timer?

    public override init() { super.init() }

    public func start() {
        _ = Metrics.cpuLoad()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = 0.5
    }

    public var image: NSImage { MenuBarText.image(snapshot) }

    private func refresh() {
        snapshot = Snapshot(
            cpu: Metrics.cpuLoad() ?? snapshot.cpu,
            memory: Metrics.memory(),
            cpuTemperature: smc?.hottestCPU(),
            batteryTemperature: smc?.temperature("TB0T") ?? smc?.temperature("TB1T"))
        onChange?()
    }

    /// Le bloc des mesures, lisible (une ligne qu'on ne peut pas cliquer est grisée par macOS,
    /// d'où une vue), puis l'ouverture du Moniteur d'activité.
    public func menuItems() -> [NSMenuItem] {
        let card = NSMenuItem()
        card.view = self.card(width: 0)
        let monitor = NSMenuItem(title: "Moniteur d'activité", action: #selector(openActivityMonitor), keyEquivalent: "")
        monitor.target = self
        monitor.image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: nil)
        return [card, monitor]
    }

    /// Le bloc des mesures, à la largeur demandée (ou à sa largeur naturelle).
    public func card(width: CGFloat) -> NSView { VitalsCard(snapshot, width: width) }

    @objc public func openActivityMonitor() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Le détail des mesures dans le menu : processeur et mémoire avec une barre, températures sur
/// une ligne.
final class VitalsCard: NSView {
    init(_ snapshot: Snapshot, width: CGFloat) {
        super.init(frame: .zero)
        let gb = { (bytes: Double) in String(format: "%.1f", bytes / 1_073_741_824).replacingOccurrences(of: ".", with: ",") }
        var rows: [[NSView]] = [
            [label("Processeur"), Bar(snapshot.cpu), value(VitalsCard.percent(snapshot.cpu))],
            [label("Mémoire"), Bar(snapshot.memoryRatio),
             value(snapshot.memory.map { "\(gb($0.used)) / \(gb($0.total)) Go" } ?? "–")],
        ]
        let temperatures = [
            snapshot.cpuTemperature.map { "cœur \(Int($0.rounded())) °C" },
            snapshot.batteryTemperature.map { "batterie \(Int($0.rounded())) °C" },
        ].compactMap { $0 }
        if !temperatures.isEmpty {
            rows.append([label("Température"), value(temperatures.joined(separator: ", ")), NSGridCell.emptyContentView])
        }
        let grid = NSGridView(views: rows)
        grid.columnSpacing = 10
        grid.rowSpacing = 8
        grid.yPlacement = .center
        grid.column(at: 1).width = 110
        grid.column(at: 2).xPlacement = .trailing
        if rows.count == 3 { grid.cell(atColumnIndex: 1, rowIndex: 2).row?.mergeCells(in: NSRange(location: 1, length: 2)) }
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        let natural = fittingSize
        setFrameSize(NSSize(width: max(natural.width, width), height: natural.height))
    }

    required init?(coder: NSCoder) { fatalError() }

    static func percent(_ ratio: Double?) -> String {
        ratio.map { "\(Int(($0 * 100).rounded()))\u{202F}%" } ?? "–"
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .menuFont(ofSize: 0)
        return field
    }

    private func value(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.textColor = .secondaryLabelColor
        return field
    }

    /// Jauge arrondie : verte, orange au-delà de 80 %, rouge au-delà de 90 %.
    final class Bar: NSView {
        private let ratio: Double?
        init(_ ratio: Double?) {
            self.ratio = ratio
            super.init(frame: NSRect(x: 0, y: 0, width: 110, height: 6))
        }
        required init?(coder: NSCoder) { fatalError() }
        override var intrinsicContentSize: NSSize { NSSize(width: 110, height: 6) }
        override func draw(_ dirtyRect: NSRect) {
            let track = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
            NSColor.quaternaryLabelColor.setFill()
            track.fill()
            guard let ratio else { return }
            let clamped = min(max(ratio, 0), 1)
            (clamped > 0.9 ? NSColor.systemRed : clamped > 0.8 ? NSColor.systemOrange : NSColor.systemGreen).setFill()
            var fill = bounds
            fill.size.width = max(bounds.height, bounds.width * clamped)
            NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
        }
    }
}
