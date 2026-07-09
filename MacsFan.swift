//
//  MacsFan.swift — single-file macOS fan control app
//
//  Everything lives in this one file: the SwiftUI app, the SMC layer,
//  the privileged helper CLI and a self-installer.
//
//  Build & install:
//      swiftc -O MacsFan.swift -o macsfan
//      ./macsfan --install
//
//  CLI modes:
//      macsfan                     launch the GUI
//      macsfan --install [dir]     build MacsFan.app (default /Applications) and install
//      macsfan --uninstall         remove the installed app
//      macsfan --probe             print fans / sensors found via SMC (diagnostics)
//      macsfan <fan> <rpm|auto>    privileged helper mode (run as root)
//
//  Requires macOS 14+ and Xcode Command Line Tools to build.
//

import SwiftUI
import AppKit
import IOKit
import Combine
import ServiceManagement

// MARK: - Localization & units

/// Language: follows the system unless overridden in Settings ("appLanguage" =
/// "sk" / "en" / "system"). Evaluated once at launch — changing it relaunches
/// the app.
let kIsSlovak: Bool = {
    switch UserDefaults.standard.string(forKey: "appLanguage") {
    case "sk": return true
    case "en": return false
    default:   return Locale.preferredLanguages.first?.lowercased().hasPrefix("sk") ?? false
    }
}()

/// Tiny two-language helper: Slovak if selected/preferred, English otherwise.
func tr(_ sk: String, _ en: String) -> String { kIsSlovak ? sk : en }

/// Format a °C value in the user's preferred unit (Settings → Fahrenheit).
func formatTemp(_ celsius: Double, precise: Bool = false) -> String {
    if UserDefaults.standard.bool(forKey: "useFahrenheit") {
        let f = celsius * 9 / 5 + 32
        return precise ? String(format: "%.1f °F", f) : String(format: "%.0f°", f)
    }
    return precise ? String(format: "%.1f °C", celsius) : String(format: "%.0f°", celsius)
}

// MARK: - SMC low-level layer
//
// Canonical SMCParamStruct layout (matches AppleSMC kernel expectations on
// both Intel and Apple Silicon). The previous version of this app declared
// `data16: UInt16` instead of `data32: UInt32`, shifting `bytes` by 2 — the
// mysterious "Apple Silicon data offset 2" was an artifact of that. With the
// canonical struct, SMC data always lives at bytes[0].

private struct SMCVersion {
    var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

private struct SMCPLimitData {
    var version: UInt16 = 0, length: UInt16 = 0
    var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
}

private struct SMCKeyInfoData {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}

typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

private let kEmptyBytes: SMCBytes = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
                                     0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)

private struct SMCParamStruct {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = kEmptyBytes
}

private let kSMCHandleYPCEvent: UInt32 = 2
private let kSMCReadKey: UInt8 = 5
private let kSMCWriteKey: UInt8 = 6
private let kSMCGetKeyFromIndex: UInt8 = 8
private let kSMCGetKeyInfo: UInt8 = 9

/// Thin, synchronous SMC client. Usable from both the GUI and the CLI helper.
final class SMC {
    struct KeyInfo {
        var dataSize: UInt32
        var dataType: UInt32
        var typeString: String { SMC.fourCCToString(dataType) }
    }

    private var conn: io_connect_t = 0
    var isOpen: Bool { conn != 0 }

    @discardableResult
    func open() -> Bool {
        guard conn == 0 else { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess
    }

    func close() {
        if conn != 0 { IOServiceClose(conn); conn = 0 }
    }

    deinit { close() }

    // MARK: FourCC helpers

    static func fourCC(_ string: String) -> UInt32 {
        var result: UInt32 = 0
        for char in string.utf8.prefix(4) { result = (result << 8) | UInt32(char) }
        return result
    }

    static func fourCCToString(_ value: UInt32) -> String {
        let chars: [UInt8] = [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
                              UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        return String(bytes: chars, encoding: .ascii) ?? "????"
    }

    // MARK: Calls

    private func call(_ input: inout SMCParamStruct) -> SMCParamStruct? {
        guard conn != 0 else { return nil }
        var output = SMCParamStruct()
        let size = MemoryLayout<SMCParamStruct>.stride
        var outSize = size
        let ret = IOConnectCallStructMethod(conn, kSMCHandleYPCEvent, &input, size, &output, &outSize)
        return ret == kIOReturnSuccess ? output : nil
    }

    func keyInfo(_ key: String) -> KeyInfo? {
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.data8 = kSMCGetKeyInfo
        guard let out = call(&input), out.result == 0 else { return nil }
        return KeyInfo(dataSize: out.keyInfo.dataSize, dataType: out.keyInfo.dataType)
    }

    /// Raw read: returns key info + data bytes (data starts at bytes[0]).
    func readData(_ key: String) -> (info: KeyInfo, bytes: [UInt8])? {
        guard let info = keyInfo(key) else { return nil }
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.keyInfo.dataSize = info.dataSize
        input.keyInfo.dataType = info.dataType
        input.data8 = kSMCReadKey
        guard let out = call(&input), out.result == 0 else { return nil }
        let count = min(Int(info.dataSize), 32)
        let bytes = withUnsafeBytes(of: out.bytes) { Array($0.prefix(count)) }
        return (info, bytes)
    }

    /// Raw write at bytes[0]. Returns true when the SMC accepted the write.
    @discardableResult
    func writeData(_ key: String, bytes: [UInt8]) -> Bool {
        guard let info = keyInfo(key) else { return false }
        var input = SMCParamStruct()
        input.key = SMC.fourCC(key)
        input.keyInfo.dataSize = info.dataSize
        input.keyInfo.dataType = info.dataType
        input.data8 = kSMCWriteKey
        withUnsafeMutableBytes(of: &input.bytes) { dst in
            for (i, b) in bytes.prefix(32).enumerated() { dst[i] = b }
        }
        guard let out = call(&input) else { return false }
        return out.result == 0
    }

    // MARK: Key enumeration

    func keyCount() -> Int {
        guard let (_, bytes) = readData("#KEY"), bytes.count >= 4 else { return 0 }
        return Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
    }

    func key(atIndex index: Int) -> String? {
        var input = SMCParamStruct()
        input.data8 = kSMCGetKeyFromIndex
        input.data32 = UInt32(index)
        guard let out = call(&input), out.result == 0 else { return nil }
        return SMC.fourCCToString(out.key)
    }

    // MARK: Typed decode

    /// Decode any numeric SMC value: flt, fpXY, spXY, ui8/16/32, flag.
    func readDouble(_ key: String) -> Double? {
        guard let (info, bytes) = readData(key) else { return nil }
        return SMC.decode(type: info.typeString, bytes: bytes)
    }

    static func decode(type: String, bytes: [UInt8]) -> Double? {
        func beInt(_ b: [UInt8]) -> UInt64 {
            b.reduce(0) { ($0 << 8) | UInt64($1) }
        }
        switch true {
        case type == "flt " && bytes.count >= 4:
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            return Double(Float(bitPattern: raw))
        case type.hasPrefix("fp") && bytes.count >= 2:
            let frac = Int(String(type.suffix(1)), radix: 16) ?? 0
            return Double(beInt(Array(bytes.prefix(2)))) / Double(1 << frac)
        case type.hasPrefix("sp") && bytes.count >= 2:
            let frac = Int(String(type.suffix(1)), radix: 16) ?? 0
            let raw = Int16(bitPattern: UInt16(beInt(Array(bytes.prefix(2)))))
            return Double(raw) / Double(1 << frac)
        case type == "ui8 " && bytes.count >= 1:
            return Double(bytes[0])
        case type == "ui16" && bytes.count >= 2:
            return Double(beInt(Array(bytes.prefix(2))))
        case type == "ui32" && bytes.count >= 4:
            return Double(beInt(Array(bytes.prefix(4))))
        case type == "flag" && bytes.count >= 1:
            return Double(bytes[0])
        default:
            return nil
        }
    }

    func readUInt8(_ key: String) -> UInt8? {
        guard let (_, bytes) = readData(key), let first = bytes.first else { return nil }
        return first
    }

    /// Encode + write a numeric value respecting the key's declared type.
    @discardableResult
    func writeDouble(_ key: String, value: Double) -> Bool {
        guard let info = keyInfo(key) else { return false }
        let type = info.typeString
        var bytes = [UInt8](repeating: 0, count: max(Int(info.dataSize), 4))
        if type == "flt " {
            var f = Float(value)
            withUnsafeBytes(of: &f) { src in for i in 0..<4 { bytes[i] = src[i] } }
        } else if type.hasPrefix("fp") {
            let frac = Int(String(type.suffix(1)), radix: 16) ?? 0
            let raw = UInt16(max(0, min(65535, value * Double(1 << frac))))
            bytes[0] = UInt8(raw >> 8); bytes[1] = UInt8(raw & 0xFF)
        } else if type == "ui8 " || type == "flag" {
            bytes[0] = UInt8(max(0, min(255, value)))
        } else {
            return false
        }
        return writeData(key, bytes: Array(bytes.prefix(Int(info.dataSize))))
    }
}

// MARK: - Models

struct FanInfo: Identifiable, Equatable {
    let id: Int
    var name: String
    var actualRPM: Double
    var minRPM: Double
    var maxRPM: Double
    var targetRPM: Double
    var isManual: Bool

    var percentage: Double {
        guard maxRPM > minRPM else { return 0 }
        return min(max((actualRPM - minRPM) / (maxRPM - minRPM), 0), 1)
    }

    func rpm(forPercent pct: Double) -> Double {
        minRPM + (maxRPM - minRPM) * min(max(pct, 0), 1)
    }

    var speedCategory: SpeedCategory {
        if percentage < 0.33 { return .low }
        if percentage < 0.66 { return .medium }
        return .high
    }

    enum SpeedCategory { case low, medium, high }
}

enum SensorCategory: String, Codable, CaseIterable, Identifiable {
    case cpu, gpu, memory, ssd, battery, system
    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu:     return "CPU"
        case .gpu:     return "GPU"
        case .memory:  return tr("Pamäť", "Memory")
        case .ssd:     return "SSD"
        case .battery: return tr("Batéria", "Battery")
        case .system:  return tr("Systém", "System")
        }
    }

    var icon: String {
        switch self {
        case .cpu:     return "cpu"
        case .gpu:     return "display"
        case .memory:  return "memorychip"
        case .ssd:     return "internaldrive"
        case .battery: return "battery.100percent"
        case .system:  return "gearshape"
        }
    }

    var tint: Color {
        switch self {
        case .cpu:     return .orange
        case .gpu:     return .purple
        case .memory:  return .teal
        case .ssd:     return .indigo
        case .battery: return .green
        case .system:  return .blue
        }
    }
}

struct TemperatureSensor: Identifiable {
    let id: String          // SMC key, e.g. "Tp04"
    var name: String
    var value: Double?
    var category: SensorCategory

