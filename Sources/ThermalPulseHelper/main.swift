import Foundation
import Security
import ThermalPulseShared

final class HelperService: NSObject, ThermalPulseHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    private let smc = SMCFanController()
    private let clientRequirement: String?
    private let clientsLock = NSLock()
    private var activeClients: Set<ObjectIdentifier> = []

    override init() {
        self.clientRequirement = Self.buildClientRequirement()
        super.init()
        if let req = clientRequirement {
            NSLog("ThermalPulseHelper started; client requirement configured: \(req)")
        } else {
            NSLog("ThermalPulseHelper started without valid Team ID; rejecting all XPC clients (fail-closed)")
        }
    }

    func restoreAutoOnShutdown() {
        _ = smc.setAuto()
    }

    // MARK: NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        guard let requirement = clientRequirement else {
            NSLog("ThermalPulseHelper: rejecting client (missing valid helper Team ID)")
            return false
        }

        // Verify client code signature + audit token at libxpc layer before dispatching any call.
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.exportedInterface = NSXPCInterface(with: ThermalPulseHelperProtocol.self)
        newConnection.exportedObject = self

        let connID = ObjectIdentifier(newConnection)
        clientsLock.lock()
        activeClients.insert(connID)
        clientsLock.unlock()

        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.clientsLock.lock()
            self.activeClients.remove(connID)
            let noClientsLeft = self.activeClients.isEmpty
            self.clientsLock.unlock()

            if noClientsLeft {
                NSLog("ThermalPulseHelper: client invalidated; restoring automatic fan control")
                _ = self.smc.setAuto()
            }
        }

        newConnection.resume()
        return true
    }

    // MARK: ThermalPulseHelperProtocol

    func setManual(percent: Double, reply: @escaping @Sendable (Bool, String?) -> Void) {
        let (ok, err) = smc.setManual(percent: percent)
        reply(ok, err)
    }

    func setAuto(reply: @escaping @Sendable (Bool, String?) -> Void) {
        let (ok, err) = smc.setAuto()
        reply(ok, err)
    }

    func getStatus(reply: @escaping @Sendable (Bool, Bool, Double, String?) -> Void) {
        let st = smc.status()
        reply(st.alive, st.isManual, st.percent, st.error)
    }

    // MARK: Code Signing Requirement

    private static func buildClientRequirement() -> String? {
        guard let teamID = selfTeamIdentifier() else { return nil }
        let candidate =
            "identifier \"\(ThermalPulseHelperConstants.appBundleIdentifier)\" " +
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

    private static func selfTeamIdentifier() -> String? {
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
        return teamID
    }
}

let service = HelperService()

// Restore automatic fan control cleanly on SIGTERM / SIGINT.
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler {
    NSLog("ThermalPulseHelper: received SIGTERM; restoring automatic fan control")
    service.restoreAutoOnShutdown()
    exit(0)
}
termSource.resume()

let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
intSource.setEventHandler {
    NSLog("ThermalPulseHelper: received SIGINT; restoring automatic fan control")
    service.restoreAutoOnShutdown()
    exit(0)
}
intSource.resume()

let listener = NSXPCListener(machServiceName: ThermalPulseHelperConstants.machServiceName)
listener.delegate = service
listener.resume()
dispatchMain()
