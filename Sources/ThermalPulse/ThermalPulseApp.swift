import AppKit
import Charts
import ServiceManagement
import SwiftUI

@main
struct ThermalPulseApp: App {
    @State private var monitor = Monitor()

    var body: some Scene {
        MenuBarExtra {
            Panel(monitor: monitor)
        } label: {
            Image(nsImage: StatusIcons.image(for: monitor.band))
        }
        .menuBarExtraStyle(.window)
    }
}

/// Pre-rendered menu bar icons: monochrome template below 90 C, explicit orange/red
/// non-template images at >= 90 C and >= 100 C so macOS does not strip the alert color.
@MainActor
private enum StatusIcons {
    private static let normal: NSImage = makeSymbol("thermometer.medium", color: nil)
    private static let warm: NSImage = makeSymbol("thermometer.high", color: .systemOrange)
    private static let hot: NSImage = makeSymbol("thermometer.high", color: .systemRed)

    static func image(for band: ThermalBand) -> NSImage {
        switch band {
        case .normal: normal
        case .warm: warm
        case .hot: hot
        }
    }

    private static func makeSymbol(_ name: String, color: NSColor?) -> NSImage {
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "ThermalPulse") ?? NSImage()
        let sizeConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        if let color {
            let palette = NSImage.SymbolConfiguration(paletteColors: [color])
            let configured = base.withSymbolConfiguration(sizeConfig.applying(palette)) ?? base
            configured.isTemplate = false
            return configured
        }
        let configured = base.withSymbolConfiguration(sizeConfig) ?? base
        configured.isTemplate = true
        return configured
    }
}

// MARK: - Panel

private struct Panel: View {
    let monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Header(monitor: monitor)
            Gauges(reading: monitor.reading)
            HistoryChart(history: monitor.history)
            if monitor.reading == nil || !(monitor.reading?.fans.isEmpty ?? true) {
                Divider()
                FanControlSection(monitor: monitor)
            }
            Divider()
            SensorsGrid(reading: monitor.reading)
            Divider()
            Footer(monitor: monitor)
        }
        .padding(16)
        .frame(width: 340)
        .onAppear { monitor.panelOpened() }
        .onDisappear { monitor.panelClosed() }
    }
}

// MARK: - Header

private struct Header: View {
    let monitor: Monitor

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(dotColor.gradient)
                .frame(width: 10, height: 10)
                .shadow(color: dotColor.opacity(0.6), radius: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(monitor.chipName).font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Button(action: monitor.refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.body.weight(.semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .help("Refresh now")
            .keyboardShortcut("r")
        }
    }

    private var dotColor: Color {
        switch monitor.band {
        case .normal: .green
        case .warm: .orange
        case .hot: .red
        }
    }

    private var subtitle: String {
        guard let r = monitor.reading else { return "Reading SMC…" }
        let state = thermalStateLabel(r.thermalState)
        if let peak = r.diePeak {
            return String(format: "Peak %.0f°C · %@", peak, state)
        }
        return state
    }
}

// MARK: - Gauges

private struct Gauges: View {
    let reading: ThermalReading?

    var body: some View {
        HStack(spacing: 0) {
            TempRing(title: "CPU", temp: reading?.cpuPeak,
                     detail: reading?.cpuAvg.map { String(format: "avg %.0f°C", $0) } ?? "–")
            TempRing(title: "GPU", temp: reading?.gpuPeak,
                     detail: reading?.gpuAvg.map { String(format: "avg %.0f°C", $0) } ?? "–")
            TempRing(title: "SoC / RAM", temp: reading?.socPeak,
                     detail: "peak")
        }
    }
}

private struct TempRing: View {
    let title: String
    let temp: Double?
    let detail: String

    var body: some View {
        let fraction = temp.map { max(0, min(1, $0 / 110.0)) } ?? 0
        let colors = ringColors(for: temp)
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 7)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(AngularGradient(colors: colors + [colors[0]], center: .center),
                            style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: colors.last!.opacity(0.35), radius: 3)
                    .animation(.smooth(duration: 0.4), value: fraction)
                Text(temp.map { String(format: "%.0f°", $0) } ?? "–")
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: temp ?? 0))
                    .animation(.snappy, value: temp)
            }
            .frame(width: 64, height: 64)
            Text(title).font(.caption.weight(.semibold))
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func ringColors(for temp: Double?) -> [Color] {
        guard let t = temp else { return [.teal, .blue] }
        if t >= 100 { return [.red, .pink] }
        if t >= 90 { return [.orange, .red] }
        if t >= 75 { return [.yellow, .orange] }
        return [.teal, .blue]
    }
}

// MARK: - 1h History

private struct HistoryChart: View {
    let history: [TempSample]