    var formattedValue: String {
        guard let v = value else { return "--" }
        return formatTemp(v, precise: true)
    }

    var warningLevel: WarningLevel {
        guard let v = value else { return .ok }
        switch category {
        case .cpu:     if v > 95 { return .critical }; if v > 82 { return .warning }
        case .gpu:     if v > 90 { return .critical }; if v > 75 { return .warning }
        case .battery: if v > 50 { return .critical }; if v > 42 { return .warning }
        case .ssd:     if v > 70 { return .critical }; if v > 58 { return .warning }
        case .memory, .system:
                       if v > 92 { return .critical }; if v > 78 { return .warning }
        }
        return .ok
    }

    enum WarningLevel { case ok, warning, critical }
}

struct FanPreset: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var fanSpeeds: [String: Double]   // "fan_<id>" -> RPM (kept for backward compat)
    var createdAt: Date

    init(id: UUID = UUID(), name: String, fanSpeeds: [String: Double], createdAt: Date = Date()) {
        self.id = id; self.name = name; self.fanSpeeds = fanSpeeds; self.createdAt = createdAt
    }

    static let builtInAuto = FanPreset(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: tr("Automaticky", "Automatic"),
        fanSpeeds: [:],
        createdAt: .distantPast
    )

    var isBuiltIn: Bool { id == FanPreset.builtInAuto.id }
}

/// Temperature-driven automation rule: when the max temperature of `category`
/// reaches `threshold`, drive all fans at `fanPercent` of their range.
struct AutomationRule: Identifiable, Codable, Equatable {
    var id = UUID()
    var enabled = true
    var category: SensorCategory = .cpu
    var threshold: Double = 80      // °C
    var fanPercent: Double = 0.7    // 0…1 of each fan's min→max range

    var summary: String {
        "\(category.label) ≥ \(formatTemp(threshold)) → \(Int(fanPercent * 100)) %"
    }
}

// MARK: - Known sensor names
//
// Friendly names for well-known SMC keys (Apple Silicon + Intel). Sensors
// discovered at runtime that aren't listed here fall back to their raw key.

let kKnownSensorNames: [String: String] = [
    // Apple Silicon CPU cores
    "Tp01": tr("CPU E-jadro", "CPU E-core"), "Tp05": tr("CPU P-jadro", "CPU P-core"),
    "Tp04": tr("CPU P-jadro 1", "CPU P-core 1"), "Tp06": tr("CPU P-jadro 3", "CPU P-core 3"),
    "Tp07": tr("CPU P-jadro 4", "CPU P-core 4"), "Tp08": tr("CPU P-jadro 5", "CPU P-core 5"),
    "Tp09": tr("CPU P-jadro 6", "CPU P-core 6"), "Tp0C": tr("CPU E-jadro 1", "CPU E-core 1"),
    "Tp0D": tr("CPU E-jadro 2", "CPU E-core 2"), "Tp0E": tr("CPU E-jadro 3", "CPU E-core 3"),
    "Tp0F": tr("CPU E-jadro 4", "CPU E-core 4"), "Tp0A": tr("CPU jadro", "CPU core"),
    "Tp0B": tr("CPU jadro", "CPU core"), "Tp0X": tr("CPU jadro", "CPU core"),
    // Intel CPU
    "TC0P": tr("CPU okolie", "CPU proximity"), "TC0D": tr("CPU dióda", "CPU die"),
    "TC0E": "CPU PECI", "TC0F": "CPU PECI", "TCXC": "CPU PECI",
    "TC1C": tr("CPU jadro 1", "CPU core 1"), "TC2C": tr("CPU jadro 2", "CPU core 2"),
    "TC3C": tr("CPU jadro 3", "CPU core 3"), "TC4C": tr("CPU jadro 4", "CPU core 4"),
    // GPU
    "Tg0P": "GPU 1", "Tg1P": "GPU 2", "TG0P": tr("GPU okolie", "GPU proximity"),
    "TG0D": tr("GPU dióda", "GPU die"), "Tg05": "GPU", "Tg0D": "GPU", "Tg0f": "GPU", "Tg0j": "GPU",
    // Memory
    "Tm0P": "RAM 1", "Tm1P": "RAM 2", "TM0P": tr("RAM okolie", "RAM proximity"), "Tm02": "RAM",
    // Storage
    "Ts0P": "SSD 1", "Ts1P": "SSD 2", "TH0A": "SSD A", "TH0B": "SSD B", "TH0C": "SSD C",
    "TaSD": "SSD", "TH0x": "SSD",
    // Battery / power
    "TB0T": tr("Batéria 1", "Battery 1"), "TB1T": tr("Batéria 2", "Battery 2"),
    "TB2T": tr("Batéria 3", "Battery 3"), "TW0P": tr("WiFi modul", "WiFi module"),
    "TCHP": tr("Nabíjačka", "Charger"), "TA0P": tr("Okolie 1", "Ambient 1"),
    "TA1P": tr("Okolie 2", "Ambient 2"), "TaLP": tr("Anténa L", "Antenna L"),
    "TaRF": tr("Anténa R", "Antenna R"), "TPCD": tr("Platform Controller", "Platform Controller"),
]

func sensorCategory(forKey key: String) -> SensorCategory {
    let k = key.lowercased()
    if key == "TCHP" || k.hasPrefix("tw") || k.hasPrefix("ta") { return .system }
    if k.hasPrefix("tp") || k.hasPrefix("tc") { return .cpu }
    if k.hasPrefix("tg") { return .gpu }
    if k.hasPrefix("tm") { return .memory }
    if k.hasPrefix("ts") || k.hasPrefix("th") || key.hasPrefix("TaS") { return .ssd }
    if k.hasPrefix("tb") { return .battery }
    return .system
}

// MARK: - Persistence stores

private let kAppSupportDir: URL = {
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = appSupport.appendingPathComponent("MacsFan", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

final class PresetManager: ObservableObject {
    @Published private(set) var presets: [FanPreset] = []
    private let saveURL = kAppSupportDir.appendingPathComponent("presets.json")

    init() { load() }

    func save(name: String, fans: [FanInfo]) {
        var speeds: [String: Double] = [:]
        for fan in fans where fan.isManual { speeds["fan_\(fan.id)"] = fan.targetRPM }
        if let existing = presets.firstIndex(where: { $0.name == name && !$0.isBuiltIn }) {
            presets[existing] = FanPreset(id: presets[existing].id, name: name,
                                          fanSpeeds: speeds, createdAt: presets[existing].createdAt)
        } else {
            presets.append(FanPreset(name: name, fanSpeeds: speeds))
        }
        persist()
    }

    func delete(_ preset: FanPreset) {
        presets.removeAll { $0.id == preset.id }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: saveURL),
              let loaded = try? JSONDecoder().decode([FanPreset].self, from: data) else { return }
        presets = loaded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        try? data.write(to: saveURL, options: .atomic)
    }
}

final class AutomationStore: ObservableObject {
    @Published var rules: [AutomationRule] = [] { didSet { persist() } }
    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "automationEnabled") }
    }

    private let saveURL = kAppSupportDir.appendingPathComponent("rules.json")

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: "automationEnabled")
        if let data = try? Data(contentsOf: saveURL),
           let loaded = try? JSONDecoder().decode([AutomationRule].self, from: data) {
            rules = loaded
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: saveURL, options: .atomic)
    }
}

// MARK: - Privileged writer
//
// Fan writes need root on Apple Silicon. Instead of a separate bundled
// helper binary, we re-exec *this same executable* in helper mode
// (`macsfan <fan> <rpm|auto>`): first via passwordless `sudo -n`, then via
// an osascript administrator prompt (auth is cached ~5 minutes by macOS).

enum PrivilegedWriter {
    static var executablePath: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    static func setFanSpeed(fanIndex: Int, rpm: Double) -> Bool {
        run(args: [String(fanIndex), String(format: "%.0f", rpm)])
    }

    static func setAutoMode(fanIndex: Int) -> Bool {
        run(args: [String(fanIndex), "auto"])
    }

    /// Silent best-effort variant (no password prompt) — used on app quit.
    static func setAutoModeSilently(fanIndex: Int) {
        _ = runProcess("/usr/bin/sudo", ["-n", executablePath, String(fanIndex), "auto"])
    }

    private static func run(args: [String]) -> Bool {
        let path = executablePath
        // 1. Passwordless sudo (works when the user configured a sudoers rule).
        if runProcess("/usr/bin/sudo", ["-n", path] + args) { return true }
        // 2. Administrator prompt via osascript.
        let escaped = ([path] + args).map { "'\($0)'" }.joined(separator: " ")
        let script = "do shell script \"\(escaped.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        return runProcess("/usr/bin/osascript", ["-e", script])
    }

    @discardableResult
    private static func runProcess(_ launchPath: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }
}

// MARK: - SMC Controller (GUI state)

@MainActor
final class SMCController: ObservableObject {
    @Published var fans: [FanInfo] = []
    @Published var temperatures: [TemperatureSensor] = []
    @Published var isConnected = false
    @Published var errorMessage: String? = nil
    @Published var requiresRoot = false
    @Published var history: [SensorCategory: [Double]] = [:]   // max temp per tick
    @Published var activeRuleID: UUID? = nil
    @Published var automationSuspended = false
    @Published var failsafeTriggered = false

    static weak var current: SMCController?

    private let smc = SMC()
    private var updateTimer: Timer?
    private var lastAutomationChange = Date.distantPast
    private let automation: AutomationStore
    private var pendingWrites = 0
    private let historyLimit = 120

    var isIntel: Bool { smc.keyInfo("FS! ") != nil }

    init(automation: AutomationStore) {
        self.automation = automation
        SMCController.current = self
        if smc.open() {
            isConnected = true
            loadFans()
            discoverSensors()
            updateTemperatures()
            startMonitoring()
        } else {
            errorMessage = tr("SMC servis nenájdený — aplikácia vyžaduje fyzický Mac.",
                              "SMC service not found — this app requires a physical Mac.")
        }
    }

    // MARK: Fans

    private func loadFans() {
        guard let count = smc.readDouble("FNum"), count > 0 else {
            errorMessage = tr("Žiadne ventilátory (pasívne chladenie).",
                              "No fans found (passively cooled Mac).")
            return
        }
        fans = (0..<Int(count)).compactMap { index in
            let i = String(index)
            guard let actual = smc.readDouble("F\(i)Ac"),
                  let minRPM = smc.readDouble("F\(i)Mn"),
                  let maxRPM = smc.readDouble("F\(i)Mx") else { return nil }
            return FanInfo(id: index,
                           name: tr("Ventilátor \(index + 1)", "Fan \(index + 1)"),
                           actualRPM: actual, minRPM: minRPM, maxRPM: maxRPM,
                           targetRPM: smc.readDouble("F\(i)Tg") ?? actual,
                           isManual: readManualBit(index: index))
        }
    }

