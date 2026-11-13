import Foundation

// MARK: - ⚠️ Fan control safety
//
// Manual fan control turns off the iDRAC's automatic thermal management. If the fans
// run too slowly under load, CPUs, DIMMs, drives, and power supplies can overheat,
// throttle, shut down, or be damaged.
//
// The iDRAC stays in manual mode until something sends the restore command
// (`raw 0x30 0x30 0x01 0x01`). This app sends it when you switch back to Auto, when it
// quits normally, and when it launches. If the app crashes, is force-quit, or the Mac
// sleeps or loses its network connection while the fans are in manual mode, the fans
// stay at the last speed with no thermal response.
//
// While the fans are in manual mode, keep this app running. If it dies, relaunch it
// (it restores Auto at launch), or reboot or power-cycle the server, or reset the iDRAC,
// to get automatic thermal control back.

enum FanMode: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case manual = "Manual"

    var id: String { rawValue }
}

struct FanReading: Identifiable, Hashable {
    let id: String
    let name: String
    let rpm: Int
}

struct TemperatureReading: Identifiable, Hashable {
    enum Kind: Int, Comparable {
        case inlet, cpu, exhaust, other
        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: String
    let name: String
    let celsius: Double
    let kind: Kind

    /// Only inlet and CPU temperatures count toward the overheat warning.
    var countsTowardWarning: Bool { kind == .inlet || kind == .cpu }
}

@MainActor
final class FanController: ObservableObject {
    /// Lowest speed the app will ever send. Below this some fans stall, and the
    /// chassis can heat up quickly. Every speed command is clamped to this floor.
    nonisolated static let minimumFanPercent = 15
    nonisolated static let maximumFanPercent = 100
    nonisolated static let defaultManualPercent = 30
    /// Wait this long after the slider is released before sending, so quick
    /// successive adjustments collapse into one IPMI call.
    nonisolated static let applyDebounce: Duration = .milliseconds(350)

    // Dell OEM raw commands (12th/13th-gen PowerEdge, and iDRAC 9 before firmware 3.34).
    nonisolated static let enableManualCommand = ["raw", "0x30", "0x30", "0x01", "0x00"]
    nonisolated static let restoreAutomaticCommand = ["raw", "0x30", "0x30", "0x01", "0x01"]
    nonisolated static func setSpeedCommand(percent: Int) -> [String] {
        ["raw", "0x30", "0x30", "0x02", "0xff", hexByte(clamp(percent))]
    }

    @Published private(set) var mode: FanMode = .auto
    @Published private(set) var isChangingMode = false
    /// Value shown by the slider. The menu's binding clamps it to the floor.
    @Published var sliderPercent = Double(FanController.defaultManualPercent)
    /// Last speed the iDRAC accepted, or nil when in Auto.
    @Published private(set) var appliedPercent: Int?
    @Published private(set) var isApplyingSpeed = false

    @Published private(set) var fans: [FanReading] = []
    @Published private(set) var temperatures: [TemperatureReading] = []
    @Published var sensorError: String?
    @Published var actionError: String?

    private let client: IDRACClient
    private var applyTask: Task<Void, Never>?

    init(client: IDRACClient) {
        self.client = client
    }

    // MARK: Helpers

    nonisolated static func clamp(_ percent: Int) -> Int {
        min(maximumFanPercent, max(minimumFanPercent, percent))
    }

    nonisolated static func clamp(_ percent: Double) -> Int {
        guard percent.isFinite else { return defaultManualPercent }
        return clamp(Int(percent.rounded()))
    }

    nonisolated static func hexByte(_ value: Int) -> String {
        String(format: "0x%02x", min(255, max(0, value)))
    }

    // MARK: Mode

    func setMode(_ newMode: FanMode) async {
        guard newMode != mode, !isChangingMode else { return }
        isChangingMode = true
        defer { isChangingMode = false }
        applyTask?.cancel()

        switch newMode {
        case .manual:
            do {
                try await client.run(Self.enableManualCommand)
                mode = .manual
                try await sendSpeed(Self.clamp(sliderPercent))
                actionError = nil
            } catch {
                actionError = "Couldn't switch to manual fan control. \(error.localizedDescription)"
                // Don't leave the iDRAC half-configured. Go back to automatic control.
                if (try? await client.run(Self.restoreAutomaticCommand)) != nil {
                    mode = .auto
                    appliedPercent = nil
                }
            }
        case .auto:
            await restoreAutomatic()
        }
    }

