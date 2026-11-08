import Foundation

/// Connection details for one iDRAC.
struct IDRACConfig: Equatable, Sendable {
    var host: String
    var username: String
    var password: String

    static let empty = IDRACConfig(host: "", username: "", password: "")

    /// Host and username with surrounding whitespace removed. The password is left untouched.
    func normalized() -> IDRACConfig {
        IDRACConfig(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
    }

    var isComplete: Bool {
        let n = normalized()
        return !n.host.isEmpty && !n.username.isEmpty && !n.password.isEmpty
    }
}

enum IDRACError: LocalizedError, Equatable {
    case notConfigured
    case ipmitoolNotFound
    case launchFailed(String)
    case timedOut(command: String, seconds: Int)
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case unexpectedOutput(command: String, output: String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "The iDRAC host, username, and password haven't been set. Open Settings to add them."
        case .ipmitoolNotFound:
            return "ipmitool wasn't found at \(IDRACClient.candidatePaths.joined(separator: " or ")). Install it with “brew install ipmitool”."
        case .launchFailed(let reason):
            return "Couldn't launch ipmitool: \(reason)"
        case .timedOut(let command, let seconds):
            return "“\(command)” got no response within \(seconds) seconds. Check that the iDRAC is reachable (on Tailscale, check that the subnet route is up) and that IPMI over LAN is enabled."
        case .commandFailed(let command, let exitCode, let stderr):
            let detail = Self.condense(stderr)
            let hint = Self.hint(for: stderr)
            var message = "“\(command)” failed"
            if let hint { message += ": \(hint)" } else { message += " (exit code \(exitCode))." }
            if !detail.isEmpty { message += "\n\nipmitool said: \(detail)" }
            return message
        case .unexpectedOutput(let command, let output):
            let detail = Self.condense(output)
            return "“\(command)” returned output this app doesn't recognize" + (detail.isEmpty ? "." : ": \(detail)")
        }
    }

    /// Turns well-known ipmitool failures into an actionable sentence.
    private static func hint(for stderr: String) -> String? {
        let s = stderr.lowercased()
        if s.contains("address lookup") || s.contains("unknown host") || s.contains("could not resolve") {
            return "the iDRAC host name couldn't be resolved. Check the spelling, or use the IP address."
        }
        if s.contains("unable to establish ipmi v2") || s.contains("unable to establish lan session")
            || s.contains("rakp") || s.contains("activate session") {
            return "couldn't open an IPMI session. Check the host, username, and password, and that “IPMI over LAN” is enabled in the iDRAC."
        }
        if s.contains("insufficient privilege") || s.contains("privilege level") {
            return "this iDRAC user doesn't have enough IPMI privilege. Give it Administrator privilege for IPMI over LAN."
        }
        if s.contains("invalid user name") || s.contains("unauthorized name") {
            return "the iDRAC rejected the username."
        }
        if s.contains("unable to send raw command") || s.contains("invalid command") {
            return "the iDRAC rejected the raw command. Newer iDRAC firmware may not support manual fan control."
        }
        return nil
    }

    /// Keeps the first few non-empty lines so a chatty stderr doesn't flood the menu.
    private static func condense(_ text: String, maxLines: Int = 4, maxLength: Int = 400) -> String {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var joined = lines.prefix(maxLines).joined(separator: " · ")
        if joined.count > maxLength { joined = String(joined.prefix(maxLength)) + "…" }
        return joined
    }
}

/// Runs `ipmitool -I lanplus -H <host> -U <user> -E <command>` with the password in
/// the `IPMI_PASSWORD` environment variable, so it never shows up in `ps` output.
///
/// Commands run one at a time on a private serial queue. iDRACs allow only a few
/// concurrent IPMI sessions, and serializing also keeps fan commands in the order
/// they were issued.
final class IDRACClient: @unchecked Sendable {
    static let candidatePaths = ["/opt/homebrew/bin/ipmitool", "/usr/local/bin/ipmitool"]
    static let defaultTimeout: TimeInterval = 20

    private let queue = DispatchQueue(label: "iDRACBar.ipmitool", qos: .userInitiated)
    private let lock = NSLock()
    private var storedConfig: IDRACConfig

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
    }

    static func locateIpmitool() -> URL? {
        candidatePaths
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Runs an ipmitool command off the main thread and returns its stdout.
    /// - Parameters:
    ///   - command: ipmitool arguments after `-E`, for example `["chassis", "power", "status"]`.
    ///   - override: use these connection details instead of the saved ones (Test Connection uses this).
    @discardableResult
    func run(_ command: [String], config override: IDRACConfig? = nil,
             timeout: TimeInterval = IDRACClient.defaultTimeout) async throws -> String {
        let cfg = (override ?? config).normalized()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try Self.execute(command, config: cfg, timeout: timeout)
                })
            }
        }
    }

    /// Blocking variant that skips the serial queue. Only for app termination, where
    /// the main thread has to wait and a poll might still be holding the queue.
    @discardableResult
    func runSynchronously(_ command: [String], timeout: TimeInterval) throws -> String {
        try Self.execute(command, config: config, timeout: timeout)
    }

    // MARK: - Process plumbing

    private static func execute(_ command: [String], config: IDRACConfig, timeout: TimeInterval) throws -> String {
        guard config.isComplete else { throw IDRACError.notConfigured }
        guard let executable = locateIpmitool() else { throw IDRACError.ipmitoolNotFound }

        let commandText = command.joined(separator: " ")
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-I", "lanplus", "-H", config.host, "-U", config.username, "-E"] + command

        var environment = ProcessInfo.processInfo.environment
        environment["IPMI_PASSWORD"] = config.password
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw IDRACError.launchFailed(error.localizedDescription)
        }

        // Kill a hung session. lanplus retries for a long time when the host is unreachable.
        let timedOut = Flag()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        // Drain stderr on another thread so a full pipe can't deadlock the child.
        let stderrBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        group.wait()
        watchdog.cancel()

        let stdout = String(decoding: stdoutData, as: UTF8.self)
        let stderr = String(decoding: stderrBox.data, as: UTF8.self)

        if timedOut.isSet {
            throw IDRACError.timedOut(command: commandText, seconds: Int(timeout))
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw IDRACError.commandFailed(
                command: commandText,
                exitCode: process.terminationStatus,
                stderr: stderr.isEmpty ? stdout : stderr
            )
        }
        return stdout
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}
