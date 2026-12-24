import Foundation
import Testing
@testable import MotoManager

// MARK: - Log parser

@MainActor
struct MonitorLogParserTests {
    @Test func parsesAMeasurementLineOfTheTestFirmware() throws {
        let line = MonitorLogParser.parse(
            "[00:00:12.345,000] <inf> moto: # 11  14.204 V (raw 14.238, VREF 1253 mV)  lead-acid SoC 100 %  "
                + "die 18.00 C  RUNNING charging  crank min 9.479 V")
        #expect(line.level == "inf")
        #expect(line.module == "moto")
        #expect(abs((line.uptime ?? 0) - 12.345) < 0.0001)
        guard case .measurement(let m) = line.content else {
            Issue.record("not a measurement: \(line.content)")
            return
        }
        #expect(m.sequence == 11)
        #expect(m.voltage == 14.204)
        #expect(m.rawVoltage == 14.238)
        #expect(m.referenceMillivolts == 1253)
        #expect(m.chemistry == .leadAcid)
        #expect(m.stateOfCharge == 100)
        #expect(m.temperature == 18.0)
        #expect(m.isRunning == true)
        #expect(m.isCharging)
        #expect(!m.isLow && !m.isCold && !m.isOvervoltage)
        #expect(m.crankMinimum == 9.479)
    }

    @Test func parsesFlagsNegativeTemperatureAndNoCrankYet() throws {
        let line = MonitorLogParser.parse(
            "[00:10:00.000,000] <inf> moto: #  7  11.850 V (raw 11.880, VREF 1250 mV)  LiFePO4 SoC  12 %  "
                + "die -3.50 C  parked LOW COLD OVERVOLTAGE  crank min -")
        guard case .measurement(let m) = line.content else {
            Issue.record("not a measurement")
            return
        }
        #expect(m.chemistry == .lifepo4)
        #expect(m.stateOfCharge == 12)
        #expect(m.temperature == -3.5)
        #expect(m.isRunning == false)
        #expect(!m.isCharging)
        #expect(m.isLow && m.isCold && m.isOvervoltage)
        #expect(m.crankMinimum == nil)
    }

    /// The line of the protocol 2 firmware: ripple added, AGM, "crank" without "min".
    @Test func parsesTheMeasurementLineOfTheConfigurableFirmware() throws {
        let line = MonitorLogParser.parse(
            "[00:02:10.000,000] <inf> moto: # 65  14.310 V (raw 14.344, VREF 1253 mV)  ripple 212 mV  AGM SoC  97 %  "
                + "die 21.25 C  RUNNING charging  crank 10.120 V")
        guard case .measurement(let m) = line.content else {
            Issue.record("not a measurement")
            return
        }
        #expect(m.voltage == 14.31)
        #expect(m.chemistry == .agm)
        #expect(m.stateOfCharge == 97)
        #expect(m.temperature == 21.25)
        #expect(m.isRunning == true && m.isCharging)
        #expect(m.crankMinimum == 10.12)
    }

    /// Firmware 0.2.10: RMS ripple, and "on charger" in place of "parked".
    @Test func parsesTheMeasurementLineOnACharger() throws {
        let line = MonitorLogParser.parse(
            "[00:20:10.000,000] <inf> moto: #605  13.590 V (raw 13.614, VREF 1252 mV)  ripple rms  13 mV (p-p  64)  "
                + "AGM SoC 100 %  die 8.25 C  on charger charging  crank -")
        guard case .measurement(let m) = line.content else {
            Issue.record("not a measurement")
            return
        }
        #expect(m.voltage == 13.59)
        #expect(m.rawVoltage == 13.614)
        #expect(m.chemistry == .agm)
        #expect(m.stateOfCharge == 100)
        #expect(m.isRunning == false && m.isCharging)
        #expect(m.crankMinimum == nil)
    }

    /// The format will change: a line with only the essentials still counts,
    /// and unknown additions do no harm.
    @Test func toleratesAReducedOrExtendedMeasurementLine() {
        guard case .measurement(let bare) = MonitorLogParser.parse("# 3 12.6 V").content else {
            Issue.record("bare line not parsed")
            return
        }
        #expect(bare.sequence == 3)
        #expect(bare.voltage == 12.6)
        #expect(bare.stateOfCharge == nil && bare.temperature == nil && bare.isRunning == nil)

        let extended = MonitorLogParser.parse(
            "<inf> moto: # 4  13.900 V  ripple 180 mV  SoC 80 %  RUNNING  crank min 10.100 V  flux 7")
        guard case .measurement(let m) = extended.content else {
            Issue.record("extended line not parsed")
            return
        }
        #expect(m.voltage == 13.9)
        #expect(m.stateOfCharge == 80)
        #expect(m.isRunning == true)
        #expect(m.crankMinimum == 10.1)
    }

    @Test func parsesCrankSamplesAndSummary() {
        #expect(MonitorLogParser.parse("[00:01:00.002,000] <inf> moto:   t   120 ms   9.612 V").content
            == .crankSample(CrankSample(milliseconds: 120, voltage: 9.612)))
        #expect(MonitorLogParser.parse("[00:01:00.000,000] <inf> moto:   t  -200 ms  12.650 V").content
            == .crankSample(CrankSample(milliseconds: -200, voltage: 12.65)))

        let summary = MonitorLogParser.parse(
            "[00:01:03.500,000] <inf> moto: crank: before 12.650 V, minimum 9.479 V at 35 ms, "
                + "below 11.650 V for 870 ms, after 3 s 14.050 V, 0 late samples -> replace battery")
        #expect(summary.content == .crankSummary(CrankSummary(
            before: 12.65, minimum: 9.479, minimumAtMilliseconds: 35,
            belowVoltage: 11.65, belowMilliseconds: 870, rating: "replace battery")))
    }

    /// Firmware 0.2.11: new summary line, then the attempt, later the series.
    @Test func parsesStartAttemptsAndSeries() {
        #expect(MonitorLogParser.parse(
            "[00:01:03.500,000] <inf> moto: crank: before 12.100 V, minimum 8.037 V at -1 ms, below 11.100 V for 2990 ms, "
                + "watched 4200 ms longer, end 11.950 V, 0 late samples -> weak").content
            == .crankSummary(CrankSummary(before: 12.1, minimum: 8.037, belowVoltage: 11.1, belowMilliseconds: 2990,
                                          rating: "weak", watchedLongerMilliseconds: 4200)))
        func attempt(_ outcome: String) -> MonitorLogContent {
            MonitorLogParser.parse("<inf> moto: crank: attempt 2, crank voltage 8.738 V, starter 300 ms, \(outcome); "
                + "the first attempt (9310 mV) rates the battery").content
        }
        func expected(_ outcome: CrankAttempt.Outcome) -> MonitorLogContent {
            .crankAttempt(CrankAttempt(number: 2, crankVoltage: 8.738, starterMilliseconds: 300, outcome: outcome,
                                       firstVoltage: 9.31))
        }
        #expect(attempt("started") == expected(.started))
        #expect(attempt("not started yet") == expected(.notStarted))
        #expect(attempt("started or ignition off, waiting for the ripple") == expected(.unclear))

        #expect(MonitorLogParser.parse("start: engine started after 1 attempt, starter 300 ms, first 8738 mV, lowest 8738 mV").content
            == .crankSeries(CrankSeries(started: true, attempts: 1, starterMilliseconds: 300,
                                        firstVoltage: 8.738, lowestVoltage: 8.738)))
        #expect(MonitorLogParser.parse("start: engine did not start after 3 attempts, starter 4120 ms, first 9310 mV, lowest 8890 mV").content
            == .crankSeries(CrankSeries(started: false, attempts: 3, starterMilliseconds: 4120,
                                        firstVoltage: 9.31, lowestVoltage: 8.89)))
    }

    /// Firmware 0.2.10, from the K 75 S on 2026-12-24.
    @Test func readsTheCrankVoltageOfTheOlderSummary() {
        guard case .crankSummary(let summary) = MonitorLogParser.parse(
            "[00:15:23.353,424] <inf> moto: crank: before 11.895 V, minimum 8.037 V at 17 ms, crank voltage 8.738 V (after 50 ms), "
                + "below 10.895 V for 279 ms, after 3 s 12.716 V (started), 0 late samples -> replace battery").content
        else { Issue.record("no summary"); return }
        #expect(summary.minimum == 8.037)
        #expect(summary.crankVoltage == 8.738)
        #expect(summary.isCrank)
    }

    @Test func namesTheReasonForARejectedCapture() {
        #expect(CrankRating.label(boardText: "not a crank: drop too small for a starter, ignition or lights on?")
            == "Kein Startvorgang: Zündung oder Licht eingeschaltet?")
        #expect(CrankRating.label(boardText: "not a crank: something new") == "Kein Startvorgang")
        #expect(CrankRating.label(boardText: "good") == "gut")
        #expect(CrankRating.label(boardText: "LiFePO4: no rating yet") == "LiFePO4: no rating yet")
    }

    @Test func keepsUnknownLinesAsText() {
        let line = MonitorLogParser.parse("[00:00:01.000,000] <wrn> moto: VREF only 12 mV: is J2 pin 5 connected?")
        #expect(line.content == .text)
        #expect(line.isWarning)
        #expect(line.message == "VREF only 12 mV: is J2 pin 5 connected?")

        // No Zephyr prefix at all, and near misses of the known lines.
        #expect(MonitorLogParser.parse("*** Booting Zephyr OS build v4.1.0 ***").content == .text)
        #expect(MonitorLogParser.parse("crank detected: 11450 mV, 1200 mV below the last reading").content == .text)
        #expect(MonitorLogParser.parse("<inf> moto: # of samples: 12").content == .text)
        #expect(MonitorLogParser.parse("").content == .text)
    }

    @Test func stripsColourCodesAndLineEndings() {
        let line = MonitorLogParser.parse("\u{1B}[1;33m[00:00:02.000,000] <wrn> moto: reading clipped\u{1B}[0m\r\n")
        #expect(line.raw == "[00:00:02.000,000] <wrn> moto: reading clipped")
        #expect(line.level == "wrn")
        #expect(line.message == "reading clipped")
    }
}

