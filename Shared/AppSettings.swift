import Foundation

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
