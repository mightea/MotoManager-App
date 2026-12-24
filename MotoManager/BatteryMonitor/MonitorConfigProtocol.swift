import Foundation

// The configuration service of the moto-monitor board, exactly as proposed in
// docs/moto-monitor-config-protocol.md. Change that document and this file
// together. Pure value code: no Bluetooth in here.

nonisolated enum MonitorUUID {
    /// Nordic UART Service: the text log of the test firmware.
    static let uartService = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    /// Phone to board; unused by the firmware.
    static let uartRX = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    /// Board to phone (notify).
    static let uartTX = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

    /// MCUmgr SMP, Zephyr's firmware update service, and its one characteristic.
    static let smpService = "8D53DC1D-1DB7-4CD3-868B-8A527460AA84"
    static let smpCharacteristic = "DA2E7828-FBCE-4E01-AE9E-261174997C48"

    static let configService = "56490001-50B3-4DA8-88E5-C850F346BCE1"
    static let deviceInfo = "56490002-50B3-4DA8-88E5-C850F346BCE1"
    static let settings = "56490003-50B3-4DA8-88E5-C850F346BCE1"
    static let command = "56490004-50B3-4DA8-88E5-C850F346BCE1"
    static let name = "56490005-50B3-4DA8-88E5-C850F346BCE1"

    /// BTHome service data in the advertisement.
    static let btHome = "FCD2"
}

nonisolated enum MonitorConfigCharacteristic: String, CaseIterable, Sendable {
    case deviceInfo, settings, command, name

    var uuid: String {
        switch self {
        case .deviceInfo: MonitorUUID.deviceInfo
        case .settings: MonitorUUID.settings
        case .command: MonitorUUID.command
        case .name: MonitorUUID.name
        }
    }
}

nonisolated enum MonitorCommand: UInt8, Sendable {
    case resetToDefaults = 0x01
}

/// The firmware's reasons to refuse a write (ATT application error codes).
nonisolated enum MonitorRejection: Int, Equatable, Sendable {
    case invalidLength = 0x0D
    case unsupportedVersion = 0x80
    case outOfRange = 0x81
    case storeFailed = 0x82
    case unknownCommand = 0x83

    var message: String {
        switch self {
        case .invalidLength: "Der Monitor erwartet ein anderes Datenformat."
        case .unsupportedVersion: "Der Monitor verwendet eine andere Einstellungsversion."
        case .outOfRange: "Der Monitor hat einen Wert als ungültig abgelehnt."
        case .storeFailed: "Der Monitor konnte die Einstellungen nicht speichern."
        case .unknownCommand: "Der Monitor kennt diesen Befehl nicht."
        }
    }
}

nonisolated enum MonitorCodecError: Error, Equatable {
    case wrongLength(expected: Int, actual: Int)
    case unsupportedSettingsVersion(Int)
    case unsupportedProtocolVersion(Int)
}

// MARK: - Name

/// The board's own name: what it advertises, so that several boards in range
/// can be told apart before they are linked to a bike.
nonisolated enum MonitorDeviceName {
    /// UTF-8 bytes, not characters.
    static let maxLength = 20
    /// What an unnamed board is called, followed by four hex digits.
    static let defaultPrefix = "moto-monitor"

    /// As it is sent: without spaces around it.
    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a name cannot be written, or `nil`. An empty name is fine: it
    /// gives the board its default name back.
    static func issue(_ text: String) -> String? {
        let name = normalized(text)
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "Der Name darf keine Steuerzeichen enthalten."
        }
        let length = name.utf8.count
        if length > maxLength {
            return "Zu lang: \(length) von höchstens \(maxLength) Bytes (Umlaute und Emoji zählen mehrfach)."
        }
        return nil
    }

    static func encoded(_ text: String) -> Data { Data(normalized(text).utf8) }

    static func decode(_ data: Data) -> String? {
        String(data: data.prefix { $0 != 0 }, encoding: .utf8)
    }

    /// A name for a bike that fits: cut at a character boundary.
    static func suggestion(from text: String) -> String {
        var name = normalized(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
            .reduce(into: "") { $0.unicodeScalars.append($1) })
        while name.utf8.count > maxLength { name.removeLast() }
        return normalized(name)
    }
}

/// What tells a moto-monitor apart from other Bluetooth devices while scanning.
nonisolated enum MonitorAdvertising {
    /// Manufacturer data in the scan response: company id 0xFFFF, then "MM".
    /// It stays when the board is renamed.
    static let marker = Data([0xFF, 0xFF, 0x4D, 0x4D])

    static func isMonitor(name: String?, manufacturerData: Data?) -> Bool {
        if let manufacturerData, manufacturerData.starts(with: marker) { return true }
        return name?.lowercased().hasPrefix(MonitorDeviceName.defaultPrefix) ?? false
    }
}

