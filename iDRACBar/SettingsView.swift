import AppKit
import SwiftUI

/// Non-secret settings live in UserDefaults. The password lives in the Keychain (see KeychainStore).
enum AppSettings {
    static let hostKey = "idracHost"
    static let usernameKey = "idracUsername"
    static let thresholdKey = "temperatureWarningThreshold"
    static let defaultTemperatureThreshold: Double = 70

    static func loadConfig() -> IDRACConfig {
        let defaults = UserDefaults.standard
        return IDRACConfig(
            host: defaults.string(forKey: hostKey) ?? "",
            username: defaults.string(forKey: usernameKey) ?? "",
            password: KeychainStore.readPassword() ?? ""
        )
    }

    static var temperatureThreshold: Double {
        let stored = UserDefaults.standard.object(forKey: thresholdKey) as? Double
        return stored ?? defaultTemperatureThreshold
    }
}

struct SettingsView: View {
    let model: AppModel
    var onClose: () -> Void = {}

    @State private var host: String
    @State private var username: String
    @State private var password: String
    @State private var threshold: Double
    @State private var testState: TestState = .idle
    @State private var saveError: String?

    private enum TestState: Equatable {
        case idle, running
        case success(String)
        case failure(String)
    }

    init(model: AppModel, onClose: @escaping () -> Void = {}) {
        self.model = model
        self.onClose = onClose
        let config = AppSettings.loadConfig()
        _host = State(initialValue: config.host)
        _username = State(initialValue: config.username)
        _password = State(initialValue: config.password)
        _threshold = State(initialValue: AppSettings.temperatureThreshold)
    }

    private var draftConfig: IDRACConfig {
        IDRACConfig(host: host, username: username, password: password).normalized()
    }

    var body: some View {
        Form {
            Section {
                TextField("Host or IP", text: $host, prompt: Text("192.168.1.120"))
                TextField("Username", text: $username, prompt: Text("root"))
                SecureField("Password", text: $password)
            } header: {
                Text("iDRAC Connection")
            } footer: {
                Text("The password is stored in your login Keychain. IPMI over LAN must be enabled in the iDRAC.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Stepper(value: $threshold, in: 40...100, step: 1) {
                    Text("Warn above \(Int(threshold)) °C")
                        .monospacedDigit()
                }
            } header: {
                Text("Safety")
            } footer: {
                Text("The menu shows a warning when the inlet or CPU temperature goes over this value.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button("Test Connection", action: testConnection)
                        .disabled(!draftConfig.isComplete || testState == .running)
                    if testState == .running {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button("Cancel", action: onClose)
                        .keyboardShortcut(.cancelAction)
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                }
                testResultView
                if let saveError {
                    Label(saveError, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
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
        saveError = nil

        if config != model.client.config {
            Task { await model.applyConnectionSettings(config) }
        }
        onClose()
    }
}

/// Hosts SettingsView in a plain AppKit window. Opening a SwiftUI `Settings` scene from a
/// MenuBarExtra-only agent app isn't reliable on every macOS version from 13 on.
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(model: AppModel) {
        if let window, window.isVisible {
            activateApp()
            window.makeKeyAndOrderFront(nil)
            return
        }
        // Rebuild the view each time so the fields reload the saved values.
        let view = SettingsView(model: model) { [weak self] in self?.window?.close() }
        let hosting = NSHostingController(rootView: view)
        let window = self.window ?? NSWindow(contentViewController: hosting)
        window.contentViewController = hosting
        window.title = "iDRACBar Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        activateApp()
        window.makeKeyAndOrderFront(nil)
    }
}