    private func readManualBit(index: Int) -> Bool {
        if let flags = smc.readUInt8("FS! ") {                     // Intel: global bitmask
            return (flags & (1 << index)) != 0
        }
        if let mode = smc.readUInt8("F\(index)Md") {               // Apple Silicon: per-fan mode
            return mode == 1     // 0 = auto, 1 = manual, 3 = system mitigation (thermalmonitord)
        }
        return false
    }

    // MARK: Sensor discovery
    //
    // Enumerate every SMC key once at launch and keep all readable
    // temperature sensors ('T…' keys with a sane value). Works on any Mac —
    // no hardcoded model-specific key list.

    private func discoverSensors() {
        let count = smc.keyCount()
        var found: [TemperatureSensor] = []
        var seen = Set<String>()
        for i in 0..<count {
            guard let key = smc.key(atIndex: i), key.hasPrefix("T"), !seen.contains(key) else { continue }
            guard let value = smc.readDouble(key), value > 1, value < 125 else { continue }
            seen.insert(key)
            found.append(TemperatureSensor(id: key,
                                           name: kKnownSensorNames[key] ?? key,
                                           value: value,
                                           category: sensorCategory(forKey: key)))
        }
        let order = SensorCategory.allCases
        found.sort {
            let a = order.firstIndex(of: $0.category) ?? 0
            let b = order.firstIndex(of: $1.category) ?? 0
            return a == b ? $0.id < $1.id : a < b
        }
        // Undocumented keys get a readable per-category name ("CPU snímač 7");
        // the raw SMC key stays visible as a small caption in the detail view.
        var counters: [SensorCategory: Int] = [:]
        for i in found.indices where kKnownSensorNames[found[i].id] == nil {
            let n = (counters[found[i].category] ?? 0) + 1
            counters[found[i].category] = n
            found[i].name = "\(found[i].category.label) \(tr("snímač", "sensor")) \(n)"
        }
        temperatures = found
    }

    // MARK: Monitoring loop

    func startMonitoring() {
        updateTimer?.invalidate()
        let interval = max(UserDefaults.standard.double(forKey: "updateInterval"), 0.5)
        let effective = interval == 0.5 && UserDefaults.standard.object(forKey: "updateInterval") == nil ? 2.0 : interval
        updateTimer = Timer.scheduledTimer(withTimeInterval: effective, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func tick() {
        for i in fans.indices {
            let idx = String(fans[i].id)
            if let actual = smc.readDouble("F\(idx)Ac") { fans[i].actualRPM = actual }
            if let target = smc.readDouble("F\(idx)Tg") { fans[i].targetRPM = target }
            fans[i].isManual = readManualBit(index: fans[i].id)
        }
        updateTemperatures()
        recordHistory()
        runFailsafe()
        runAutomation()
    }

    private func updateTemperatures() {
        for i in temperatures.indices {
            if let v = smc.readDouble(temperatures[i].id), v > 0, v < 200 {
                temperatures[i].value = v
            }
        }
    }

    private func recordHistory() {
        for category in SensorCategory.allCases {
            guard let maxTemp = maxTemperature(for: category) else { continue }
            var series = history[category] ?? []
            series.append(maxTemp)
            if series.count > historyLimit { series.removeFirst(series.count - historyLimit) }
            history[category] = series
        }
    }

    func maxTemperature(for category: SensorCategory) -> Double? {
        temperatures.filter { $0.category == category }.compactMap(\.value).max()
    }

    var hottest: (category: SensorCategory, value: Double)? {
        SensorCategory.allCases
            .compactMap { cat in maxTemperature(for: cat).map { (cat, $0) } }
            .max { $0.1 < $1.1 }
    }

    // MARK: Safety failsafe
    //
    // If the CPU crosses the critical threshold while fans are held at a
    // manual speed, hand control back to the firmware.

    private func runFailsafe() {
        guard UserDefaults.standard.object(forKey: "failsafeEnabled") as? Bool ?? true else { return }
        let threshold = UserDefaults.standard.object(forKey: "failsafeThreshold") as? Double ?? 100
        guard let cpu = maxTemperature(for: .cpu), cpu >= threshold,
              fans.contains(where: { $0.isManual }) else { return }
        failsafeTriggered = true
        setAllAuto()
    }

    // MARK: Temperature automation engine
    //
    // Rules act on *transitions* with hysteresis so fans don't flap and the
    // privileged helper isn't invoked repeatedly: a rule engages when the
    // category max reaches its threshold and releases 4 °C below it.

    private func runAutomation() {
        guard automation.isEnabled else {
            activeRuleID = nil
            automationSuspended = false
            return
        }
        let candidates = automation.rules.filter { rule in
            rule.enabled && (maxTemperature(for: rule.category) ?? -1) >= rule.threshold
        }
        let candidate = candidates.max { $0.fanPercent < $1.fanPercent }

        if automationSuspended {
            // Manual override stays in effect until temps drop below all rules.
            if candidate == nil { automationSuspended = false }
            return
        }

        if let rule = candidate {
            guard rule.id != activeRuleID,
                  Date().timeIntervalSince(lastAutomationChange) > 15 else { return }
            activeRuleID = rule.id
            lastAutomationChange = Date()
            for fan in fans {
                applyFanSpeed(fanIndex: fan.id, rpm: fan.rpm(forPercent: rule.fanPercent))
            }
        } else if let engagedID = activeRuleID {
            let engaged = automation.rules.first { $0.id == engagedID }
            let stillHot = engaged.map { rule in
                (maxTemperature(for: rule.category) ?? -1) >= rule.threshold - 4
            } ?? false
            if !stillHot {
                activeRuleID = nil
                lastAutomationChange = Date()
                setAllAuto(fromAutomation: true)
            }
        }
    }

    // MARK: Fan control

    /// User-initiated speed change — suspends an engaged automation rule.
    func setFanSpeed(fanIndex: Int, rpm: Double) {
        if activeRuleID != nil { automationSuspended = true; activeRuleID = nil }
        applyFanSpeed(fanIndex: fanIndex, rpm: rpm)
    }

    private func applyFanSpeed(fanIndex: Int, rpm: Double) {
        guard let fan = fans.first(where: { $0.id == fanIndex }) else { return }
        let clamped = min(max(rpm, fan.minRPM), fan.maxRPM)

        // Intel: direct unprivileged writes work (FS! bit + F%dTg).
        if isIntel {
            setIntelManualFlag(fanIndex: fanIndex, enabled: true)
            if smc.writeDouble("F\(fanIndex)Tg", value: clamped) {
                markManual(fanIndex: fanIndex, target: clamped)
                return
            }
        }

        // Apple Silicon (or Intel fallback): privileged helper off the main thread.
        pendingWrites += 1
        Task.detached(priority: .userInitiated) {
            let ok = PrivilegedWriter.setFanSpeed(fanIndex: fanIndex, rpm: clamped)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingWrites -= 1
                if ok {
                    self.requiresRoot = false
                    self.markManual(fanIndex: fanIndex, target: clamped)
                } else {
                    self.requiresRoot = true
                }
            }
        }
    }

    private func markManual(fanIndex: Int, target: Double) {
        guard let i = fans.firstIndex(where: { $0.id == fanIndex }) else { return }
        fans[i].targetRPM = target
        fans[i].isManual = true
    }

    func setAutoMode(fanIndex: Int) {
        if activeRuleID != nil { automationSuspended = true; activeRuleID = nil }
        setIntelManualFlag(fanIndex: fanIndex, enabled: false)
        Task.detached { _ = PrivilegedWriter.setAutoMode(fanIndex: fanIndex) }
        if let i = fans.firstIndex(where: { $0.id == fanIndex }) { fans[i].isManual = false }
    }

    func setAllAuto(fromAutomation: Bool = false) {
        if !fromAutomation, activeRuleID != nil { automationSuspended = true; activeRuleID = nil }
        if smc.keyInfo("FS! ") != nil { _ = smc.writeData("FS! ", bytes: [0, 0]) }
        let ids = fans.map(\.id)
        Task.detached {
            for id in ids { _ = PrivilegedWriter.setAutoMode(fanIndex: id) }
        }
        for i in fans.indices { fans[i].isManual = false }
    }

    func applyPreset(_ preset: FanPreset) {
        if preset.isBuiltIn { setAllAuto(); return }
        if activeRuleID != nil { automationSuspended = true; activeRuleID = nil }
        for fan in fans {
            if let rpm = preset.fanSpeeds["fan_\(fan.id)"] {
                applyFanSpeed(fanIndex: fan.id, rpm: rpm)
            }
        }
    }

    private func setIntelManualFlag(fanIndex: Int, enabled: Bool) {
        guard var flags = smc.readUInt8("FS! ") else { return }
        if enabled { flags |= (1 << fanIndex) } else { flags &= ~(1 << fanIndex) }
        _ = smc.writeData("FS! ", bytes: [flags, 0])
    }

    /// Best-effort restore on quit: direct writes on Intel, silent sudo on
    /// Apple Silicon (never prompts — a password dialog at quit would hang).
    nonisolated func restoreAutoOnQuitIfNeeded() {
        guard UserDefaults.standard.object(forKey: "restoreAutoOnQuit") as? Bool ?? true else { return }
        let localSMC = SMC()
        guard localSMC.open() else { return }
        defer { localSMC.close() }
        guard let count = localSMC.readDouble("FNum") else { return }
        if localSMC.keyInfo("FS! ") != nil { _ = localSMC.writeData("FS! ", bytes: [0, 0]) }
        for i in 0..<Int(count) {
            if let mode = localSMC.readUInt8("F\(i)Md"), mode != 0 {
                PrivilegedWriter.setAutoModeSilently(fanIndex: i)
            }
        }
    }
}

// MARK: - Helper CLI (root mode) + diagnostics

enum HelperCLI {
    /// `macsfan <fan> <rpm|auto>` — the privileged write path, run as root.
    static func run(_ argv: [String]) -> Int32 {
        guard argv.count == 3, let fanIndex = Int(argv[1]), (0...9).contains(fanIndex) else {
            FileHandle.standardError.write(Data("Usage: macsfan <fan_index> <rpm|auto>\n".utf8))
            return 1
        }
        let smc = SMC()
        guard smc.open() else {
            FileHandle.standardError.write(Data("macsfan: cannot open AppleSMC\n".utf8))
            return 1
        }
        defer { smc.close() }

        // Per-fan mode key: "F%dMd" on most chips, lowercase "F%dmd" on M5.
        let modeKey = ["F\(fanIndex)Md", "F\(fanIndex)md"].first { smc.keyInfo($0) != nil }

        func stderr(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

        /// Write `value` to the mode key and verify; on M3+ the firmware
        /// rejects this while thermalmonitord holds mode 3 (error 0x82) —
        /// setting Ftst=1 inhibits the daemon, after which the write lands
        /// within a few seconds of retrying.
        func setMode(_ value: UInt8) -> Bool {
            guard let mk = modeKey else { return false }
            if smc.readUInt8(mk) == value { return true }
            _ = smc.writeDouble(mk, value: Double(value))
            if smc.readUInt8(mk) == value { return true }
            guard smc.keyInfo("Ftst") != nil else { return false }
            _ = smc.writeDouble("Ftst", value: 1)
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                _ = smc.writeDouble(mk, value: Double(value))
                if smc.readUInt8(mk) == value { return true }
                usleep(100_000)
            }
            return false
        }

        if argv[2] == "auto" {
            if modeKey != nil {
                if !setMode(0) { stderr("macsfan: could not restore auto mode") }
                // Release the diagnostic flag once every fan is back on auto,
                // returning control to thermalmonitord.
                let fanCount = Int(smc.readDouble("FNum") ?? 0)
                let allAuto = (0..<fanCount).allSatisfy { i in
                    let mk = ["F\(i)Md", "F\(i)md"].first { smc.keyInfo($0) != nil }
                    guard let mk else { return true }
                    let mode = smc.readUInt8(mk)
                    return mode != 1
                }
                if allAuto, smc.keyInfo("Ftst") != nil {
                    _ = smc.writeDouble("Ftst", value: 0)
                }
            }
            if var flags = smc.readUInt8("FS! ") {                 // Intel
                flags &= ~(1 << fanIndex)
                _ = smc.writeData("FS! ", bytes: [flags, 0])
            }
            return 0
        }

        guard let rpm = Double(argv[2]), rpm >= 0, rpm <= 20000 else {
            stderr("macsfan: rpm out of range")
            return 1
        }

        // Enable manual mode first (per-fan key on Apple Silicon, FS! on Intel).
        if modeKey != nil, !setMode(1) {
            stderr("macsfan: manual mode rejected by firmware (thermalmonitord)")
            return 1
        }
        if var flags = smc.readUInt8("FS! ") {
            flags |= (1 << fanIndex)
            _ = smc.writeData("FS! ", bytes: [flags, 0])
        }

        // Write the target and verify; retry briefly — right after the mode
        // transition the first write is sometimes ignored.
        let key = "F\(fanIndex)Tg"
        var accepted = false
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            accepted = smc.writeDouble(key, value: rpm)
            if let after = smc.readDouble(key), abs(after - rpm) < 1 { return 0 }
            usleep(150_000)
        }
        stderr("macsfan: \(key) accepted=\(accepted) readback=\(smc.readDouble(key) ?? -1)")
        return accepted ? 0 : 1
    }