// MARK: - Settings

/// Thresholds that depend on the battery chemistry. Voltages in millivolts.
nonisolated struct MonitorProfile: Equatable, Sendable {
    var chargeOk: Int
    var overvoltage: Int
    var crankGood: Int
    var crankReplace: Int

    static let leadAcidDefaults = MonitorProfile(chargeOk: 13_800, overvoltage: 15_000, crankGood: 10_000, crankReplace: 9_600)
    static let lifepo4Defaults = MonitorProfile(chargeOk: 13_800, overvoltage: 14_600, crankGood: 10_000, crankReplace: 9_600)
    static let agmDefaults = MonitorProfile(chargeOk: 14_100, overvoltage: 15_000, crankGood: 10_000, crankReplace: 9_600)
}

/// The 40-byte settings struct, version 3. Version 2 had the same layout, but
/// a peak-to-peak ripple threshold.
nonisolated struct MonitorSettings: Equatable, Sendable {
    static let version = 3
    static let encodedLength = 40

    /// The battery type, `MonitorChemistry.wireValue`; an `Int` so that a
    /// value the app does not know survives a read and is reported, not replaced.
    var chemistry = MonitorChemistry.leadAcid.wireValue
    /// mV RMS.
    var rippleThreshold = 25
    var runningOnReadings = 2
    var runningOffReadings = 3
    var crankTriggerDrop = 1_000
    var crankMinDuration = 200
    var parkedAdvInterval = 10
    var txPower = 0
    var reserved = 0
    /// × 0.0001.
    var gainCorrection = 10_000
    var leadAcid = MonitorProfile.leadAcidDefaults
    var lifepo4 = MonitorProfile.lifepo4Defaults
    var agm = MonitorProfile.agmDefaults

    subscript(profile chemistry: MonitorChemistry) -> MonitorProfile {
        switch chemistry {
        case .leadAcid: leadAcid
        case .lifepo4: lifepo4
        case .agm: agm
        }
    }

    static let defaults = MonitorSettings()

    init() {}

    init(decoding data: Data) throws {
        guard data.count == Self.encodedLength else {
            throw MonitorCodecError.wrongLength(expected: Self.encodedLength, actual: data.count)
        }
        var reader = ByteReader(data)
        let version = reader.u8()
        guard version == Self.version else { throw MonitorCodecError.unsupportedSettingsVersion(version) }
        chemistry = reader.u8()
        rippleThreshold = reader.u16()
        runningOnReadings = reader.u8()
        runningOffReadings = reader.u8()
        crankTriggerDrop = reader.u16()
        crankMinDuration = reader.u16()
        parkedAdvInterval = reader.u16()
        txPower = reader.i8()
        reserved = reader.u8()
        gainCorrection = reader.u16()
        leadAcid = Self.profile(&reader)
        lifepo4 = Self.profile(&reader)
        agm = Self.profile(&reader)
    }

    private static func profile(_ reader: inout ByteReader) -> MonitorProfile {
        MonitorProfile(chargeOk: reader.u16(), overvoltage: reader.u16(),
                       crankGood: reader.u16(), crankReplace: reader.u16())
    }

    /// Values outside what a field can hold are clamped; `issues` reports
    /// them before anything is sent.
    func encoded() -> Data {
        var writer = ByteWriter()
        writer.u8(Self.version)
        writer.u8(chemistry)
        writer.u16(rippleThreshold)
        writer.u8(runningOnReadings)
        writer.u8(runningOffReadings)
        writer.u16(crankTriggerDrop)
        writer.u16(crankMinDuration)
        writer.u16(parkedAdvInterval)
        writer.i8(txPower)
        writer.u8(reserved)
        writer.u16(gainCorrection)
        for profile in [leadAcid, lifepo4, agm] {
            writer.u16(profile.chargeOk)
            writer.u16(profile.overvoltage)
            writer.u16(profile.crankGood)
            writer.u16(profile.crankReplace)
        }
        return writer.data
    }

    // MARK: Validation

    struct Issue: Equatable, Sendable {
        /// `MonitorSettingsField.id` of the offending field.
        var field: String
        var message: String
    }

    /// Everything the firmware would reject. Empty means the struct may be written.
    var issues: [Issue] {
        var found: [Issue] = []
        if MonitorChemistry(wireValue: chemistry) == nil {
            found.append(Issue(field: "chemistry", message: "Unbekannte Batterieart."))
        }
        if reserved != 0 {
            found.append(Issue(field: "reserved", message: "Reserviertes Feld ist nicht 0."))
        }
        for field in MonitorSettingsField.all {
            let value = self[keyPath: field.keyPath]
            if !field.range.contains(value) {
                found.append(Issue(field: field.id, message: "Erlaubt: \(field.rangeText)"))
            }
        }
        for chemistry in MonitorChemistry.all {
            let (prefix, profile) = (chemistry.rawValue, self[profile: chemistry])
            if profile.chargeOk >= profile.overvoltage {
                found.append(Issue(field: "\(prefix).chargeOk", message: "Muss unter der Überspannungsgrenze liegen."))
            }
            if profile.crankReplace > profile.crankGood {
                found.append(Issue(field: "\(prefix).crankReplace", message: "Darf nicht über «gut ab» liegen."))
            }
        }
        return found
    }

    var isValid: Bool { issues.isEmpty }
}

