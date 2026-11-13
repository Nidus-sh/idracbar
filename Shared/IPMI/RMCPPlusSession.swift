import CommonCrypto
import CryptoKit
import Foundation

/// An IPMI v2.0 RMCP+ session over UDP port 623, equivalent to `ipmitool -I lanplus`
/// with its default cipher suite 3: RAKP-HMAC-SHA1 authentication, HMAC-SHA1-96 integrity,
/// and AES-CBC-128 confidentiality. Every message after the handshake is signed and encrypted.
///
/// Not thread-safe. `IDRACClient` creates one per operation on its serial queue.
final class RMCPPlusSession {
    struct Response {
        let completionCode: UInt8
        let data: [UInt8]
    }

    static let defaultPort: UInt16 = 623

    // Payload types (IPMI 2.0 table 13-16).
    private enum Payload: UInt8 {
        case ipmi = 0x00
        case openSessionRequest = 0x10, openSessionResponse = 0x11
        case rakp1 = 0x12, rakp2 = 0x13, rakp3 = 0x14, rakp4 = 0x15
    }

    private static let administrator: UInt8 = 0x04
    /// RAKP 1 role byte: Administrator plus the "name-only lookup" bit, as ipmitool sends it.
    private static let rakpRole: UInt8 = 0x14
    private static let bmcAddress: UInt8 = 0x20
    private static let consoleAddress: UInt8 = 0x81

    private let socket: UDPSocket
    private let username: [UInt8]
    private let password: [UInt8]
    private let deadline: Date
    /// How long to wait for each response before resending.
    private let attemptTimeout: TimeInterval = 2
    private let maxAttempts = 3

    private let consoleSessionID = UInt32.random(in: 1...UInt32.max)
    private var bmcSessionID: UInt32 = 0
    private var sessionSequence: UInt32 = 0
    private var requestSequence: UInt8 = 0
    private var integrityKey: [UInt8] = [] // K1
    private var cipherKey: [UInt8] = []    // first 16 bytes of K2
    private(set) var isEstablished = false

    /// - Parameter deadline: no request in this session waits past this time.
    init(host: String, port: UInt16 = defaultPort, username: String, password: String, deadline: Date) throws {
        self.username = Array(username.utf8)
        self.password = Array(password.utf8)
        self.deadline = deadline
        guard self.username.count <= 16 else {
            throw IPMIFailure.session("the username is longer than IPMI's 16-byte limit")
        }
        guard self.password.count <= 20 else {
            throw IPMIFailure.session("the password is longer than IPMI 2.0's 20-byte limit")
        }
        socket = try UDPSocket(host: host, port: port)
    }

    // MARK: - Handshake

    /// Runs Open Session, RAKP 1–4, and raises the session to Administrator.
    func open() throws {
        let tag: UInt8 = 0

        // Open Session Request: ask for cipher suite 3.
        var request: [UInt8] = [tag, Self.administrator, 0, 0] + le32(consoleSessionID)
        request += [0x00, 0, 0, 0x08, 0x01, 0, 0, 0] // authentication: RAKP-HMAC-SHA1
        request += [0x01, 0, 0, 0x08, 0x01, 0, 0, 0] // integrity: HMAC-SHA1-96
        request += [0x02, 0, 0, 0x08, 0x01, 0, 0, 0] // confidentiality: AES-CBC-128
        let openResponse = try handshake(.openSessionRequest, request, expecting: .openSessionResponse, tag: tag)
        try checkRMCPStatus(openResponse, step: "Open Session")
        guard openResponse.count >= 12, readLE32(openResponse, 4) == consoleSessionID else {
            throw IPMIFailure.malformed("Open Session response was too short or for another session")
        }
        bmcSessionID = readLE32(openResponse, 8)
        if openResponse.count >= 36,
           openResponse[16] != 0x01 || openResponse[24] != 0x01 || openResponse[32] != 0x01 {
            throw IPMIFailure.session("the iDRAC doesn't accept cipher suite 3 (HMAC-SHA1, AES-128)")
        }

        // RAKP 1 → RAKP 2.
        let consoleRandom = randomBytes(16)
        let nameLength = UInt8(username.count)
        let rakp1: [UInt8] = [tag, 0, 0, 0] + le32(bmcSessionID) + consoleRandom
            + [Self.rakpRole, 0, 0, nameLength] + username
        let rakp2 = try handshake(.rakp1, rakp1, expecting: .rakp2, tag: tag)
        try checkRMCPStatus(rakp2, step: "RAKP 2")
        guard rakp2.count >= 60, readLE32(rakp2, 4) == consoleSessionID else {
            throw IPMIFailure.malformed("RAKP 2 was too short or for another session")
        }
        let bmcRandom = Array(rakp2[8..<24])
        let bmcGUID = Array(rakp2[24..<40])
        let bmcAuthCode = Array(rakp2[40..<60])

        let expectedAuthCode = hmac(key: password,
            le32(consoleSessionID) + le32(bmcSessionID) + consoleRandom + bmcRandom + bmcGUID
                + [Self.rakpRole, nameLength] + username)
        guard constantTimeEqual(expectedAuthCode, bmcAuthCode) else {
            throw IPMIFailure.session("RAKP 2 HMAC is invalid. The password is probably wrong.")
        }

        // Session keys. Kg is the BMC key; with the default all-zero key it equals the user key.
        let sik = hmac(key: password, consoleRandom + bmcRandom + [Self.rakpRole, nameLength] + username)
        integrityKey = hmac(key: sik, [UInt8](repeating: 0x01, count: 20))
        cipherKey = Array(hmac(key: sik, [UInt8](repeating: 0x02, count: 20)).prefix(16))

        // RAKP 3 → RAKP 4.
        let rakp3AuthCode = hmac(key: password,
            bmcRandom + le32(consoleSessionID) + [Self.rakpRole, nameLength] + username)
        let rakp3: [UInt8] = [tag, 0, 0, 0] + le32(bmcSessionID) + rakp3AuthCode
        let rakp4 = try handshake(.rakp3, rakp3, expecting: .rakp4, tag: tag)
        try checkRMCPStatus(rakp4, step: "RAKP 4")
        guard rakp4.count >= 20, readLE32(rakp4, 4) == consoleSessionID else {
            throw IPMIFailure.malformed("RAKP 4 was too short or for another session")
        }
        let expectedICV = Array(hmac(key: sik, consoleRandom + le32(bmcSessionID) + bmcGUID).prefix(12))
        guard constantTimeEqual(expectedICV, Array(rakp4[8..<20])) else {
            throw IPMIFailure.session("RAKP 4 integrity check failed")
        }
        isEstablished = true

        // Sessions start at User privilege. Raise to Administrator for power and fan commands.
        let privilege = try command(netFn: 0x06, command: 0x3B, data: [Self.administrator])
        if privilege.completionCode != 0 {
            if privilege.completionCode == 0x81 || privilege.completionCode == 0x82 || privilege.completionCode == 0xD4 {
                throw IPMIFailure.session("Insufficient privilege level. The user can't get Administrator privilege over IPMI LAN.")
            }
            throw IPMIFailure.completion(code: privilege.completionCode, netFn: 0x06, command: 0x3B)
        }
    }

