import Charts
import Combine
import SwiftUI

// MARK: - Server data

/// `GET /api/motorcycles/{id}/battery`: what relays reported about a bike.
nonisolated struct ServerBattery: Codable, Sendable {
    let latest: ServerBatteryReading?
    let readings: [Point]
    /// Newest first.
    let events: [Event]

    /// One averaged stretch of the history.
    struct Point: Codable, Sendable {
        let recordedAt: String
        let voltage: Double
        let voltageMin: Double
        let voltageMax: Double
    }

    struct Event: Codable, Sendable, Identifiable {
        let id: Int
        let kind: String
        let occurredAt: String
        let voltage: Double?

        /// The same wording as the webapp.
        var label: String {
            switch kind {
            case "crank": "Motorstart"
            case "rideStart": "Motor läuft"
            case "rideEnd": "Motor aus"
            case "chargeStart": "Ladegerät angeschlossen"
            case "chargeEnd": "Ladegerät getrennt"
            default: kind
            }
        }

        var date: Date? { try? Date(occurredAt, strategy: .iso8601) }
    }

    init(latest: ServerBatteryReading?, readings: [Point], events: [Event]) {
        self.latest = latest
        self.readings = readings
        self.events = events
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latest = try container.decodeIfPresent(ServerBatteryReading.self, forKey: .latest)
        readings = try container.decodeIfPresent([Point].self, forKey: .readings) ?? []
        events = try container.decodeIfPresent([Event].self, forKey: .events) ?? []
    }
}

// MARK: - Model

/// The battery history of one bike from the server, or as last loaded while
/// the server cannot be reached.
@MainActor
final class BatteryHistoryModel: ObservableObject {
    struct Point: Identifiable, Equatable {
        let date: Date
        let voltage: Double
        let low: Double
        let high: Double
        var id: Date { date }
    }

    static let ranges: [(days: Int, label: String)] = [(7, "7 T"), (30, "30 T"), (90, "90 T"), (365, "1 J")]
    static let defaultDays = 30
    static let refreshInterval: Duration = .seconds(60)

    typealias Fetcher = (_ motorcycleId: Int, _ days: Int) async throws -> ServerBattery
    typealias Cache = (_ motorcycleId: Int, _ days: Int) -> ServerBattery?

    @Published var days = BatteryHistoryModel.defaultDays
    @Published private(set) var latest: BatterySnapshot?
    @Published private(set) var points: [Point] = []
    @Published private(set) var events: [ServerBattery.Event] = []
    /// Something was loaded, from the server or the cache.
    @Published private(set) var hasLoaded = false
    /// The last try to reach the server failed.
    @Published private(set) var isOffline = false

    private let motorcycleId: Int
    private let fetch: Fetcher
    private let cached: Cache
    private let flushRelay: () async -> Void
    /// The range `points` and `events` belong to.
    private var shownDays: Int?

    init(motorcycleId: Int, fetch: Fetcher? = nil, cached: Cache? = nil, flushRelay: (() async -> Void)? = nil) {
        self.motorcycleId = motorcycleId
        self.fetch = fetch ?? { try await NetworkManager.shared.fetchBattery(motorcycleId: $0, days: $1) }
        self.cached = cached ?? { NetworkManager.shared.cachedBattery(motorcycleId: $0, days: $1) }
        self.flushRelay = flushRelay ?? { await BatteryTelemetryRelay.shared.upload() }
    }

