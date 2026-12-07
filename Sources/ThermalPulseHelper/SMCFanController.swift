import Foundation
import IOKit

/// Direct kernel AppleSMC fan controller using one persistent IOKit connection.
/// Zero IOHIDEventSystemClient, zero WindowServer.
final class SMCFanController: @unchecked Sendable {
    private struct KeySpec {
        let name: String
        let key: UInt32
        let dataSize: UInt32
        let dataType: UInt32
    }

    private struct FanChannel {
        let index: Int
        let mode: KeySpec
        let target: KeySpec
        let minSpec: KeySpec?
        let maxSpec: KeySpec?
        let fallbackMinRPM: Double
        let fallbackMaxRPM: Double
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
    private static let kSMCWriteKey: UInt8 = 6
    private static let kSMCGetKeyInfo: UInt8 = 9
    private static let typeFlt = fourCC("flt ")
    private static let typeFpe2 = fourCC("fpe2")

    private let lock = NSLock()
    private let keepaliveQueue = DispatchQueue(label: "cz.jandrly.ThermalPulse.helper.keepalive", qos: .utility)
    private var conn: io_connect_t = 0
    private var fans: [FanChannel] = []
    private var ftstSpec: KeySpec?
    private var keepaliveTimer: DispatchSourceTimer?

    private var isManual = false
    private var manualPercent: Double = 0
    private var lastError: String?

    init() {
        openSMC()
    }

    deinit {
        _ = setAuto()
        lock.lock()
        if conn != 0 {
            IOServiceClose(conn)
            conn = 0
        }
        lock.unlock()
    }

    func status() -> (alive: Bool, isManual: Bool, percent: Double, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        let alive = conn != 0 && !fans.isEmpty
        return (alive, isManual, manualPercent, lastError)
    }

    func setManual(percent: Double) -> (Bool, String?) {
        let clamped = max(0.0, min(100.0, percent))
        lock.lock()
        defer { lock.unlock() }

        guard ensureOpenLocked() else {
            let msg = "Could not open AppleSMC or discover controllable fans"
            lastError = msg
            return (false, msg)
        }

        if let err = applyManualLocked(percent: clamped) {
            lastError = err
            return (false, err)
        }

        isManual = true
        manualPercent = clamped
        lastError = nil
        startKeepaliveLocked()
        return (true, nil)
    }

    @discardableResult
    func setAuto() -> (Bool, String?) {
        lock.lock()
        defer { lock.unlock() }

        stopKeepaliveLocked()
        isManual = false
        manualPercent = 0

        guard ensureOpenLocked() else {
            let msg = "Could not open AppleSMC"
            lastError = msg
            return (false, msg)
        }

        var errors: [String] = []
        for fan in fans {
            if let err = writeUInt8Locked(fan.mode, value: 0) {
                errors.append("\(fan.mode.name): \(err)")
            }
        }
        if let ftst = ftstSpec {
            if let err = writeUInt8Locked(ftst, value: 0) {
                errors.append("Ftst: \(err)")
            }
        }

        if !errors.isEmpty {
            let msg = errors.joined(separator: "; ")
            lastError = msg
            return (false, msg)
        }

        lastError = nil
        return (true, nil)
    }

    // MARK: Keepalive (active ONLY during manual mode)

    private func startKeepaliveLocked() {
        guard keepaliveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: keepaliveQueue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            self?.keepaliveTick()
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func stopKeepaliveLocked() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    private func keepaliveTick() {
        lock.lock()
        defer { lock.unlock() }
        guard isManual, ensureOpenLocked() else {
            stopKeepaliveLocked()
            return
        }

        if let ftst = ftstSpec {
            if let cur = readBytesLocked(ftst)?.first, cur != 1 {
                _ = writeUInt8Locked(ftst, value: 1)
            }
        }

        for fan in fans {
            let targetRPM = computeTargetRPMLocked(for: fan, percent: manualPercent)
            let modeVal = readBytesLocked(fan.mode)?.first
            let targetVal = readNumberLocked(fan.target)
            if modeVal != 1 {
                _ = writeUInt8Locked(fan.mode, value: 1)
            }
            if targetVal == nil || abs((targetVal ?? -1000) - targetRPM) > 5.0 {
                _ = writeRPMLocked(fan.target, rpm: targetRPM)
            }
        }
    }

    // MARK: Core SMC apply

    private func applyManualLocked(percent: Double) -> String? {
        if let ftst = ftstSpec {
            if let err = writeUInt8Locked(ftst, value: 1) {
                return "Ftst: \(err)"
            }
        }

        for fan in fans {
            if let err = writeUInt8Locked(fan.mode, value: 1) {
                return "\(fan.mode.name): \(err)"
            }
            let targetRPM = computeTargetRPMLocked(for: fan, percent: percent)
            if let err = writeRPMLocked(fan.target, rpm: targetRPM) {
                return "\(fan.target.name): \(err)"
            }
        }
        return nil
    }

    private func computeTargetRPMLocked(for fan: FanChannel, percent: Double) -> Double {
        guard percent > 0 else { return 0 }
        let minRPM = fan.minSpec.flatMap(readNumberLocked) ?? fan.fallbackMinRPM
        let maxRPM = fan.maxSpec.flatMap(readNumberLocked) ?? fan.fallbackMaxRPM
        guard maxRPM > minRPM else { return max(0, maxRPM * (percent / 100.0)) }
        return minRPM + (percent / 100.0) * (maxRPM - minRPM)
    }

    // MARK: Discovery & connection

    private func openSMC() {
        lock.lock()
        defer { lock.unlock() }
        _ = ensureOpenLocked()
    }

    private func ensureOpenLocked() -> Bool {
        if conn == 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
            guard service != 0 else { return false }
            defer { IOObjectRelease(service) }
            var connection: io_connect_t = 0
            guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return false }
            conn = connection
        }
        if fans.isEmpty {
            discoverFanKeysLocked()
        }
        return conn != 0 && !fans.isEmpty
    }

