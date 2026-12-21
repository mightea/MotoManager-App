import Combine
import Foundation

/// One set of values of a board, on its way to the server.
nonisolated struct RelayReading: Codable, Equatable, Sendable {
    /// Server and motorcycle, as `BatteryMonitorHub.bikeKey` builds it.
    var bikeKey: String
    var motorcycleId: Int
    var recordedAt: Date
    var voltage: Double
    var stateOfCharge: Int?
    var temperature: Double?
    var crankMinimum: Double?
    var isRunning: Bool?
    var isCharging: Bool?
    var isLow: Bool?
    var isCold: Bool?
    var isOvervoltage: Bool?
    var rssi: Int?
    var deviceName: String?

    init(bikeKey: String, motorcycleId: Int, recordedAt: Date, voltage: Double) {
        self.bikeKey = bikeKey
        self.motorcycleId = motorcycleId
        self.recordedAt = recordedAt
        self.voltage = voltage
    }

    /// From the log stream of a connected board.
    init(bikeKey: String, motorcycleId: Int, recordedAt: Date, measurement: MonitorMeasurement, deviceName: String?) {
        self.init(bikeKey: bikeKey, motorcycleId: motorcycleId, recordedAt: recordedAt, voltage: measurement.voltage)
        stateOfCharge = measurement.stateOfCharge
        temperature = measurement.temperature
        crankMinimum = measurement.crankMinimum
        isRunning = measurement.isRunning
        // The log line names a flag only when it is set.
        isCharging = measurement.isCharging
        isLow = measurement.isLow
        isCold = measurement.isCold
        isOvervoltage = measurement.isOvervoltage
        self.deviceName = deviceName
    }

    /// From a broadcast; `nil` if it carried no voltage.
    init?(bikeKey: String, motorcycleId: Int, recordedAt: Date, broadcast: BTHomePreview, rssi: Int, deviceName: String?) {
        guard let voltage = broadcast.voltage else { return nil }
        self.init(bikeKey: bikeKey, motorcycleId: motorcycleId, recordedAt: recordedAt, voltage: voltage)
        stateOfCharge = broadcast.stateOfCharge
        temperature = broadcast.temperature
        crankMinimum = broadcast.crankMinimum
        isRunning = broadcast.isRunning
        isCharging = broadcast.isCharging
        isLow = broadcast.isLow
        isCold = broadcast.isCold
        isOvervoltage = broadcast.isOvervoltage
        self.rssi = rssi
        self.deviceName = deviceName
    }

    /// What makes a reading news even shortly after the last one.
    private var state: [Bool?] { [isRunning, isCharging, isLow, isCold, isOvervoltage] }

    func showsSameState(as other: RelayReading) -> Bool {
        state == other.state && abs((crankMinimum ?? 0) - (other.crankMinimum ?? 0)) < 0.0005
    }

    private static let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// The reading as `POST /api/telemetry/battery` takes it. The app cannot
    /// name the board (iOS hides Bluetooth addresses), so it names the bike.
    var payload: [String: Any] {
        var body: [String: Any] = [
            "motorcycleId": motorcycleId,
            "recordedAt": Self.timestamp.string(from: recordedAt),
            "voltage": voltage,
            "source": "ios",
        ]
        body["stateOfCharge"] = stateOfCharge
        body["temperature"] = temperature
        body["crankMinimum"] = crankMinimum
        body["isRunning"] = isRunning
        body["isCharging"] = isCharging
        body["isLow"] = isLow
        body["isCold"] = isCold
        body["isOvervoltage"] = isOvervoltage
        body["rssi"] = rssi
        body["name"] = deviceName
        return body
    }
}

