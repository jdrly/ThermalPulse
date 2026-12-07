import Foundation
import IOKit

struct FanReading: Identifiable, Sendable {
    var id: Int
    var rpm: Double
    var minRPM: Double
    var maxRPM: Double

    var label: String { id == 0 ? "Left Fan" : id == 1 ? "Right Fan" : "Fan \(id + 1)" }
    var percent: Double {
        guard maxRPM > 0, rpm > 0 else { return 0 }
        return max(0, min(100, (rpm / maxRPM) * 100))
    }
}

struct ThermalReading: Sendable {
    var date: Date
    var cpuPeak: Double?
    var cpuAvg: Double?
    var gpuPeak: Double?
    var gpuAvg: Double?
    var socPeak: Double?
    var ssdTemp: Double?
    var batteryTemp: Double?
    var ambientTemp: Double?
    var fans: [FanReading]
    var thermalState: ProcessInfo.ThermalState

    var diePeak: Double? {
        switch (cpuPeak, gpuPeak) {
        case let (c?, g?): max(c, g)
        case let (c?, nil): c
        case let (nil, g?): g
        case (nil, nil): nil
        }
    }
}

/// Direct kernel AppleSMC reader using one persistent IOKit connection.
/// Never touches IOHIDEventSystemClient or WindowServer.
final class SMCReader: @unchecked Sendable {
    private struct KeySpec {
        let key: UInt32
        let dataSize: UInt32
        let dataType: UInt32
    }

    private struct FanSpec {
        let index: Int
        let actual: KeySpec
        let minRPM: Double
        let maxRPM: Double
    }

    private struct SMCKeyData {
        typealias Bytes32 = (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        )
        var key: UInt32 = 0
        var vers: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var pLimitData: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var keyInfo: (UInt32, UInt32, UInt8) = (0, 0, 0)
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes32 = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    private static let kSMCReadKey: UInt8 = 5
    private static let kSMCGetKeyFromIndex: UInt8 = 8
    private static let kSMCGetKeyInfo: UInt8 = 9
    private static let typeFlt = fourCC("flt ")
    private static let typeSp78 = fourCC("sp78")
    private static let typeFpe2 = fourCC("fpe2")

    private let lock = NSLock()
    private var conn: io_connect_t = 0
    private var cpuKeys: [KeySpec] = []
    private var gpuKeys: [KeySpec] = []
    private var socKeys: [KeySpec] = []
    private var ssdKeys: [KeySpec] = []
    private var batteryKeys: [KeySpec] = []
    private var ambientKeys: [KeySpec] = []
    private var fanSpecs: [FanSpec] = []

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        self.conn = connection
        discoverKeys()
    }

    deinit {
        if conn != 0 { IOServiceClose(conn) }
    }

    /// Lightweight background check: reads only CPU + GPU die sensors directly from AppleSMC.
    func readHotPeak() -> (cpu: Double?, gpu: Double?) {
        lock.lock()
        defer { lock.unlock() }
        let cpu = cpuKeys.compactMap(readTemp).max()
        let gpu = gpuKeys.compactMap(readTemp).max()
        return (cpu, gpu)
    }