    /// `macsfan --probe` — human-readable dump of everything we can read.
    static func probe() {
        let smc = SMC()
        guard smc.open() else { print("Cannot open AppleSMC (are you on a physical Mac?)"); return }
        defer { smc.close() }

        print("SMC keys: \(smc.keyCount())")
        print("Platform: \(smc.keyInfo("FS! ") != nil ? "Intel (FS! present)" : "Apple Silicon (per-fan F%dMd)")")
        if smc.keyInfo("Ftst") != nil {
            print("Ftst (diagnostic unlock): present, value=\(smc.readUInt8("Ftst").map(String.init) ?? "?")")
        }
        print("Fan modes: 0=auto, 1=manual, 3=system mitigation (thermalmonitord)")

        let fanCount = Int(smc.readDouble("FNum") ?? 0)
        print("\nFans (\(fanCount)):")
        for i in 0..<fanCount {
            let ac = smc.readDouble("F\(i)Ac") ?? 0
            let mn = smc.readDouble("F\(i)Mn") ?? 0
            let mx = smc.readDouble("F\(i)Mx") ?? 0
            let tg = smc.readDouble("F\(i)Tg") ?? 0
            let md = smc.readUInt8("F\(i)Md").map(String.init) ?? "-"
            print(String(format: "  F%d: actual=%.0f  min=%.0f  max=%.0f  target=%.0f  mode=%@",
                         i, ac, mn, mx, tg, md))
        }

        print("\nTemperature sensors:")
        var count = 0
        for i in 0..<smc.keyCount() {
            guard let key = smc.key(atIndex: i), key.hasPrefix("T") else { continue }
            guard let value = smc.readDouble(key), value > 1, value < 125 else { continue }
            let name = kKnownSensorNames[key] ?? ""
            let cat = sensorCategory(forKey: key).rawValue
            print(String(format: "  %@  %6.1f °C  [%@] %@", key, value, cat, name))
            count += 1
        }
        print("\n\(count) usable sensors found.")
    }
}

// MARK: - Self-installer
//
// `macsfan --install` turns the bare binary into a proper .app bundle in
// /Applications (with a programmatically drawn icon), ad-hoc signs it and
// tells the user how to launch it.