@MainActor
struct MonitorLineSplitterTests {
    @Test func joinsLinesCutAcrossNotifications() {
        var splitter = MonitorLineSplitter()
        #expect(splitter.append(Data("first li".utf8)).isEmpty)
        #expect(splitter.append(Data("ne\r\nsecond\nthi".utf8)) == ["first line", "second"])
        #expect(splitter.append(Data("rd\n".utf8)) == ["third"])
        #expect(splitter.flush() == nil)
    }

    @Test func survivesACharacterCutInTheMiddle() {
        var splitter = MonitorLineSplitter()
        let bytes = Array("die 18.00 °C\n".utf8)
        let cut = bytes.firstIndex(of: 0xC2)! + 1 // between the two bytes of "°"
        #expect(splitter.append(Data(bytes[..<cut])).isEmpty)
        #expect(splitter.append(Data(bytes[cut...])) == ["die 18.00 °C"])
    }

    @Test func flushReturnsTheUnfinishedLineAndCapsEndlessOnes() {
        var splitter = MonitorLineSplitter()
        _ = splitter.append(Data("half".utf8))
        #expect(splitter.flush() == "half")
        #expect(splitter.flush() == nil)

        let endless = Data(repeating: 0x41, count: MonitorLineSplitter.maxLineLength + 1)
        #expect(splitter.append(endless).count == 1)
    }
}

@MainActor
struct CrankTraceAssemblerTests {
    private func line(_ text: String) -> MonitorLogLine { MonitorLogParser.parse(text) }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func collectsSamplesUntilTheSummary() {
        var assembler = CrankTraceAssembler()
        #expect(assembler.consume(line("  t  -20 ms  12.650 V"), at: now) == nil)
        #expect(assembler.consume(line("  t    0 ms   8.100 V"), at: now) == nil)
        // Other lines in between do not end the capture.
        #expect(assembler.consume(line("<inf> moto: phone connected"), at: now) == nil)
        #expect(assembler.consume(line("  t   20 ms   9.900 V"), at: now) == nil)
        let trace = assembler.consume(line("crank: before 12.650 V, minimum 8.100 V at 0 ms -> replace battery"), at: now)
        #expect(trace?.samples.count == 3)
        #expect(trace?.summary?.minimum == 8.1)
        #expect(trace?.minimum == 8.1)
        #expect(assembler.current == nil)
    }

    @Test func aStepBackInTimeStartsANewCapture() {
        var assembler = CrankTraceAssembler()
        _ = assembler.consume(line("  t    0 ms   9.000 V"), at: now)
        _ = assembler.consume(line("  t   20 ms   9.500 V"), at: now)
        // The summary was lost; the next capture begins.
        let lost = assembler.consume(line("  t  -200 ms  12.700 V"), at: now)
        #expect(lost?.samples.count == 2)
        #expect(lost?.summary == nil)
        #expect(lost?.minimum == 9.0)
        #expect(assembler.flush()?.samples.count == 1)
        #expect(assembler.flush() == nil)
    }
}

// MARK: - Configuration codec

@MainActor
struct MonitorConfigCodecTests {
    /// The defaults, byte for byte as the protocol document lays them out.
    private let defaultBytes: [UInt8] = [
        0x03,             // settings_version
        0x01,             // battery type: flooded lead-acid
        0x19, 0x00,       // ripple_threshold_mv 25 (RMS)
        0x02, 0x03,       // running on / off readings
        0xE8, 0x03,       // crank_trigger_drop_mv 1000
        0xC8, 0x00,       // crank_min_duration_ms 200
        0x0A, 0x00,       // parked_adv_interval_s 10
        0x00,             // tx_power_dbm 0
        0x00,             // reserved
        0x10, 0x27,       // gain_correction 10000
        0xE8, 0x35, 0x98, 0x3A, 0x10, 0x27, 0x80, 0x25, // lead-acid 13800 15000 10000 9600
        0xE8, 0x35, 0x08, 0x39, 0x10, 0x27, 0x80, 0x25, // LiFePO4   13800 14600 10000 9600
        0x14, 0x37, 0x98, 0x3A, 0x10, 0x27, 0x80, 0x25, // AGM       14100 15000 10000 9600
    ]

    @Test func defaultsEncodeToTheDocumentedLayout() {
        let data = MonitorSettings.defaults.encoded()
        #expect(data.count == MonitorSettings.encodedLength)
        #expect([UInt8](data) == defaultBytes)
    }

    @Test func decodingReversesEncoding() throws {
        var settings = MonitorSettings.defaults
        settings.chemistry = MonitorChemistry.agm.wireValue
        settings.agm.chargeOk = 14_200
        settings.rippleThreshold = 250
        settings.txPower = -12
        settings.gainCorrection = 10_042
        settings.lifepo4.overvoltage = 14_800
        let decoded = try MonitorSettings(decoding: settings.encoded())
        #expect(decoded == settings)
        #expect(try MonitorSettings(decoding: Data(defaultBytes)) == .defaults)
        // Negative TX power is a signed byte on the wire.
        #expect(settings.encoded()[12] == 0xF4)
    }

