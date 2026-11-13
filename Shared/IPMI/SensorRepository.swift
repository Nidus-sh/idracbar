import Foundation

/// A threshold sensor from a Full Sensor Record (SDR type 01h), with what's needed to
/// read it and convert its raw reading.
struct SDRSensor: Sendable {
    static let temperatureType: UInt8 = 0x01
    static let fanType: UInt8 = 0x04

    let name: String
    let ownerID: UInt8
    let ownerLUN: UInt8
    let number: UInt8
    let entityID: UInt8
    let entityInstance: UInt8
    let sensorType: UInt8
    let analogFormat: UInt8 // 0 unsigned, 1 one's complement, 2 two's complement, 3 none
    let baseUnit: UInt8     // 1 = degrees C, 2 = degrees F, 18 = RPM
    let linearization: UInt8
    let m: Int
    let b: Int
    let resultExponent: Int
    let bExponent: Int

    /// Parses a complete Full Sensor Record, header included. Returns nil for other record types.
    init?(record r: [UInt8]) {
        guard r.count >= 48, r[3] == 0x01 else { return nil }
        ownerID = r[5]
        ownerLUN = r[6] & 0x03
        number = r[7]
        entityID = r[8]
        entityInstance = r[9] & 0x7F
        sensorType = r[12]
        analogFormat = (r[20] >> 6) & 0x03
        baseUnit = r[21]
        linearization = r[23] & 0x7F
        m = Self.signed(Int(r[24]) | Int(r[25] & 0xC0) << 2, bits: 10)
        b = Self.signed(Int(r[26]) | Int(r[27] & 0xC0) << 2, bits: 10)
        resultExponent = Self.signed(Int(r[29] >> 4), bits: 4)
        bExponent = Self.signed(Int(r[29] & 0x0F), bits: 4)

        let nameLength = Int(r[47] & 0x1F)
        let nameBytes = r.dropFirst(48).prefix(nameLength)
        name = String(decoding: nameBytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }

    private static func signed(_ value: Int, bits: Int) -> Int {
        value & (1 << (bits - 1)) != 0 ? value - (1 << bits) : value
    }

    /// y = L[(M·x + B·10^Bexp) · 10^Rexp] (IPMI 2.0 section 36.3).
    func convert(_ raw: UInt8) -> Double? {
        let x: Int
        switch analogFormat {
        case 0: x = Int(raw)
        case 1: x = raw & 0x80 != 0 ? -Int(~raw) : Int(raw)
        case 2: x = Int(Int8(bitPattern: raw))
        default: return nil
        }
        let y = (Double(m * x) + Double(b) * pow(10, Double(bExponent))) * pow(10, Double(resultExponent))
        switch linearization {
        case 0: return y
        case 1: return log(y)
        case 2: return log10(y)
        case 3: return log2(y)
        case 4: return exp(y)
        case 5: return pow(10, y)
        case 6: return pow(2, y)
        case 7: return y == 0 ? nil : 1 / y
        case 8: return y * y
        case 9: return y * y * y
        case 10: return sqrt(y)
        case 11: return cbrt(y)
        default: return nil
        }
    }

    var unitLabel: String {
        switch baseUnit {
        case 1: return "degrees C"
        case 2: return "degrees F"
        case 18: return "RPM"
        default: return "unspecified"
        }
    }
}

/// Reads the iDRAC's Sensor Data Record repository and current sensor readings.
enum SensorRepository {
    /// Walks the whole SDR repository and returns its Full Sensor Records.
    static func readSensors(_ session: RMCPPlusSession) throws -> [SDRSensor] {
        var reservation = try reserve(session)
        var recordID: UInt16 = 0
        var sensors: [SDRSensor] = []
        var wholeRecordReadsWork = true

        for _ in 0..<2048 { // guards against a repository whose "next" links loop
            guard recordID != 0xFFFF else { break }
            var record: [UInt8] = []
            var nextID: UInt16 = 0xFFFF

            if wholeRecordReadsWork {
                let response = try getSDR(session, &reservation, recordID: recordID, offset: 0, count: 0xFF)
                if response.completionCode == 0, response.data.count >= 2 + 5 {
                    nextID = UInt16(response.data[0]) | UInt16(response.data[1]) << 8
                    record = Array(response.data.dropFirst(2))
                } else if [0xCA, 0xC7, 0xC8, 0xFF].contains(response.completionCode) {
                    wholeRecordReadsWork = false // fall through to chunked reads below
                } else {
                    throw IPMIFailure.completion(code: response.completionCode, netFn: 0x0A, command: 0x23)
                }
            }

            if record.isEmpty {
                let header = try getSDRChecked(session, &reservation, recordID: recordID, offset: 0, count: 5)
                guard header.count >= 2 + 5 else { throw IPMIFailure.malformed("Short SDR header") }
                nextID = UInt16(header[0]) | UInt16(header[1]) << 8
                record = Array(header[2..<7])
                // Only Full Sensor Records matter here, so skip the body of everything else.
                if record[3] == 0x01 {
                    let total = 5 + Int(record[4])
                    while record.count < total {
                        let chunk = min(16, total - record.count)
                        let part = try getSDRChecked(session, &reservation, recordID: recordID,
                                                     offset: UInt8(record.count), count: UInt8(chunk))
                        guard part.count > 2 else { break }
                        record += part.dropFirst(2)
                    }
                }
            }

            if let sensor = SDRSensor(record: record) { sensors.append(sensor) }
            if nextID == recordID { break }
            recordID = nextID
        }
        return sensors
    }

