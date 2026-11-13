import Foundation

/// iOS counterpart of the Mac app's ipmitool-based `IDRACClient`, with the same API.
///
/// iOS apps can't run ipmitool, so this speaks IPMI 2.0 (RMCP+) directly over UDP port 623
/// through `RMCPPlusSession`. It accepts the same ipmitool-style commands the shared
/// controllers send (`chassis power …`, `raw …`, `sdr type …`) and returns text in the
/// format ipmitool prints, so `PowerController` and `SensorParser` work unchanged.
///
/// Commands run one at a time on a serial queue, each in its own short-lived session.
final class IDRACClient: @unchecked Sendable {
    static let defaultTimeout: TimeInterval = 20
    /// Extra time allowed for the first sensor query, which walks the whole SDR repository.
    static let repositoryReadTimeout: TimeInterval = 60
    /// IPMI's UDP port. Only changed by tests that talk to a simulated BMC.
    var port: UInt16 = RMCPPlusSession.defaultPort

    private let queue = DispatchQueue(label: "iDRACMobile.ipmi", qos: .userInitiated)
    private let lock = NSLock()
    private var storedConfig: IDRACConfig
    /// Sensor definitions for the current host and user. Reading the repository takes
    /// many round trips, so it's read once and reused until the connection settings change.
    private var sensorCache: (key: String, sensors: [SDRSensor])?

    init(config: IDRACConfig) {
        storedConfig = config.normalized()
    }

    var config: IDRACConfig {
        lock.lock(); defer { lock.unlock() }
        return storedConfig
    }

    var isConfigured: Bool { config.isComplete }

    func updateConfig(_ newConfig: IDRACConfig) {
        lock.lock(); defer { lock.unlock() }
        storedConfig = newConfig.normalized()
        sensorCache = nil
    }