    @Test func decodingRejectsWrongLengthAndVersion() {
        #expect(throws: MonitorCodecError.wrongLength(expected: 40, actual: 39)) {
            try MonitorSettings(decoding: Data(defaultBytes.dropLast()))
        }
        var other = defaultBytes
        // Version 2 has the same layout, but its ripple threshold means something else.
        for version in [1, 2, 4] {
            other[0] = UInt8(version)
            #expect(throws: MonitorCodecError.unsupportedSettingsVersion(version)) {
                try MonitorSettings(decoding: Data(other))
            }
        }
        // A protocol 1 board (32 bytes) is not read.
        #expect(throws: MonitorCodecError.wrongLength(expected: 40, actual: 32)) {
            try MonitorSettings(decoding: Data(defaultBytes.prefix(32)))
        }
    }

    @Test func defaultsAreValidAndRangesAreEnforced() {
        #expect(MonitorSettings.defaults.isValid)

        var settings = MonitorSettings.defaults
        settings.rippleThreshold = 4
        settings.txPower = 9
        #expect(Set(settings.issues.map(\.field)) == ["rippleThreshold", "txPower"])

        // Both ends of every range are allowed, one step beyond is not.
        for field in MonitorSettingsField.all {
            for (value, ok) in [(field.range.lowerBound, true), (field.range.upperBound, true),
                                (field.range.lowerBound - 1, false), (field.range.upperBound + 1, false)] {
                var probe = MonitorSettings.defaults
                probe[keyPath: field.keyPath] = value
                // Only the range check: a boundary value may still break a cross-field rule.
                let outOfRange = probe.issues.contains { $0.field == field.id && $0.message.hasPrefix("Erlaubt") }
                #expect(outOfRange == !ok, "\(field.id) = \(value)")
            }
        }
    }

    @Test func crossFieldRulesAreEnforced() {
        var settings = MonitorSettings.defaults
        settings.leadAcid.chargeOk = 14_500
        settings.leadAcid.overvoltage = 14_500
        settings.lifepo4.crankReplace = 10_500
        settings.agm.chargeOk = 15_000 // in range, but not below its overvoltage limit
        #expect(Set(settings.issues.map(\.field)) == ["leadAcid.chargeOk", "lifepo4.crankReplace", "agm.chargeOk"])

        // 0 was "follow JP1" in protocol 1 and is refused now.
        for unknown in [0, 4] {
            settings = .defaults
            settings.chemistry = unknown
            settings.reserved = 1
            #expect(Set(settings.issues.map(\.field)) == ["chemistry", "reserved"])
        }
        for known in 1...3 {
            settings = .defaults
            settings.chemistry = known
            #expect(settings.isValid)
        }
    }

    @Test func fieldIdsAreUniqueAndCoverEveryNumber() {
        let ids = MonitorSettingsField.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.count == 20)
    }

    @Test func fieldsConvertBetweenTextAndRawValues() {
        let charge = MonitorSettingsField.profile(.leadAcid)[0]
        #expect(charge.text(13_800) == "13.8")
        #expect(charge.raw(from: "13.8") == 13_800)
        #expect(charge.raw(from: " 14,25 ") == 14_250)
        #expect(charge.raw(from: "") == nil)
        #expect(charge.raw(from: "abc") == nil)

        let gain = MonitorSettingsField.calibration[0]
        #expect(gain.text(10_000) == "1.0000")
        #expect(gain.raw(from: "0,9985") == 9_985)

        let power = MonitorSettingsField.radio[1]
        #expect(power.raw(from: "-12") == -12)
        #expect(power.raw(from: "1.5") == nil)
    }

    @Test func decodesDeviceInfo() throws {
        var writer = ByteWriter()
        writer.u8(2); writer.u8(2)
        writer.u8(0); writer.u8(3); writer.u8(1)
        writer.u8(1)
        writer.u32(0x203F_5BD0)
        writer.u32(0b1_1000) // power-on + watchdog
        writer.u32(93_784)
        writer.u8(3)
        writer.u8(0x02)
        let info = try MonitorDeviceInfo(decoding: writer.data + Data([0xAA, 0xBB])) // appended fields are ignored
        #expect(info.firmwareVersion == "0.3.1")
        #expect(info.hardwareLabel == "Rev A")
        #expect(info.buildLabel == "203f5bd0")
        #expect(info.resetReasonLabel == "Einschalten, Watchdog")
        #expect(info.uptime == 93_784)
        #expect(info.uptimeLabel == "1 T 2 h")
        #expect(info.activeChemistry == .agm)
        #expect(info.settingsWereDiscarded)

        #expect(throws: MonitorCodecError.wrongLength(expected: 20, actual: 19)) {
            try MonitorDeviceInfo(decoding: writer.data.dropLast())
        }
        for other in [1, 3] { // the first proposal, and a future one
            var data = writer.data
            data[0] = UInt8(other)
            #expect(throws: MonitorCodecError.unsupportedProtocolVersion(other)) {
                try MonitorDeviceInfo(decoding: data)
            }
        }
    }

    @Test func decodesAnUnencryptedBTHomeAdvertisement() {
        // What the test firmware broadcasts: pid, SoC, temperature, voltage,
        // crank minimum, then the status flags.
        let data = Data([0x40, 0x00, 0x07, 0x01, 0x5F, 0x02, 0x08, 0x07, 0x0C, 0x7C, 0x37, 0x0C, 0x07, 0x25,
                         0x15, 0x00, 0x16, 0x01, 0x18, 0x00, 0x27, 0x01, 0x28, 0x01])
        let preview = BTHomePreview(serviceData: data)
        #expect(preview?.voltage == 14.204)
        #expect(preview?.stateOfCharge == 95)
        #expect(preview?.isRunning == true)
        // Encrypted packets cannot be read without the key.
        #expect(BTHomePreview(serviceData: Data([0x41, 0x12, 0x34])) == nil)
    }
}

// MARK: - Mock board and configuration client

@MainActor
struct MonitorConfigClientTests {
    private func connected() -> (MockMonitorTransport, MonitorConfigClient) {
        let mock = MockMonitorTransport(measurementInterval: nil)
        mock.start()
        return (mock, MonitorConfigClient(transport: mock))
    }

    @Test func readsEditsWritesAndResets() async throws {
        let (mock, client) = connected()
        #expect(try await client.settings() == .defaults)
        let info = try await client.deviceInfo()
        #expect(info.settingsVersion == MonitorSettings.version)
        #expect(info.activeChemistry == .leadAcid)

        var edited = MonitorSettings.defaults
        edited.chemistry = MonitorChemistry.agm.wireValue
        edited.crankTriggerDrop = 800
        try await client.save(edited)
        #expect(mock.storedSettings == edited.encoded())
        #expect(try await client.settings() == edited)
        #expect(try await client.deviceInfo().activeChemistry == .agm)

        #expect(try await client.resetToDefaults() == .defaults)
        #expect(mock.storedSettings == MonitorSettings.defaults.encoded())
    }

    @Test func invalidSettingsNeverReachTheBoard() async throws {
        let (mock, client) = connected()
        var invalid = MonitorSettings.defaults
        invalid.parkedAdvInterval = 11
        await #expect(throws: MonitorError.rejected(.outOfRange)) { try await client.save(invalid) }
        #expect(mock.storedSettings == MonitorSettings.defaults.encoded())
    }

    /// The mock is the reference for the firmware: it refuses what the
    /// protocol says a board refuses, whatever the client sends.
    @Test func theBoardRejectsBadWrites() async throws {
        let (mock, _) = connected()
        let valid = MonitorSettings.defaults.encoded()

        await #expect(throws: MonitorError.rejected(.invalidLength)) {
            try await mock.write(valid.dropLast(), to: .settings)
        }
        var wrongVersion = valid
        wrongVersion[0] = 1
        await #expect(throws: MonitorError.rejected(.unsupportedVersion)) {
            try await mock.write(wrongVersion, to: .settings)
        }
        var followJumper = valid
        followJumper[1] = 0 // battery type 0 was "follow JP1" in protocol 1
        await #expect(throws: MonitorError.rejected(.outOfRange)) {
            try await mock.write(followJumper, to: .settings)
        }
        var outOfRange = valid
        outOfRange[4] = 0 // running_on_readings below 1
        await #expect(throws: MonitorError.rejected(.outOfRange)) {
            try await mock.write(outOfRange, to: .settings)
        }
        await #expect(throws: MonitorError.rejected(.unknownCommand)) {
            try await mock.write(Data([0x7F]), to: .command)
        }
        #expect(mock.storedSettings == valid)
    }

    @Test func renamesTheBoardAndRestoresTheDefaultName() async throws {
        let (mock, client) = connected()
        #expect(try await client.name() == MockMonitorTransport.defaultName)

        #expect(try await client.rename("  BMW R 100/7 ") == "BMW R 100/7")
        #expect(mock.storedName == "BMW R 100/7")
        #expect(mock.name == "BMW R 100/7")

        // Resetting the settings leaves the name alone.
        _ = try await client.resetToDefaults()
        #expect(try await client.name() == "BMW R 100/7")

        #expect(try await client.rename("") == MockMonitorTransport.defaultName)
        #expect(mock.storedName == nil)
    }

    @Test func namesAreLimitedTo20BytesOfUTF8() async throws {
        let (mock, client) = connected()
        #expect(MonitorDeviceName.issue("12345678901234567890") == nil)
        #expect(MonitorDeviceName.issue("123456789012345678901") != nil)
        // 19 characters, but 21 bytes: two umlauts count twice.
        #expect(MonitorDeviceName.issue("Zündapp KS 601 grün") != nil)
        #expect(MonitorDeviceName.issue("Zündapp KS 601") == nil)
        #expect(MonitorDeviceName.issue("Tab\there") != nil)
        #expect(MonitorDeviceName.issue("   ") == nil)

        await #expect(throws: MonitorError.rejected(.outOfRange)) {
            _ = try await client.rename("123456789012345678901")
        }
        // The board checks too, whatever a client sends.
        await #expect(throws: MonitorError.rejected(.invalidLength)) {
            try await mock.write(Data(repeating: 0x41, count: 21), to: .name)
        }
        await #expect(throws: MonitorError.rejected(.outOfRange)) {
            try await mock.write(Data([0x41, 0x0A]), to: .name)
        }
        await #expect(throws: MonitorError.rejected(.outOfRange)) {
            try await mock.write(Data([0xC3]), to: .name) // cut-off UTF-8
        }
        #expect(mock.storedName == nil)
    }

    @Test func suggestsABikeNameThatFits() {
        #expect(MonitorDeviceName.suggestion(from: "BMW R 100/7") == "BMW R 100/7")
        let long = MonitorDeviceName.suggestion(from: "Moto Guzzi V7 850 Special Édition")
        #expect(long.utf8.count <= MonitorDeviceName.maxLength)
        #expect(long == "Moto Guzzi V7 850 Sp")
        #expect(MonitorDeviceName.issue(long) == nil)
        // Never cuts a character in half.
        #expect(MonitorDeviceName.suggestion(from: "ääääääääääää").utf8.count == 20)
    }

    @Test func aFirmwareWithoutTheNameStillConfigures() async throws {
        let (mock, client) = connected()
        mock.hasNameCharacteristic = false
        #expect(try await client.name() == nil)
        #expect(try await client.settings() == .defaults)
        await #expect(throws: MonitorError.nameUnavailable) { _ = try await client.rename("BMW") }
    }

    @Test func recognisesARenamedBoardByItsMarker() {
        #expect(MonitorAdvertising.isMonitor(name: "moto-monitor 4D4F", manufacturerData: nil))
        #expect(MonitorAdvertising.isMonitor(name: "BMW R 100/7", manufacturerData: Data([0xFF, 0xFF, 0x4D, 0x4D])))
        #expect(!MonitorAdvertising.isMonitor(name: "BMW R 100/7", manufacturerData: nil))
        #expect(!MonitorAdvertising.isMonitor(name: nil, manufacturerData: Data([0x4C, 0x00, 0x10, 0x05])))
    }

    @Test func reportsMissingServicePairingAndLostLink() async {
        let (mock, client) = connected()
        mock.hasConfigurationService = false
        await #expect(throws: MonitorError.configurationUnavailable) { try await client.settings() }

        mock.hasConfigurationService = true
        mock.requiresPairing = true
        await #expect(throws: MonitorError.pairingRequired) { try await client.deviceInfo() }

        mock.requiresPairing = false
        mock.stop()
        await #expect(throws: MonitorError.notConnected) { try await client.settings() }
    }
}

