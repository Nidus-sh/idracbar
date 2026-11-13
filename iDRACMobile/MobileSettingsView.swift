import SwiftUI

struct MobileSettingsView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var host: String
    @State private var username: String
    @State private var password: String
    @State private var threshold: Double
    @State private var restoreAuto: Bool
    @State private var testState: TestState = .idle
    @State private var saveError: String?

    private enum TestState: Equatable {
        case idle, running
        case success(String)
        case failure(String)
    }

    init(model: AppModel) {
        self.model = model
        let config = AppSettings.loadConfig()
        _host = State(initialValue: config.host)
        _username = State(initialValue: config.username)
        _password = State(initialValue: config.password)
        _threshold = State(initialValue: AppSettings.temperatureThreshold)
        _restoreAuto = State(initialValue: MobileSettings.restoreAutoWhenLeaving)
    }

    private var draftConfig: IDRACConfig {
        IDRACConfig(host: host, username: username, password: password).normalized()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Host or IP", text: $host, prompt: Text("192.168.1.120"))
                        .keyboardType(.URL)
                        .textContentType(.URL)
                    TextField("Username", text: $username, prompt: Text("root"))
                        .textContentType(.username)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("iDRAC Connection")
                } footer: {
                    Text("The password is stored in the Keychain. IPMI over LAN must be enabled in the iDRAC, and your phone must be able to reach it on UDP port 623 (on the same network or over a VPN such as Tailscale).")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Section {
                    Button {
                        testConnection()
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if testState == .running { ProgressView() }
                        }
                    }
                    .disabled(!draftConfig.isComplete || testState == .running)
                    testResultView
                }

                Section {
                    Stepper(value: $threshold, in: 40...100, step: 1) {
                        Text("Warn above \(Int(threshold)) °C").monospacedDigit()
                    }
                    Toggle("Return fans to Auto when leaving the app", isOn: $restoreAuto)
                } header: {
                    Text("Safety")
                } footer: {
                    Text("A warning appears in the app when the inlet or CPU temperature goes over the threshold. A manual fan speed stays in place after you leave or close the app, and the app re-sends it each time you open it. While the app is closed, nothing watches temperatures and the iDRAC's thermal protection stays off until you switch back to Auto. Turn on the switch to have the fans go back to Auto whenever you leave the app instead.")
                }

                if let saveError {
                    Section {
                        Label(saveError, systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                }
            }
        }
    }

    @ViewBuilder
    private var testResultView: some View {
        switch testState {
        case .idle, .running:
            EmptyView()
        case .success(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failure(let message):
            Label {
                Text(message).textSelection(.enabled)
            } icon: {
                Image(systemName: "xmark.octagon.fill")
            }
            .foregroundStyle(.red)
        }
    }

    private func testConnection() {
        let config = draftConfig
        testState = .running
        Task {
            do {
                let output = try await model.client.run(["chassis", "power", "status"], config: config)
                let state = try PowerController.parseStatus(output)
                testState = .success("Connected to \(config.host). Power is \(state.label.lowercased()).")
            } catch {
                testState = .failure(error.localizedDescription)
            }
        }
    }

    private func save() {
        let config = draftConfig
        do {
            try KeychainStore.savePassword(config.password)
        } catch {
            saveError = "Couldn't save the password: \(error.localizedDescription)"
            return
        }
        let defaults = UserDefaults.standard
        defaults.set(config.host, forKey: AppSettings.hostKey)
        defaults.set(config.username, forKey: AppSettings.usernameKey)
        defaults.set(threshold, forKey: AppSettings.thresholdKey)
        defaults.set(restoreAuto, forKey: MobileSettings.restoreAutoKey)
        saveError = nil

        if config != model.client.config {
            Task { await model.applyConnectionSettings(config) }
        }
        dismiss()
    }
}