    /// Runs a command off the main thread and returns ipmitool-style output.
    /// - Parameters:
    ///   - command: ipmitool-style arguments, for example `["chassis", "power", "status"]`.
    ///   - override: use these connection details instead of the saved ones (Test Connection uses this).
    @discardableResult
    func run(_ command: [String], config override: IDRACConfig? = nil,
             timeout: TimeInterval = IDRACClient.defaultTimeout) async throws -> String {
        let cfg = (override ?? config).normalized()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try self.execute(command, config: cfg, timeout: timeout)
                })
            }
        }
    }

    /// Blocking variant that skips the serial queue.
    @discardableResult
    func runSynchronously(_ command: [String], timeout: TimeInterval) throws -> String {
        try execute(command, config: config, timeout: timeout)
    }

    // MARK: - Commands

    private enum Request {
        case powerStatus
        case powerControl(UInt8)
        case raw(netFn: UInt8, command: UInt8, data: [UInt8])
        case sensors(type: UInt8)
    }

    private static func parse(_ command: [String]) -> Request? {
        let lowered = command.map { $0.lowercased() }
        switch lowered.first {
        case "chassis":
            guard lowered.count == 3, lowered[1] == "power" else { return nil }
            switch lowered[2] {
            case "status": return .powerStatus
            case "on": return .powerControl(0x01)
            case "off": return .powerControl(0x00)
            case "soft": return .powerControl(0x05)
            case "cycle": return .powerControl(0x02)
            case "reset": return .powerControl(0x03)
            default: return nil
            }
        case "raw":
            let bytes = lowered.dropFirst().compactMap { token -> UInt8? in
                let digits = token.hasPrefix("0x") ? String(token.dropFirst(2)) : token
                return UInt8(digits, radix: 16)
            }
            guard bytes.count == lowered.count - 1, bytes.count >= 2 else { return nil }
            return .raw(netFn: bytes[0], command: bytes[1], data: Array(bytes.dropFirst(2)))
        case "sdr":
            guard lowered.count == 3, lowered[1] == "type" else { return nil }
            switch lowered[2] {
            case "fan": return .sensors(type: SDRSensor.fanType)
            case "temperature": return .sensors(type: SDRSensor.temperatureType)
            default: return nil
            }
        default:
            return nil
        }
    }

    private func execute(_ command: [String], config: IDRACConfig, timeout: TimeInterval) throws -> String {
        guard config.isComplete else { throw IDRACError.notConfigured }
        let commandText = command.joined(separator: " ")
        guard let request = Self.parse(command) else { throw IDRACError.unsupportedCommand(commandText) }

        let cacheKey = "\(config.username)@\(config.host)"
        var cached: [SDRSensor]?
        if case .sensors = request {
            lock.lock()
            if sensorCache?.key == cacheKey { cached = sensorCache?.sensors }
            lock.unlock()
        }
        var budget = timeout
        if case .sensors = request, cached == nil { budget = max(timeout, Self.repositoryReadTimeout) }

        do {
            let (host, hostPort) = Self.splitHostPort(config.host)
            let session = try RMCPPlusSession(host: host, port: hostPort ?? port, username: config.username,
                                              password: config.password,
                                              deadline: Date().addingTimeInterval(budget))
            defer { session.close() }
            try session.open()

            switch request {
            case .powerStatus:
                let response = try checked(session.command(netFn: 0x00, command: 0x01), netFn: 0x00, command: 0x01)
                guard let state = response.first else {
                    throw IDRACError.unexpectedOutput(command: commandText, output: "empty chassis status")
                }
                return "Chassis Power is \(state & 0x01 == 1 ? "on" : "off")\n"

            case .powerControl(let action):
                _ = try checked(session.command(netFn: 0x00, command: 0x02, data: [action]), netFn: 0x00, command: 0x02)
                return "Chassis Power Control: OK\n"

            case .raw(let netFn, let cmd, let data):
                let response = try session.command(netFn: netFn, command: cmd, data: data)
                guard response.completionCode == 0 else {
                    throw IPMIFailure.completion(code: response.completionCode, netFn: netFn, command: cmd)
                }
                return response.data.map { String(format: "%02x", $0) }.joined(separator: " ") + "\n"

            case .sensors(let type):
                let sensors: [SDRSensor]
                if let cached {
                    sensors = cached
                } else {
                    sensors = try SensorRepository.readSensors(session)
                    lock.lock()
                    if storedConfig.normalized() == config { sensorCache = (cacheKey, sensors) }
                    lock.unlock()
                }
                return try sensors.filter { $0.sensorType == type }.compactMap { sensor in
                    guard let value = try SensorRepository.reading(of: sensor, session),
                          value.isFinite, abs(value) < 1_000_000 else { return nil }
                    return Self.sdrLine(sensor, value: value)
                }.joined(separator: "\n")
            }
        } catch let failure as IPMIFailure {
            if case .sensors = request {
                lock.lock(); sensorCache = nil; lock.unlock()
            }
            throw Self.translate(failure, command: commandText, seconds: Int(budget))
        }
    }

    /// Accepts "host", "host:port", "[v6addr]", or "[v6addr]:port". A bare IPv6 address has no port.
    static func splitHostPort(_ text: String) -> (host: String, port: UInt16?) {
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            return (host, rest.hasPrefix(":") ? UInt16(rest.dropFirst()) : nil)
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = UInt16(parts[1]) {
            return (String(parts[0]), port)
        }
        return (text, nil)
    }

    private func checked(_ response: RMCPPlusSession.Response, netFn: UInt8, command: UInt8) throws -> [UInt8] {
        guard response.completionCode == 0 else {
            throw IPMIFailure.completion(code: response.completionCode, netFn: netFn, command: command)
        }
        return response.data
    }

    /// Formats a reading the way `ipmitool sdr type` does, for `SensorParser`:
    /// `Inlet Temp | 04h | ok | 7.1 | 23 degrees C`
    private static func sdrLine(_ sensor: SDRSensor, value: Double) -> String {
        let number = value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
        let name = sensor.name.isEmpty ? "Sensor \(sensor.number)" : sensor.name
        return "\(name) | \(String(format: "%02Xh", sensor.number)) | ok | \(sensor.entityID).\(sensor.entityInstance) | \(number) \(sensor.unitLabel)"
    }

    /// Words failures like ipmitool's messages so `IDRACError`'s hints match them.
    private static func translate(_ failure: IPMIFailure, command: String, seconds: Int) -> IDRACError {
        switch failure {
        case .timeout:
            return .timedOut(command: command, seconds: seconds)
        case .resolve(let host):
            return .commandFailed(command: command, exitCode: 1, stderr: "Address lookup for \(host) failed")
        case .network(let message):
            return .commandFailed(command: command, exitCode: 1, stderr: message)
        case .session(let message):
            return .commandFailed(command: command, exitCode: 1,
                                  stderr: "Unable to establish IPMI v2 / RMCP+ session: \(message)")
        case .malformed(let message):
            return .unexpectedOutput(command: command, output: message)
        case .completion(let code, let netFn, let cmd):
            let description = completionDescription(code)
            let prefix = command.hasPrefix("raw")
                ? String(format: "Unable to send RAW command (netfn=0x%02x cmd=0x%02x rsp=0x%02x): ", netFn, cmd, code)
                : String(format: "Command failed (completion code 0x%02x): ", code)
            return .commandFailed(command: command, exitCode: 1, stderr: prefix + description)
        }
    }

    /// IPMI completion codes (IPMI 2.0 table 5-2).
    private static func completionDescription(_ code: UInt8) -> String {
        switch code {
        case 0xC0: return "Node busy"
        case 0xC1: return "Invalid command"
        case 0xC2: return "Invalid command on LUN"
        case 0xC3: return "Timeout while processing command"
        case 0xC4: return "Out of space"
        case 0xC5: return "Reservation cancelled or invalid"
        case 0xC6: return "Request data truncated"
        case 0xC7: return "Request data length invalid"
        case 0xC8: return "Request data field length limit exceeded"
        case 0xC9: return "Parameter out of range"
        case 0xCA: return "Cannot return number of requested data bytes"
        case 0xCB: return "Requested sensor, data, or record not found"
        case 0xCC: return "Invalid data field in request"
        case 0xCD: return "Command illegal for specified sensor or record type"
        case 0xCE: return "Command response could not be provided"
        case 0xCF: return "Cannot execute duplicated request"
        case 0xD0: return "SDR repository in update mode"
        case 0xD1: return "Device firmware in update mode"
        case 0xD2: return "BMC initialization in progress"
        case 0xD3: return "Destination unavailable"
        case 0xD4: return "Insufficient privilege level"
        case 0xD5: return "Command not supported in present state"
        case 0xD6: return "Command sub-function disabled or unavailable"
        default: return "Unspecified error"
        }
    }
}
