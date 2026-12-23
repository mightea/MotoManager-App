import Combine
import Foundation

/// Which board belongs to a bike. Kept on this device only: the identifier
/// is the one iOS gives the board, and it differs on every phone.
struct MonitorLink: Codable, Equatable {
    var peripheralId: UUID
    var deviceName: String
    var linkedAt: Date
    /// What the board ran when it was last connected.
    var firmware: BoardFirmware?
    /// What the server was last told about it, and when.
    var reportedFirmware: BoardFirmware?
    var firmwareReportedAt: Date?

    var isDemo: Bool { peripheralId == MockMonitorTransport.demoIdentifier }
}

/// A recording that was running when the app last ran, so a relaunch in the
/// background (or after a crash) carries on in the same file.
private struct ActiveRecording: Codable {
    var bikeKey: String
    var bikeName: String
    var fileName: String
}

/// Links between bikes and boards, and the live connection per bike.
@MainActor
final class BatteryMonitorHub: ObservableObject {
    static let shared = BatteryMonitorHub(relay: .shared)

    /// The switch in the settings. Off, nothing of the battery monitor shows
    /// and Bluetooth stays untouched. Kept on this device only.
    @Published private(set) var isEnabled: Bool
    @Published private(set) var links: [String: MonitorLink]
    /// The last values heard per bike since the app started.
    @Published private(set) var latest: [String: BatterySnapshot] = [:]

    /// The bikes whose board is connected right now.
    @Published private(set) var connectedKeys: Set<String> = []

    private var connections: [String: BatteryMonitorConnection] = [:]
    private let defaults: UserDefaults
    private let sessionsRoot: URL
    private let makeTransport: (MonitorLink) -> MonitorTransport
    /// Where the boards' values go on their way to the server; `nil` in tests.
    private let relay: BatteryTelemetryRelay?
    /// Makes iOS ask for Bluetooth if it has not asked yet.
    private let requestBluetooth: @MainActor () -> Void
    typealias FirmwareReporter = (_ motorcycleId: Int, _ firmware: BoardFirmware, _ name: String) async throws -> Void
    private let reportFirmware: FirmwareReporter
    private let currentServerPrefix: () -> String
    /// Bikes whose report is on its way.
    private var reporting: Set<String> = []
    private var isAppActive = false

    /// An unchanged version is told again after this long, so the server
    /// knows it is still current.
    static let firmwareReportInterval: TimeInterval = 24 * 3600

    private static let enabledKey = "com.motomanager.batteryMonitor.enabled"
    private static let linksKey = "com.motomanager.batteryMonitor.links"
    private static let recordingKey = "com.motomanager.batteryMonitor.activeRecording"

    init(defaults: UserDefaults = .standard,
         sessionsRoot: URL? = nil,
         makeTransport: ((MonitorLink) -> MonitorTransport)? = nil,
         relay: BatteryTelemetryRelay? = nil,
         reportFirmware: FirmwareReporter? = nil,
         serverPrefix: (() -> String)? = nil,
         requestBluetooth: @escaping @MainActor () -> Void = { MonitorCentral.shared.requestPermission() }) {
        self.defaults = defaults
        self.relay = relay
        self.requestBluetooth = requestBluetooth
        currentServerPrefix = serverPrefix ?? { Self.serverPrefix() }
        self.reportFirmware = reportFirmware ?? {
            try await NetworkManager.shared.reportMonitorFirmware(motorcycleId: $0, firmware: $1, name: $2)
        }
        self.sessionsRoot = sessionsRoot ?? URL.applicationSupportDirectory.appendingPathComponent("MonitorSessions")
        self.makeTransport = makeTransport ?? { link in
            if link.isDemo { return MockMonitorTransport() }
            return CoreBluetoothMonitorTransport(identifier: link.peripheralId)
        }
        let links = defaults.data(forKey: Self.linksKey)
            .flatMap { try? JSONDecoder().decode([String: MonitorLink].self, from: $0) } ?? [:]
        self.links = links
        if defaults.object(forKey: Self.enabledKey) != nil {
            // `bool`, not a cast: a launch argument arrives as text.
            isEnabled = defaults.bool(forKey: Self.enabledKey)
        } else {
            // Linked before there was a switch: stays on. Stored, so that
            // removing the board later does not turn the feature off.
            isEnabled = !links.isEmpty
            if isEnabled { defaults.set(true, forKey: Self.enabledKey) }
        }
    }

