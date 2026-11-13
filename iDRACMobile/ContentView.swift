import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if model.isConfigured {
                    DashboardView(model: model, power: model.power, fans: model.fans)
                } else {
                    ContentUnavailableView {
                        Label("No iDRAC Set Up", systemImage: "server.rack")
                    } description: {
                        Text("Add your iDRAC's address and IPMI credentials to get started.")
                    } actions: {
                        Button("Open Settings") { showingSettings = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("iDRAC")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showingSettings) {
                MobileSettingsView(model: model)
            }
        }
    }
}

// MARK: - Dashboard

private struct DashboardView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var power: PowerController
    @ObservedObject var fans: FanController
    @AppStorage(AppSettings.thresholdKey) private var threshold = AppSettings.defaultTemperatureThreshold
    @AppStorage(MobileSettings.restoreAutoKey) private var restoreAutoWhenLeaving = false
    @State private var pendingConfirmation: PowerAction?

    var body: some View {
        List {
            serverSection
            powerSection
            fanSection
            if !fans.temperatures.isEmpty { temperatureSection }
            if !fans.fans.isEmpty { fanSpeedSection }
            if fans.fans.isEmpty && fans.temperatures.isEmpty && fans.sensorError == nil {
                Section("Sensors") {
                    HStack {
                        Text("Reading sensors…").foregroundStyle(.secondary)
                        Spacer()
                        ProgressView()
                    }
                }
            }
        }
        .refreshable { await model.refresh() }
        .confirmationDialog(
            pendingConfirmation?.confirmation(host: model.host)?.title ?? "",
            isPresented: Binding(get: { pendingConfirmation != nil }, set: { if !$0 { pendingConfirmation = nil } }),
            titleVisibility: .visible,
            presenting: pendingConfirmation
        ) { action in
            Button(action.confirmation(host: model.host)?.confirmButton ?? action.title, role: .destructive) {
                Task { await power.perform(action) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            if let message = action.confirmation(host: model.host)?.message {
                Text(message)
            }
        }
    }

    // MARK: Server

    private var serverSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.host)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let updated = model.lastUpdated {
                        Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if model.isRefreshing {
                        Text("Connecting…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                PowerStateBadge(state: power.state)
            }
            .padding(.vertical, 4)
            if let hot = fans.temperatureWarning(threshold: threshold) {
                TemperatureWarning(reading: hot, threshold: threshold, isManual: fans.mode == .manual) {
                    Task { await fans.setMode(.auto) }
                }
            }
        }
    }

    // MARK: Power

    private var powerSection: some View {
        Section("Power") {
            powerButton(.powerOn, disabled: power.state == .on)
            powerButton(.gracefulShutdown, disabled: power.state == .off)
            powerButton(.forceOff, disabled: power.state == .off)
            if let error = power.statusError {
                ErrorRow(message: error)
            }
            if let error = power.actionError {
                ErrorRow(message: error) { power.actionError = nil }
            }
        }
    }

    private func powerButton(_ action: PowerAction, disabled: Bool) -> some View {
        Button(role: action == .powerOn ? nil : .destructive) {
            if action.confirmation(host: model.host) != nil {
                pendingConfirmation = action
            } else {
                Task { await power.perform(action) }
            }
        } label: {
            HStack {
                Label(action.title, systemImage: action.systemImage)
                Spacer()
                if power.pendingAction == action {
                    ProgressView()
                }
            }
            .opacity(disabled ? 0.4 : 1)
        }
        .disabled(disabled || power.pendingAction != nil)
    }

    // MARK: Fans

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

    private var fanSection: some View {
        Section {
            HStack {
                Picker("Fan mode", selection: modeBinding) {
                    ForEach(FanMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(fans.isChangingMode)
                if fans.isChangingMode {
                    ProgressView()
                }
            }

            if fans.mode == .manual {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Speed")
                        Spacer()
                        if fans.isApplyingSpeed {
                            ProgressView()
                        }
                        Text("\(Int(fans.sliderPercent))%")
                            .font(.body.monospacedDigit().weight(.semibold))
                    }
                    Slider(value: sliderBinding, in: 0...100) {
                        Text("Fan speed")
                    } minimumValueLabel: {
                        Image(systemName: "fan")
                    } maximumValueLabel: {
                        Image(systemName: "fan.fill")
                    } onEditingChanged: { editing in
                        fans.sliderEditingChanged(editing)
                    }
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
                .padding(.vertical, 4)
            }

            if let error = fans.actionError {
                ErrorRow(message: error) { fans.actionError = nil }
            }
        } header: {
            Text("Fans")
        } footer: {
            if fans.mode == .manual {
                Text(restoreAutoWhenLeaving
                     ? "Manual mode turns off the iDRAC's thermal protection. The fans go back to Auto when you leave the app."
                     : "Manual mode turns off the iDRAC's thermal protection. This speed stays in place after you leave or close the app, until you switch back to Auto.")
            }
        }
    }

    // MARK: Sensors

    private var temperatureSection: some View {
        Section("Temperatures") {
            ForEach(fans.temperatures) { temp in
                let isHot = temp.countsTowardWarning && temp.celsius > threshold
                LabeledContent(temp.name) {
                    Text("\(Int(temp.celsius)) °C")
                        .monospacedDigit()
                        .foregroundStyle(isHot ? Color.orange : Color.secondary)
                        .fontWeight(isHot ? .semibold : .regular)
                }
            }
            if let error = fans.sensorError {
                ErrorRow(message: error)
            }
        }
    }

    private var fanSpeedSection: some View {
        Section("Fan Speeds") {
            ForEach(fans.fans) { fan in
                LabeledContent(fan.name) {
                    Text("\(fan.rpm) RPM").monospacedDigit()
                }
            }
            if fans.temperatures.isEmpty, let error = fans.sensorError {
                ErrorRow(message: error)
            }
        }
    }
}

// MARK: - Pieces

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
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Power \(state.label)")
    }
}

private struct TemperatureWarning: View {
    let reading: TemperatureReading
    let threshold: Double
    let isManual: Bool
    let switchToAuto: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("\(reading.name) is \(Int(reading.celsius)) °C, above the \(Int(threshold)) °C warning threshold.")
            } icon: {
                Image(systemName: "thermometer.high").foregroundStyle(.orange)
            }
            .font(.callout.weight(.medium))
            if isManual {
                Text("Switch back to Auto so the iDRAC can ramp up the fans.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Switch to Auto", action: switchToAuto)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.orange.opacity(0.15))
    }
}

private struct ErrorRow: View {
    let message: String
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
        }
        .listRowBackground(Color.red.opacity(0.08))
    }
}