// MARK: - Recording

@MainActor
struct MonitorRecordingTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("monitor-tests-\(UUID().uuidString)")
    }

    private func makeConnection(_ mock: MockMonitorTransport, directory: URL) -> BatteryMonitorConnection {
        BatteryMonitorConnection(bikeName: "BMW R 100/7", deviceName: "moto-monitor", transport: mock,
                                 sessionsDirectory: directory)
    }

    @Test func liveValuesFollowTheStreamInSmallNotifications() {
        let mock = MockMonitorTransport(measurementInterval: nil)
        mock.chunkSize = 7 // every line arrives in many pieces
        let connection = makeConnection(mock, directory: temporaryDirectory())
        connection.watch()
        #expect(connection.state == .connected)

        mock.emitMeasurement(millivolts: 12_640, soc: 95)
        mock.emitCrank(before: 12_650, minimum: 9_480)
        mock.emitLine("engine running (14180 mV)")
        mock.emitMeasurement(millivolts: 14_180, soc: 95, running: true, charging: true)

        #expect(connection.digest.measurementCount == 2)
        #expect(connection.digest.latest?.voltage == 14.18)
        #expect(connection.digest.latest?.isRunning == true)
        #expect(connection.digest.latest?.crankMinimum == 9.48)
        #expect(connection.digest.traces.count == 1)
        #expect(connection.digest.traces.first?.samples.count == 160)
        #expect(connection.digest.traces.first?.summary?.rating == "replace battery")
        #expect(connection.digest.traces.first?.attempt?.outcome == .started)
        #expect(connection.lines.last?.line.isWarning == false)
    }

    private func digest(_ lines: [String]) -> MonitorLogDigest {
        var digest = MonitorLogDigest()
        for line in lines { digest.consume(MonitorLogParser.parse(line), at: Date(timeIntervalSince1970: 1_800_000_000)) }
        return digest
    }

    private func crank(_ number: Int, _ outcome: String, first: Int = 9_700) -> [String] {
        ["crank: before 12.600 V, minimum 8.900 V at 17 ms, below 11.600 V for 900 ms, watched 0 ms longer, "
            + "end 12.500 V, 0 late samples -> weak",
         "crank: attempt \(number), crank voltage 9.700 V, starter 900 ms, \(outcome); the first attempt (\(first) mV) rates the battery"]
    }

    @Test func aSeriesGivesItsAttemptsTheResult() {
        let ignition = "crank: before 12.600 V, minimum 11.700 V at 90 ms, below 11.600 V for 0 ms, watched 0 ms longer, "
            + "end 11.900 V, 0 late samples -> not a crank: drop too small for a starter, ignition or lights on?"
        let traces = digest(
            crank(1, "not started yet")
                + ["start: engine did not start after 1 attempt, starter 900 ms, first 9700 mV, lowest 9700 mV", ignition]
                + crank(1, "not started yet") + crank(2, "started or ignition off, waiting for the ripple")
                + ["start: engine started after 2 attempts, starter 1800 ms, first 9700 mV, lowest 9700 mV"]).traces
        #expect(traces.map(\.isCrank) == [true, false, true, true])
        #expect(traces.map { $0.attempt?.outcome } == [.notStarted, nil, .notStarted, .started])
        // The first series keeps its own result.
        #expect(traces.map { $0.series?.attempts } == [1, nil, 2, 2])
        #expect(traces[2].crankVoltage == 9.7)
    }

    /// Two presses in the first capture: it is number 2, and the only one.
    /// The older series before it never got a result.
    @Test func aSeriesCanBeginWithTheSecondAttempt() {
        let traces = digest(
            crank(1, "not started yet", first: 9_600) + crank(2, "started")
                + ["start: engine started after 2 attempts, starter 1800 ms, first 9700 mV, lowest 9700 mV"]).traces
        #expect(traces.map { $0.series?.attempts } == [nil, 2])
        #expect(traces[1].attempt?.outcome == .started)
        #expect(traces[1].attempt?.ratesBattery == true)
    }

    @Test func aSeriesReportedAgainReplacesTheFirstReport() {
        let traces = digest(
            crank(1, "started") + ["start: engine started after 1 attempt, starter 900 ms, first 9700 mV, lowest 9700 mV"]
                + crank(2, "not started yet")
                + ["start: engine did not start after 2 attempts, starter 1800 ms, first 9700 mV, lowest 9700 mV"]).traces
        #expect(traces.map { $0.attempt?.outcome } == [.started, .notStarted])
        #expect(traces.map { $0.series?.started } == [false, false])
    }

    @Test func anAttemptLineWithoutItsCaptureIsIgnored() {
        #expect(digest([crank(1, "started")[1]]).traces.isEmpty)
        // The connection dropped before the first attempt line.
        var interrupted = digest([crank(1, "started")[0]])
        interrupted.endOfStream()
        interrupted.consume(MonitorLogParser.parse(crank(2, "started")[1]), at: Date())
        #expect(interrupted.traces.map(\.attempt) == [nil])
    }

    @Test func recordingSurvivesALossOfSignalAndReadsBack() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mock = MockMonitorTransport(measurementInterval: nil)
        let connection = makeConnection(mock, directory: directory)
        connection.watch()
        connection.startRecording()
        #expect(connection.isRecording)

        mock.emitMeasurement(millivolts: 12_600)
        mock.emit("[00:00:04.000,000] <inf> moto: #  2  12.5") // cut off by the loss of signal
        mock.dropConnection()
        mock.emitMeasurement(millivolts: 14_100, running: true, charging: true)
        mock.emitLine("something the parser has never seen", level: "wrn")

        // The screen closes: the link must stay up for the recording.
        connection.unwatch()
        #expect(mock.state == .connected)
        mock.emitMeasurement(millivolts: 14_200, running: true, charging: true)

        connection.stopRecording()
        #expect(!connection.isRecording)
        #expect(mock.state == .idle) // nothing left to stay connected for

        let file = try #require(connection.sessions.first)
        #expect(file.url.lastPathComponent.hasPrefix("moto-monitor_BMW-R-100-7_"))
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.hasPrefix("# moto-monitor log\n# bike: BMW R 100/7\n"))

        let recorded = try RecordedSession(contentsOf: file.url)
        #expect(recorded.disconnects == 1)
        #expect(recorded.digest.measurementCount == 3)
        // The line cut off by the loss of signal is kept as far as it came.
        #expect(recorded.rows.contains { $0.text.hasSuffix("#  2  12.5") && $0.line?.content == .text })
        #expect(recorded.digest.maximumVoltage == 14.2)
        #expect(recorded.rows.contains { $0.line == nil && $0.text == "disconnected" })
        #expect(recorded.rows.contains { $0.line?.content == .text && $0.line?.isWarning == true })
        // Every row carries the phone's time.
        #expect(recorded.rows.allSatisfy { abs($0.date.timeIntervalSinceNow) < 60 })
    }

    @Test func theSwitchIsOffUntilTurnedOnAndThenAsksForBluetooth() throws {
        let suite = "monitor-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var requests = 0
        let hub = BatteryMonitorHub(defaults: defaults, requestBluetooth: { requests += 1 })
        #expect(!hub.isEnabled)
        #expect(requests == 0)

        hub.setEnabled(true)
        #expect(hub.isEnabled)
        #expect(requests == 1)

        // The choice survives a relaunch, which does not ask again.
        let relaunched = BatteryMonitorHub(defaults: defaults, requestBluetooth: { requests += 1 })
        #expect(relaunched.isEnabled)
        #expect(requests == 1)
    }

    @Test func aBoardLinkedBeforeTheSwitchExistedKeepsItOn() throws {
        let suite = "monitor-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let link = MonitorLink(peripheralId: UUID(), deviceName: "moto-monitor", linkedAt: Date())
        BatteryMonitorHub(defaults: defaults, requestBluetooth: {}).setLink(link, for: "host_39")

        let updated = BatteryMonitorHub(defaults: defaults, requestBluetooth: {})
        #expect(updated.isEnabled)
        // Removing the board does not turn the feature off.
        updated.removeLink(for: "host_39")
        #expect(BatteryMonitorHub(defaults: defaults, requestBluetooth: {}).isEnabled)
    }

    @Test func turningTheSwitchOffEndsTheRecordingAndKeepsTheLink() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "monitor-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var transports = 0
        let makeHub = {
            BatteryMonitorHub(defaults: defaults, sessionsRoot: directory, makeTransport: { _ in
                transports += 1
                return MockMonitorTransport(measurementInterval: nil)
            }, requestBluetooth: {})
        }
        let hub = makeHub()
        hub.setEnabled(true)
        hub.setLink(MonitorLink(peripheralId: UUID(), deviceName: "moto-monitor", linkedAt: Date()), for: "host_39")
        let connection = try #require(hub.connection(for: "host_39", bikeName: "BMW R 100/7"))
        connection.startRecording()
        #expect(connection.isRecording)

        hub.setEnabled(false)
        #expect(!connection.isRecording)
        #expect(hub.link(for: "host_39") != nil)
        #expect(hub.connectedKeys.isEmpty)

        // Nothing connects again at the next launch.
        let relaunched = makeHub()
        relaunched.resumeInterruptedRecording()
        #expect(!relaunched.isEnabled)
        #expect(transports == 1)
    }

    @Test func aRelaunchContinuesTheSameFile() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "monitor-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var mocks: [MockMonitorTransport] = []
        let makeHub = {
            BatteryMonitorHub(defaults: defaults, sessionsRoot: directory) { _ in
                let mock = MockMonitorTransport(measurementInterval: nil)
                mocks.append(mock)
                return mock
            }
        }

        let first = makeHub()
        first.setLink(MonitorLink(peripheralId: UUID(), deviceName: "moto-monitor", linkedAt: Date()), for: "host_39")
        let before = try #require(first.connection(for: "host_39", bikeName: "BMW R 100/7"))
        before.watch()
        before.startRecording()
        mocks[0].emitMeasurement(millivolts: 12_600)
        // The app is gone without a chance to stop the recording.

        let second = makeHub()
        #expect(second.link(for: "host_39") != nil)
        second.resumeInterruptedRecording()
        let after = try #require(second.connection(for: "host_39", bikeName: "BMW R 100/7"))
        #expect(after.isRecording)
        #expect(mocks[1].state == .connected) // connected again without the screen
        mocks[1].emitMeasurement(millivolts: 14_100, running: true, charging: true)
        after.stopRecording()

        #expect(after.sessions.count == 1)
        let recorded = try RecordedSession(contentsOf: try #require(after.sessions.first).url)
        #expect(recorded.digest.measurementCount == 2)
        #expect(recorded.rows.contains { $0.text == "app relaunched, recording resumed" })

        // Stopped: the next launch has nothing to resume.
        let third = makeHub()
        third.resumeInterruptedRecording()
        #expect(third.connection(for: "host_39", bikeName: "BMW R 100/7")?.isRecording == false)
    }

    @Test func sessionRowsRoundTripTheirTimestamp() throws {
        let date = Date(timeIntervalSince1970: 1_797_170_602.431)
        let row = MonitorSessionFormat.row("some\ttext with a tab", at: date)
        let parsed = try #require(MonitorSessionFormat.parseRow(row.dropLast()))
        #expect(abs(parsed.date.timeIntervalSince(date)) < 0.002) // stored to the millisecond
        #expect(parsed.text == "some\ttext with a tab")
        #expect(MonitorSessionFormat.parseRow("# header") == nil)
        #expect(MonitorSessionFormat.parseRow("no tab here") == nil)
    }

    @Test func bikeKeysAreScopedToTheServer() {
        #expect(BatteryMonitorHub.bikeKey(motorcycleId: 39, server: "https://moto.example.org") == "moto-example-org_39")
        #expect(BatteryMonitorHub.bikeKey(motorcycleId: 39, server: "http://localhost:3010") == "localhost_39")
        #expect(BatteryMonitorHub.bikeKey(motorcycleId: 39, server: "https://a.example")
            != BatteryMonitorHub.bikeKey(motorcycleId: 39, server: "https://b.example"))
    }
}

