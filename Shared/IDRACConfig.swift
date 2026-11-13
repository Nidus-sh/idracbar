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
    /// The native IPMI client (iOS) doesn't implement this ipmitool-style command.
    case unsupportedCommand(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "The iDRAC host, username, and password haven't been set. Open Settings to add them."
        case .ipmitoolNotFound:
            return "ipmitool wasn't found in /opt/homebrew/bin or /usr/local/bin. Install it with “brew install ipmitool”."
        case .launchFailed(let reason):
            return "Couldn't launch ipmitool: \(reason)"
        case .timedOut(let command, let seconds):
            return "“\(command)” got no response within \(seconds) seconds. Check that the iDRAC is reachable (on Tailscale, check that the subnet route is up) and that IPMI over LAN is enabled."
        case .commandFailed(let command, let exitCode, let stderr):
            let detail = Self.condense(stderr)
            let hint = Self.hint(for: stderr)
            var message = "“\(command)” failed"
            if let hint { message += ": \(hint)" } else { message += " (exit code \(exitCode))." }
            if !detail.isEmpty { message += "\n\nDetails: \(detail)" }
            return message
        case .unexpectedOutput(let command, let output):
            let detail = Self.condense(output)
            return "“\(command)” returned output this app doesn't recognize" + (detail.isEmpty ? "." : ": \(detail)")
        case .unsupportedCommand(let command):
            return "“\(command)” isn't supported by this app's IPMI client."
        }
    }

    /// Turns well-known ipmitool failures into an actionable sentence.
    private static func hint(for stderr: String) -> String? {
        let s = stderr.lowercased()
        if s.contains("address lookup") || s.contains("unknown host") || s.contains("could not resolve") {
            return "the iDRAC host name couldn't be resolved. Check the spelling, or use the IP address."
        }
        if s.contains("connection refused") || s.contains("network is unreachable") || s.contains("no route to host") {
            return "the iDRAC couldn't be reached on UDP port 623. Check the host, your network or VPN connection, and that “IPMI over LAN” is enabled in the iDRAC."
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