    private struct Point: Identifiable {
        let date: Date
        let temp: Double
        let series: String
        var id: String { "\(series)-\(date.timeIntervalSinceReferenceDate)" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("History (1h)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let last = history.last {
                    Text(String(format: "CPU %.0f° · GPU %.0f°", last.cpu, last.gpu))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            let points = chartPoints
            if points.count < 4 {
                Text("Collecting samples…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .center)
            } else {
                Chart {
                    RuleMark(y: .value("Warm", 90))
                        .foregroundStyle(.orange.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    RuleMark(y: .value("Hot", 100))
                        .foregroundStyle(.red.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    ForEach(points) { point in
                        LineMark(x: .value("Time", point.date), y: .value("°C", point.temp))
                            .foregroundStyle(by: .value("Sensor", point.series))
                            .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round))
                            .interpolationMethod(.monotone)
                    }
                }
                .chartForegroundStyleScale(["CPU": Color.blue, "GPU": Color.orange])
                .chartYScale(domain: 20...110)
                .chartYAxis {
                    AxisMarks(values: [30, 60, 90, 100]) { value in
                        AxisGridLine().foregroundStyle(.quaternary)
                        AxisValueLabel { Text("\(value.as(Int.self) ?? 0)°").font(.caption2) }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisValueLabel(format: .dateTime.hour().minute(), centered: false)
                            .font(.caption2)
                    }
                }
                .chartLegend(position: .top, alignment: .leading, spacing: 4)
                .frame(height: 96)
            }
        }
    }

    private var chartPoints: [Point] {
        let stride = max(1, history.count / 120)
        let thinned = history.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        return thinned.flatMap {
            [Point(date: $0.date, temp: $0.cpu, series: "CPU"),
             Point(date: $0.date, temp: $0.gpu, series: "GPU")]
        }
    }
}

// MARK: - Fan Control

private struct FanControlSection: View {
    let monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Fan Control", systemImage: monitor.fanMode == .manual ? "fan.fill" : "fan")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if monitor.helperStatus == .enabled {
                    Picker("Fan Mode", selection: Binding(
                        get: { monitor.fanMode },
                        set: { monitor.setFanMode($0) }
                    )) {
                        ForEach(FanControlMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 136)
                }
            }

            switch monitor.helperStatus {
            case .enabled:
                if monitor.fanMode == .manual {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Target Speed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(targetSpeedText)
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { monitor.manualPercent },
                            set: { monitor.setManualPercent($0) }
                        ), in: 0...100, step: 1)
                        .controlSize(.small)
                    }
                }
            case .requiresApproval:
                HStack(spacing: 8) {
                    Text("Approve helper in Login Items to enable fan control.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Login Items") {
                        monitor.openLoginItemsSettings()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            default:
                HStack(spacing: 8) {
                    Text("Enable root helper to unlock manual fan control.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Enable") {
                        monitor.registerHelper()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }

            if let note = monitor.thermalFailsafeNote {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption2)
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let error = monitor.fanControlError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var targetSpeedText: String {
        let pct = Int(monitor.manualPercent.rounded())
        guard pct > 0 else { return "0% · Off" }
        if let fan = monitor.reading?.fans.first, fan.maxRPM > fan.minRPM {
            let rpm = fan.minRPM + (Double(pct) / 100.0) * (fan.maxRPM - fan.minRPM)
            let formattedRPM = Self.rpmFormatter.string(from: NSNumber(value: Int(rpm.rounded()))) ?? "\(Int(rpm.rounded()))"
            return "\(pct)% · \(formattedRPM) RPM"
        }
        return "\(pct)%"
    }

    private static let rpmFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.maximumFractionDigits = 0
        return f
    }()
}

// MARK: - Sensors & Fans

private struct SensorsGrid: View {
    let reading: ThermalReading?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            if let fans = reading?.fans, !fans.isEmpty {
                ForEach(fans) { fan in
                    row("fan", fan.label, fanText(fan))
                }
            }
            row("internaldrive", "SSD / NAND", formatTemp(reading?.ssdTemp))
            row("battery.100percent", "Battery", formatTemp(reading?.batteryTemp))
            row("wind", "Ambient", formatTemp(reading?.ambientTemp))
            row("gauge.with.dots.needle.33percent", "Pressure",
                reading.map { thermalStateLabel($0.thermalState) } ?? "–",
                color: pressureColor(reading?.thermalState))
        }
        .font(.caption)
    }

    private func row(_ symbol: String, _ title: String, _ value: String, color: Color = .primary) -> some View {
        GridRow {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
            Text(title).foregroundStyle(.secondary)
            Text(value).foregroundStyle(color).monospacedDigit()
                .gridCellAnchor(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func fanText(_ fan: FanReading) -> String {
        guard fan.rpm > 0 else { return "Off (0 RPM)" }
        return String(format: "%.0f RPM (%.0f%%)", fan.rpm, fan.percent)
    }

    private func formatTemp(_ t: Double?) -> String {
        t.map { String(format: "%.1f°C", $0) } ?? "–"
    }

    private func pressureColor(_ state: ProcessInfo.ThermalState?) -> Color {
        switch state {
        case .serious: .orange
        case .critical: .red
        default: .primary
        }
    }
}

// MARK: - Footer

private struct Footer: View {
    let monitor: Monitor

    var body: some View {
        HStack(spacing: 10) {
            Toggle("Open at Login", isOn: Binding(
                get: { monitor.launchesAtLogin },
                set: { monitor.setLaunchesAtLogin($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            Spacer()
            Button {
                monitor.cleanupBeforeTermination()
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.body.weight(.semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .keyboardShortcut("q")
            .help("Quit ThermalPulse")
        }
    }
}

private func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: "Nominal"
    case .fair: "Fair"
    case .serious: "Serious"
    case .critical: "Critical"
    @unknown default: "Unknown"
    }
}
