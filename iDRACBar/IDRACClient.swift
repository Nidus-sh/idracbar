import Foundation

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