// MARK: - Relay to the server

@MainActor
struct BatteryTelemetryRelayTests {
    private final class Sink {
        var batches: [[RelayReading]] = []
        var error: Error?
    }

    private func makeRelay(_ sink: Sink, prefix: String = "server_") -> (BatteryTelemetryRelay, URL) {
        let suite = "relay-tests-\(UUID().uuidString)"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")
        let relay = BatteryTelemetryRelay(
            defaults: UserDefaults(suiteName: suite)!, queueURL: url, uploadDelay: .seconds(3600),
            serverPrefix: { prefix },
            uploader: { batch in
                if let error = sink.error { throw error }
                sink.batches.append(batch)
            })
        return (relay, url)
    }

    private func reading(_ seconds: TimeInterval, running: Bool = false, crank: Double? = nil,
                         key: String = "server_7") -> RelayReading {
        var reading = RelayReading(bikeKey: key, motorcycleId: 7,
                                   recordedAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds), voltage: 12.7)
        reading.isRunning = running
        reading.isCharging = running
        reading.crankMinimum = crank
        return reading
    }

    @Test func keepsOneReadingAMinuteAndEveryChangeOfState() {
        let (relay, _) = makeRelay(Sink())
        relay.offer(reading(0))
        relay.offer(reading(10))
        relay.offer(reading(59))
        #expect(relay.pendingCount == 1)
        relay.offer(reading(60))
        #expect(relay.pendingCount == 2)
        // The engine starts: news at once, and so is the crank minimum.
        relay.offer(reading(61, running: true))
        relay.offer(reading(62, running: true, crank: 9.8))
        relay.offer(reading(63, running: true, crank: 9.8))
        #expect(relay.pendingCount == 4)
        // Another bike has its own minute.
        relay.offer(reading(64, key: "server_8"))
        #expect(relay.pendingCount == 5)
    }

    @Test func sendsWhatWaitsAndKeepsItWhenOffline() async {
        let sink = Sink()
        let (relay, url) = makeRelay(sink)
        relay.offer(reading(0))
        relay.offer(reading(120, running: true))
        relay.offer(reading(0, key: "other_3"))

        sink.error = APIError.offline
        await relay.upload()
        #expect(relay.pendingCount == 3)
        #expect(relay.lastSentAt == nil)

        // The queue survives a restart of the app.
        let (restarted, _) = makeRelay(sink)
        _ = restarted
        let stored = try? JSONDecoder().decode([RelayReading].self, from: Data(contentsOf: url))
        #expect(stored?.count == 3)

        sink.error = nil
        await relay.upload()
        #expect(sink.batches.count == 1)
        #expect(sink.batches.first?.map(\.bikeKey) == ["server_7", "server_7"])
        // What belongs to another server waits for it.
        #expect(relay.pendingCount == 1)
        #expect(relay.lastSentAt != nil)
    }

    @Test func dropsWhatTheServerRefusesAndNothingWhenSwitchedOff() async {
        let sink = Sink()
        let (relay, _) = makeRelay(sink)
        relay.offer(reading(0))
        sink.error = APIError.http(status: 404, message: "Motorcycle not found")
        await relay.upload()
        #expect(relay.pendingCount == 0)

        relay.isEnabled = false
        relay.offer(reading(300))
        #expect(relay.pendingCount == 0)
    }

    @Test func namesTheBikeInThePayload() {
        var reading = reading(0, running: true, crank: 9.8)
        reading.stateOfCharge = 85
        reading.rssi = -70
        let payload = reading.payload
        #expect(payload["motorcycleId"] as? Int == 7)
        #expect(payload["monitor"] == nil)
        #expect(payload["source"] as? String == "ios")
        #expect(payload["recordedAt"] as? String == "2027-01-15T08:00:00Z")
        #expect(payload["isRunning"] as? Bool == true)
        #expect(payload["crankMinimum"] as? Double == 9.8)
        #expect(payload["temperature"] == nil)
    }

    @Test func readsAllValuesOfABroadcast() throws {
        // Device info, packet id, 85 %, -3.50 °C, 12.650 V, crank 9.479 V,
        // low 0, charging 1, cold 1, running 0, safety 0.
        let data = Data([0x40, 0x00, 0x07, 0x01, 0x55, 0x02, 0xA2, 0xFE, 0x0C, 0x6A, 0x31, 0x0C, 0x07, 0x25,
                         0x15, 0x00, 0x16, 0x01, 0x18, 0x01, 0x27, 0x00, 0x28, 0x00])
        let broadcast = try #require(BTHomePreview(serviceData: data))
        #expect(broadcast.stateOfCharge == 85)
        #expect(broadcast.temperature == -3.5)
        #expect(broadcast.voltage == 12.65)
        #expect(broadcast.crankMinimum == 9.479)
        #expect(broadcast.isLow == false)
        #expect(broadcast.isCharging == true)
        #expect(broadcast.isCold == true)
        #expect(broadcast.isRunning == false)
        #expect(broadcast.isOvervoltage == false)

        let reading = try #require(RelayReading(bikeKey: "server_7", motorcycleId: 7, recordedAt: Date(),
                                                broadcast: broadcast, rssi: -64, deviceName: "moto-monitor A941"))
        #expect(reading.voltage == 12.65)
        #expect(reading.rssi == -64)
    }

    @Test func keysCarryTheMotorcycleId() {
        let key = BatteryMonitorHub.bikeKey(motorcycleId: 42, server: "https://moto.example.com")
        #expect(key == "moto-example-com_42")
        #expect(key.hasPrefix(BatteryMonitorHub.serverPrefix("https://moto.example.com")))
        #expect(BatteryMonitorHub.motorcycleId(ofKey: key) == 42)
    }
}