    /// Loads now and then every minute until cancelled: another relay may
    /// report meanwhile.
    func keepCurrent() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: Self.refreshInterval)
        }
    }

    func load() async {
        let days = days
        if shownDays != days, let battery = cached(motorcycleId, days) { show(battery, days: days) }
        // What this iPhone measured last should be part of the answer.
        await flushRelay()
        do {
            let battery = try await fetch(motorcycleId, days)
            guard !Task.isCancelled, days == self.days else { return }
            show(battery, days: days)
            isOffline = false
        } catch {
            guard !Task.isCancelled, days == self.days else { return }
            // Never another range's curve under this range's name.
            if shownDays != days {
                points = []
                events = []
            }
            isOffline = true
        }
    }

    private func show(_ battery: ServerBattery, days: Int) {
        points = battery.readings.compactMap { reading in
            guard let date = try? Date(reading.recordedAt, strategy: .iso8601) else { return nil }
            return Point(date: date, voltage: reading.voltage, low: reading.voltageMin, high: reading.voltageMax)
        }
        events = battery.events
        // A range cached long ago must not take newer values back.
        if let snapshot = battery.latest?.snapshot, snapshot.recordedAt >= latest?.recordedAt ?? .distantPast {
            latest = snapshot
        }
        shownDays = days
        hasLoaded = true
    }
}

// MARK: - Views

/// The newest values known while no live ones arrive, with when and from where.
struct LastValuesSection: View {
    let heard: BatterySnapshot?
    @ObservedObject var history: BatteryHistoryModel

    private var isHeardNewer: Bool {
        guard let heard else { return false }
        return heard.recordedAt >= history.latest?.recordedAt ?? .distantPast
    }

    var body: some View {
        Section {
            if let snapshot = isHeardNewer ? heard : history.latest {
                BatteryValues(voltage: snapshot.voltage, stamp: MonitorFormat.dateTime(snapshot.recordedAt),
                              flags: BatteryFlags(snapshot), stateOfCharge: snapshot.stateOfCharge,
                              temperature: snapshot.temperature, crankMinimum: snapshot.crankMinimum)
            } else if history.hasLoaded || history.isOffline {
                Text("Noch keine Messwerte").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Lade Messwerte …").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Letzte Messung")
        } footer: {
            if isHeardNewer {
                Text("Von diesem iPhone über Bluetooth empfangen.")
            } else if history.latest != nil {
                Text("Vom MotoManager-Server.")
            }
        }
        .accessibilityIdentifier("monitor.lastValues")
    }
}

/// The server's voltage curve and events.
struct BatteryHistorySections: View {
    @ObservedObject var history: BatteryHistoryModel

    private static let eventsShown = 10

    var body: some View {
        Section {
            Picker("Zeitraum", selection: $history.days) {
                ForEach(BatteryHistoryModel.ranges, id: \.days) { Text($0.label).tag($0.days) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("monitor.history.range")
            if history.points.count > 1 {
                BatteryHistoryChart(points: history.points)
                    .frame(height: 180)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("monitor.history.chart")
            } else if history.hasLoaded {
                Text("In diesem Zeitraum gibt es noch zu wenige Messwerte für einen Verlauf.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Verlauf")
        } footer: {
            if history.isOffline {
                Text(history.points.isEmpty ? "Der Server ist nicht erreichbar."
                     : "Der Server ist nicht erreichbar. Gezeigt wird der zuletzt geladene Stand.")
            }
        }
        if !history.events.isEmpty {
            Section("Ereignisse") {
                ForEach(history.events.prefix(Self.eventsShown)) { event in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.label)
                            if let date = event.date {
                                Text(MonitorFormat.dateTime(date)).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let voltage = event.voltage {
                            Text(MonitorFormat.volts(voltage)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// Average voltage as a line, the spread of each stretch behind it.
private struct BatteryHistoryChart: View {
    let points: [BatteryHistoryModel.Point]

    private var domain: ClosedRange<Double> {
        let low = (points.map(\.low).min() ?? 11) - 0.2, high = (points.map(\.high).max() ?? 15) + 0.2
        return low...max(high, low + 0.5)
    }

    var body: some View {
        Chart(points) { point in
            AreaMark(x: .value("Zeit", point.date), yStart: .value("Tiefste", point.low),
                     yEnd: .value("Höchste", point.high))
                .foregroundStyle(Theme.Colors.primary.opacity(0.18))
            LineMark(x: .value("Zeit", point.date), y: .value("Spannung", point.voltage))
                .foregroundStyle(Theme.Colors.primary)
        }
        .chartYScale(domain: domain)
        .chartYAxisLabel("V")
        .accessibilityLabel("Verlauf der Batteriespannung vom Server")
    }
}