    /// Turning it on asks for Bluetooth; turning it off disconnects and ends
    /// a running recording. Links and recordings are kept.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            requestBluetooth()
        } else {
            connections.values.forEach { $0.shutDown() }
            connections = [:]
            connectedKeys = []
        }
        updateListening()
    }

    /// Motorcycle ids are only unique per server, so the key carries the host.
    static func bikeKey(motorcycleId: Int, server: String? = nil) -> String {
        "\(serverPrefix(server))\(motorcycleId)"
    }

    /// What the keys of all bikes of one server start with.
    static func serverPrefix(_ server: String? = nil) -> String {
        let server = server ?? NetworkManager.shared.baseURL
        let host = URL(string: server)?.host() ?? server
        let safe = host.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
        return "\(safe)_"
    }

    /// The motorcycle id a key ends in.
    static func motorcycleId(ofKey key: String) -> Int? {
        key.split(separator: "_").last.flatMap { Int($0) }
    }

    func link(for key: String) -> MonitorLink? { links[key] }

    func setLink(_ link: MonitorLink, for key: String) {
        connections[key]?.shutDown()
        connections[key] = nil
        links[key] = link
        persistLinks()
        updateListening()
    }

    /// Recordings stay on the device.
    func removeLink(for key: String) {
        connections[key]?.shutDown()
        connections[key] = nil
        links[key] = nil
        latest[key] = nil
        persistLinks()
        relay?.forget(bikeKey: key)
        updateListening()
    }

    /// The board was renamed: the link and the open connection carry the new name.
    func renameDevice(for key: String, to name: String) {
        guard var link = links[key], link.deviceName != name else { return }
        link.deviceName = name
        links[key] = link
        persistLinks()
        connections[key]?.deviceName = name
    }

    private func persistLinks() {
        if let data = try? JSONEncoder().encode(links) { defaults.set(data, forKey: Self.linksKey) }
    }

    func sessionsDirectory(for key: String) -> URL { sessionsRoot.appendingPathComponent(key) }

    /// The connection of a linked bike; the same object for as long as the link exists.
    func connection(for key: String, bikeName: String) -> BatteryMonitorConnection? {
        if let existing = connections[key] { return existing }
        guard let link = links[key] else { return nil }
        let connection = BatteryMonitorConnection(
            bikeName: bikeName, deviceName: link.deviceName, transport: makeTransport(link),
            sessionsDirectory: sessionsDirectory(for: key), firmware: link.firmware,
            onRecordingChanged: { [weak self] url in self?.noteRecording(url, key: key, bikeName: bikeName) })
        if let motorcycleId = Self.motorcycleId(ofKey: key) {
            let passesOn = !link.isDemo
            connection.onMeasurement = { [weak self, weak connection] measurement, date in
                self?.note(RelayReading(bikeKey: key, motorcycleId: motorcycleId, recordedAt: date,
                                        measurement: measurement, deviceName: connection?.deviceName),
                           passOn: passesOn)
            }
        }
        connection.onFirmware = { [weak self] firmware in self?.noteFirmware(firmware, for: key) }
        connection.onConnectedChanged = { [weak self] connected in
            if connected { self?.connectedKeys.insert(key) } else { self?.connectedKeys.remove(key) }
        }
        connections[key] = connection
        return connection
    }

    // MARK: Passing values on to the server

    /// Call when the app comes to the front or leaves it. While it is open,
    /// the linked boards' broadcasts are heard and passed on; what waits
    /// from earlier goes out.
    func setAppActive(_ active: Bool) {
        isAppActive = active
        updateListening()
        if active {
            relay?.uploadSoon()
            links.keys.forEach(reportFirmwareIfDue)
        }
    }

    /// The board said what it runs: remembered for the time it is not
    /// connected, and passed on.
    private func noteFirmware(_ firmware: BoardFirmware, for key: String) {
        guard let link = links[key] else { return }
        if link.firmware != firmware {
            links[key]?.firmware = firmware
            persistLinks()
        }
        reportFirmwareIfDue(for: key)
    }

    /// Tells the server which firmware the board runs, unless it knows.
    /// Belongs to passing values on: switched off there, nothing is sent.
    /// Without a connection the next start or connection tries again.
    private func reportFirmwareIfDue(for key: String) {
        guard isEnabled, relay?.isEnabled == true, let link = links[key], !link.isDemo, let firmware = link.firmware,
              key.hasPrefix(currentServerPrefix()), let motorcycleId = Self.motorcycleId(ofKey: key),
              !reporting.contains(key) else { return }
        if link.reportedFirmware == firmware, let at = link.firmwareReportedAt,
           Date().timeIntervalSince(at) < Self.firmwareReportInterval { return }
        reporting.insert(key)
        Task {
            var isSent = false
            do {
                try await reportFirmware(motorcycleId, firmware, link.deviceName)
                isSent = true
            } catch {
                AppLog.debug("Monitor firmware not reported: \(error.localizedDescription)")
            }
            reporting.remove(key)
            // Not if the bike got another board meanwhile.
            guard isSent, links[key]?.peripheralId == link.peripheralId else { return }
            links[key]?.reportedFirmware = firmware
            links[key]?.firmwareReportedAt = Date()
            persistLinks()
            // It may have been updated while the report was under way.
            reportFirmwareIfDue(for: key)
        }
    }

    /// Keeps the values for the summary and hands them to the relay.
    private func note(_ reading: RelayReading, passOn: Bool) {
        let snapshot = BatterySnapshot(reading)
        // Only what changes the summary: a board sends every second on a ride.
        if latest[reading.bikeKey].map({ !$0.showsSame(as: snapshot) }) ?? true {
            latest[reading.bikeKey] = snapshot
        }
        if passOn { relay?.offer(reading) }
    }

    private func updateListening() {
        guard relay != nil else { return }
        let hasBoard = links.values.contains { !$0.isDemo }
        // Only where Bluetooth is already allowed: listening must never be
        // what makes iOS ask.
        let listen = isEnabled && isAppActive && hasBoard && MonitorCentral.isAuthorized
        let central = MonitorCentral.shared
        if listen {
            central.onMeasurement = { [weak self] peripheralId, broadcast, rssi in
                self?.heard(broadcast, from: peripheralId, rssi: rssi)
            }
        }
        central.setListening(listen)
    }

    private func heard(_ broadcast: BTHomePreview, from peripheralId: UUID, rssi: Int) {
        let prefix = currentServerPrefix()
        for (key, link) in links where link.peripheralId == peripheralId && key.hasPrefix(prefix) {
            guard let motorcycleId = Self.motorcycleId(ofKey: key),
                  let reading = RelayReading(bikeKey: key, motorcycleId: motorcycleId, recordedAt: Date(),
                                             broadcast: broadcast, rssi: rssi, deviceName: link.deviceName)
            else { continue }
            note(reading, passOn: true)
        }
    }

    // MARK: Recording across relaunches

    private func noteRecording(_ url: URL?, key: String, bikeName: String) {
        if let url {
            let record = ActiveRecording(bikeKey: key, bikeName: bikeName, fileName: url.lastPathComponent)
            if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.recordingKey) }
        } else {
            defaults.removeObject(forKey: Self.recordingKey)
        }
    }

    /// Call at launch. If a recording was running, connects again and
    /// continues it. Does nothing otherwise, so Bluetooth stays untouched
    /// (and unasked for) until the user turns the monitor on.
    func resumeInterruptedRecording() {
        guard isEnabled, let data = defaults.data(forKey: Self.recordingKey),
              let record = try? JSONDecoder().decode(ActiveRecording.self, from: data) else { return }
        let url = sessionsDirectory(for: record.bikeKey).appendingPathComponent(record.fileName)
        guard let connection = connection(for: record.bikeKey, bikeName: record.bikeName),
              connection.resumeRecording(at: url) else {
            defaults.removeObject(forKey: Self.recordingKey)
            return
        }
    }
}