/// Collects readings of the linked boards and passes them on to the server:
/// the way a bike's battery history gets there without Home Assistant or a
/// gateway. Readings wait on the device while there is no connection (a
/// garage often has none) and go out with the next one.
///
/// A board broadcasts every 10 s parked and every second while running, far
/// more than the history needs. Per bike one reading a minute is kept, plus
/// every change of state. The server drops what another relay already sent.
@MainActor
final class BatteryTelemetryRelay: ObservableObject {
    static let shared = BatteryTelemetryRelay()

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled { uploadSoon() }
        }
    }
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastSentAt: Date?

    /// Kept at most this long apart while nothing changes.
    static let interval: TimeInterval = 60
    /// The oldest readings go first when this many wait.
    static let queueLimit = 2000
    static let batchSize = 200

    typealias Uploader = ([RelayReading]) async throws -> Void

    private var pending: [RelayReading]
    /// The last reading kept per bike.
    private var lastKept: [String: RelayReading] = [:]
    private var isUploading = false
    private var uploadTask: Task<Void, Never>?

    private let defaults: UserDefaults
    private let queueURL: URL
    private let uploader: Uploader
    private let serverPrefix: () -> String
    private let uploadDelay: Duration

    private static let enabledKey = "com.motomanager.batteryMonitor.relayEnabled"
    private static let lastSentKey = "com.motomanager.batteryMonitor.relayLastSent"

    init(defaults: UserDefaults = .standard,
         queueURL: URL? = nil,
         uploadDelay: Duration = .seconds(5),
         serverPrefix: (() -> String)? = nil,
         uploader: Uploader? = nil) {
        self.defaults = defaults
        self.queueURL = queueURL ?? URL.applicationSupportDirectory.appendingPathComponent("MonitorRelayQueue.json")
        self.uploadDelay = uploadDelay
        self.serverPrefix = serverPrefix ?? { BatteryMonitorHub.serverPrefix() }
        self.uploader = uploader ?? { readings in
            try await NetworkManager.shared.postBatteryReadings(readings.map(\.payload))
        }
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        lastSentAt = defaults.object(forKey: Self.lastSentKey) as? Date
        pending = (try? Data(contentsOf: self.queueURL))
            .flatMap { try? JSONDecoder().decode([RelayReading].self, from: $0) } ?? []
        pendingCount = pending.count
    }

    /// Takes a reading if it is due: the first of a bike, one that shows a
    /// change, or one a minute after the last.
    func offer(_ reading: RelayReading) {
        guard isEnabled else { return }
        if let last = lastKept[reading.bikeKey],
           reading.showsSameState(as: last),
           reading.recordedAt.timeIntervalSince(last.recordedAt) < Self.interval,
           reading.recordedAt >= last.recordedAt {
            return
        }
        lastKept[reading.bikeKey] = reading
        pending.append(reading)
        if pending.count > Self.queueLimit { pending.removeFirst(pending.count - Self.queueLimit) }
        persist()
        uploadSoon()
    }

    /// Sends what waits, a little later, so a burst goes out as one request.
    func uploadSoon() {
        guard uploadTask == nil else { return }
        uploadTask = Task { [weak self, uploadDelay] in
            try? await Task.sleep(for: uploadDelay)
            await self?.upload()
        }
    }

    /// Sends what waits for the current server. Stops at the first failure;
    /// the readings stay for the next try.
    func upload() async {
        uploadTask = nil
        guard isEnabled, !isUploading else { return }
        isUploading = true
        defer { isUploading = false }

        let prefix = serverPrefix()
        while true {
            let batch = Array(pending.filter { $0.bikeKey.hasPrefix(prefix) }.prefix(Self.batchSize))
            guard !batch.isEmpty else { return }
            do {
                try await uploader(batch)
                lastSentAt = Date()
                defaults.set(lastSentAt, forKey: Self.lastSentKey)
            } catch APIError.http(let status, _) where (400..<500).contains(status) && status != 429 {
                // The server will not take these (the bike is gone, say):
                // keeping them would block everything behind them.
                AppLog.debug("Battery relay: \(batch.count) reading(s) refused with \(status), dropped")
            } catch {
                return
            }
            remove(batch)
        }
    }

    /// Readings of a bike whose link was removed are not sent any more.
    func forget(bikeKey: String) {
        lastKept[bikeKey] = nil
        guard pending.contains(where: { $0.bikeKey == bikeKey }) else { return }
        pending.removeAll { $0.bikeKey == bikeKey }
        persist()
    }

    private func remove(_ batch: [RelayReading]) {
        var left = batch
        pending.removeAll { reading in
            guard let index = left.firstIndex(of: reading) else { return false }
            left.remove(at: index)
            return true
        }
        persist()
    }

    private func persist() {
        pendingCount = pending.count
        guard let data = try? JSONEncoder().encode(pending) else { return }
        try? FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: queueURL, options: .atomic)
    }
}
