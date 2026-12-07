import AppKit
import Foundation
import Observation
import ServiceManagement
import ThermalPulseShared

struct TempSample: Identifiable, Sendable {
    var date: Date
    var cpu: Double
    var gpu: Double
    var id: Date { date }
}

enum FanControlMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case manual = "Manual"
    var id: Self { self }
}

enum ThermalBand: Equatable, Sendable {
    case normal   // < 90 C
    case warm     // >= 90 C (orange)
    case hot      // >= 100 C (red)

    func next(for peak: Double) -> ThermalBand {
        // 2 C hysteresis prevents rapid menu bar redraws around thresholds.
        switch self {
        case .hot:
            if peak >= 98 { return .hot }
            return peak >= 90 ? .warm : .normal
        case .warm:
            if peak >= 100 { return .hot }
            return peak >= 88 ? .warm : .normal
        case .normal:
            if peak >= 100 { return .hot }
            return peak >= 90 ? .warm : .normal
        }
    }
}

/// Polls AppleSMC directly. While closed, touches zero @Observable properties
/// unless the peak CPU/GPU die temperature crosses 90 C or 100 C.
@MainActor @Observable
final class Monitor {
    static let backgroundInterval: Duration = .seconds(5)
    static let openInterval: Duration = .seconds(2)
    static let historyWindow: TimeInterval = 3600
    static let sliderThrottleInterval: Duration = .milliseconds(100)
    static let failsafeTempC: Double = 100.0
    static let failsafeMinManualPercent: Double = 80.0

    /// Only property observed by the MenuBarExtra label.
    private(set) var band: ThermalBand = .normal

    /// Properties observed only while the popover panel is open.
    private(set) var reading: ThermalReading?
    private(set) var history: [TempSample] = []
    private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled

    /// Fan control state (observed only by the open popover).
    private(set) var helperStatus: SMAppService.Status = .notRegistered
    private(set) var fanMode: FanControlMode = .auto
    var manualPercent: Double = 50
    private(set) var fanControlError: String?
    private(set) var thermalFailsafeNote: String?

    let chipName = SMCReader.chipName

