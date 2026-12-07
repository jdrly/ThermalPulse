import Foundation

public enum ThermalPulseHelperConstants {
    public static let appBundleIdentifier = "cz.jandrly.ThermalPulse"
    public static let helperBundleIdentifier = "cz.jandrly.ThermalPulse.helper"
    public static let machServiceName = "cz.jandrly.ThermalPulse.helper"
    public static let launchDaemonPlistName = "cz.jandrly.ThermalPulse.helper.plist"
}

@objc public protocol ThermalPulseHelperProtocol {
    func setManual(percent: Double, reply: @escaping @Sendable (Bool, String?) -> Void)
    func setAuto(reply: @escaping @Sendable (Bool, String?) -> Void)
    func getStatus(reply: @escaping @Sendable (Bool, Bool, Double, String?) -> Void)
}
