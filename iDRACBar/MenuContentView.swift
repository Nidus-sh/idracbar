import AppKit
import SwiftUI

struct MenuContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage(AppSettings.thresholdKey) private var threshold = AppSettings.defaultTemperatureThreshold

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HeaderView(model: model, power: model.power)
            Divider()
            if model.isConfigured {
                PowerSection(power: model.power, host: model.host)
                Divider()
                FanSection(fans: model.fans, threshold: threshold)
            } else {
                NotConfiguredView { openSettings() }
            }
            Divider()
            FooterView(model: model, openSettings: openSettings)
        }
        .padding(14)
        .frame(width: 340)
        // Refresh whenever the menu opens. onAppear fires only the first time on some
        // macOS versions, so also watch for the menu window becoming key.
        .background(MenuWindowObserver { refreshNow() })
        .onAppear { refreshNow() }
    }

    private func refreshNow() {
        Task { await model.refresh() }
    }

    private func openSettings() {
        SettingsWindowController.shared.show(model: model)
    }
}

// MARK: - Header

private struct HeaderView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var power: PowerController

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "server.rack")
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("iDRAC").font(.headline)
                Text(model.isConfigured ? model.host : "Not configured")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if model.isConfigured {
                PowerStateBadge(state: power.state)
                Button {
                    Task { await model.refresh() }
                } label: {
                    if model.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .frame(width: 18, height: 18)
                .disabled(model.isRefreshing)
                .help("Refresh now")
            }
        }
    }
}

private struct PowerStateBadge: View {
    let state: PowerState

    private var color: Color {
        switch state {
        case .on: return .green
        case .off: return .secondary
        case .unknown: return .orange
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(state.label).font(.callout.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Power \(state.label)")
    }
}

// MARK: - Power

private struct PowerSection: View {
    @ObservedObject var power: PowerController
    let host: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Power")
            HStack(spacing: 6) {
                actionButton(.powerOn, disabled: power.state == .on)
                actionButton(.gracefulShutdown, disabled: power.state == .off)
                actionButton(.forceOff, disabled: power.state == .off)
            }
            if let error = power.statusError {
                ErrorBanner(message: error)
            }
            if let error = power.actionError {
                ErrorBanner(message: error) { power.actionError = nil }
            }
        }
    }