// MARK: - Summary

@MainActor
struct BatteryStatusTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(ago: TimeInterval = 60, _ change: (inout BatterySnapshot) -> Void = { _ in }) -> BatterySnapshot {
        var snapshot = BatterySnapshot(recordedAt: now.addingTimeInterval(-ago), voltage: 12.7)
        snapshot.stateOfCharge = 100
        snapshot.isRunning = false
        snapshot.isCharging = false
        change(&snapshot)
        return snapshot
    }

    @Test func namesTheWorstFindingFirstLikeTheWebapp() {
        #expect(BatteryStatus(nil, now: now).label == "Noch keine Messwerte")
        #expect(BatteryStatus(snapshot(), now: now) == BatteryStatus(label: "Geparkt", tone: .good))
        #expect(BatteryStatus(snapshot { $0.isCharging = true }, now: now).label == "Am Ladegerät")
        #expect(BatteryStatus(snapshot { $0.isRunning = true; $0.isCharging = true }, now: now).label == "Motor läuft")
        #expect(BatteryStatus(snapshot { $0.stateOfCharge = 60 }, now: now)
            == BatteryStatus(label: "Ladegerät anschliessen", tone: .warning))
        #expect(BatteryStatus(snapshot { $0.isLow = true; $0.isCold = true }, now: now).label == "Batterie schwach")
        #expect(BatteryStatus(snapshot { $0.isOvervoltage = true; $0.isLow = true }, now: now).tone == .bad)
        // Old values are not judged.
        #expect(BatteryStatus(snapshot(ago: 7200) { $0.isLow = true }, now: now)
            == BatteryStatus(label: "Kein Signal", tone: .neutral))
    }

    @Test func theDetailScreenUsesTheWordsOfTheRow() {
        func labels(_ snapshot: BatterySnapshot) -> [String] { BatteryChip.chips(snapshot, now: now).map(\.label) }
        #expect(labels(snapshot()) == ["Geparkt"])
        #expect(labels(snapshot { $0.isCharging = true }) == ["Am Ladegerät"])
        #expect(labels(snapshot { $0.isRunning = true; $0.isCharging = true }) == ["Motor läuft", "Lädt"])
        #expect(labels(snapshot { $0.isRunning = true }) == ["Motor läuft", "Lädt nicht"])
        #expect(labels(snapshot { $0.stateOfCharge = 60 }) == ["Geparkt", "Ladegerät anschliessen"])
        #expect(labels(snapshot(ago: 7200) { $0.isLow = true }) == ["Kein Signal"])
        #expect(BatteryChip.chips(snapshot { $0.isLow = true }, now: now).last
            == BatteryChip(label: "Batterie schwach", tone: .bad))
    }

    @Test func ratesTheStartVoltage() {
        #expect(CrankRating(voltage: 10, chemistry: .agm) == .good)
        #expect(CrankRating(voltage: 9.7, chemistry: nil) == .weak)
        #expect(CrankRating(voltage: 9.5, chemistry: .leadAcid) == .replace)
        #expect(CrankRating(voltage: 9.5, chemistry: .lifepo4) == nil)
        #expect(CrankRating(voltage: nil, chemistry: .agm) == nil)
        #expect(CrankRating.label(boardText: "replace battery") == "Batterie ersetzen")
        #expect(CrankRating.label(boardText: "too cold") == "too cold")
    }

    @Test func readsTheServersLatestReading() throws {
        let json = #"{"monitor":{"id":1},"latest":{"id":9,"recordedAt":"2026-12-21T21:05:38Z","voltage":13.628,"#
            + #""stateOfCharge":100,"temperature":8.75,"isRunning":false,"isCharging":true,"isLow":null,"source":"homeAssistant"},"readings":[]}"#
        let battery = try JSONDecoder().decode(ServerBattery.self, from: Data(json.utf8))
        let snapshot = try #require(battery.latest?.snapshot)
        #expect(snapshot.voltage == 13.628)
        #expect(snapshot.isCharging == true)
        #expect(snapshot.isLow == nil)
        #expect(snapshot.recordedAt == Date(timeIntervalSince1970: 1_797_887_138))
        let none = try JSONDecoder().decode(ServerBattery.self, from: Data(#"{"monitor":null,"latest":null}"#.utf8))
        #expect(none.latest == nil)
    }
}

// MARK: - History scale

struct BatteryHistoryScaleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Zurich")!
        return calendar
    }
    private func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
    private func date(_ iso: String) throws -> Date { try Date(iso, strategy: .iso8601) }

    @Test func offersOnlyRangesThatShowMore() {
        #expect(BatteryHistoryScale.available(first: nil, now: now).isEmpty)
        #expect(BatteryHistoryScale.available(first: ago(0.2), now: now).map(\.days) == [1])
        #expect(BatteryHistoryScale.available(first: ago(2), now: now).map(\.days) == [1, 7])
        #expect(BatteryHistoryScale.available(first: ago(500), now: now).map(\.days) == [1, 7, 30, 90, 365])
        #expect(BatteryHistoryScale.initialDays(first: ago(2), last: now, now: now) == 7)
        #expect(BatteryHistoryScale.initialDays(first: ago(200), last: now, now: now) == 30)
        #expect(BatteryHistoryScale.initialDays(first: ago(200), last: ago(60), now: now) == 365)
        #expect(BatteryHistoryScale.initialDays(first: nil, last: nil, now: now) == 30)
    }

    @Test func labelsRoundTimes() throws {
        let twoDays = BatteryHistoryScale.timeTicks(from: try date("2026-12-21T10:30:00Z"),
                                                    to: try date("2026-12-23T10:30:00Z"), calendar: calendar)
        #expect(twoDays.map { BatteryHistoryScale.tickLabel($0, calendar: calendar) }
            == ["12:00", "22.12.", "12:00", "23.12."])
        // Across the end of summer time.
        let autumn = BatteryHistoryScale.timeTicks(from: try date("2026-10-24T22:00:00Z"),
                                                   to: try date("2026-10-25T22:59:00Z"), calendar: calendar)
        #expect(autumn.map { BatteryHistoryScale.tickLabel($0, calendar: calendar) }
            == ["25.10.", "06:00", "12:00", "18:00"])
        #expect(BatteryHistoryScale.timeTicks(from: now, to: now).isEmpty)
        #expect(BatteryHistoryScale.timeTicks(from: ago(365), to: now, calendar: calendar).count <= 6)
    }

    @Test func enclosesTheVoltages() {
        #expect(BatteryHistoryScale.voltageTicks(min: 12.42, max: 14.2) == [12, 12.5, 13, 13.5, 14, 14.5])
        let flat = BatteryHistoryScale.voltageTicks(min: 12.6, max: 12.6)
        #expect(flat.first! <= 12.35 && flat.last! >= 12.85)
    }

    @Test func findsStretchesOfChargingAndRunning() {
        let states: [BatteryState] = [.parked, .running, .running, .parked, .onCharger]
        let points = states.enumerated().map { (date: now.addingTimeInterval(Double($0.offset) * 60), state: $0.element) }
        #expect(BatteryStateSpan.spans(points) == [
            BatteryStateSpan(state: .running, from: points[1].date, to: points[3].date),
            BatteryStateSpan(state: .onCharger, from: points[4].date, to: points[4].date)
        ])
    }
}

// MARK: - Live and history