/// The live side of one bike's monitor: link state, the incoming log, the
/// values parsed from it, and the recording.
@MainActor
final class BatteryMonitorConnection: ObservableObject {
    struct LoggedLine: Identifiable, Equatable {
        let id: Int
        let date: Date
        let line: MonitorLogLine
    }

    @Published private(set) var state: MonitorLinkState = .idle
    /// Since when the current connection stands; `nil` while there is none.
    @Published private(set) var connectedAt: Date?
    @Published private(set) var lines: [LoggedLine] = []
    @Published private(set) var digest = MonitorLogDigest(voltageLimit: 900)
    @Published private(set) var problem: MonitorError?
    @Published private(set) var isRecording = false
    @Published private(set) var recordedLineCount = 0
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var recordingError: String?
    /// Bumped when a recording file was added or finished.
    @Published private(set) var sessionsVersion = 0

    let bikeName: String
    @Published fileprivate(set) var deviceName: String
    /// What the board runs, or ran when it was last connected.
    @Published private(set) var firmware: BoardFirmware?
    let transport: MonitorTransport
    let sessionsDirectory: URL

    /// Lines kept for the live view; the recording has all of them.
    static let lineLimit = 1500

    private var splitter = MonitorLineSplitter()
    private var recorder: MonitorSessionRecorder?
    private var nextLineId = 0
    /// The monitor screen is open.
    private var isWatched = false
    private let onRecordingChanged: (URL?) -> Void
    /// Every measurement of the log stream, with when it arrived.
    var onMeasurement: ((MonitorMeasurement, Date) -> Void)?
    /// The board got connected or the connection ended.
    var onConnectedChanged: ((Bool) -> Void)?
    /// The board said what it runs, after every time it connects.
    var onFirmware: ((BoardFirmware) -> Void)?
    private var firmwareTask: Task<Void, Never>?
    private let now: () -> Date