/// One editable number of the settings: where it lives, its range and how
/// the form shows it. The ranges are those of the protocol document.
nonisolated struct MonitorSettingsField: Identifiable, @unchecked Sendable {
    let id: String
    let label: String
    let unit: String
    let range: ClosedRange<Int>
    /// Decimal places shown to the user: millivolts are edited as volts
    /// (3), the gain correction as a factor (4).
    var decimals = 0
    var hint: String? = nil
    let keyPath: WritableKeyPath<MonitorSettings, Int>

    /// The raw value as the user sees it ("13.8", "1.0000", "200").
    func text(_ raw: Int) -> String {
        guard decimals > 0 else { return "\(raw)" }
        let value = Double(raw) / pow(10, Double(decimals))
        // Voltages read better without trailing zeros; the factor keeps them.
        if decimals == 4 { return String(format: "%.4f", value) }
        return String(format: "%g", value)
    }

    /// The raw value for user input, or `nil` if it is not a number.
    func raw(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty else { return nil }
        if decimals == 0 { return Int(trimmed) }
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return Int((value * pow(10, Double(decimals))).rounded())
    }

    var rangeText: String { "\(text(range.lowerBound)) – \(text(range.upperBound)) \(unit)" }

    static let general: [MonitorSettingsField] = [
        .init(id: "rippleThreshold", label: "Welligkeit ab", unit: "mV", range: 5...500,
              hint: "Effektivwert (RMS) der Lichtmaschinen-Welligkeit, ab dem der Motor als laufend gilt.",
              keyPath: \.rippleThreshold),
        .init(id: "runningOnReadings", label: "Messungen bis «läuft»", unit: "Messungen", range: 1...10,
              keyPath: \.runningOnReadings),
        .init(id: "runningOffReadings", label: "Messungen bis «steht»", unit: "Messungen", range: 1...10,
              keyPath: \.runningOffReadings),
    ]

    static let crank: [MonitorSettingsField] = [
        .init(id: "crankTriggerDrop", label: "Auslöser: Spannungseinbruch", unit: "V", range: 300...3000, decimals: 3,
              hint: "Einbruch gegenüber der letzten Messung, der eine Startaufzeichnung auslöst. Als Startvorgang zählt "
                + "ab Firmware 0.2.11 erst ein Einbruch von mindestens 1,5 V.",
              keyPath: \.crankTriggerDrop),
        .init(id: "crankMinDuration", label: "Mindestdauer", unit: "ms", range: 50...1000,
              hint: "Kürzere Einbrüche zählen nicht als Startvorgang.",
              keyPath: \.crankMinDuration),
    ]

    static let radio: [MonitorSettingsField] = [
        .init(id: "parkedAdvInterval", label: "Sendeintervall geparkt", unit: "s", range: 2...10,
              keyPath: \.parkedAdvInterval),
        .init(id: "txPower", label: "Sendeleistung", unit: "dBm", range: -20...8,
              keyPath: \.txPower),
    ]

    static let calibration: [MonitorSettingsField] = [
        .init(id: "gainCorrection", label: "Korrekturfaktor", unit: "×", range: 9500...10500, decimals: 4,
              hint: "Die gemessene Spannung wird mit diesem Faktor multipliziert.",
              keyPath: \.gainCorrection),
    ]

    static func profile(_ chemistry: MonitorChemistry) -> [MonitorSettingsField] {
        let prefix = chemistry.rawValue
        let base: WritableKeyPath<MonitorSettings, MonitorProfile> = switch chemistry {
        case .leadAcid: \.leadAcid
        case .lifepo4: \.lifepo4
        case .agm: \.agm
        }
        return [
            .init(id: "\(prefix).chargeOk", label: "Lädt ab", unit: "V", range: 12_500...14_800, decimals: 3,
                  keyPath: base.appending(path: \.chargeOk)),
            .init(id: "\(prefix).overvoltage", label: "Überspannung ab", unit: "V", range: 14_000...16_000, decimals: 3,
                  keyPath: base.appending(path: \.overvoltage)),
            .init(id: "\(prefix).crankGood", label: "Start gut ab", unit: "V", range: 6_000...12_500, decimals: 3,
                  keyPath: base.appending(path: \.crankGood)),
            .init(id: "\(prefix).crankReplace", label: "Batterie ersetzen unter", unit: "V", range: 6_000...12_500, decimals: 3,
                  keyPath: base.appending(path: \.crankReplace)),
        ]
    }

    static let all: [MonitorSettingsField] =
        general + crank + radio + calibration + MonitorChemistry.all.flatMap(profile)
}