@MainActor
struct BatteryLiveAndHistoryTests {
    private func battery(_ voltage: Double, at time: String = "2026-12-21T21:05:38Z") throws -> ServerBattery {
        let json = #"{"monitor":{"id":1},"latest":{"id":9,"recordedAt":"\#(time)","voltage":\#(voltage),"#
            + #""stateOfCharge":90,"temperature":8.5,"crankMinimum":9.9},"days":30,"readings":["#
            + #"{"recordedAt":"2026-12-20T21:00:00Z","voltage":12.6,"voltageMin":12.5,"voltageMax":12.7,"stateOfCharge":88.5},"#
            + #"{"recordedAt":"\#(time)","voltage":\#(voltage),"voltageMin":12.4,"voltageMax":14.1}],"#
            + #""events":[{"id":3,"monitorId":1,"kind":"crank","occurredAt":"2026-12-20T21:00:00Z","voltage":9.9}]}"#
        return try JSONDecoder().decode(ServerBattery.self, from: Data(json.utf8))
    }

    private func date(_ iso: String) -> Date { (try? Date(iso, strategy: .iso8601)) ?? .distantPast }

    @Test func opensWithARangeThatFitsTheHistory() async throws {
        let answer = try battery(12.8)
        var requested: [Int] = []
        let model = BatteryHistoryModel(motorcycleId: 1, fetch: { _, days in
            requested.append(days)
            return answer
        }, cached: { _, _ in nil }, flushRelay: {}, now: { date("2026-12-21T22:00:00Z") })
        #expect(model.isLoading)
        await model.load()
        #expect(model.days == 7)
        #expect(model.ranges.map(\.days) == [1, 7])
        #expect(requested == [365, 7])
        #expect(!model.isLoading)

        // A chosen range stays, and the overview is not asked for again.
        model.choose(days: 1)
        await model.load()
        #expect(model.days == 1)
        #expect(requested == [365, 7, 1])
    }

    @Test func namesOtherFailuresThanAMissingConnection() async {
        let model = BatteryHistoryModel(motorcycleId: 1, fetch: { _, _ in throw APIError.http(status: 500, message: nil) },
                                        cached: { _, _ in nil }, flushRelay: {})
        await model.load()
        #expect(model.failure == "Der Verlauf konnte nicht geladen werden: Serverfehler (500).")
        #expect(!model.hasLoaded)
        #expect(!model.isLoading)
    }

    @Test func onlyTheStandingConnectionIsLive() {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let board = MockMonitorTransport(measurementInterval: nil)
        let connection = BatteryMonitorConnection(bikeName: "R 80 GS", deviceName: "moto-monitor", transport: board,
                                                  sessionsDirectory: .temporaryDirectory, now: { clock })
        var changes: [Bool] = []
        connection.onConnectedChanged = { changes.append($0) }

        #expect(connection.liveMeasurement == nil)
        connection.watch()
        #expect(connection.liveMeasurement == nil)
        board.emitMeasurement(millivolts: 12_700)
        #expect(connection.liveMeasurement?.voltage == 12.7)

        clock += 10
        board.dropConnection(reconnect: false)
        #expect(connection.liveMeasurement == nil)
        #expect(connection.digest.latest != nil)

        // Back again: the value from before the gap is not live.
        clock += 10
        connection.unwatch()
        connection.watch()
        #expect(connection.state == .connected)
        #expect(connection.liveMeasurement == nil)
        board.emitMeasurement(millivolts: 14_100)
        #expect(connection.liveMeasurement?.voltage == 14.1)
        connection.unwatch()
        #expect(changes == [true, false, true, false])
    }

    @Test func showsTheServersHistory() async throws {
        let answer = try battery(12.8)
        let model = BatteryHistoryModel(motorcycleId: 1, fetch: { _, _ in answer }, cached: { _, _ in nil }, flushRelay: {})
        await model.load()
        #expect(model.latest?.voltage == 12.8)
        #expect(model.latest?.temperature == 8.5)
        #expect(model.latest?.crankMinimum == 9.9)
        #expect(model.points.map(\.low) == [12.5, 12.4])
        #expect(model.events.map(\.label) == ["Motorstart"])
        #expect(model.failure == nil)
    }

    @Test func fallsBackToWhatWasLoadedBeforeWithoutMixingRanges() async throws {
        let stored = try battery(12.5)
        let model = BatteryHistoryModel(motorcycleId: 1, fetch: { _, _ in throw APIError.offline },
                                        cached: { _, days in days == 30 ? stored : nil }, flushRelay: {})
        await model.load()
        #expect(model.failure == "Der Server ist nicht erreichbar.")
        #expect(model.points.count == 2)

        model.choose(days: 7)
        await model.load()
        #expect(model.points.isEmpty)
        #expect(model.latest?.voltage == 12.5)
    }

    @Test func anOldCacheDoesNotReplaceNewerValues() async throws {
        let fresh = try battery(12.9), old = try battery(11.9, at: "2026-11-01T08:00:00Z")
        let model = BatteryHistoryModel(motorcycleId: 1, fetch: { _, days in
            if days == 30 || days == 365 { return fresh }
            throw APIError.offline
        }, cached: { _, days in days == 90 ? old : nil }, flushRelay: {}, now: { date("2027-01-10T00:00:00Z") })
        await model.load()
        model.choose(days: 90)
        await model.load()
        #expect(model.latest?.voltage == 12.9)
    }
}

// MARK: - Firmware update