    /// Reads one sensor. Returns nil when the iDRAC reports no reading (sensor absent,
    /// scanning disabled, or reading unavailable) or the sensor lives behind another controller.
    static func reading(of sensor: SDRSensor, _ session: RMCPPlusSession) throws -> Double? {
        guard sensor.ownerID == 0x20 else { return nil }
        let response = try session.command(netFn: 0x04, command: 0x2D, lun: sensor.ownerLUN, data: [sensor.number])
        guard response.completionCode == 0, response.data.count >= 2 else { return nil }
        let flags = response.data[1]
        guard flags & 0x20 == 0, flags & 0x40 != 0 else { return nil }
        return sensor.convert(response.data[0])
    }

    private static func reserve(_ session: RMCPPlusSession) throws -> [UInt8] {
        let response = try session.command(netFn: 0x0A, command: 0x22)
        guard response.completionCode == 0, response.data.count >= 2 else {
            throw IPMIFailure.completion(code: response.completionCode, netFn: 0x0A, command: 0x22)
        }
        return Array(response.data.prefix(2))
    }

    /// Get SDR, re-reserving when another client cancels our reservation (0xC5).
    private static func getSDR(_ session: RMCPPlusSession, _ reservation: inout [UInt8],
                               recordID: UInt16, offset: UInt8, count: UInt8) throws -> RMCPPlusSession.Response {
        var response: RMCPPlusSession.Response
        var tries = 0
        repeat {
            let data = reservation + [UInt8(recordID & 0xFF), UInt8(recordID >> 8), offset, count]
            response = try session.command(netFn: 0x0A, command: 0x23, data: data)
            guard response.completionCode == 0xC5 else { break }
            reservation = try reserve(session)
            tries += 1
        } while tries < 4
        return response
    }

    private static func getSDRChecked(_ session: RMCPPlusSession, _ reservation: inout [UInt8],
                                      recordID: UInt16, offset: UInt8, count: UInt8) throws -> [UInt8] {
        let response = try getSDR(session, &reservation, recordID: recordID, offset: offset, count: count)
        guard response.completionCode == 0 else {
            throw IPMIFailure.completion(code: response.completionCode, netFn: 0x0A, command: 0x23)
        }
        return response.data
    }
}