    /// Sends the restore command and returns the iDRAC to automatic thermal control.
    func restoreAutomatic() async {
        applyTask?.cancel()
        do {
            try await client.run(Self.restoreAutomaticCommand)
            mode = .auto
            appliedPercent = nil
            actionError = nil
        } catch {
            // Mode stays Manual because the hardware is most likely still in manual mode.
            actionError = "Couldn't restore automatic fan control, so the fans may still be in manual mode. \(error.localizedDescription)"
        }
    }

    /// At launch, restore Auto so the UI matches the hardware. It also recovers from
    /// an earlier crash that left the fans in manual mode.
    func syncToAutomaticOnLaunch() async {
        if (try? await client.run(Self.restoreAutomaticCommand)) != nil {
            mode = .auto
            appliedPercent = nil
        }
    }

    /// Shows Manual mode at `percent` without sending anything. The iOS app uses this at
    /// launch when the user has opted to leave the fans in manual mode between launches,
    /// since IPMI has no command to read the current fan mode back.
    func adoptPersistedManual(percent: Int) {
        let safePercent = Self.clamp(percent)
        mode = .manual
        appliedPercent = safePercent
        sliderPercent = Double(safePercent)
    }

    /// Sends the manual-mode and speed commands again for the current manual speed.
    /// An iDRAC reset or reboot quietly returns the fans to Auto, so the iOS app calls this
    /// at launch and when it comes back to the foreground to keep a manual speed in place.
    func reassertManual() async {
        guard mode == .manual, !isChangingMode else { return }
        isChangingMode = true
        defer { isChangingMode = false }
        let percent = Self.clamp(Double(appliedPercent ?? Self.clamp(sliderPercent)))
        do {
            try await client.run(Self.enableManualCommand)
            try await sendSpeed(percent)
            actionError = nil
        } catch {
            actionError = "Couldn't reapply the manual fan speed of \(percent)%. \(error.localizedDescription)"
        }
    }

    /// Called from the app delegate while quitting. Blocks for up to `timeout` seconds.
    nonisolated func restoreAutomaticBeforeQuit(timeout: TimeInterval = 8) {
        guard client.isConfigured else { return }
        do {
            try client.runSynchronously(Self.restoreAutomaticCommand, timeout: timeout)
        } catch {
            NSLog("iDRACBar: failed to restore automatic fan control on quit: \(error.localizedDescription)")
        }
    }

    // MARK: Speed

    /// Connected to the slider's `onEditingChanged`. Sends only on release.
    func sliderEditingChanged(_ isEditing: Bool) {
        if isEditing {
            applyTask?.cancel()
        } else {
            scheduleApply()
        }
    }

    /// Debounced apply. Each call cancels any pending send and waits `applyDebounce`.
    func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.applyDebounce)
            } catch {
                return // cancelled by a newer change
            }
            guard let self, self.mode == .manual, !self.isChangingMode else { return }
            let percent = Self.clamp(self.sliderPercent)
            guard percent != self.appliedPercent else { return }
            do {
                try await self.sendSpeed(percent)
                self.actionError = nil
            } catch {
                self.actionError = "Couldn't set the fan speed to \(percent)%. \(error.localizedDescription)"
            }
        }
    }

    private func sendSpeed(_ percent: Int) async throws {
        let safePercent = Self.clamp(percent) // enforce the floor regardless of caller
        isApplyingSpeed = true
        defer { isApplyingSpeed = false }
        try await client.run(Self.setSpeedCommand(percent: safePercent))
        appliedPercent = safePercent
    }

    // MARK: Sensors

    func refreshSensors() async {
        var errors: [String] = []

        do {
            let output = try await client.run(["sdr", "type", "Fan"])
            fans = SensorParser.fans(from: output)
        } catch {
            fans = []
            errors.append(error.localizedDescription)
        }

        do {
            let output = try await client.run(["sdr", "type", "Temperature"])
            temperatures = SensorParser.temperatures(from: output)
        } catch {
            temperatures = []
            // The fan and temperature queries usually fail for the same reason, so show it once.
            let message = error.localizedDescription
            if !errors.contains(message) { errors.append(message) }
        }

        sensorError = errors.isEmpty ? nil : errors.joined(separator: "\n\n")
    }

    /// Hottest inlet or CPU reading above `threshold`, if any.
    func temperatureWarning(threshold: Double) -> TemperatureReading? {
        temperatures
            .filter { $0.countsTowardWarning && $0.celsius > threshold }
            .max { $0.celsius < $1.celsius }
    }

    func reset() {
        applyTask?.cancel()
        mode = .auto
        appliedPercent = nil
        fans = []
        temperatures = []
        sensorError = nil
        actionError = nil
    }
}