    private func discoverFanKeysLocked() {
        ftstSpec = keySpecLocked("Ftst")
        guard let fnumSpec = keySpecLocked("FNum"),
              let fnumBytes = readBytesLocked(fnumSpec),
              let count = fnumBytes.first else {
            return
        }
        var discovered: [FanChannel] = []
        for idx in 0..<Int(count) {
            let modeSpec = keySpecLocked("F\(idx)md") ?? keySpecLocked("F\(idx)Md")
            let targetSpec = keySpecLocked("F\(idx)Tg")
            guard let modeSpec, let targetSpec else { continue }
            let minSpec = keySpecLocked("F\(idx)Mn")
            let maxSpec = keySpecLocked("F\(idx)Mx")
            let minRPM = minSpec.flatMap(readNumberLocked) ?? 0
            let maxRPM = maxSpec.flatMap(readNumberLocked) ?? 0
            discovered.append(FanChannel(
                index: idx,
                mode: modeSpec,
                target: targetSpec,
                minSpec: minSpec,
                maxSpec: maxSpec,
                fallbackMinRPM: minRPM,
                fallbackMaxRPM: maxRPM
            ))
        }
        fans = discovered
    }

    // MARK: Low-level SMC I/O

    private func callLocked(_ input: inout SMCKeyData) -> (SMCKeyData?, kern_return_t, UInt8) {
        var output = SMCKeyData()
        var outSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData>.stride, &output, &outSize)
        if kr == KERN_SUCCESS && output.result == 0 {
            return (output, kr, output.result)
        }
        return (nil, kr, output.result)
    }

    private func keySpecLocked(_ name: String) -> KeySpec? {
        let key = Self.fourCC(name)
        var input = SMCKeyData()
        input.key = key
        input.data8 = Self.kSMCGetKeyInfo
        let (info, _, _) = callLocked(&input)
        guard let info else { return nil }
        return KeySpec(name: name, key: key, dataSize: info.keyInfo.0, dataType: info.keyInfo.1)
    }

    private func readBytesLocked(_ spec: KeySpec) -> [UInt8]? {
        var input = SMCKeyData()
        input.key = spec.key
        input.keyInfo = (spec.dataSize, spec.dataType, 0)
        input.data8 = Self.kSMCReadKey
        let (out, _, _) = callLocked(&input)
        guard let out else { return nil }
        return withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(spec.dataSize))) }
    }

    private func readNumberLocked(_ spec: KeySpec) -> Double? {
        guard let b = readBytesLocked(spec) else { return nil }
        if spec.dataType == Self.typeFlt, b.count == 4 {
            let v = b.withUnsafeBytes { $0.load(as: Float.self) }
            return v.isFinite ? Double(v) : nil
        }
        if spec.dataType == Self.typeFpe2, b.count == 2 {
            let raw = UInt16(b[0]) << 8 | UInt16(b[1])
            return Double(raw) / 4.0
        }
        return nil
    }

    private func writeUInt8Locked(_ spec: KeySpec, value: UInt8) -> String? {
        writeBytesLocked(spec, bytes: [value])
    }

    private func writeRPMLocked(_ spec: KeySpec, rpm: Double) -> String? {
        let safeRPM = max(0.0, rpm)
        if spec.dataType == Self.typeFlt && spec.dataSize == 4 {
            let f = Float(safeRPM)
            let bytes = withUnsafeBytes(of: f) { Array($0) }
            return writeBytesLocked(spec, bytes: bytes)
        }
        if spec.dataType == Self.typeFpe2 && spec.dataSize == 2 {
            let raw = UInt16(clamping: Int((min(16383.75, safeRPM) * 4.0).rounded()))
            return writeBytesLocked(spec, bytes: [UInt8(raw >> 8), UInt8(raw & 0xff)])
        }
        return "Unsupported target key type/size (\(spec.dataSize))"
    }

    private func writeBytesLocked(_ spec: KeySpec, bytes: [UInt8]) -> String? {
        guard bytes.count == Int(spec.dataSize), bytes.count <= 32 else {
            return "Byte count mismatch (\(bytes.count) vs \(spec.dataSize))"
        }
        var input = SMCKeyData()
        input.key = spec.key
        input.keyInfo = (spec.dataSize, spec.dataType, 0)
        input.data8 = Self.kSMCWriteKey
        withUnsafeMutableBytes(of: &input.bytes) { dest in
            for i in 0..<bytes.count {
                dest[i] = bytes[i]
            }
        }
        let (out, kr, res) = callLocked(&input)
        if out != nil { return nil }
        return "SMC write failed (kr=\(kr), res=\(res))"
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
