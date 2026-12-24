import Foundation

/// A simulated moto-monitor board: it produces the text log of the test
/// firmware and implements the configuration service as specified in
/// docs/moto-monitor-config-protocol.md. Used by the tests, and offered as
/// "Demo-Monitor" in the simulator, where there is no Bluetooth.
@MainActor
final class MockMonitorTransport: MonitorTransport {
    /// The identifier a link to the demo board carries.
    static let demoIdentifier = UUID(uuidString: "00000000-0000-4000-8000-00004D4F544F")!

    /// The demo board is offered where real Bluetooth cannot work, or on request.
    static var isOffered: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        ProcessInfo.processInfo.arguments.contains("-MonitorDemo")
        #endif
    }

    var onEvent: ((MonitorTransportEvent) -> Void)?
    private(set) var state: MonitorLinkState = .idle

    // Knobs for tests.
    /// `false` behaves like today's firmware: log only, no configuration service.
    var hasConfigurationService = true
    /// `false` behaves like a firmware with settings but without the name characteristic.
    var hasNameCharacteristic = true
    /// The board refuses protected access until the phone is bonded.
    var requiresPairing = false
    /// Bytes per notification; small values cut lines apart.
    var chunkSize = 120
    /// `nil`: the test drives the log with `emit…` itself.
    var measurementInterval: Duration?

    private(set) var storedSettings = MonitorSettings.defaults.encoded()
    private(set) var settingsWereDiscarded = false
    /// `nil`: the board uses its default name.
    private(set) var storedName: String?
    static let defaultName = "moto-monitor 4D4F"
    /// What the board advertises.
    var name: String { storedName ?? Self.defaultName }
    private var startedAt = Date()
    private var ride: Task<Void, Never>?
    private var sequence = 0
    private var uptimeMilliseconds = 0
    private var crankMinimum: Int?

    init(measurementInterval: Duration? = .seconds(2)) {
        self.measurementInterval = measurementInterval
    }

    // MARK: - Link

    func start() {
        guard state == .idle else { return }
        set(.searching)
        guard let measurementInterval else {
            set(.connected)
            return
        }
        ride = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.set(.connected)
            await self.simulateRide(every: measurementInterval)
        }
    }

    func stop() {
        ride?.cancel()
        ride = nil
        set(.idle)
    }

    /// A loss of signal: the stream stops, then the board is back.
    func dropConnection(reconnect: Bool = true) {
        guard state == .connected else { return }
        set(.searching)
        if reconnect { set(.connected) }
    }

    private func set(_ new: MonitorLinkState) {
        guard new != state else { return }
        state = new
        onEvent?(.state(new))
    }

    // MARK: - Log

    /// Sends text as the board would: in notifications of `chunkSize` bytes.
    func emit(_ text: String) {
        guard state == .connected else { return }
        let bytes = Data(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + max(1, chunkSize), bytes.count)
            onEvent?(.log(bytes.subdata(in: offset..<end)))
            offset = end
        }
    }

    func emitLine(_ message: String, level: String = "inf") {
        emit("\(Self.prefix(uptimeMilliseconds)) <\(level)> moto: \(message)\r\n")
    }

    /// One measurement line in the test firmware's format.
    func emitMeasurement(millivolts: Int, soc: Int = 100, centiCelsius: Int = 1800, running: Bool = false,
                         charging: Bool = false, low: Bool = false, cold: Bool = false, overvoltage: Bool = false) {
        sequence += 1
        uptimeMilliseconds += 2000
        let raw = millivolts + 34
        let temperature = "\(centiCelsius < 0 ? "-" : "")\(abs(centiCelsius) / 100).\(String(format: "%02d", abs(centiCelsius) % 100))"
        let crank = crankMinimum.map { "\(Self.volts($0)) V" } ?? "-"
        let flags = (running ? "RUNNING" : "parked") + (charging ? " charging" : "") + (low ? " LOW" : "")
            + (cold ? " COLD" : "") + (overvoltage ? " OVERVOLTAGE" : "")
        emitLine("#\(String(format: "%3d", sequence))  \(Self.volts(millivolts, width: 2)) V "
            + "(raw \(Self.volts(raw, width: 2)), VREF 1253 mV)  ripple rms \(String(format: "%3d", running ? 52 : 13)) mV "
            + "(p-p \(String(format: "%3d", running ? 212 : 64)))  "
            + "\(batteryName) SoC \(String(format: "%3d", soc)) %  "
            + "die \(temperature) C  \(flags)  crank \(crank)")
    }

    /// The selected battery type as the firmware's log names it.
    private var batteryName: String {
        switch (try? MonitorSettings(decoding: storedSettings))?.chemistry {
        case MonitorChemistry.lifepo4.wireValue: "LiFePO4"
        case MonitorChemistry.agm.wireValue: "AGM"
        default: "lead-acid"
        }
    }

    /// A complete crank capture: 10 samples before the trigger, one every
    /// 20 ms for 3 s, the summary and the attempt, as firmware 0.2.11 sends
    /// them. Attempts after the first pass the first one's voltage.
    func emitCrank(before: Int = 12_650, minimum: Int = 9_480, attempt: Int = 1, first: Int? = nil,
                   started: Bool = true) {
        let first = first ?? minimum
        emitLine("crank detected: \(before - 1200) mV, 1200 mV below the last reading")
        for k in stride(from: -200, to: 0, by: 20) {
            emitLine("  t \(String(format: "%5d", k)) ms  \(Self.volts(before, width: 2)) V")
        }
        var below = 0
        for t in stride(from: 0, to: 3000, by: 20) {
            let mv = Self.crankVoltage(at: t, before: before, minimum: minimum, started: started)
            if mv < before - 1000 { below += 20 }
            emitLine("  t \(String(format: "%5d", t)) ms  \(Self.volts(mv, width: 2)) V")
        }
        let end = Self.crankVoltage(at: 2999, before: before, minimum: minimum, started: started)
        let rating = first >= 10_000 ? "good" : (first >= 9_600 ? "weak" : "replace battery")
        emitLine("crank: before \(Self.volts(before)) V, minimum \(Self.volts(minimum)) V at 60 ms, "
            + "below \(Self.volts(before - 1000)) V for \(below) ms, watched 0 ms longer, end \(Self.volts(end)) V, "
            + "0 late samples -> \(rating)")
        emitLine("crank: attempt \(attempt), crank voltage \(Self.volts(minimum)) V, starter 900 ms, "
            + "\(started ? "started" : "not started yet"); the first attempt (\(first) mV) rates the battery")
        crankMinimum = first
        uptimeMilliseconds += 3200
    }

    /// The result of the attempts, once the board knows it.
    func emitStart(started: Bool = true, attempts: Int = 1, starter: Int = 900, first: Int = 9_480, lowest: Int = 9_480) {
        emitLine("start: \(started ? "engine started" : "engine did not start") after \(attempts) "
            + "attempt\(attempts == 1 ? "" : "s"), starter \(starter) ms, first \(first) mV, lowest \(lowest) mV")
    }

    /// First dip, cranking plateau with compression ripple, then the
    /// alternator takes over, or the voltage recovers if the engine did not fire.
    private static func crankVoltage(at t: Int, before: Int, minimum: Int, started: Bool) -> Int {
        let end = started ? before + 1400 : before - 100
        switch t {
        case ..<20: return before - 600
        case ..<60: return minimum + 300
        case ..<80: return minimum
        case ..<900:
            let ripple = Int(180 * sin(Double(t) / 35))
            return minimum + 900 + ripple
        default:
            let rise = min(1.0, Double(t - 900) / 700)
            return minimum + 900 + Int(Double(end - minimum - 900) * rise)
        }
    }

    /// Parked, a failed start after ten seconds, a second one that works, then a ride with a charging battery.
    private func simulateRide(every interval: Duration) async {
        emitLine("phone connected")
        emitLine("log over Bluetooth on")
        var tick = 0
        while !Task.isCancelled {
            if state == .connected {
                let wobble = Int(40 * sin(Double(tick) / 3))
                if tick < 5 {
                    emitMeasurement(millivolts: 12_640 + wobble / 4, soc: 95)
                } else if tick == 5 {
                    emitCrank(minimum: 9_780, started: false)
                } else if tick == 6 {
                    emitCrank(before: 12_550, minimum: 9_480, attempt: 2, first: 9_780)
                    emitLine("engine running (crank, voltage rose, 14180 mV, ripple 52 mV)")
                    emitStart(attempts: 2, starter: 1_800, first: 9_780, lowest: 9_480)
                } else {
                    emitMeasurement(millivolts: 14_180 + wobble, soc: 95, centiCelsius: 1800 + tick * 5,
                                    running: true, charging: true)
                    if tick % 20 == 0 {
                        emitLine("pin voltage is at the VDD limit: reading clipped, lower the input or raise VDD",
                                 level: "wrn")
                    }
                }
                tick += 1
            }
            try? await Task.sleep(for: interval)
        }
    }

    private static func prefix(_ milliseconds: Int) -> String {
        let s = milliseconds / 1000
        return String(format: "[%02d:%02d:%02d.%03d,000]", s / 3600, s / 60 % 60, s % 60, milliseconds % 1000)
    }

    private static func volts(_ millivolts: Int, width: Int = 1) -> String {
        String(format: "%\(width)d.%03d", millivolts / 1000, millivolts % 1000)
    }

    // MARK: - Firmware update

    /// The simulated firmware has the update service.
    var hasUpdateService = true
    /// After a reset the board comes back; `false` simulates one that does not.
    var returnsAfterReset = true
    /// The new image boots; `false` simulates MCUboot refusing it.
    var bootsNewImage = true
    var restartDelay: Duration = .milliseconds(1200)
    var smpWriteLimit = 244

    struct MockImage: Equatable {
        var version: String
        var hash: Data
        var confirmed: Bool
    }
    private(set) var runningImage = MockImage(version: "0.2.0", hash: Data(repeating: 0xA0, count: 32), confirmed: true)
    private(set) var spareImage: MockImage?
    private(set) var pendingHash: Data?
    private var uploadBuffer = Data()
    private var uploadLength = 0

    func smpRequest(_ frame: Data) async throws -> Data {
        guard state == .connected else { throw MonitorError.notConnected }
        guard hasUpdateService else { throw MonitorError.updateUnavailable }
        guard frame.count >= SMP.headerLength, frame.count <= smpWriteLimit else {
            throw MonitorError.other("Ungültige Anfrage.")
        }
        let header = [UInt8](frame.prefix(SMP.headerLength))
        let group = UInt16(header[4]) << 8 | UInt16(header[5])
        let command = header[7]
        let isWrite = header[0] == SMP.Operation.write.rawValue
        let request = (try? SMP.payload(of: frame)) ?? .map([:])
        var answer: [(String, CBORValue)] = [("rc", .unsigned(0))]

        switch (group, command) {
        case (SMP.groupImage, SMP.commandImageUpload):
            guard case .bytes(let data)? = request["data"], let offset = request["off"]?.intValue else {
                answer = [("rc", .unsigned(3))]
                break
            }
            if offset == 0 {
                uploadBuffer = Data()
                uploadLength = request["len"]?.intValue ?? 0
            }
            guard offset == uploadBuffer.count else {
                answer.append(("off", .unsigned(UInt64(uploadBuffer.count))))
                break
            }
            uploadBuffer.append(data)
            answer.append(("off", .unsigned(UInt64(uploadBuffer.count))))
            if uploadBuffer.count >= uploadLength, let image = try? FirmwareImage(data: uploadBuffer, name: "") {
                spareImage = MockImage(version: image.version, hash: image.sha256, confirmed: false)
            }
        case (SMP.groupImage, SMP.commandImageState):
            if isWrite {
                if request["confirm"] == .bool(true) {
                    runningImage.confirmed = true
                } else if case .bytes(let hash)? = request["hash"], hash == spareImage?.hash {
                    pendingHash = hash
                } else {
                    answer = [("rc", .unsigned(5))]
                    break
                }
            }
            answer = [("images", .array(slots()))]
        case (SMP.groupOS, SMP.commandReset):
            restart()
        default:
            answer = [("rc", .unsigned(8))]
        }
        let operation: SMP.Operation = isWrite ? .writeResponse : .readResponse
        return SMP.frame(operation, group: group, command: command, sequence: header[6], payload: CBOR.encode(answer))
    }

    private func slots() -> [CBORValue] {
        func slot(_ index: UInt64, _ image: MockImage, active: Bool) -> CBORValue {
            .map(["slot": .unsigned(index), "version": .text(image.version), "hash": .bytes(image.hash),
                  "active": .bool(active), "confirmed": .bool(image.confirmed),
                  "pending": .bool(!active && image.hash == pendingHash), "bootable": .bool(true)])
        }
        var result = [slot(0, runningImage, active: true)]
        if let spareImage { result.append(slot(1, spareImage, active: false)) }
        return result
    }

    /// What MCUboot does at a reset: an image marked for a test boot is
    /// swapped in; one that ran unconfirmed is swapped back.
    private func restart() {
        set(.searching)
        if let spare = spareImage, spare.hash == pendingHash, bootsNewImage {
            spareImage = runningImage
            runningImage = spare
        } else if !runningImage.confirmed, let spare = spareImage {
            spareImage = runningImage
            runningImage = spare
        }
        pendingHash = nil
        startedAt = Date()
        guard returnsAfterReset else { return }
        Task { [weak self, restartDelay] in
            try? await Task.sleep(for: restartDelay)
            guard let self, self.state == .searching else { return }
            self.set(.connected)
        }
    }

    // MARK: - Configuration service

    func read(_ characteristic: MonitorConfigCharacteristic) async throws -> Data {
        try checkAccess()
        switch characteristic {
        case .deviceInfo: return deviceInfo()
        case .settings: return storedSettings
        case .command: throw MonitorError.other("Nicht lesbar.")
        case .name:
            guard hasNameCharacteristic else { throw MonitorError.nameUnavailable }
            return Data(name.utf8)
        }
    }

    func write(_ data: Data, to characteristic: MonitorConfigCharacteristic) async throws {
        try checkAccess()
        switch characteristic {
        case .deviceInfo:
            throw MonitorError.other("Nicht schreibbar.")
        case .settings:
            guard data.count == MonitorSettings.encodedLength else { throw MonitorError.rejected(.invalidLength) }
            guard data.first == UInt8(MonitorSettings.version) else { throw MonitorError.rejected(.unsupportedVersion) }
            guard let settings = try? MonitorSettings(decoding: data), settings.isValid else {
                throw MonitorError.rejected(.outOfRange)
            }
            storedSettings = data
            settingsWereDiscarded = false
        case .command:
            guard data.count == 1 else { throw MonitorError.rejected(.invalidLength) }
            guard data.first == MonitorCommand.resetToDefaults.rawValue else {
                throw MonitorError.rejected(.unknownCommand)
            }
            storedSettings = MonitorSettings.defaults.encoded()
            settingsWereDiscarded = false
        case .name:
            guard hasNameCharacteristic else { throw MonitorError.nameUnavailable }
            guard data.count <= MonitorDeviceName.maxLength else { throw MonitorError.rejected(.invalidLength) }
            guard let text = String(data: data, encoding: .utf8),
                  !data.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
                throw MonitorError.rejected(.outOfRange)
            }
            storedName = text.isEmpty ? nil : text
        }
    }

    private func checkAccess() throws {
        guard state == .connected else { throw MonitorError.notConnected }
        guard hasConfigurationService else { throw MonitorError.configurationUnavailable }
        guard !requiresPairing else { throw MonitorError.pairingRequired }
    }

    private func deviceInfo() -> Data {
        let chemistry = (try? MonitorSettings(decoding: storedSettings))?.chemistry ?? MonitorChemistry.leadAcid.wireValue
        var writer = ByteWriter()
        writer.u8(MonitorDeviceInfo.protocolVersion)
        writer.u8(MonitorSettings.version)
        let version = runningImage.version.split(separator: ".").map { UInt8($0) ?? 0 } + [0, 0, 0]
        writer.u8(Int(version[0])); writer.u8(Int(version[1])); writer.u8(Int(version[2]))
        writer.u8(0)                                    // DK with test board
        writer.u32(0x203F_5BD0)
        writer.u32(1 << 3)                              // power-on reset
        writer.u32(UInt32(max(0, Date().timeIntervalSince(startedAt))) + 75)
        writer.u8(chemistry)
        writer.u8(settingsWereDiscarded ? 0x02 : 0x00)
        return writer.data
    }
}
