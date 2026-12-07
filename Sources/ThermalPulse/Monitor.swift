import Foundation
import Observation
import ServiceManagement

struct TempSample: Identifiable, Sendable {
    var date: Date
    var cpu: Double
    var gpu: Double
    var id: Date { date }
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

    /// Only property observed by the MenuBarExtra label.
    private(set) var band: ThermalBand = .normal

    /// Properties observed only while the popover panel is open.
    private(set) var reading: ThermalReading?
    private(set) var history: [TempSample] = []
    private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled

    let chipName = SMCReader.chipName

    @ObservationIgnored private let smc = SMCReader()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var panelOpen = false
    @ObservationIgnored private var bufferedHistory: [TempSample] = []

    init() {
        startLoop()
    }

    func panelOpened() {
        panelOpen = true
        history = bufferedHistory
        startLoop()
    }

    func panelClosed() {
        panelOpen = false
        startLoop()
    }

    func refresh() {
        Task { await pollOnce(full: true) }
    }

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
            if let peak = r.diePeak { updateBand(peak) }
            appendHistory(date: r.date, cpu: r.cpuPeak, gpu: r.gpuPeak, publish: true)
        } else {
            let (cpu, gpu) = await Task.detached(priority: .utility) { smc.readHotPeak() }.value
            let peak = max(cpu ?? 0, gpu ?? 0)
            if peak > 0 { updateBand(peak) }
            // Record into non-observed buffer while closed so zero SwiftUI updates fire.
            appendHistory(date: Date(), cpu: cpu, gpu: gpu, publish: false)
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
