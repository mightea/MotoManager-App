import Charts
import Combine
import SwiftUI

// MARK: - Server data

/// `GET /api/motorcycles/{id}/battery`: what relays reported about a bike.
nonisolated struct ServerBattery: Codable, Sendable {
    let monitor: Monitor?
    let latest: ServerBatteryReading?
    let readings: [Point]
    /// Newest first.
    let events: [Event]

    struct Monitor: Codable, Sendable {
        let batteryType: String?
    }

    /// One averaged stretch of the history.
    struct Point: Codable, Sendable {
        let recordedAt: String
        let voltage: Double
        let voltageMin: Double
        let voltageMax: Double
        let isRunning: Bool?
        let isCharging: Bool?

        var date: Date? { try? Date(recordedAt, strategy: .iso8601) }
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

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        monitor = try container.decodeIfPresent(Monitor.self, forKey: .monitor)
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
        var state = BatteryState.parked
        var id: Date { date }
    }

    static let refreshInterval: Duration = .seconds(60)

    typealias Fetcher = (_ motorcycleId: Int, _ days: Int) async throws -> ServerBattery
    typealias Cache = (_ motorcycleId: Int, _ days: Int) -> ServerBattery?

    /// The range on screen: fitted to the history until one is chosen.
    @Published private(set) var days = BatteryHistoryScale.defaultDays
    /// The ranges worth offering.
    @Published private(set) var ranges = BatteryHistoryScale.ranges
    @Published private(set) var latest: BatterySnapshot?
    @Published private(set) var chemistry: MonitorChemistry?
    @Published private(set) var points: [Point] = []
    @Published private(set) var events: [ServerBattery.Event] = []
    /// The range `points` and `events` belong to; `nil` before anything was
    /// loaded, from the server or the cache.
    @Published private(set) var shownDays: Int?
    /// Why the last try to load failed.
    @Published private(set) var failure: String?

    private let motorcycleId: Int
    private let fetch: Fetcher
    private let cached: Cache
    private let flushRelay: () async -> Void
    private let now: () -> Date
    private var hasChosen = false
    private var hasFittedRanges = false

    init(motorcycleId: Int, fetch: Fetcher? = nil, cached: Cache? = nil, flushRelay: (() async -> Void)? = nil,
         now: @escaping () -> Date = { Date() }) {
        self.motorcycleId = motorcycleId
        self.fetch = fetch ?? { try await NetworkManager.shared.fetchBattery(motorcycleId: $0, days: $1) }
        self.cached = cached ?? { NetworkManager.shared.cachedBattery(motorcycleId: $0, days: $1) }
        self.flushRelay = flushRelay ?? { await BatteryTelemetryRelay.shared.upload() }
        self.now = now
    }

    var hasLoaded: Bool { shownDays != nil }
    /// The curve of the chosen range is still on its way.
    var isLoading: Bool { shownDays != days && failure == nil }

    func choose(days: Int) {
        hasChosen = true
        guard days != self.days else { return }
        failure = nil
        self.days = days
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
        if !hasLoaded, let overview = cached(motorcycleId, BatteryHistoryScale.maxDays) { fitRanges(to: overview) }
        showCached()
        // What this iPhone measured last should be part of the answer.
        await flushRelay()
        var requested = days
        do {
            // The longest range tells how far the history goes back, and so
            // which range to open with.
            var overview: ServerBattery?
            if !hasFittedRanges {
                do {
                    overview = try await fetch(motorcycleId, BatteryHistoryScale.maxDays)
                } catch APIError.offline {
                    throw APIError.offline
                } catch {
                    // The request below decides whether anything can be shown.
                }
                guard !Task.isCancelled else { return }
                if let overview {
                    hasFittedRanges = true
                    fitRanges(to: overview)
                }
                requested = days
                showCached()
            }
            let battery: ServerBattery
            if let overview, requested == BatteryHistoryScale.maxDays {
                battery = overview
            } else {
                battery = try await fetch(motorcycleId, requested)
            }
            guard !Task.isCancelled, requested == days else { return }
            show(battery, days: requested)
            failure = nil
        } catch {
            guard !Task.isCancelled, requested == days else { return }
            // Never another range's curve under this range's name.
            if shownDays != requested {
                points = []
                events = []
            }
            failure = Self.message(for: error)
        }
    }

    private static func message(for error: Error) -> String {
        if case APIError.offline = error { return "Der Server ist nicht erreichbar." }
        return "Der Verlauf konnte nicht geladen werden: \(error.localizedDescription)"
    }

    private func showCached() {
        if shownDays != days, let battery = cached(motorcycleId, days) { show(battery, days: days) }
    }

    private func fitRanges(to overview: ServerBattery) {
        let first = overview.readings.first.flatMap(\.date)
        let fitting = BatteryHistoryScale.available(first: first, now: now())
        ranges = fitting.isEmpty ? BatteryHistoryScale.ranges : fitting
        if !hasChosen || !ranges.contains(where: { $0.days == days }) {
            let initial = BatteryHistoryScale.initialDays(first: first, last: overview.latest?.snapshot?.recordedAt, now: now())
            if initial != days { days = initial }
        }
    }

    private func show(_ battery: ServerBattery, days: Int) {
        points = battery.readings.compactMap { reading in
            guard let date = reading.date else { return nil }
            return Point(date: date, voltage: reading.voltage, low: reading.voltageMin, high: reading.voltageMax,
                         state: BatteryState(isRunning: reading.isRunning, isCharging: reading.isCharging))
        }
        events = battery.events
        chemistry = battery.monitor?.batteryType.flatMap(MonitorChemistry.init(rawValue:))
        // A range cached long ago must not take newer values back.
        if let snapshot = battery.latest?.snapshot, snapshot.recordedAt >= latest?.recordedAt ?? .distantPast {
            latest = snapshot
        }
        shownDays = days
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
                              chips: BatteryChip.chips(snapshot), stateOfCharge: snapshot.stateOfCharge,
                              temperature: snapshot.temperature, crankMinimum: snapshot.crankMinimum,
                              chemistry: history.chemistry)
            } else if history.hasLoaded {
                Text("Noch keine Messwerte").foregroundStyle(.secondary)
            } else if history.failure != nil {
                Text("Messwerte konnten nicht geladen werden").foregroundStyle(.secondary)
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
            if history.hasLoaded && history.ranges.count > 1 {
                Picker("Zeitraum", selection: Binding(get: { history.days }, set: { history.choose(days: $0) })) {
                    ForEach(history.ranges, id: \.days) {
                        Text($0.label).accessibilityLabel($0.spoken).tag($0.days)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("monitor.history.range")
            }
            if history.points.count > 1 {
                BatteryHistoryChart(points: history.points, events: history.events)
                    .padding(.vertical, 4)
                    .opacity(history.isLoading ? 0.4 : 1)
                    .overlay { if history.isLoading { ProgressView() } }
                    .accessibilityIdentifier("monitor.history.chart")
            } else if history.isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Lade Verlauf …").foregroundStyle(.secondary)
                }
            } else if history.shownDays == history.days {
                Text("In diesem Zeitraum gibt es noch zu wenige Messwerte für einen Verlauf.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Verlauf")
        } footer: {
            if let failure = history.failure {
                Text(history.points.isEmpty ? failure : failure + " Gezeigt wird der zuletzt geladene Stand.")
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

/// Average voltage as a line, the spread of each stretch behind it, shaded
/// while charging or running. Touching it reads out one point.
private struct BatteryHistoryChart: View {
    let points: [BatteryHistoryModel.Point]
    private let spans: [BatteryStateSpan]
    private let starts: [Date]
    private let timeTicks: [Date]
    private let voltageTicks: [Double]

    @State private var touched: Date?

    /// Up to this many readings each one gets a dot, so a sparse line shows
    /// what was measured.
    private static let maxDots = 40
    /// Above this many engine starts the marker lines would only be noise.
    private static let maxStarts = 60

    init(points: [BatteryHistoryModel.Point], events: [ServerBattery.Event]) {
        self.points = points
        let first = points.first?.date ?? .distantPast, last = points.last?.date ?? .distantFuture
        spans = BatteryStateSpan.spans(points.map { ($0.date, $0.state) })
        let starts = events.filter { $0.kind == "crank" }.compactMap(\.date).filter { $0 >= first && $0 <= last }
        self.starts = starts.count <= Self.maxStarts ? starts : []
        timeTicks = BatteryHistoryScale.timeTicks(from: first, to: last)
        voltageTicks = BatteryHistoryScale.voltageTicks(min: points.map(\.low).min() ?? 12,
                                                        max: points.map(\.high).max() ?? 13)
    }

    private var selected: BatteryHistoryModel.Point? {
        guard let touched else { return nil }
        return points.min { abs($0.date.timeIntervalSince(touched)) < abs($1.date.timeIntervalSince(touched)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            readout
            chart.frame(height: 180)
            legend
        }
    }

    /// Always takes its line, so the chart does not jump when touched.
    private var readout: some View {
        Group {
            if let selected {
                Text("\(MonitorFormat.volts(selected.voltage)) · \(selected.state.label)").fontWeight(.semibold)
                    + Text("  \(MonitorFormat.dateTime(selected.date))").foregroundStyle(.secondary)
            } else {
                Text("Volt").foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityHidden(true)
    }

    private var chart: some View {
        Chart {
            ForEach(spans, id: \.from) { span in
                RectangleMark(xStart: .value("Von", span.from), xEnd: .value("Bis", span.to))
                    .foregroundStyle(Self.color(span.state).opacity(0.18))
            }
            ForEach(starts, id: \.self) { start in
                RuleMark(x: .value("Motorstart", start))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .foregroundStyle(Color.secondary)
            }
            ForEach(points) { point in
                AreaMark(x: .value("Zeit", point.date), yStart: .value("Tiefste", point.low),
                         yEnd: .value("Höchste", point.high))
                    .foregroundStyle(Theme.Colors.primary.opacity(0.18))
                LineMark(x: .value("Zeit", point.date), y: .value("Spannung", point.voltage))
                    .foregroundStyle(Theme.Colors.primary)
                if points.count <= Self.maxDots {
                    PointMark(x: .value("Zeit", point.date), y: .value("Spannung", point.voltage))
                        .symbolSize(18)
                        .foregroundStyle(Theme.Colors.primary)
                }
            }
            if let selected {
                RuleMark(x: .value("Zeit", selected.date))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .foregroundStyle(Color.primary.opacity(0.5))
                PointMark(x: .value("Zeit", selected.date), y: .value("Spannung", selected.voltage))
                    .symbolSize(60)
                    .foregroundStyle(Theme.Colors.primary)
            }
        }
        .chartXSelection(value: $touched)
        .chartXScale(domain: (points.first?.date ?? Date())...(points.last?.date ?? Date()))
        .chartXAxis {
            AxisMarks(values: timeTicks) { value in
                AxisGridLine()
                AxisValueLabel(anchor: .top, collisionResolution: .greedy(minimumSpacing: 6)) {
                    if let date = value.as(Date.self) { Text(BatteryHistoryScale.tickLabel(date)) }
                }
            }
        }
        .voltageAxis(voltageTicks)
        .accessibilityLabel("Verlauf der Batteriespannung vom Server")
    }

    private var legend: some View {
        let states = [BatteryState.onCharger, .running].filter { state in spans.contains { $0.state == state } }
        return HStack(spacing: Theme.Spacing.m) {
            ForEach(states, id: \.self) { state in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(Self.color(state).opacity(0.35)).frame(width: 14, height: 10)
                    Text(state.label)
                }
            }
            if !starts.isEmpty {
                HStack(spacing: 5) {
                    Path { path in
                        path.move(to: CGPoint(x: 1, y: 0))
                        path.addLine(to: CGPoint(x: 1, y: 12))
                    }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .frame(width: 2, height: 12)
                    Text("Motorstart")
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .accessibilityElement(children: .combine)
    }

    private static func color(_ state: BatteryState) -> Color { state == .running ? .orange : .green }
}

extension View {
    /// Round voltages with a decimal comma, like every other value.
    func voltageAxis(_ ticks: [Double]) -> some View {
        chartYScale(domain: (ticks.first ?? 0)...(ticks.last ?? 1))
            .chartYAxis {
                AxisMarks(values: ticks) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let volts = value.as(Double.self) {
                            Text(volts.formatted(.number.precision(.fractionLength(1)).locale(Formatters.displayLocale)))
                        }
                    }
                }
            }
    }
}