    /// Full read for the open popover.
    func readAll() -> ThermalReading {
        lock.lock()
        defer { lock.unlock() }
        let cpus = cpuKeys.compactMap(readTemp)
        let gpus = gpuKeys.compactMap(readTemp)
        let socs = socKeys.compactMap(readTemp)
        let ssds = ssdKeys.compactMap(readTemp)
        let bats = batteryKeys.compactMap(readTemp)
        let ambs = ambientKeys.compactMap(readTemp)
        let fans = fanSpecs.map { spec in
            FanReading(
                id: spec.index,
                rpm: readNumber(spec.actual) ?? 0,
                minRPM: spec.minRPM,
                maxRPM: spec.maxRPM
            )
        }
        return ThermalReading(
            date: Date(),
            cpuPeak: cpus.max(),
            cpuAvg: cpus.isEmpty ? nil : cpus.reduce(0, +) / Double(cpus.count),
            gpuPeak: gpus.max(),
            gpuAvg: gpus.isEmpty ? nil : gpus.reduce(0, +) / Double(gpus.count),
            socPeak: socs.max(),
            ssdTemp: ssds.max(),
            batteryTemp: bats.isEmpty ? nil : bats.reduce(0, +) / Double(bats.count),
            ambientTemp: ambs.isEmpty ? nil : ambs.reduce(0, +) / Double(ambs.count),
            fans: fans,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    // MARK: Discovery

    private func discoverKeys() {
        guard let countBytes = readRawBytes(Self.fourCC("#KEY")), countBytes.count == 4 else { return }
        let total = countBytes.reduce(0) { ($0 << 8) | Int($1) }

        for i in 0..<total {
            var input = SMCKeyData()
            input.data8 = Self.kSMCGetKeyFromIndex
            input.data32 = UInt32(i)
            guard let res = call(&input) else { continue }
            let name = Self.unFourCC(res.key)
            guard name.hasPrefix("T") else { continue }
            let prefix = String(name.prefix(2))
            // Exclude synthetic fan targets (Tf*), power/current/offset channels (TD*, TV*, TP*, TR*, TU*).
            guard ["Tp", "Tg", "Tm", "TH", "TN", "TB", "TA", "Ta"].contains(prefix) else { continue }
            guard let spec = keySpec(res.key),
                  spec.dataType == Self.typeFlt || spec.dataType == Self.typeSp78,
                  let val = readTemp(spec), val > 10 && val < 125 else { continue }
            switch prefix {
            case "Tp": cpuKeys.append(spec)
            case "Tg": gpuKeys.append(spec)
            case "Tm": socKeys.append(spec)
            case "TH", "TN": ssdKeys.append(spec)
            case "TB": batteryKeys.append(spec)
            case "TA", "Ta": ambientKeys.append(spec)
            default: break
            }
        }

        if let fnum = readRawBytes(Self.fourCC("FNum")), let count = fnum.first {
            for idx in 0..<Int(count) {
                guard let ac = keySpec(Self.fourCC("F\(idx)Ac")) else { continue }
                let mn = keySpec(Self.fourCC("F\(idx)Mn")).flatMap(readNumber) ?? 0
                let mx = keySpec(Self.fourCC("F\(idx)Mx")).flatMap(readNumber) ?? 0
                fanSpecs.append(FanSpec(index: idx, actual: ac, minRPM: mn, maxRPM: mx))
            }
        }
    }

    // MARK: Low-level SMC

    private func call(_ input: inout SMCKeyData) -> SMCKeyData? {
        var output = SMCKeyData()
        var outSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData>.stride, &output, &outSize)
        return kr == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    private func keySpec(_ key: UInt32) -> KeySpec? {
        var input = SMCKeyData()
        input.key = key
        input.data8 = Self.kSMCGetKeyInfo
        guard let info = call(&input) else { return nil }
        return KeySpec(key: key, dataSize: info.keyInfo.0, dataType: info.keyInfo.1)
    }

    private func readRawBytes(_ key: UInt32) -> [UInt8]? {
        guard let spec = keySpec(key) else { return nil }
        return readBytes(spec)
    }

    private func readBytes(_ spec: KeySpec) -> [UInt8]? {
        var input = SMCKeyData()
        input.key = spec.key
        input.keyInfo = (spec.dataSize, spec.dataType, 0)
        input.data8 = Self.kSMCReadKey
        guard let out = call(&input) else { return nil }
        return withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(spec.dataSize))) }
    }

    private func readNumber(_ spec: KeySpec) -> Double? {
        guard let b = readBytes(spec) else { return nil }
        if spec.dataType == Self.typeFlt, b.count == 4 {
            let v = b.withUnsafeBytes { $0.load(as: Float.self) }
            return v.isFinite ? Double(v) : nil
        }
        if spec.dataType == Self.typeSp78, b.count == 2 {
            let raw = Int16(b[0]) << 8 | Int16(b[1])
            return Double(raw) / 256.0
        }
        if spec.dataType == Self.typeFpe2, b.count == 2 {
            let raw = UInt16(b[0]) << 8 | UInt16(b[1])
            return Double(raw) / 4.0
        }
        return nil
    }

    private func readTemp(_ spec: KeySpec) -> Double? {
        guard let v = readNumber(spec), v > 10 && v < 125 else { return nil }
        return v
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func unFourCC(_ v: UInt32) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    static var chipName: String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 1 else { return "Apple Silicon" }
        var buf = [UInt8](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self)
    }
}