    private func actionButton(_ action: PowerAction, disabled: Bool) -> some View {
        Button {
            guard confirm(action) else { return }
            Task { await power.perform(action) }
        } label: {
            HStack(spacing: 4) {
                if power.pendingAction == action {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: action.systemImage)
                }
                Text(action.title).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .controlSize(.small)
        .disabled(disabled || power.pendingAction != nil)
    }

    /// Shows a confirmation dialog for the shutdown actions.
    private func confirm(_ action: PowerAction) -> Bool {
        guard let confirmation = action.confirmation(host: host) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        let confirmButton = alert.addButton(withTitle: confirmation.confirmButton)
        confirmButton.hasDestructiveAction = confirmation.isDestructive
        alert.addButton(withTitle: "Cancel")
        activateApp()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Fans

private struct FanSection: View {
    @ObservedObject var fans: FanController
    let threshold: Double

    private var modeBinding: Binding<FanMode> {
        Binding(
            get: { fans.mode },
            set: { newMode in Task { await fans.setMode(newMode) } }
        )
    }

    /// Clamps to the safety floor, so the slider stops at the minimum even though its track starts at 0.
    private var sliderBinding: Binding<Double> {
        Binding(
            get: { fans.sliderPercent },
            set: { fans.sliderPercent = Double(FanController.clamp($0)) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle("Fans")
                Spacer()
                if fans.isChangingMode {
                    ProgressView().controlSize(.mini)
                }
            }

            Picker("Fan mode", selection: modeBinding) {
                ForEach(FanMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(fans.isChangingMode)

            if fans.mode == .manual {
                manualControls
            }

            if let hot = fans.temperatureWarning(threshold: threshold) {
                TemperatureWarning(reading: hot, threshold: threshold, isManual: fans.mode == .manual) {
                    Task { await fans.setMode(.auto) }
                }
            }

            SensorReadings(fans: fans.fans, temperatures: fans.temperatures, threshold: threshold)

            if let error = fans.actionError {
                ErrorBanner(message: error) { fans.actionError = nil }
            }
            if let error = fans.sensorError {
                ErrorBanner(message: error)
            }
        }
    }

    private var manualControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Speed")
                Spacer()
                if fans.isApplyingSpeed {
                    ProgressView().controlSize(.mini)
                }
                Text("\(Int(fans.sliderPercent))%")
                    .font(.body.monospacedDigit().weight(.semibold))
            }
            Slider(value: sliderBinding, in: 0...100, onEditingChanged: fans.sliderEditingChanged) {
                Text("Fan speed")
            }
            .labelsHidden()
            .accessibilityValue("\(Int(fans.sliderPercent)) percent")
            HStack {
                Text("Minimum \(FanController.minimumFanPercent)%")
                Spacer()
                if let applied = fans.appliedPercent {
                    Text("Applied: \(applied)%")
                } else {
                    Text("Not applied yet")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct TemperatureWarning: View {
    let reading: TemperatureReading
    let threshold: Double
    let isManual: Bool
    let switchToAuto: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("\(reading.name) is \(Int(reading.celsius)) °C, above the \(Int(threshold)) °C warning threshold.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "thermometer.high")
            }
            .font(.callout.weight(.medium))
            if isManual {
                HStack {
                    Text("Switch back to Auto so the iDRAC can ramp up the fans.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Switch to Auto", action: switchToAuto)
                        .controlSize(.small)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.primary)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.6)))
    }
}

private struct SensorReadings: View {
    let fans: [FanReading]
    let temperatures: [TemperatureReading]
    let threshold: Double

    var body: some View {
        if fans.isEmpty && temperatures.isEmpty {
            Text("No sensor readings yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .top, spacing: 16) {
                if !fans.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                        ForEach(fans) { fan in
                            GridRow {
                                Text(fan.name).foregroundStyle(.secondary)
                                Text("\(fan.rpm) RPM").monospacedDigit()
                                    .gridColumnAlignment(.trailing)
                            }
                        }
                    }
                }
                if !temperatures.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                        ForEach(temperatures) { temp in
                            let isHot = temp.countsTowardWarning && temp.celsius > threshold
                            GridRow {
                                Text(temp.name).foregroundStyle(.secondary)
                                Text("\(Int(temp.celsius)) °C").monospacedDigit()
                                    .foregroundStyle(isHot ? Color.orange : Color.primary)
                                    .fontWeight(isHot ? .semibold : .regular)
                                    .gridColumnAlignment(.trailing)
                            }
                        }
                    }
                }
            }
            .font(.caption)
        }
    }
}

// MARK: - Shared pieces

private struct NotConfiguredView: View {
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add your iDRAC's address and IPMI credentials to get started.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Settings…", action: openSettings)
        }
    }
}

private struct FooterView: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        HStack {
            if let updated = model.lastUpdated {
                Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Settings…", action: openSettings)
                .keyboardShortcut(",")
            Button("Quit") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .controlSize(.small)
    }
}

private struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// Shows the IPMI error output, or another error message, as selectable text.
private struct ErrorBanner: View {
    let message: String
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
    }
}

/// Calls `onBecomeKey` each time the window hosting the menu becomes key, meaning each time the menu opens.
private struct MenuWindowObserver: NSViewRepresentable {
    let onBecomeKey: () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onBecomeKey = onBecomeKey
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onBecomeKey = onBecomeKey
    }

    final class ObserverView: NSView {
        var onBecomeKey: (() -> Void)?
        private var token: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
            guard let window else { return }
            token = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                self?.onBecomeKey?()
            }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }
}
