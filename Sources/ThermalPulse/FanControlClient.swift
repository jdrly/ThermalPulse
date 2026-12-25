import Foundation
import Security
import ThermalPulseShared

struct HelperStatus: Sendable {
    var alive: Bool
    var isManual: Bool
    var percent: Double
    var error: String?
}

/// Privileged XPC client for cz.jandrly.ThermalPulse.helper.
/// Connects lazily on demand and never touches WindowServer or IOHIDEventSystemClient.
final class FanControlClient: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let helperRequirement: String?

    init() {
        self.helperRequirement = Self.buildHelperRequirement()
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        lock.lock()
        let conn = connection
        connection = nil
        lock.unlock()
        conn?.invalidate()
    }

    func setManual(percent: Double) async -> (Bool, String?) {
        await withCheckedContinuation { continuation in
            let box = ResumeOnce<(Bool, String?)>(continuation)
            let conn = getOrCreateConnection()
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ error in
                box.resume((false, error.localizedDescription))
            }) as? ThermalPulseHelperProtocol else {
                box.resume((false, "Failed to create helper XPC proxy"))
                return
            }
            proxy.setManual(percent: percent) { ok, err in
                box.resume((ok, err))
            }
        }
    }

    func setAuto() async -> (Bool, String?) {
        await withCheckedContinuation { continuation in
            let box = ResumeOnce<(Bool, String?)>(continuation)
            let conn = getOrCreateConnection()
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ error in
                box.resume((false, error.localizedDescription))
            }) as? ThermalPulseHelperProtocol else {
                box.resume((false, "Failed to create helper XPC proxy"))
                return
            }
            proxy.setAuto { ok, err in
                box.resume((ok, err))
            }
        }
    }

    func getStatus() async -> HelperStatus {
        await withCheckedContinuation { continuation in
            let box = ResumeOnce<HelperStatus>(continuation)
            let conn = getOrCreateConnection()
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ error in
                box.resume(HelperStatus(alive: false, isManual: false, percent: 0, error: error.localizedDescription))
            }) as? ThermalPulseHelperProtocol else {
                box.resume(HelperStatus(alive: false, isManual: false, percent: 0, error: "Failed to create helper XPC proxy"))
                return
            }
            proxy.getStatus { alive, isManual, percent, err in
                box.resume(HelperStatus(alive: alive, isManual: isManual, percent: percent, error: err))
            }
        }
    }

    /// Synchronous failsafe call used during app termination so fans return to Auto before exit.
    func setAutoSynchronously(timeout: TimeInterval = 1.5) {
        let conn = getOrCreateConnection()
        let sem = DispatchSemaphore(value: 0)
        if let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
            sem.signal()
        }) as? ThermalPulseHelperProtocol {
            proxy.setAuto { _, _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + timeout)
        }
        invalidate()
    }

    private func getOrCreateConnection() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let existing = connection { return existing }

        let conn = NSXPCConnection(machServiceName: ThermalPulseHelperConstants.machServiceName, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: ThermalPulseHelperProtocol.self)
        if let req = helperRequirement {
            conn.setCodeSigningRequirement(req)
        }
        conn.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.connection === conn { self.connection = nil }
            self.lock.unlock()
        }
        conn.interruptionHandler = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.connection === conn { self.connection = nil }
            self.lock.unlock()
        }
        conn.resume()
        connection = conn
        return conn
    }

    private static func buildHelperRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty,
              teamID.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            return nil
        }
        let candidate =
            "identifier \"\(ThermalPulseHelperConstants.helperBundleIdentifier)\" " +
            "and anchor apple generic " +
            "and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ " +
            "and certificate leaf[subject.OU] = \"\(teamID)\""
        var req: SecRequirement?
        guard SecRequirementCreateWithString(candidate as CFString, [], &req) == errSecSuccess else {
            return nil
        }
        return candidate
    }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}