// MARK: - SDR parsing

/// Parses `ipmitool sdr type …` output. Each line has pipe-separated columns:
///
///     Fan1 RPM         | 30h | ok  |  7.1 | 3600 RPM
///     Inlet Temp       | 04h | ok  |  7.1 | 23 degrees C
///     Temp             | 0Eh | ok  |  3.1 | 41 degrees C
///     Fan Redundancy   | 75h | ok  |  7.1 | Fully Redundant
///     Temp             | 0Fh | ns  |  3.2 | No Reading
///
/// Malformed lines, discrete sensors, and "No Reading" rows are skipped.
enum SensorParser {
    struct Row {
        let name: String
        let sensorID: String
        let status: String
        let entity: String
        let reading: String
    }

    static func rows(from output: String) -> [Row] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line
                .split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 5, !columns[0].isEmpty else { return nil }
            return Row(name: columns[0], sensorID: columns[1], status: columns[2],
                       entity: columns[3], reading: columns[4])
        }
    }

    static func leadingNumber(in text: String) -> Double? {
        guard let range = text.range(of: #"-?\d+(\.\d+)?"#, options: .regularExpression) else { return nil }
        return Double(text[range])
    }

    static func fans(from output: String) -> [FanReading] {
        rows(from: output).enumerated().compactMap { index, row in
            guard row.reading.range(of: "RPM", options: .caseInsensitive) != nil,
                  let value = leadingNumber(in: row.reading), value >= 0 else { return nil }
            var name = row.name
            if let suffix = name.range(of: #"\s*RPM$"#, options: [.regularExpression, .caseInsensitive]) {
                name.removeSubrange(suffix)
            }
            return FanReading(id: "\(row.sensorID)-\(index)", name: name.isEmpty ? row.name : name, rpm: Int(value))
        }
    }

    static func temperatures(from output: String) -> [TemperatureReading] {
        let readings: [TemperatureReading] = rows(from: output).enumerated().compactMap { index, row in
            guard row.reading.range(of: "degrees C", options: .caseInsensitive) != nil,
                  let value = leadingNumber(in: row.reading) else { return nil }
            let (kind, name) = classify(row)
            return TemperatureReading(id: "\(row.sensorID)-\(index)", name: name, celsius: value, kind: kind)
        }
        return readings.sorted { ($0.kind, $0.name) < ($1.kind, $1.name) }
    }

    /// Dell names CPU sensors plainly "Temp", with IPMI entity 3.x (processor) and
    /// instance x. Those are relabeled "CPU x".
    private static func classify(_ row: Row) -> (TemperatureReading.Kind, String) {
        let lower = row.name.lowercased()
        if lower.contains("inlet") { return (.inlet, row.name) }
        if lower.contains("exhaust") { return (.exhaust, row.name) }
        if lower.contains("cpu") || lower.contains("processor") { return (.cpu, row.name) }
        if row.entity.hasPrefix("3.") {
            let instance = row.entity.dropFirst(2)
            return (.cpu, instance.isEmpty ? "CPU" : "CPU \(instance)")
        }
        return (.other, row.name)
    }
}