    init(bikeName: String, deviceName: String, transport: MonitorTransport, sessionsDirectory: URL,
         firmware: BoardFirmware? = nil,
         onRecordingChanged: @escaping (URL?) -> Void = { _ in }, now: @escaping () -> Date = Date.init) {
        self.bikeName = bikeName
        self.deviceName = deviceName
        self.transport = transport
        self.sessionsDirectory = sessionsDirectory
        self.firmware = firmware
        self.onRecordingChanged = onRecordingChanged
        self.now = now
        transport.onEvent = { [weak self] event in self?.handle(event) }
    }

    var config: MonitorConfigClient { MonitorConfigClient(transport: transport) }

    /// The last measurement of the connection that stands now. `nil` without a
    /// connection and until the first measurement after connecting: what an
    /// earlier connection delivered is not live any more.
    var liveMeasurement: MonitorMeasurement? {
        guard state == .connected, let connectedAt, let at = digest.latestAt, at >= connectedAt else { return nil }
        return digest.latest
    }

    var sessions: [MonitorSessionFile] { MonitorSessionFile.list(in: sessionsDirectory) }

    // MARK: Link

    /// The monitor screen appeared: connect.
    func watch() {
        isWatched = true
        transport.start()
    }

    /// The monitor screen went away: stay connected only for a recording.
    func unwatch() {
        isWatched = false
        if !isRecording { transport.stop() }
    }