enum Installer {
    static func install(to targetDir: String?) {
        let fm = FileManager.default
        let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()

        var appsDir = URL(fileURLWithPath: targetDir ?? "/Applications")
        if targetDir == nil && !fm.isWritableFile(atPath: appsDir.path) {
            appsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        }
        let appURL = appsDir.appendingPathComponent("MacsFan.app")
        let contents = appURL.appendingPathComponent("Contents")
        let macOSDir = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")

        do {
            try? fm.removeItem(at: appURL)
            try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)

            try infoPlist.write(to: contents.appendingPathComponent("Info.plist"),
                                atomically: true, encoding: .utf8)

            let binDest = macOSDir.appendingPathComponent("MacsFan")
            try fm.copyItem(at: selfPath, to: binDest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binDest.path)

            print(tr("• Generujem ikonu…", "• Generating icon…"))
            try makeIcon(into: resources)

            print(tr("• Podpisujem (ad-hoc)…", "• Signing (ad-hoc)…"))
            shell("/usr/bin/codesign", ["--force", "--deep", "-s", "-", appURL.path])

            print(tr("\n✓ Nainštalované: \(appURL.path)", "\n✓ Installed: \(appURL.path)"))
            print(tr("Spusti: open \"\(appURL.path)\"", "Launch it with: open \"\(appURL.path)\""))
        } catch {
            print(tr("Inštalácia zlyhala: \(error.localizedDescription)",
                     "Install failed: \(error.localizedDescription)"))
            exit(1)
        }
    }

    static func uninstall() {
        let fm = FileManager.default
        var removed = false
        for dir in ["/Applications", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path] {
            let app = URL(fileURLWithPath: dir).appendingPathComponent("MacsFan.app")
            if fm.fileExists(atPath: app.path) {
                try? fm.removeItem(at: app)
                print(tr("Odstránené: \(app.path)", "Removed: \(app.path)"))
                removed = true
            }
        }
        if !removed { print(tr("MacsFan.app nebol nájdený.", "MacsFan.app not found.")) }
    }

    private static var infoPlist: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key><string>MacsFan</string>
            <key>CFBundleIdentifier</key><string>app.macsfan.MacsFan</string>
            <key>CFBundleName</key><string>MacsFan</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>2.0</string>
            <key>CFBundleVersion</key><string>2</string>
            <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
            <key>CFBundleIconFile</key><string>AppIcon</string>
            <key>LSMinimumSystemVersion</key><string>14.0</string>
            <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
            <key>NSPrincipalClass</key><string>NSApplication</string>
            <key>NSHighResolutionCapable</key><true/>
            <key>NSHumanReadableCopyright</key><string>© 2026 byteminds s.r.o. — MIT License</string>
        </dict>
        </plist>
        """
    }

    // MARK: Icon

    private static func makeIcon(into resources: URL) throws {
        let fm = FileManager.default
        let iconset = fm.temporaryDirectory.appendingPathComponent("MacsFan.iconset")
        try? fm.removeItem(at: iconset)
        try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

        let variants: [(name: String, px: CGFloat)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32),
            ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256),
            ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for v in variants {
            let png = renderIconPNG(size: v.px)
            try png.write(to: iconset.appendingPathComponent("\(v.name).png"))
        }
        shell("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o",
                                    resources.appendingPathComponent("AppIcon.icns").path])
        try? fm.removeItem(at: iconset)
    }

    private static func pol(_ r: CGFloat, _ a: CGFloat) -> CGPoint {
        CGPoint(x: r * cos(a), y: r * sin(a))
    }

    /// A believable cooling fan: inset squircle, circular shroud, 7 swept
    /// blades with root→tip gradients and a metallic hub.
    private static func renderIconPNG(size: CGFloat) -> Data {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = rect.width
            let colorSpace = CGColorSpaceCreateDeviceRGB()

            // Background: inset squircle (macOS icon grid) with drop shadow
            let inset = s * 0.093
            let bgRect = rect.insetBy(dx: inset, dy: inset)
            let corner = bgRect.width * 0.225
            let bgPath = CGMutablePath()
            bgPath.addRoundedRect(in: bgRect, cornerWidth: corner, cornerHeight: corner)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.02,
                          color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
            ctx.setFillColor(CGColor(red: 0.05, green: 0.08, blue: 0.16, alpha: 1))
            ctx.addPath(bgPath); ctx.fillPath()
            ctx.restoreGState()
            ctx.addPath(bgPath); ctx.clip()
            let bgGrad = CGGradient(colorsSpace: colorSpace, colors: [
                CGColor(red: 0.13, green: 0.18, blue: 0.30, alpha: 1),
                CGColor(red: 0.05, green: 0.08, blue: 0.16, alpha: 1)] as CFArray,
                locations: [0, 1])!
            ctx.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.3, y: s), end: CGPoint(x: s * 0.7, y: 0), options: [])

            ctx.translateBy(x: s / 2, y: s / 2)

            // Soft glow behind the fan
            let glow = CGGradient(colorsSpace: colorSpace, colors: [
                CGColor(red: 0.35, green: 0.65, blue: 1.0, alpha: 0.22),
                CGColor(red: 0.35, green: 0.65, blue: 1.0, alpha: 0.0)] as CFArray, locations: [0, 1])!
            ctx.drawRadialGradient(glow, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: s * 0.40, options: [])

            // Shroud (outer housing ring)
            let shroudOuter = s * 0.355
            let shroudInner = s * 0.312
            ctx.saveGState()
            let ring = CGMutablePath()
            ring.addEllipse(in: CGRect(x: -shroudOuter, y: -shroudOuter, width: shroudOuter * 2, height: shroudOuter * 2))
            ring.addEllipse(in: CGRect(x: -shroudInner, y: -shroudInner, width: shroudInner * 2, height: shroudInner * 2))
            ctx.addPath(ring)
            ctx.clip(using: .evenOdd)
            let ringGrad = CGGradient(colorsSpace: colorSpace, colors: [
                CGColor(red: 0.42, green: 0.50, blue: 0.64, alpha: 1),
                CGColor(red: 0.16, green: 0.21, blue: 0.32, alpha: 1)] as CFArray, locations: [0, 1])!
            ctx.drawLinearGradient(ringGrad, start: CGPoint(x: 0, y: shroudOuter), end: CGPoint(x: 0, y: -shroudOuter), options: [])
            ctx.restoreGState()

            // Dark inset just inside the shroud (depth)
            ctx.setStrokeColor(CGColor(red: 0.02, green: 0.04, blue: 0.09, alpha: 0.8))
            ctx.setLineWidth(s * 0.012)
            ctx.strokeEllipse(in: CGRect(x: -shroudInner, y: -shroudInner, width: shroudInner * 2, height: shroudInner * 2))

            // 7 swept blades
            let blades = 7
            let rRoot = s * 0.092
            let rTip  = s * 0.296
            let rMid  = s * 0.205
            for i in 0..<blades {
                let a = CGFloat(i) * (2 * .pi / CGFloat(blades)) + .pi / 2
                let sweep: CGFloat = 0.72
                let width: CGFloat = 0.52

                let path = CGMutablePath()
                let p1 = pol(rRoot, a)
                let p2 = pol(rTip, a + sweep)
                let p3 = pol(rTip, a + sweep + 0.38)
                let p4 = pol(rRoot, a + width)
                path.move(to: p1)
                path.addQuadCurve(to: p2, control: pol(rMid, a + 0.12))
                path.addQuadCurve(to: p3, control: pol(rTip * 1.06, a + sweep + 0.19))
                path.addQuadCurve(to: p4, control: pol(rMid, a + width + 0.28))
                path.addQuadCurve(to: p1, control: pol(rRoot * 1.02, a + width / 2))
                path.closeSubpath()

                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()
                let tipDir = pol(rTip, a + sweep + 0.2)
                let bladeGrad = CGGradient(colorsSpace: colorSpace, colors: [
                    CGColor(red: 0.55, green: 0.68, blue: 0.86, alpha: 0.95),
                    CGColor(red: 0.88, green: 0.94, blue: 1.0, alpha: 0.98)] as CFArray, locations: [0, 1])!
                ctx.drawLinearGradient(bladeGrad, start: .zero, end: tipDir, options: [])
                ctx.restoreGState()

                ctx.saveGState()
                ctx.addPath(path)
                ctx.setStrokeColor(CGColor(red: 0.05, green: 0.09, blue: 0.18, alpha: 0.55))
                ctx.setLineWidth(s * 0.006)
                ctx.strokePath()
                ctx.restoreGState()
            }

            // Hub
            let hubR = s * 0.118
            let hubGrad = CGGradient(colorsSpace: colorSpace, colors: [
                CGColor(red: 0.50, green: 0.58, blue: 0.72, alpha: 1),
                CGColor(red: 0.18, green: 0.23, blue: 0.35, alpha: 1)] as CFArray, locations: [0, 1])!
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: -hubR, y: -hubR, width: hubR * 2, height: hubR * 2))
            ctx.clip()
            ctx.drawLinearGradient(hubGrad, start: CGPoint(x: 0, y: hubR), end: CGPoint(x: 0, y: -hubR), options: [])
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(red: 0.04, green: 0.07, blue: 0.14, alpha: 0.9))
            ctx.setLineWidth(s * 0.008)
            ctx.strokeEllipse(in: CGRect(x: -hubR, y: -hubR, width: hubR * 2, height: hubR * 2))
            let hub2 = hubR * 0.62
            ctx.setFillColor(CGColor(red: 0.11, green: 0.15, blue: 0.25, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: -hub2, y: -hub2, width: hub2 * 2, height: hub2 * 2))
            let hl = CGGradient(colorsSpace: colorSpace, colors: [
                CGColor(red: 1, green: 1, blue: 1, alpha: 0.35),
                CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)] as CFArray, locations: [0, 1])!
            ctx.drawRadialGradient(hl, startCenter: CGPoint(x: -hubR * 0.35, y: hubR * 0.4), startRadius: 0,
                                   endCenter: CGPoint(x: -hubR * 0.35, y: hubR * 0.4), endRadius: hubR * 0.9, options: [])

            return true
        }
        guard let tiff = img.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return Data() }
        return png
    }

    @discardableResult
    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        try? task.run()
        task.waitUntilExit()
        return task.terminationStatus
    }
}

// MARK: - Reusable UI components

struct Card<Content: View>: View {
    var tint: Color = .clear
    @ViewBuilder var content: Content
    @State private var hovering = false

    private var borderColor: Color {
        if !hovering { return Color.primary.opacity(0.06) }
        return tint == .clear ? Color.accentColor.opacity(0.35) : tint.opacity(0.4)
    }

    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 14).fill(tint.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(borderColor, lineWidth: 1))
                    .shadow(color: .black.opacity(hovering ? 0.10 : 0.05),
                            radius: hovering ? 10 : 4, y: hovering ? 4 : 2)
            )
            .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
    }
}

/// Fan icon that spins at a rate proportional to the fan's actual speed.
struct SpinningFanIcon: View {
    let percentage: Double     // 0…1 of the fan's range
    var size: CGFloat = 13
    var color: Color = .secondary

    var body: some View {
        if percentage > 0.01 {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let rps = 0.25 + percentage * 1.6
                Image(systemName: "fan.fill")
                    .font(.system(size: size))
                    .foregroundStyle(color)
                    .rotationEffect(.degrees((t * rps * 360).truncatingRemainder(dividingBy: 360)))
            }
        } else {
            Image(systemName: "fan.fill")
                .font(.system(size: size))
                .foregroundStyle(color)
        }
    }
}

/// System Settings-style sidebar glyph: white symbol on a colored tile.
struct SidebarIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(LinearGradient(colors: [color.opacity(0.85), color],
                                         startPoint: .top, endPoint: .bottom))
            )
    }
}

struct Sparkline: View {
    let values: [Double]
    var color: Color = .blue

    var body: some View {
        GeometryReader { geo in
            if values.count > 1, let mn = values.min(), let mx = values.max() {
                let range = max(mx - mn, 1)
                let stepX = geo.size.width / CGFloat(values.count - 1)
                let points = values.enumerated().map { i, v in
                    CGPoint(x: CGFloat(i) * stepX,
                            y: geo.size.height * (1 - CGFloat((v - mn) / range)) * 0.9 + geo.size.height * 0.05)
                }
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height))
                        points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points.last!.x, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.25), color.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                    Path { p in
                        p.move(to: points[0])
                        points.dropFirst().forEach { p.addLine(to: $0) }
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

struct FanRing: View {
    let fan: FanInfo
    var size: CGFloat = 56
    var lineWidth: CGFloat = 5

    private var speedColor: Color {
        switch fan.speedCategory {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(speedColor.opacity(0.15), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(fan.percentage, 0.02))
                .stroke(speedColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: speedColor.opacity(0.45), radius: 2)
                .animation(.easeInOut(duration: 0.4), value: fan.percentage)
            SpinningFanIcon(percentage: fan.percentage, size: size * 0.32, color: speedColor)
        }
        .frame(width: size, height: size)
    }
}

func tempColor(_ value: Double, category: SensorCategory) -> Color {
    let sensor = TemperatureSensor(id: "", name: "", value: value, category: category)
    switch sensor.warningLevel {
    case .ok: return .blue
    case .warning: return .orange
    case .critical: return .red
    }
}

// MARK: - Dashboard

struct DashboardView: View {
    @EnvironmentObject var smc: SMCController
    @EnvironmentObject var presetManager: PresetManager
    @EnvironmentObject var automation: AutomationStore

    private var categoriesWithData: [SensorCategory] {
        SensorCategory.allCases.filter { smc.maxTemperature(for: $0) != nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                statusHero
                automationBanner
                fansSection
                temperatureSection
                quickActions
            }
            .padding(24)
        }
        .navigationTitle(tr("Prehľad", "Overview"))
    }

    private var statusHero: some View {
        let hottest = smc.hottest
        let color: Color = hottest.map { tempColor($0.value, category: $0.category) } ?? .blue
        let (title, icon): (String, String) = {
            if color == .red { return (tr("Vysoké teploty!", "Running hot!"), "flame.fill") }
            if color == .orange { return (tr("Systém sa zahrieva", "Warming up"), "thermometer.sun.fill") }
            return (tr("Všetko v poriadku", "All good"), "checkmark.seal.fill")
        }()
        let manual = smc.fans.filter(\.isManual).count
        let fansLine = smc.fans.isEmpty
            ? tr("Žiadne ventilátory", "No fans")
            : manual == 0
                ? tr("Ventilátory riadi firmvér", "Fans under firmware control")
                : tr("Manuálne riadené: \(manual) z \(smc.fans.count)", "Manually driven: \(manual) of \(smc.fans.count)")

        return ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [color.opacity(0.88), color.opacity(0.6)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle().fill(.white.opacity(0.09))
                .frame(width: 210, height: 210)
                .offset(x: 190, y: -110)
            Circle().fill(.white.opacity(0.07))
                .frame(width: 130, height: 130)
                .offset(x: -230, y: 70)

            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                    Text(fansLine)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                    if automation.isEnabled {
                        Label(tr("Automatika zapnutá", "Automation on"), systemImage: "bolt.fill")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                Spacer()
                if let hottest {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(formatTemp(hottest.value))
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.3), value: hottest.value)
                        Text(tr("najteplejšie: ", "hottest: ") + hottest.category.label)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .animation(.easeInOut(duration: 0.5), value: color)
    }

    @ViewBuilder
    private var automationBanner: some View {
        if let activeID = smc.activeRuleID,
           let rule = automation.rules.first(where: { $0.id == activeID }) {
            Card(tint: .orange) {
                Label {
                    Text(tr("Automatika aktívna: ", "Automation active: ") + rule.summary)
                        .font(.callout)
                } icon: {
                    Image(systemName: "bolt.fill").foregroundStyle(.orange)
                }
            }
        } else if smc.automationSuspended {
            Card {
                Label {
                    Text(tr("Automatika pozastavená manuálnym zásahom — obnoví sa po ochladení.",
                            "Automation paused by manual override — resumes once temperatures drop."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var fansSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Ventilátory", "Fans")).font(.title3.bold())
            if smc.fans.isEmpty {
                Card {
                    Text(smc.errorMessage ?? tr("Žiadne ventilátory.", "No fans."))
                        .foregroundStyle(.secondary)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 12)], spacing: 12) {
                    ForEach(smc.fans) { fan in
                        DashboardFanCard(fan: fan)
                    }
                }
            }
        }
    }

    private var temperatureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Teploty", "Temperatures")).font(.title3.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
                ForEach(categoriesWithData) { category in
                    DashboardTempCard(category: category)
                }
            }
        }
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Rýchle akcie", "Quick actions")).font(.title3.bold())
            HStack(spacing: 8) {
                Button {
                    smc.setAllAuto()
                } label: {
                    Label(tr("Všetko na Auto", "All to Auto"), systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)

                Button {
                    for fan in smc.fans { smc.setFanSpeed(fanIndex: fan.id, rpm: fan.maxRPM) }
                } label: {
                    Label("Max", systemImage: "wind")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                ForEach(presetManager.presets) { preset in
                    Button {
                        smc.applyPreset(preset)
                    } label: {
                        Label(preset.name, systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
            }
        }
    }
}

struct DashboardFanCard: View {
    @EnvironmentObject var smc: SMCController
    let fan: FanInfo

    @State private var sliderValue: Double = 0
    @State private var isDragging = false

    private var current: FanInfo { smc.fans.first(where: { $0.id == fan.id }) ?? fan }

    var body: some View {
        Card {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    FanRing(fan: current)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.name).font(.headline)
                        Text("\(Int(current.actualRPM)) RPM")
                            .font(.system(.title3, design: .rounded).bold())
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.3), value: current.actualRPM)
                    }
                    Spacer()
                    if current.isManual {
                        Button("Auto") { smc.setAutoMode(fanIndex: current.id) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.blue)
                    } else {
                        Text("AUTO")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.green.opacity(0.15))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                }
                Slider(value: $sliderValue, in: current.minRPM...current.maxRPM, step: 50) { editing in
                    isDragging = editing
                    if !editing { smc.setFanSpeed(fanIndex: current.id, rpm: sliderValue) }
                }
                .controlSize(.small)
            }
        }
        .onAppear { sliderValue = current.isManual ? current.targetRPM : current.actualRPM }
        .onChange(of: current.actualRPM) { _, v in if !isDragging && !current.isManual { sliderValue = v } }
        .onChange(of: current.targetRPM) { _, v in if !isDragging && current.isManual { sliderValue = v } }
    }
}

struct DashboardTempCard: View {
    @EnvironmentObject var smc: SMCController
    let category: SensorCategory

    var body: some View {
        let maxTemp = smc.maxTemperature(for: category) ?? 0
        let color = tempColor(maxTemp, category: category)
        Card(tint: category.tint) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(category.label, systemImage: category.icon)
                        .font(.callout.bold())
                        .foregroundStyle(category.tint)
                    Spacer()
                    Text(formatTemp(maxTemp))
                        .font(.system(.title2, design: .rounded).bold())
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.3), value: maxTemp)
                }
                Sparkline(values: smc.history[category] ?? [], color: color)
                    .frame(height: 32)
                Text(tr("max z \(sensorCount) senzorov", "max of \(sensorCount) sensors"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var sensorCount: Int {
        smc.temperatures.filter { $0.category == category && $0.value != nil }.count
    }
}

// MARK: - Automation view

struct AutomationView: View {
    @EnvironmentObject var smc: SMCController
    @EnvironmentObject var automation: AutomationStore

    @State private var editingRule: AutomationRule?
    @State private var isNewRule = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Card(tint: .blue) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: $automation.isEnabled) {
                            Text(tr("Riadiť ventilátory podľa teploty", "Drive fans by temperature"))
                                .font(.headline)
                        }
                        .toggleStyle(.switch)
                        Text(tr("Keď maximálna teplota komponentu prekročí prah, ventilátory sa nastavia na zvolený výkon. Po ochladení o 4 °C pod prah sa vráti automatické riadenie firmvérom.",
                                "When a component's max temperature crosses a threshold, fans are set to the chosen power. Once it cools 4 °C below the threshold, firmware control is restored."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text(tr("Pravidlá", "Rules")).font(.title3.bold())
                    Spacer()
                    Button {
                        editingRule = AutomationRule()
                        isNewRule = true
                    } label: {
                        Label(tr("Pridať pravidlo", "Add rule"), systemImage: "plus")
                    }
                }

                if automation.rules.isEmpty {
                    Card {
                        VStack(spacing: 6) {
                            Image(systemName: "thermometer.medium.slash")
                                .font(.title2).foregroundStyle(.tertiary)
                            Text(tr("Zatiaľ žiadne pravidlá. Pridaj napr.: CPU ≥ 85 °C → 80 %.",
                                    "No rules yet. Try e.g.: CPU ≥ 85 °C → 80 %."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    ForEach(automation.rules) { rule in
                        ruleRow(rule)
                    }
                }
            }
            .padding(24)
        }
        .navigationTitle(tr("Automatizácia", "Automation"))
        .sheet(item: $editingRule) { rule in
            RuleEditorSheet(rule: rule, isNew: isNewRule) { saved in
                if let idx = automation.rules.firstIndex(where: { $0.id == saved.id }) {
                    automation.rules[idx] = saved
                } else {
                    automation.rules.append(saved)
                }
            }
        }
    }

    private func ruleRow(_ rule: AutomationRule) -> some View {
        Card(tint: smc.activeRuleID == rule.id ? .orange : .clear) {
            HStack(spacing: 12) {
                Toggle("", isOn: Binding(
                    get: { rule.enabled },
                    set: { newValue in
                        if let idx = automation.rules.firstIndex(where: { $0.id == rule.id }) {
                            automation.rules[idx].enabled = newValue
                        }
                    }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()

                Image(systemName: rule.category.icon)
                    .foregroundStyle(rule.category.tint)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(rule.summary).font(.callout.bold())
                        if smc.activeRuleID == rule.id {
                            Text(tr("AKTÍVNE", "ACTIVE"))
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.orange.opacity(0.18))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }
                    if let current = smc.maxTemperature(for: rule.category) {
                        HStack(spacing: 8) {
                            ProgressView(value: min(current / rule.threshold, 1))
                                .tint(current >= rule.threshold ? .orange : rule.category.tint)
                                .frame(maxWidth: 150)
                            Text(tr("teraz ", "now ") + formatTemp(current))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                Spacer()
                Button {
                    editingRule = rule
                    isNewRule = false
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                Button(role: .destructive) {
                    automation.rules.removeAll { $0.id == rule.id }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
        .opacity(rule.enabled ? 1 : 0.55)
    }
}

struct RuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: AutomationRule
    let isNew: Bool
    let onSave: (AutomationRule) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? tr("Nové pravidlo", "New rule") : tr("Upraviť pravidlo", "Edit rule"))
                .font(.headline)
                .padding(.top, 18)

            Form {
                Picker(tr("Komponent", "Component"), selection: $rule.category) {
                    ForEach(SensorCategory.allCases) { cat in
                        Label(cat.label, systemImage: cat.icon).tag(cat)
                    }
                }

                LabeledContent(tr("Prah teploty", "Temperature threshold")) {
                    HStack {
                        Slider(value: $rule.threshold, in: 40...105, step: 1)
                        Text(formatTemp(rule.threshold))
                            .monospacedDigit()
                            .frame(width: 52, alignment: .trailing)
                    }
                }

                LabeledContent(tr("Výkon ventilátorov", "Fan power")) {
                    HStack {
                        Slider(value: $rule.fanPercent, in: 0.1...1, step: 0.05)
                        Text("\(Int(rule.fanPercent * 100)) %")
                            .monospacedDigit()
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button(tr("Zrušiť", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("Uložiť", "Save")) {
                    onSave(rule)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(18)
        }
        .frame(width: 440, height: 320)
    }
}

// MARK: - Fan detail

struct FanDetailView: View {
    @EnvironmentObject var smc: SMCController
    let fan: FanInfo

    @State private var sliderValue: Double = 0
    @State private var isDragging = false

    private var current: FanInfo { smc.fans.first(where: { $0.id == fan.id }) ?? fan }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                gauge
                controls
                stats
            }
            .padding(28)
        }
        .navigationTitle(current.name)
        .onAppear { sliderValue = current.isManual ? current.targetRPM : current.actualRPM }
        .onChange(of: current.actualRPM) { _, v in if !isDragging && !current.isManual { sliderValue = v } }
        .onChange(of: current.targetRPM) { _, v in if !isDragging && current.isManual { sliderValue = v } }
    }

    private var gauge: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .trim(from: 0.15, to: 0.85)
                    .stroke(Color.secondary.opacity(0.12), style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(90 + 54))
                Circle()
                    .trim(from: 0.15, to: 0.15 + current.percentage * 0.70)
                    .stroke(
                        LinearGradient(colors: [.green, .yellow, .orange, .red],
                                       startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(90 + 54))
                    .shadow(color: .orange.opacity(0.25), radius: 6)
                    .animation(.easeInOut(duration: 0.5), value: current.percentage)
                VStack(spacing: 2) {
                    Text("\(Int(current.actualRPM))")
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.3), value: current.actualRPM)
                    Text("RPM").font(.caption).foregroundStyle(.secondary)
                    if current.isManual {
                        Text(tr("cieľ ", "target ") + "\(Int(current.targetRPM))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.blue)
                    }
                }
            }
            .frame(width: 180, height: 180)

            HStack {
                Text("\(Int(current.minRPM))").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Text(tr("Aktuálna rýchlosť", "Current speed")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(current.maxRPM))").font(.caption2).foregroundStyle(.tertiary)
            }
            .frame(width: 200)
        }
    }

    private var controls: some View {
        Card {
            VStack(spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("Rýchlosť ventilátora", "Fan speed")).font(.callout.bold())
                        Text(current.isManual
                             ? tr("Manuálny režim", "Manual mode")
                             : tr("Automatický — pohni sliderom pre manuálny", "Automatic — move the slider for manual"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if current.isManual {
                        Button("Auto") { smc.setAutoMode(fanIndex: current.id) }
                            .buttonStyle(.bordered).controlSize(.small).tint(.blue)
                    }
                }

                Divider()

                VStack(spacing: 8) {
                    HStack {
                        Text(tr("Cieľová rýchlosť", "Target speed")).font(.callout)
                        Spacer()
                        Text("\(Int(sliderValue)) RPM").font(.callout.monospacedDigit())
                    }
                    Slider(value: $sliderValue, in: current.minRPM...current.maxRPM, step: 50) {
                        Text("RPM")
                    } minimumValueLabel: {
                        Text("\(Int(current.minRPM))").font(.caption2).foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text("\(Int(current.maxRPM))").font(.caption2).foregroundStyle(.secondary)
                    } onEditingChanged: { editing in
                        isDragging = editing
                        if !editing { smc.setFanSpeed(fanIndex: current.id, rpm: sliderValue) }
                    }
                }

                HStack(spacing: 8) {
                    quickButton("Min", current.minRPM)
                    quickButton("50 %", current.rpm(forPercent: 0.5))
                    quickButton("75 %", current.rpm(forPercent: 0.75))
                    quickButton("Max", current.maxRPM)
                }
            }
        }
    }

    private func quickButton(_ label: String, _ rpm: Double) -> some View {
        Button {
            sliderValue = rpm
            smc.setFanSpeed(fanIndex: current.id, rpm: rpm)
        } label: {
            VStack(spacing: 2) {
                Text(label).font(.caption.bold())
                Text("\(Int(rpm))").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var stats: some View {
        Card {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 12) {
                statCell(tr("Aktuálna", "Current"), "\(Int(current.actualRPM))", .blue)
                statCell(tr("Cieľová", "Target"), current.isManual ? "\(Int(current.targetRPM))" : "—", .purple)
                statCell(tr("Minimálna", "Minimum"), "\(Int(current.minRPM))", .green)
                statCell(tr("Maximálna", "Maximum"), "\(Int(current.maxRPM))", .red)
            }
        }
    }

    private func statCell(_ label: String, _ value: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.bold().monospacedDigit()).foregroundStyle(color)
            Text("RPM").font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Temperatures

struct TemperatureView: View {
    @EnvironmentObject var smc: SMCController
    @State private var expanded: Set<SensorCategory> = []

    private var grouped: [(SensorCategory, [TemperatureSensor])] {
        SensorCategory.allCases.compactMap { cat in
            let sensors = smc.temperatures.filter { $0.category == cat && $0.value != nil }
            return sensors.isEmpty ? nil : (cat, sensors)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if grouped.isEmpty {
                    ContentUnavailableView(tr("Žiadne senzory", "No sensors"),
                                           systemImage: "thermometer.slash")
                        .padding(.top, 40)
                } else {
                    ForEach(grouped, id: \.0) { category, sensors in
                        categoryCard(category, sensors)
                    }
                }
            }
            .padding(24)
        }
        .navigationTitle(tr("Teploty", "Temperatures"))
    }

    private func categoryCard(_ category: SensorCategory, _ sensors: [TemperatureSensor]) -> some View {
        let isExpanded = expanded.contains(category)
        return Card(tint: category.tint) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(category.label, systemImage: category.icon)
                        .font(.callout.bold())
                        .foregroundStyle(category.tint)
                    Text(tr("\(sensors.count) snímačov", "\(sensors.count) sensors"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Sparkline(values: smc.history[category] ?? [], color: category.tint)
                        .frame(width: 90, height: 22)
                    if let maxTemp = sensors.compactMap(\.value).max() {
                        Text(formatTemp(maxTemp))
                            .font(.title3.bold().monospacedDigit())
                            .foregroundStyle(tempColor(maxTemp, category: category))
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if isExpanded { expanded.remove(category) } else { expanded.insert(category) }
                    }
                }
                if isExpanded {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10)], spacing: 10) {
                        ForEach(sensors) { sensor in
                            sensorCell(sensor)
                        }
                    }
                }
            }
        }
    }

    private func sensorCell(_ sensor: TemperatureSensor) -> some View {
        let color: Color = {
            switch sensor.warningLevel {
            case .ok: return .blue
            case .warning: return .orange
            case .critical: return .red
            }
        }()
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(sensor.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if sensor.name != sensor.id {
                        Text(sensor.id)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.quaternary)
                    }
                }
                Text(sensor.formattedValue)
                    .font(.callout.bold().monospacedDigit())
                    .foregroundStyle(color)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.3), value: sensor.value)
            }
            Spacer()
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.15))
                    RoundedRectangle(cornerRadius: 3).fill(color)
                        .frame(height: geo.size.height * min((sensor.value ?? 0) / 100, 1))
                }
            }
            .frame(width: 10, height: 30)
        }
        .padding(8)
        .background(color.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Main window

enum SidebarItem: Hashable {
    case dashboard
    case fan(Int)
    case temperatures
    case automation
}

struct ContentView: View {
    @EnvironmentObject var smc: SMCController
    @EnvironmentObject var presetManager: PresetManager
    @EnvironmentObject var automation: AutomationStore

    @State private var selectedItem: SidebarItem? = .dashboard
    @State private var showSavePreset = false
    @State private var newPresetName = ""

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 210, ideal: 230)
        } detail: {
            detailContent
        }
        .frame(minWidth: 780, minHeight: 520)
        .toolbar { toolbarItems }
        .alert(tr("Uložiť preset", "Save preset"), isPresented: $showSavePreset) {
            TextField(tr("Názov presetu", "Preset name"), text: $newPresetName)
            Button(tr("Uložiť", "Save")) {
                if !newPresetName.isEmpty {
                    presetManager.save(name: newPresetName, fans: smc.fans)
                    newPresetName = ""
                }
            }
            Button(tr("Zrušiť", "Cancel"), role: .cancel) { newPresetName = "" }
        } message: {
            Text(tr("Uloží aktuálne manuálne rýchlosti ventilátorov.",
                    "Saves the current manual fan speeds."))
        }
        .sheet(isPresented: $smc.requiresRoot) { rootRequiredSheet }
        .alert(tr("Bezpečnostná poistka", "Safety failsafe"), isPresented: $smc.failsafeTriggered) {
            Button("OK") {}
        } message: {
            Text(tr("CPU prekročilo kritickú teplotu — ventilátory boli vrátené do automatického režimu.",
                    "CPU crossed the critical temperature — fans were returned to automatic mode."))
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                showSavePreset = true
            } label: {
                Label(tr("Uložiť preset", "Save preset"), systemImage: "square.and.arrow.down")
            }
            .help(tr("Uložiť aktuálne nastavenie ako preset", "Save the current setup as a preset"))
            .disabled(smc.fans.isEmpty)
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    smc.setAllAuto()
                } label: {
                    Label("Auto (firmware)", systemImage: "cpu")
                }
                if !presetManager.presets.isEmpty {
                    Divider()
                    ForEach(presetManager.presets) { preset in
                        Button(preset.name) { smc.applyPreset(preset) }
                    }
                }
            } label: {
                Label(tr("Presety", "Presets"), systemImage: "list.bullet.rectangle")
            }
            .disabled(smc.fans.isEmpty)
        }
    }

    private var sidebar: some View {
        List(selection: $selectedItem) {
            if let error = smc.errorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            }

            Label { Text(tr("Prehľad", "Overview")) } icon: {
                SidebarIcon(symbol: "square.grid.2x2.fill", color: .blue)
            }
            .tag(SidebarItem.dashboard)

            if !smc.fans.isEmpty {
                Section(tr("Ventilátory", "Fans")) {
                    ForEach(smc.fans) { fan in
                        FanRowView(fan: fan).tag(SidebarItem.fan(fan.id))
                    }
                }
            }

            Section("Monitoring") {
                Label {
                    HStack {
                        Text(tr("Teploty", "Temperatures"))
                        Spacer()
                        if let hottest = smc.hottest {
                            Text(formatTemp(hottest.value))
                                .font(.caption)
                                .foregroundStyle(hottest.value > 80 ? .red : hottest.value > 65 ? .orange : .secondary)
                        }
                    }
                } icon: {
                    SidebarIcon(symbol: "thermometer.medium", color: .red)
                }
                .tag(SidebarItem.temperatures)

                Label {
                    HStack {
                        Text(tr("Automatizácia", "Automation"))
                        Spacer()
                        if automation.isEnabled {
                            Circle().fill(smc.activeRuleID != nil ? .orange : .green)
                                .frame(width: 7, height: 7)
                        }
                    }
                } icon: {
                    SidebarIcon(symbol: "bolt.fill", color: .orange)
                }
                .tag(SidebarItem.automation)
            }

            Section(tr("Presety", "Presets")) {
                presetRow(.builtInAuto, deletable: false)
                ForEach(presetManager.presets) { preset in
                    presetRow(preset, deletable: true)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func presetRow(_ preset: FanPreset, deletable: Bool) -> some View {
        HStack {
            SidebarIcon(symbol: preset.isBuiltIn ? "cpu.fill" : "slider.horizontal.3",
                        color: preset.isBuiltIn ? .green : .purple)
            Text(preset.name).font(.callout)
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture { smc.applyPreset(preset) }
        .contextMenu {
            Button(tr("Použiť", "Apply")) { smc.applyPreset(preset) }
            if deletable {
                Button(tr("Vymazať preset", "Delete preset"), role: .destructive) {
                    presetManager.delete(preset)
                }
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedItem {
        case .fan(let id):
            if let fan = smc.fans.first(where: { $0.id == id }) {
                FanDetailView(fan: fan)
            } else {
                DashboardView()
            }
        case .temperatures:
            TemperatureView()
        case .automation:
            AutomationView()
        case .dashboard, .none:
            DashboardView()
        }
    }

    private var rootRequiredSheet: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(tr("Vyžaduje sa prístup správcu", "Administrator access required"))
                .font(.headline)
            Text(tr("Zápis rýchlosti ventilátorov vyžaduje heslo správcu. Skús to znova a potvrď systémový dialóg.\n\nTip: bez opakovaných dialógov to pôjde po pridaní sudoers pravidla — návod nájdeš v README.",
                    "Writing fan speeds needs an administrator password. Try again and confirm the system dialog.\n\nTip: to skip repeated prompts, add a sudoers rule — see the README."))
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button(tr("Zavrieť", "Close")) { smc.requiresRoot = false }
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(width: 380)
    }
}

struct FanRowView: View {
    let fan: FanInfo

    var body: some View {
        HStack {
            FanRing(fan: fan, size: 28, lineWidth: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(fan.name).font(.callout)
                Text("\(Int(fan.actualRPM)) RPM")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.3), value: fan.actualRPM)
            }
            Spacer()
            if fan.isManual {
                Text("M")
                    .font(.caption2.bold())
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.blue.opacity(0.15))
                    .foregroundStyle(.blue)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Menu bar popover

struct MenuBarPopover: View {
    @EnvironmentObject var smc: SMCController
    @EnvironmentObject var presetManager: PresetManager
    @EnvironmentObject var automation: AutomationStore
    @AppStorage("showInDock") private var showInDock = true
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 10) {
                if smc.fans.isEmpty {
                    Text(smc.errorMessage ?? tr("Načítavam…", "Loading…"))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(smc.fans) { fan in
                        CompactFanRow(fan: fan)
                    }
                }
                tempChips
                controlsRow
                if let activeID = smc.activeRuleID,
                   let rule = automation.rules.first(where: { $0.id == activeID }) {
                    Label(rule.summary + tr(" — aktívne", " — active"), systemImage: "bolt.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            Divider()
            footer
        }
        .frame(width: 300)
    }

    private var header: some View {
        HStack {
            SpinningFanIcon(percentage: smc.fans.map(\.percentage).max() ?? 0, size: 13, color: .blue)
            Text("MacsFan").font(.headline)
            Spacer()
            if let hottest = smc.hottest {
                Text("\(hottest.category.label) \(formatTemp(hottest.value))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(tempColor(hottest.value, category: hottest.category))
            }
            Circle().fill(statusColor).frame(width: 8, height: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusColor: Color {
        guard !smc.fans.isEmpty else { return .gray }
        let maxPct = smc.fans.map(\.percentage).max() ?? 0
        if maxPct > 0.8 { return .red }
        if maxPct > 0.5 { return .orange }
        return .green
    }

    /// One compact row: the four warmest component categories as capsules.
    private var tempChips: some View {
        let tops = SensorCategory.allCases
            .compactMap { c in smc.maxTemperature(for: c).map { (c, $0) } }
            .sorted { $0.1 > $1.1 }
            .prefix(4)
        return HStack(spacing: 6) {
            ForEach(Array(tops), id: \.0) { category, temp in
                HStack(spacing: 4) {
                    Image(systemName: category.icon)
                        .font(.system(size: 9))
                        .foregroundStyle(category.tint)
                    Text(formatTemp(temp))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tempColor(temp, category: category))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.5))
                .clipShape(Capsule())
                .help(category.label)
            }
            Spacer()
        }
    }

    /// Mode menu (Auto / Max / presets) + the automation master switch.
    private var controlsRow: some View {
        HStack(spacing: 8) {
            Menu {
                Button {
                    smc.setAllAuto()
                } label: {
                    Label("Auto (firmware)", systemImage: "cpu")
                }
                Button {
                    for fan in smc.fans { smc.setFanSpeed(fanIndex: fan.id, rpm: fan.maxRPM) }
                } label: {
                    Label("Max", systemImage: "wind")
                }
                if !presetManager.presets.isEmpty {
                    Divider()
                    ForEach(presetManager.presets) { preset in
                        Button(preset.name) { smc.applyPreset(preset) }
                    }
                }
            } label: {
                Label(tr("Režim", "Mode"), systemImage: "slider.horizontal.3")
            }
            .controlSize(.small)
            .fixedSize()

            Spacer()

            Image(systemName: "bolt.badge.automatic")
                .font(.caption)
                .foregroundStyle(automation.isEnabled ? .orange : .secondary)
            Text(tr("Automatika", "Automation"))
                .font(.caption)
            Toggle("", isOn: $automation.isEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(tr("Riadiť ventilátory podľa teplotných pravidiel",
                         "Drive fans by temperature rules"))
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button {
                openMainWindow()
            } label: {
                Label(tr("Otvoriť", "Open"), systemImage: "macwindow")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.small)

            SettingsLink {
                Image(systemName: "gearshape")
            }
            .help(tr("Nastavenia", "Settings"))
            .buttonStyle(.bordered).controlSize(.small)

            Button {
                AppDelegate.setDockVisible(!showInDock)
            } label: {
                Image(systemName: "dock.rectangle")
                    .foregroundStyle(showInDock ? .primary : .tertiary)
            }
            .help(showInDock ? tr("Skryť z Docku", "Hide from Dock") : tr("Zobraziť v Docku", "Show in Dock"))
            .buttonStyle(.bordered).controlSize(.small)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .help(tr("Ukončiť MacsFan", "Quit MacsFan"))
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func openMainWindow() {
        if NSApplication.shared.activationPolicy() == .accessory {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

/// Single-line fan control: index, slider, live RPM, Auto when manual.
struct CompactFanRow: View {
    @EnvironmentObject var smc: SMCController
    let fan: FanInfo

    @State private var sliderValue: Double = 0
    @State private var isDragging = false

    private var current: FanInfo { smc.fans.first(where: { $0.id == fan.id }) ?? fan }

    private var speedColor: Color {
        switch current.speedCategory {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                SpinningFanIcon(percentage: current.percentage, size: 12, color: speedColor)
                if smc.fans.count > 1 {
                    Text("\(current.id + 1)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 26, alignment: .leading)
            .help(current.name)

            Slider(value: $sliderValue, in: current.minRPM...current.maxRPM, step: 50) { editing in
                isDragging = editing
                if !editing { smc.setFanSpeed(fanIndex: current.id, rpm: sliderValue) }
            }
            .controlSize(.mini)
            .tint(speedColor)

            Text("\(Int(current.actualRPM))")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(speedColor)
                .frame(width: 36, alignment: .trailing)
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.3), value: current.actualRPM)
                .help("RPM")

            if current.isManual {
                Button("Auto") { smc.setAutoMode(fanIndex: current.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.blue)
            }
        }
        .onAppear { sliderValue = current.isManual ? current.targetRPM : current.actualRPM }
        .onChange(of: current.actualRPM) { _, v in if !isDragging && !current.isManual { sliderValue = v } }
        .onChange(of: current.targetRPM) { _, v in if !isDragging && current.isManual { sliderValue = v } }
    }
}

// MARK: - Settings

/// Relaunch the app (used after a language change — `tr()` is resolved once
/// at startup).
func relaunchApp() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    let target = Bundle.main.bundlePath.hasSuffix(".app")
        ? "open -n \"\(Bundle.main.bundlePath)\""
        : "\"\(PrivilegedWriter.executablePath)\" &"
    task.arguments = ["-c", "sleep 0.4; \(target)"]
    try? task.run()
    NSApplication.shared.terminate(nil)
}

struct SettingsView: View {
    @EnvironmentObject var smc: SMCController
    @AppStorage("showInDock") private var showInDock = true
    @AppStorage("updateInterval") private var updateInterval = 2.0
    @AppStorage("menuBarStyle") private var menuBarStyle = "icon"
    @AppStorage("restoreAutoOnQuit") private var restoreAutoOnQuit = true
    @AppStorage("failsafeEnabled") private var failsafeEnabled = true
    @AppStorage("failsafeThreshold") private var failsafeThreshold = 100.0
    @AppStorage("useFahrenheit") private var useFahrenheit = false
    @AppStorage("appLanguage") private var appLanguage = "system"
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var isBundled: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    var body: some View {
        Form {
            Section(tr("Rozhranie", "Interface")) {
                Toggle(tr("Zobraziť ikonu v Docku", "Show icon in the Dock"), isOn: Binding(
                    get: { showInDock },
                    set: { AppDelegate.setDockVisible($0) }
                ))
                Picker(tr("Ikona v hornej lište", "Menu bar icon"), selection: $menuBarStyle) {
                    Text(tr("Len ikona", "Icon only")).tag("icon")
                    Text(tr("Ikona + max. teplota", "Icon + max temperature")).tag("temp")
                    Text(tr("Ikona + max. RPM", "Icon + max RPM")).tag("rpm")
                }
                Picker(tr("Jednotky teploty", "Temperature units"), selection: $useFahrenheit) {
                    Text("°C — Celsius").tag(false)
                    Text("°F — Fahrenheit").tag(true)
                }
                Picker(tr("Jazyk", "Language"), selection: $appLanguage) {
                    Text(tr("Podľa systému", "System default")).tag("system")
                    Text("Slovenčina").tag("sk")
                    Text("English").tag("en")
                }
                .onChange(of: appLanguage) { _, _ in relaunchApp() }
                Text(tr("Zmena jazyka reštartuje aplikáciu.", "Changing the language restarts the app."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isBundled {
                    Toggle(tr("Spustiť pri prihlásení", "Launch at login"), isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { _, enable in
                            if enable { try? SMAppService.mainApp.register() }
                            else { try? SMAppService.mainApp.unregister() }
                        }
                }
            }

            Section("Monitoring") {
                Picker(tr("Interval aktualizácie", "Update interval"), selection: $updateInterval) {
                    Text(tr("1 sekunda", "1 second")).tag(1.0)
                    Text(tr("2 sekundy", "2 seconds")).tag(2.0)
                    Text(tr("5 sekúnd", "5 seconds")).tag(5.0)
                }
                .onChange(of: updateInterval) { _, _ in smc.startMonitoring() }
            }

            Section(tr("Bezpečnosť", "Safety")) {
                Toggle(tr("Pri ukončení vrátiť ventilátory na Auto", "Restore fans to Auto on quit"),
                       isOn: $restoreAutoOnQuit)
                Toggle(tr("Poistka pri kritickej teplote CPU", "CPU critical-temperature failsafe"),
                       isOn: $failsafeEnabled)
                if failsafeEnabled {
                    Picker(tr("Kritická teplota", "Critical temperature"), selection: $failsafeThreshold) {
                        ForEach([95.0, 100.0, 105.0], id: \.self) { t in
                            Text(formatTemp(t)).tag(t)
                        }
                    }
                }
            }

            Section(tr("O aplikácii", "About")) {
                LabeledContent(tr("Verzia", "Version"), value: "2.0")
                LabeledContent(tr("Platforma", "Platform"),
                               value: smc.isIntel ? "Intel" : "Apple Silicon")
                LabeledContent(tr("Ventilátory", "Fans"), value: "\(smc.fans.count)")
                LabeledContent(tr("Teplotné senzory", "Temperature sensors"),
                               value: "\(smc.temperatures.filter { $0.value != nil }.count)")
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 560)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let showInDock = UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? true
        NSApplication.shared.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        SMCController.current?.restoreAutoOnQuitIfNeeded()
    }

    static func setDockVisible(_ visible: Bool) {
        NSApplication.shared.setActivationPolicy(visible ? .regular : .accessory)
        UserDefaults.standard.set(visible, forKey: "showInDock")
        if visible { NSApplication.shared.activate(ignoringOtherApps: true) }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var smc: SMCController
    @AppStorage("menuBarStyle") private var menuBarStyle = "icon"

    var body: some View {
        switch menuBarStyle {
        case "temp":
            if let hottest = smc.hottest {
                Text("\(Image(systemName: "fan.fill")) \(formatTemp(hottest.value))")
            } else {
                Image(systemName: "fan")
            }
        case "rpm":
            if let maxRPM = smc.fans.map(\.actualRPM).max() {
                Text("\(Image(systemName: "fan.fill")) \(Int(maxRPM))")
            } else {
                Image(systemName: "fan")
            }
        default:
            Image(systemName: smc.fans.isEmpty ? "fan" : "fan.fill")
        }
    }
}

struct MacsFanApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var smc: SMCController
    @StateObject private var presetManager: PresetManager
    @StateObject private var automation: AutomationStore

    init() {
        let automationStore = AutomationStore()
        _automation = StateObject(wrappedValue: automationStore)
        _smc = StateObject(wrappedValue: SMCController(automation: automationStore))
        _presetManager = StateObject(wrappedValue: PresetManager())
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environmentObject(smc)
                .environmentObject(presetManager)
                .environmentObject(automation)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu(tr("Ventilátory", "Fans")) {
                Button(tr("Obnoviť automatický režim", "Restore automatic mode")) { smc.setAllAuto() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            MenuBarPopover()
                .environmentObject(smc)
                .environmentObject(presetManager)
                .environmentObject(automation)
        } label: {
            MenuBarLabel(smc: smc)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(smc)
        }
    }
}

// MARK: - Entry point

let kUsage = """
MacsFan — macOS fan control (single-file app)

Usage:
  macsfan                     launch the GUI
  macsfan --install [dir]     install MacsFan.app (default: /Applications)
  macsfan --uninstall         remove the installed app
  macsfan --probe             print detected fans & temperature sensors
  macsfan <fan> <rpm|auto>    privileged helper mode (run as root)
  macsfan --help              show this help
"""

let argv = CommandLine.arguments
if argv.count >= 2 && !argv[1].hasPrefix("-psn") {
    switch argv[1] {
    case "--install":   Installer.install(to: argv.count > 2 ? argv[2] : nil)
    case "--uninstall": Installer.uninstall()
    case "--probe":     HelperCLI.probe()
    case "--help", "-h": print(kUsage)
    default:            exit(HelperCLI.run(argv))
    }
} else {
    MacsFanApp.main()
}