@MainActor
struct MonitorFirmwareTests {
    /// An MCUboot image: header with version 0.3.1, then filler.
    private func image(size: Int = 5000, version: [UInt8] = [0, 3, 1, 0]) throws -> FirmwareImage {
        var data = Data(FirmwareImage.magic)
        data.append(Data(repeating: 0, count: 16))
        data.append(Data(version))
        data.append(Data((0..<(size - data.count)).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
        return try FirmwareImage(data: data, name: "zephyr.signed.bin")
    }

    private func connectedBoard() -> MockMonitorTransport {
        let board = MockMonitorTransport(measurementInterval: nil)
        board.restartDelay = .milliseconds(50)
        board.start()
        return board
    }

    private func finish(_ updater: MonitorFirmwareUpdater) async {
        for _ in 0..<400 where updater.phase.isBusy || updater.phase == .idle {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func cborRoundTripsWhatSmpUses() throws {
        let value = CBORValue.map([
            "off": .unsigned(70000), "rc": .negative(-3), "data": .bytes(Data([1, 2, 3])),
            "images": .array([.map(["slot": .unsigned(1), "active": .bool(true), "version": .text("0.3.1")])]),
            "none": .null,
        ])
        #expect(try CBOR.decode(CBOR.encode(value)) == value)
        // {"off": 300} as any CBOR encoder writes it.
        #expect(CBOR.encode([("off", .unsigned(300))]) == Data([0xA1, 0x63, 0x6F, 0x66, 0x66, 0x19, 0x01, 0x2C]))
        // An indefinite-length map, as Zephyr's encoder may send it.
        #expect(try CBOR.decode(Data([0xBF, 0x62, 0x72, 0x63, 0x00, 0xFF])) == .map(["rc": .unsigned(0)]))
        #expect(throws: CBOR.DecodeError.self) { try CBOR.decode(Data([0xA1, 0x63, 0x6F])) }
    }

    @Test func framesCarryTheirLength() throws {
        let frame = SMP.frame(.write, group: SMP.groupImage, command: SMP.commandImageUpload, sequence: 7,
                              payload: Data(repeating: 0xAA, count: 300))
        #expect([UInt8](frame.prefix(8)) == [2, 0, 0x01, 0x2C, 0, 1, 7, 1])
        #expect(SMP.frameLength(of: frame.prefix(8)) == 308)
        #expect(SMP.frameLength(of: frame.prefix(5)) == nil)
    }

    @Test func readsVersionFromAnImageAndRefusesOtherFiles() throws {
        #expect(try image(version: [1, 2, 0x34, 0x12]).version == "1.2.4660")
        #expect(throws: FirmwareImage.Problem.notAnImage) {
            try FirmwareImage(data: Data(repeating: 0x3A, count: 400), name: "zephyr.hex")
        }
        #expect(throws: FirmwareImage.Problem.tooSmall) { try FirmwareImage(data: Data([0x3D, 0xB8]), name: "x") }
    }

    @Test func installsTestsAndConfirmsANewImage() async throws {
        let board = connectedBoard()
        let updater = MonitorFirmwareUpdater(transport: board, restartTimeout: .seconds(5), restartGrace: .milliseconds(400))
        await updater.load()
        #expect(updater.isSupported == true)
        #expect(updater.slots.map(\.version) == ["0.2.0"])

        let image = try image()
        updater.install(image)
        await finish(updater)

        #expect(updater.phase == .done(version: "0.3.1"))
        #expect(board.runningImage.version == "0.3.1")
        #expect(board.runningImage.confirmed)
        // Every piece fitted one write, and the old image is kept as the spare.
        #expect(board.spareImage?.version == "0.2.0")
        #expect(updater.slots.first { $0.isActive }?.isConfirmed == true)
        // The device info follows the image.
        #expect(try await MonitorConfigClient(transport: board).deviceInfo().firmwareVersion == "0.3.1")
    }

    @Test func reportsABoardThatKeepsTheOldImage() async throws {
        let board = connectedBoard()
        board.bootsNewImage = false
        let updater = MonitorFirmwareUpdater(transport: board, restartTimeout: .seconds(5), restartGrace: .milliseconds(400))
        updater.install(try image())
        await finish(updater)
        #expect(updater.phase == .failed(FirmwareUpdateError.wrongImageRunning.localizedDescription))
        #expect(board.runningImage.version == "0.2.0")
    }

    @Test func reportsABoardThatDoesNotComeBack() async throws {
        let board = connectedBoard()
        board.returnsAfterReset = false
        let updater = MonitorFirmwareUpdater(transport: board, restartTimeout: .milliseconds(600))
        updater.install(try image(size: 600))
        await finish(updater)
        #expect(updater.phase == .failed(FirmwareUpdateError.didNotReturn.localizedDescription))
    }

    @Test func saysWhenTheFirmwareHasNoUpdateService() async {
        let board = connectedBoard()
        board.hasUpdateService = false
        let updater = MonitorFirmwareUpdater(transport: board)
        await updater.load()
        #expect(updater.isSupported == false)
    }
}

@MainActor
struct ServerFirmwareTests {
    @Test func comparesVersionsByNumber() {
        #expect(FirmwareVersion.isNewer("0.10.0", than: "0.9.3"))
        #expect(FirmwareVersion.isNewer("0.2.8", than: "0.2.7"))
        #expect(!FirmwareVersion.isNewer("0.2.8", than: "0.2.8.0"))
        #expect(!FirmwareVersion.isNewer("0.2.7", than: "1.0"))
        #expect(FirmwareVersion.isSame("0.2.8", "0.2.8.12"))
    }

    @Test func readsTheServersListAndChecksADownload() throws {
        var data = Data(FirmwareImage.magic)
        data.append(Data(repeating: 0, count: 16))
        data.append(Data([0, 3, 1, 0]))
        data.append(Data(repeating: 0x5A, count: 200))
        let sum = try FirmwareImage(data: data, name: "x").sha256.map { String(format: "%02x", $0) }.joined()
        let json = #"[{"id":4,"hardware":0,"version":"0.3.1","fileName":"zephyr.signed.bin","size":224,"#
            + #""sha256":"\#(sum)","notes":null,"createdAt":"2026-12-21T22:00:00Z"}]"#
        let firmware = try #require(try JSONDecoder().decode([ServerFirmware].self, from: Data(json.utf8)).first)
        #expect(firmware.version == "0.3.1")
        #expect(try firmware.image(from: data).version == "0.3.1")
        // A download that lost a byte is not installed.
        #expect(throws: FirmwareUpdateError.damagedDownload) { try firmware.image(from: data.dropLast()) }
    }
}

// MARK: - Update notice and report

@MainActor
struct MonitorFirmwareCatalogTests {
    private func firmware(_ version: String, notes: String? = nil) -> ServerFirmware {
        ServerFirmware(id: version.hashValue, hardware: 0, version: version, size: 1, sha256: "", notes: notes)
    }

    @Test func offersOnlyANewerVersionAndAsksTheServerSparingly() async throws {
        var asked: [Int] = []
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let catalog = MonitorFirmwareCatalog(
            fetch: { asked.append($0); return [self.firmware("0.2.10"), self.firmware("0.2.8")] },
            serverPrefix: { "server_" }, now: { time })
        let old = BoardFirmware(version: "0.2.7", hardware: 0)
        #expect(catalog.update(for: old) == nil)
        try await catalog.refresh(for: nil)
        try await catalog.refresh(for: old)
        try await catalog.refresh(for: old)
        #expect(asked == [0])
        #expect(catalog.update(for: old)?.version == "0.2.10")
        #expect(catalog.update(for: BoardFirmware(version: "0.2.10", hardware: 0)) == nil)
        // Another variant has its own images.
        #expect(catalog.offered(for: BoardFirmware(version: "0.2.7", hardware: 1)) == nil)
        time += MonitorFirmwareCatalog.refreshInterval
        try await catalog.refresh(for: old)
        #expect(asked == [0, 0])
    }

    @Test func readsAChangelogAndCollectsTheSkippedVersions() {
        #expect(FirmwareChangelog.lines("Mehr Laufzeit.\r\n\n- Funkt seltener\n* Schläft tiefer\n-5 °C geht")
            == [.text("Mehr Laufzeit."), .point("Funkt seltener"), .point("Schläft tiefer"), .text("-5 °C geht")])
        #expect(FirmwareChangelog.lines(nil).isEmpty)
        let offered = ["0.3.0", "0.2.10", "0.2.8", "0.2.7"].map { firmware($0) }
        #expect(FirmwareChangelog.versions(in: offered, after: "0.2.7", upTo: "0.2.10").map(\.version)
            == ["0.2.10", "0.2.8"])
    }
}

@MainActor
struct MonitorFirmwareReportTests {
    private final class Server {
        var reports: [String] = []
        var error: Error?
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func makeHub(_ server: Server, defaults: UserDefaults, relay: BatteryTelemetryRelay,
                         board: MockMonitorTransport) -> BatteryMonitorHub {
        BatteryMonitorHub(
            defaults: defaults, sessionsRoot: FileManager.default.temporaryDirectory, makeTransport: { _ in board },
            relay: relay,
            reportFirmware: { id, firmware, name in
                if let error = server.error { throw error }
                server.reports.append("\(id) \(firmware.version) \(firmware.hardware) \(name)")
            },
            serverPrefix: { "server_" }, requestBluetooth: {})
    }

    private func makeRelay(_ defaults: UserDefaults) -> BatteryTelemetryRelay {
        BatteryTelemetryRelay(
            defaults: defaults,
            queueURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"),
            uploadDelay: .seconds(3600), uploader: { _ in })
    }

    private func reconnect(_ board: MockMonitorTransport) {
        board.dropConnection()
    }

    @Test func tellsTheServerOnceWhatTheBoardRunsAndRemembersIt() async throws {
        let defaults = try #require(UserDefaults(suiteName: "firmware-report-\(UUID().uuidString)"))
        let (server, relay) = (Server(), makeRelay(defaults))
        let board = MockMonitorTransport(measurementInterval: nil)
        let key = "server_7"
        let hub = makeHub(server, defaults: defaults, relay: relay, board: board)
        hub.setEnabled(true)
        hub.setLink(MonitorLink(peripheralId: UUID(), deviceName: "moto-monitor A941", linkedAt: Date()), for: key)

        // Offline first: the next connection tries again.
        server.error = APIError.offline
        let connection = try #require(hub.connection(for: key, bikeName: "BMW"))
        connection.watch()
        await waitFor { hub.link(for: key)?.firmware != nil }
        #expect(connection.firmware?.version == "0.2.0")
        #expect(hub.link(for: key)?.reportedFirmware == nil)
        try await Task.sleep(for: .milliseconds(50))
        server.error = nil
        reconnect(board)
        await waitFor { hub.link(for: key)?.reportedFirmware != nil }
        #expect(server.reports == ["7 0.2.0 \(connection.firmware?.hardware ?? -1) moto-monitor A941"])

        // The same again is not news.
        reconnect(board)
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.reports.count == 1)

        // Known after a restart without a connection.
        let restarted = makeHub(server, defaults: defaults, relay: relay, board: MockMonitorTransport(measurementInterval: nil))
        #expect(restarted.link(for: key)?.firmware?.version == "0.2.0")
        #expect(restarted.connection(for: key, bikeName: "BMW")?.firmware?.version == "0.2.0")
    }

    @Test func sendsNothingForTheDemoBoardOrWhenPassingOnIsOff() async throws {
        for isDemo in [true, false] {
            let defaults = try #require(UserDefaults(suiteName: "firmware-report-\(UUID().uuidString)"))
            let (server, relay) = (Server(), makeRelay(defaults))
            relay.isEnabled = isDemo
            let key = "server_7"
            let hub = makeHub(server, defaults: defaults, relay: relay,
                              board: MockMonitorTransport(measurementInterval: nil))
            hub.setEnabled(true)
            hub.setLink(MonitorLink(peripheralId: isDemo ? MockMonitorTransport.demoIdentifier : UUID(),
                                    deviceName: "x", linkedAt: Date()), for: key)
            hub.connection(for: key, bikeName: "BMW")?.watch()
            await waitFor { hub.link(for: key)?.firmware != nil }
            try await Task.sleep(for: .milliseconds(100))
            #expect(hub.link(for: key)?.firmware != nil)
            #expect(server.reports.isEmpty)
        }
    }

    @Test func readsLinksStoredBeforeThereWasAFirmwareVersion() throws {
        let json = #"{"peripheralId":"00000000-0000-4000-8000-000000000001","deviceName":"x","linkedAt":0}"#
        let link = try JSONDecoder().decode(MonitorLink.self, from: Data(json.utf8))
        #expect(link.firmware == nil && link.firmwareReportedAt == nil)
    }
}