    /// Closes the session. Best effort: one try, no error.
    func close() {
        guard isEstablished else { return }
        isEstablished = false
        requestSequence = (requestSequence + 1) & 0x3F
        sessionSequence &+= 1
        if let packet = try? sessionPacket(ipmiMessage(netFn: 0x06, command: 0x3C, lun: 0, data: le32(bmcSessionID))) {
            try? socket.send(packet)
        }
    }

    // MARK: - Commands

    /// Sends an IPMI request to the BMC and returns its completion code and data.
    func command(netFn: UInt8, command: UInt8, lun: UInt8 = 0, data: [UInt8] = []) throws -> Response {
        guard isEstablished else { throw IPMIFailure.session("the session isn't open") }
        requestSequence = (requestSequence + 1) & 0x3F
        let message = ipmiMessage(netFn: netFn, command: command, lun: lun, data: data)

        for _ in 0..<maxAttempts {
            guard deadline.timeIntervalSinceNow > 0 else { break }
            sessionSequence &+= 1
            if sessionSequence == 0 { sessionSequence = 1 }
            try socket.send(try sessionPacket(message))

            let attemptDeadline = min(deadline, Date().addingTimeInterval(attemptTimeout))
            while let datagram = try socket.receive(until: attemptDeadline) {
                if let response = try parseSessionResponse(datagram, netFn: netFn, command: command) {
                    return response
                }
            }
        }
        throw IPMIFailure.timeout
    }

    // MARK: - Packets

    private func handshake(_ type: Payload, _ payload: [UInt8], expecting expected: Payload, tag: UInt8) throws -> [UInt8] {
        var packet: [UInt8] = [0x06, 0x00, 0xFF, 0x07, 0x06, type.rawValue]
        packet += le32(0) + le32(0) + le16(UInt16(payload.count)) + payload

        for _ in 0..<maxAttempts {
            guard deadline.timeIntervalSinceNow > 0 else { break }
            try socket.send(packet)
            let attemptDeadline = min(deadline, Date().addingTimeInterval(attemptTimeout))
            while let datagram = try socket.receive(until: attemptDeadline) {
                guard datagram.count >= 16, datagram[0] == 0x06, datagram[3] == 0x07, datagram[4] == 0x06,
                      datagram[5] & 0x3F == expected.rawValue else { continue }
                let length = Int(readLE16(datagram, 14))
                guard datagram.count >= 16 + length, length >= 2 else { continue }
                let body = Array(datagram[16..<(16 + length)])
                guard body[0] == tag else { continue }
                return body
            }
        }
        throw IPMIFailure.timeout
    }

    private func checkRMCPStatus(_ body: [UInt8], step: String) throws {
        let status = body[1]
        guard status != 0 else { return }
        throw IPMIFailure.session("\(step) returned \(Self.rmcpStatusDescription(status)) (0x\(String(format: "%02x", status)))")
    }