// MARK: - Device info

nonisolated struct MonitorDeviceInfo: Equatable, Sendable {
    static let protocolVersion = 2
    static let minimumLength = 20

    var protocolVersion: Int
    var settingsVersion: Int
    var firmwareVersion: String
    var hardwareRevision: Int
    var firmwareBuild: UInt32
    var resetReason: UInt32
    var uptime: TimeInterval
    var activeChemistry: MonitorChemistry?
    var settingsWereDiscarded: Bool

    /// Longer values are accepted: fields may be appended later.
    init(decoding data: Data) throws {
        guard data.count >= Self.minimumLength else {
            throw MonitorCodecError.wrongLength(expected: Self.minimumLength, actual: data.count)
        }
        var reader = ByteReader(data)
        protocolVersion = reader.u8()
        guard protocolVersion == Self.protocolVersion else {
            throw MonitorCodecError.unsupportedProtocolVersion(protocolVersion)
        }
        settingsVersion = reader.u8()
        firmwareVersion = "\(reader.u8()).\(reader.u8()).\(reader.u8())"
        hardwareRevision = reader.u8()
        firmwareBuild = reader.u32()
        resetReason = reader.u32()
        uptime = TimeInterval(reader.u32())
        activeChemistry = MonitorChemistry(wireValue: reader.u8())
        // Bit 0 was the JP1 jumper in protocol 1; always 0 now.
        let flags = reader.u8()
        settingsWereDiscarded = flags & 0x02 != 0
    }

    var hardwareLabel: String { Self.hardwareLabel(hardwareRevision) }

    static func hardwareLabel(_ revision: Int) -> String {
        switch revision {
        case 0: "DK mit Testplatine"
        case 1: "Rev A"
        default: "Revision \(revision)"
        }
    }

    var buildLabel: String? {
        firmwareBuild == 0 ? nil : String(format: "%08x", firmwareBuild)
    }

    /// The Zephyr `hwinfo` reset causes the app can name, else the raw value.
    var resetReasonLabel: String {
        let names: [(UInt32, String)] = [
            (1 << 0, "Reset-Pin"), (1 << 1, "Software"), (1 << 2, "Unterspannung"),
            (1 << 3, "Einschalten"), (1 << 4, "Watchdog"), (1 << 5, "Debugger"),
        ]
        let known = names.filter { resetReason & $0.0 != 0 }.map(\.1)
        let rest = resetReason & ~names.reduce(0) { $0 | $1.0 }
        var parts = known
        if rest != 0 || parts.isEmpty { parts.append(String(format: "0x%08x", resetReason)) }
        return parts.joined(separator: ", ")
    }

    var uptimeLabel: String {
        let total = Int(uptime)
        let (d, h, m, s) = (total / 86_400, total / 3600 % 24, total / 60 % 60, total % 60)
        if d > 0 { return "\(d) T \(h) h" }
        if h > 0 { return "\(h) h \(m) min" }
        return m > 0 ? "\(m) min \(s) s" : "\(s) s"
    }
}

// MARK: - Bytes (little-endian)

nonisolated struct ByteReader {
    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    /// Reads past the end yield 0; callers check the length first.
    private mutating func next() -> UInt8 {
        defer { index += 1 }
        return index < bytes.count ? bytes[index] : 0
    }

    mutating func u8() -> Int { Int(next()) }
    mutating func i8() -> Int { Int(Int8(bitPattern: next())) }
    mutating func u16() -> Int { let lo = Int(next()); return lo | Int(next()) << 8 }
    mutating func u32() -> UInt32 {
        (0..<4).reduce(UInt32(0)) { value, shift in value | UInt32(next()) << (8 * UInt32(shift)) }
    }
}

nonisolated struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ value: Int) { data.append(UInt8(clamping: value)) }
    mutating func i8(_ value: Int) { data.append(UInt8(bitPattern: Int8(clamping: value))) }
    mutating func u16(_ value: Int) {
        let v = UInt16(clamping: value)
        data.append(UInt8(v & 0xFF))
        data.append(UInt8(v >> 8))
    }
    mutating func u32(_ value: UInt32) {
        for shift in 0..<4 { data.append(UInt8(value >> (8 * UInt32(shift)) & 0xFF)) }
    }
}