    func shutDown() {
        stopRecording()
        isWatched = false
        transport.stop()
    }

    private func handle(_ event: MonitorTransportEvent) {
        switch event {
        case .state(let new):
            let old = state
            if new == .connected, old != .connected {
                connectedAt = now()
                onConnectedChanged?(true)
            } else if new != .connected, old == .connected {
                connectedAt = nil
                onConnectedChanged?(false)
            }
            state = new
            if new == .connected {
                problem = nil
                recorder?.mark("connected")
                firmwareTask?.cancel()
                firmwareTask = Task { [weak self] in await self?.readFirmware() }
            } else if old == .connected {
                // The rest of a cut-off line will not arrive any more.
                if let partial = splitter.flush() { accept(partial) }
                digest.endOfStream()
                recorder?.mark("disconnected")
            }
        case .log(let data):
            for line in splitter.append(data) { accept(line) }
        case .problem(let error):
            problem = error
            recorder?.mark("problem: \(error.localizedDescription)")
        }
    }

    /// Asks the board what it runs. The log is up before the other services
    /// are found, so it may take a few tries. An older firmware cannot say.
    func readFirmware() async {
        for _ in 0..<20 {
            do {
                let info = try await config.deviceInfo()
                let new = BoardFirmware(version: info.firmwareVersion, hardware: info.hardwareRevision)
                if firmware != new { firmware = new }
                onFirmware?(new)
                return
            } catch MonitorError.notConnected {
                guard state == .connected else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            } catch {
                return
            }
        }
    }

    private func accept(_ text: String) {
        let date = now()
        let line = MonitorLogParser.parse(text)
        guard !line.raw.isEmpty else { return }
        recorder?.write(line: line.raw, at: date)
        if recorder != nil { recordedLineCount += 1 }
        digest.consume(line, at: date)
        if case .measurement(let measurement) = line.content { onMeasurement?(measurement, date) }
        lines.append(LoggedLine(id: nextLineId, date: date, line: line))
        nextLineId += 1
        if lines.count > Self.lineLimit { lines.removeFirst(lines.count - Self.lineLimit) }
    }

    func clearLog() {
        lines = []
        digest = MonitorLogDigest(voltageLimit: 900)
    }

    // MARK: Recording

    func startRecording() {
        guard recorder == nil else { return }
        do {
            let recorder = try MonitorSessionRecorder(directory: sessionsDirectory, bikeName: bikeName,
                                                      deviceName: deviceName, now: now())
            begin(recorder)
            recorder.mark(state == .connected ? "recording started, connected" : "recording started, not connected")
        } catch {
            recordingError = "Die Aufzeichnung konnte nicht angelegt werden: \(error.localizedDescription)"
        }
    }

    /// Continues a file after a relaunch. Returns whether the file was there.
    func resumeRecording(at url: URL) -> Bool {
        guard recorder == nil, let recorder = try? MonitorSessionRecorder(resuming: url) else { return false }
        begin(recorder)
        recorder.mark("app relaunched, recording resumed")
        transport.start()
        return true
    }

    private func begin(_ recorder: MonitorSessionRecorder) {
        self.recorder = recorder
        recordingError = nil
        recordedLineCount = 0
        recordingStartedAt = now()
        isRecording = true
        sessionsVersion += 1
        onRecordingChanged(recorder.url)
    }

    func stopRecording() {
        guard let recorder else { return }
        recorder.mark("recording stopped")
        recorder.close()
        self.recorder = nil
        isRecording = false
        recordingStartedAt = nil
        sessionsVersion += 1
        onRecordingChanged(nil)
        if !isWatched { transport.stop() }
    }

    func deleteSession(_ session: MonitorSessionFile) {
        try? FileManager.default.removeItem(at: session.url)
        sessionsVersion += 1
    }
}