    /// LAN-format IPMI request (IPMI 2.0 section 13.8).
    private func ipmiMessage(netFn: UInt8, command: UInt8, lun: UInt8, data: [UInt8]) -> [UInt8] {
        let header: [UInt8] = [Self.bmcAddress, (netFn << 2) | (lun & 0x03)]
        let body: [UInt8] = [Self.consoleAddress, requestSequence << 2, command] + data
        return header + [checksum(header)] + body + [checksum(body)]
    }

    /// Wraps an IPMI message as an encrypted, authenticated RMCP+ packet.
    private func sessionPacket(_ message: [UInt8]) throws -> [UInt8] {
        // Confidentiality trailer: pad bytes 1, 2, 3, … then the pad length.
        let padLength = (16 - (message.count + 1) % 16) % 16
        var plain = message
        plain += (0..<padLength).map { UInt8($0 + 1) }
        plain.append(UInt8(padLength))
        let iv = randomBytes(16)
        let payload = iv + (try aesCBC(CCOperation(kCCEncrypt), iv: iv, plain))

        var signed: [UInt8] = [0x06, 0xC0] + le32(bmcSessionID) + le32(sessionSequence)
        signed += le16(UInt16(payload.count)) + payload
        let integrityPad = (4 - (signed.count + 2) % 4) % 4
        signed += [UInt8](repeating: 0xFF, count: integrityPad) + [UInt8(integrityPad), 0x07]
        let authCode = hmac(key: integrityKey, signed).prefix(12)
        return [0x06, 0x00, 0xFF, 0x07] + signed + authCode
    }

    /// Returns the response if `datagram` answers the current request, nil if it's unrelated.
    private func parseSessionResponse(_ datagram: [UInt8], netFn: UInt8, command: UInt8) throws -> Response? {
        guard datagram.count >= 16 + 12, datagram[0] == 0x06, datagram[3] == 0x07, datagram[4] == 0x06 else { return nil }
        let payloadType = datagram[5]
        guard payloadType & 0x3F == Payload.ipmi.rawValue,
              payloadType & 0xC0 == 0xC0, // encrypted and authenticated
              readLE32(datagram, 6) == consoleSessionID else { return nil }

        // Verify the HMAC-SHA1-96 over everything from the auth type to the next-header byte.
        let authStart = datagram.count - 12
        let expected = Array(hmac(key: integrityKey, Array(datagram[4..<authStart])).prefix(12))
        guard constantTimeEqual(expected, Array(datagram[authStart...])) else { return nil }

        let length = Int(readLE16(datagram, 14))
        guard length >= 32, length % 16 == 0, 16 + length <= authStart else { return nil }
        let iv = Array(datagram[16..<32])
        let plain = try aesCBC(CCOperation(kCCDecrypt), iv: iv, Array(datagram[32..<(16 + length)]))
        guard let padLength = plain.last, Int(padLength) + 1 <= plain.count else { return nil }
        let message = Array(plain.prefix(plain.count - Int(padLength) - 1))

        // rqAddr, netFn/LUN, chk, rsAddr, rqSeq/LUN, cmd, completion code, data…, chk
        guard message.count >= 8,
              message[1] >> 2 == netFn | 0x01,
              message[4] >> 2 == requestSequence,
              message[5] == command else { return nil }
        return Response(completionCode: message[6], data: Array(message[7..<(message.count - 1)]))
    }

    // MARK: - Crypto and byte helpers

    private func hmac(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private func aesCBC(_ operation: CCOperation, iv: [UInt8], _ input: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                             cipherKey, cipherKey.count, iv,
                             input, input.count, &output, output.count, &moved)
        guard status == kCCSuccess else { throw IPMIFailure.malformed("AES failed (\(status))") }
        return Array(output.prefix(moved))
    }

    private func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    private func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func checksum(_ bytes: [UInt8]) -> UInt8 {
        0 &- bytes.reduce(0, &+)
    }

    private func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
    private func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    private func readLE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }
    private func readLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    /// RMCP+ status codes (IPMI 2.0 table 13-15).
    static func rmcpStatusDescription(_ code: UInt8) -> String {
        switch code {
        case 0x01: return "insufficient resources to create a session"
        case 0x02: return "invalid session ID"
        case 0x03: return "invalid payload type"
        case 0x04: return "invalid authentication algorithm"
        case 0x05: return "invalid integrity algorithm"
        case 0x06: return "no matching authentication payload"
        case 0x07: return "no matching integrity payload"
        case 0x08: return "inactive session ID"
        case 0x09: return "invalid role"
        case 0x0A: return "unauthorized role or privilege level requested"
        case 0x0B: return "insufficient resources to create a session at the requested role"
        case 0x0C: return "invalid name length"
        case 0x0D: return "unauthorized name (invalid user name)"
        case 0x0E: return "unauthorized GUID"
        case 0x0F: return "invalid integrity check value"
        case 0x10: return "invalid confidentiality algorithm"
        case 0x11: return "no cipher suite match with proposed security algorithms"
        case 0x12: return "illegal or unrecognized parameter"
        default: return "an unknown error"
        }
    }
}