    @ObservationIgnored private let smc = SMCReader()
    @ObservationIgnored private let fanClient = FanControlClient()
    @ObservationIgnored private let helperDaemon = SMAppService.daemon(plistName: ThermalPulseHelperConstants.launchDaemonPlistName)
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sliderDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var lastSliderSendTime: ContinuousClock.Instant?
    @ObservationIgnored private var panelOpen = false
    @ObservationIgnored private var bufferedHistory: [TempSample] = []
    @ObservationIgnored private var activeManualMode = false
    @ObservationIgnored private var activeManualPercent: Double = 50
    @ObservationIgnored private var pendingThermalFailsafeNote: String?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cleanupBeforeTermination()
            }
        }
        startLoop()
    }

    func panelOpened() {
        panelOpen = true
        history = bufferedHistory
        fanMode = activeManualMode ? .manual : .auto
        if let note = pendingThermalFailsafeNote {
            thermalFailsafeNote = note
            pendingThermalFailsafeNote = nil
        }
        refreshHelperStatus()
        startLoop()
    }

    func panelClosed() {
        panelOpen = false
        startLoop()
    }

    func refresh() {
        refreshHelperStatus()
        Task { await pollOnce(full: true) }
    }

    // MARK: Fan Control

    func refreshHelperStatus() {
        let status = helperDaemon.status
        helperStatus = status
        if status == .enabled {
            Task { await syncHelperStatus() }
        }
    }

    func registerHelper() {
        do {
            try helperDaemon.register()
            fanControlError = nil
        } catch {
            let status = helperDaemon.status
            if status != .requiresApproval && status != .enabled {
                fanControlError = error.localizedDescription
            } else {
                fanControlError = nil
            }
        }
        helperStatus = helperDaemon.status
        if helperStatus == .enabled {
            Task { await syncHelperStatus() }
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setFanMode(_ mode: FanControlMode) {
        thermalFailsafeNote = nil
        pendingThermalFailsafeNote = nil
        fanControlError = nil
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil

        switch mode {
        case .auto:
            fanMode = .auto
            activeManualMode = false
            Task {
                let (ok, err) = await fanClient.setAuto()
                if !ok {
                    fanControlError = err ?? "Failed to restore Auto mode"
                }
                await pollOnce(full: panelOpen)
            }
        case .manual:
            if let peak = reading?.diePeak,
               peak >= Self.failsafeTempC,
               manualPercent < Self.failsafeMinManualPercent {
                thermalFailsafeNote = String(format: "Die temp is %.0f°C — set at least 80%% or stay in Auto", peak)
                fanMode = .auto
                activeManualMode = false
                return
            }
            let target = manualPercent.rounded()
            manualPercent = target
            fanMode = .manual
            activeManualMode = true
            activeManualPercent = target
            lastSliderSendTime = .now
            Task {
                await applyManualToHelper(percent: target)
            }
        }
    }

    func setManualPercent(_ newValue: Double) {
        let clamped = max(0, min(100, newValue.rounded()))
        manualPercent = clamped
        thermalFailsafeNote = nil
        pendingThermalFailsafeNote = nil
        fanControlError = nil

        guard fanMode == .manual else { return }
        activeManualPercent = clamped

        sliderDebounceTask?.cancel()
        let now = ContinuousClock.now
        let delay: Duration
        if let last = lastSliderSendTime {
            let elapsed = last.duration(to: now)
            delay = elapsed >= Self.sliderThrottleInterval ? .zero : (Self.sliderThrottleInterval - elapsed)
        } else {
            delay = .zero
        }

        sliderDebounceTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, self.activeManualMode else { return }
            let percentToSend = self.activeManualPercent
            self.lastSliderSendTime = .now
            await self.applyManualToHelper(percent: percentToSend)
        }
    }

    func cleanupBeforeTermination() {
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        if activeManualMode {
            activeManualMode = false
            fanClient.setAutoSynchronously(timeout: 1.5)
        } else {
            fanClient.invalidate()
        }
    }

    private func syncHelperStatus() async {
        let status = await fanClient.getStatus()
        guard status.alive else {
            if let err = status.error, panelOpen {
                fanControlError = err
            }
            return
        }
        fanControlError = nil
        activeManualMode = status.isManual
        if status.isManual {
            let rounded = max(0, min(100, status.percent.rounded()))
            activeManualPercent = rounded
            if panelOpen {
                manualPercent = rounded
            }
        }
        if panelOpen {
            fanMode = status.isManual ? .manual : .auto
        }
    }

    private func applyManualToHelper(percent: Double) async {
        let (ok, err) = await fanClient.setManual(percent: percent)
        if !ok {
            activeManualMode = false
            if panelOpen {
                fanMode = .auto
                fanControlError = err ?? "Helper rejected manual fan request"
                helperStatus = helperDaemon.status
            }
        } else if panelOpen {
            fanControlError = nil
        }
    }

    // MARK: Polling & Thermal Failsafe

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce(full: self.panelOpen)
                try? await Task.sleep(for: self.panelOpen ? Self.openInterval : Self.backgroundInterval)
            }
        }
    }

    private func pollOnce(full: Bool) async {
        guard let smc else { return }
        if full {
            let r = await Task.detached(priority: .utility) { smc.readAll() }.value
            reading = r
            if let peak = r.diePeak {
                updateBand(peak)
                checkThermalFailsafe(peak: peak, publish: true)
            }
            appendHistory(date: r.date, cpu: r.cpuPeak, gpu: r.gpuPeak, publish: true)
        } else {
            let (cpu, gpu) = await Task.detached(priority: .utility) { smc.readHotPeak() }.value
            let peak = max(cpu ?? 0, gpu ?? 0)
            if peak > 0 {
                updateBand(peak)
                checkThermalFailsafe(peak: peak, publish: false)
            }
            // Record into non-observed buffer while closed so zero SwiftUI updates fire.
            appendHistory(date: Date(), cpu: cpu, gpu: gpu, publish: false)
        }
    }

    private func checkThermalFailsafe(peak: Double, publish: Bool) {
        guard activeManualMode,
              activeManualPercent < Self.failsafeMinManualPercent,
              peak >= Self.failsafeTempC else { return }

        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        activeManualMode = false

        let note = String(format: "Thermal failsafe switched fans to Auto at %.0f°C", peak)
        if publish {
            fanMode = .auto
            thermalFailsafeNote = note
        } else {
            pendingThermalFailsafeNote = note
        }

        Task {
            _ = await fanClient.setAuto()
        }
    }

    private func updateBand(_ peak: Double) {
        let next = band.next(for: peak)
        if next != band { band = next }
    }

    private func appendHistory(date: Date, cpu: Double?, gpu: Double?, publish: Bool) {
        guard let cpu, let gpu else { return }
        let minGap: TimeInterval = publish ? 2 : 15
        if let last = bufferedHistory.last, date.timeIntervalSince(last.date) < minGap { return }
        bufferedHistory.append(TempSample(date: date, cpu: cpu, gpu: gpu))
        let cutoff = date.addingTimeInterval(-Self.historyWindow)
        bufferedHistory.removeAll { $0.date < cutoff }
        if publish { history = bufferedHistory }
    }

    func setLaunchesAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Launch at login: \(error.localizedDescription)")
        }
        launchesAtLogin = SMAppService.mainApp.status == .enabled
    }
}
