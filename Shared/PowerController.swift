import Foundation

enum PowerState: Equatable {
    case on, off, unknown

    var label: String {
        switch self {
        case .on: return "On"
        case .off: return "Off"
        case .unknown: return "Unknown"
        }
    }
}

enum PowerAction: String, Identifiable {
    case powerOn, gracefulShutdown, forceOff

    var id: String { rawValue }

    var title: String {
        switch self {
        case .powerOn: return "Power On"
        case .gracefulShutdown: return "Shut Down"
        case .forceOff: return "Force Off"
        }
    }

    var systemImage: String {
        switch self {
        case .powerOn: return "power"
        case .gracefulShutdown: return "moon.zzz"
        case .forceOff: return "bolt.slash"
        }
    }

    var command: [String] {
        switch self {
        case .powerOn: return ["chassis", "power", "on"]
        case .gracefulShutdown: return ["chassis", "power", "soft"]
        case .forceOff: return ["chassis", "power", "off"]
        }
    }

    struct Confirmation {
        let title: String
        let message: String
        let confirmButton: String
        let isDestructive: Bool
    }

    /// Shutdown actions need confirmation. Power On runs immediately.
    func confirmation(host: String) -> Confirmation? {
        switch self {
        case .powerOn:
            return nil
        case .gracefulShutdown:
            return Confirmation(
                title: "Shut down \(host)?",
                message: "This sends an ACPI shutdown request, and the operating system shuts down cleanly. Anything running on the server stops.",
                confirmButton: "Shut Down",
                isDestructive: true
            )
        case .forceOff:
            return Confirmation(
                title: "Force off \(host)?",
                message: "This cuts power immediately, like holding the power button. Unsaved data is lost, and file systems may be left inconsistent.",
                confirmButton: "Force Off",
                isDestructive: true
            )
        }
    }
}

@MainActor
final class PowerController: ObservableObject {
    @Published private(set) var state: PowerState = .unknown
    @Published private(set) var pendingAction: PowerAction?
    /// Error from the last status poll. Cleared by the next successful poll.
    @Published var statusError: String?
    /// Error from the last power action. Cleared when dismissed or when another action succeeds.
    @Published var actionError: String?

    private let client: IDRACClient

    init(client: IDRACClient) {
        self.client = client
    }

    func refresh() async {
        do {
            let output = try await client.run(["chassis", "power", "status"])
            state = try Self.parseStatus(output)
            statusError = nil
        } catch {
            state = .unknown
            statusError = error.localizedDescription
        }
    }

    func perform(_ action: PowerAction) async {
        guard pendingAction == nil else { return }
        pendingAction = action
        defer { pendingAction = nil }
        do {
            try await client.run(action.command)
            actionError = nil
            // Give the iDRAC a moment to reflect the change before polling.
            try? await Task.sleep(for: .seconds(2))
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func reset() {
        state = .unknown
        statusError = nil
        actionError = nil
    }

    /// Parses output such as "Chassis Power is on".
    nonisolated static func parseStatus(_ output: String) throws -> PowerState {
        let text = output.lowercased()
        if text.range(of: #"power is\s+on\b"#, options: .regularExpression) != nil { return .on }
        if text.range(of: #"power is\s+off\b"#, options: .regularExpression) != nil { return .off }
        throw IDRACError.unexpectedOutput(command: "chassis power status", output: output)
    }
}
