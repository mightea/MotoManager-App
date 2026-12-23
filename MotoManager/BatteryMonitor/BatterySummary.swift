import SwiftUI

/// The latest values of a bike's battery, from a board heard here or from
/// the server (where another relay may have reported them).
nonisolated struct BatterySnapshot: Equatable, Sendable {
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

    init(recordedAt: Date, voltage: Double) {
        self.recordedAt = recordedAt
        self.voltage = voltage
    }

    init(_ reading: RelayReading) {
        recordedAt = reading.recordedAt
        voltage = reading.voltage
        stateOfCharge = reading.stateOfCharge
        temperature = reading.temperature
        crankMinimum = reading.crankMinimum
        isRunning = reading.isRunning
        isCharging = reading.isCharging
        isLow = reading.isLow
        isCold = reading.isCold
        isOvervoltage = reading.isOvervoltage
    }

    /// The same values, whenever they were measured: what the summary shows.
    func showsSame(as other: BatterySnapshot) -> Bool {
        var copy = other
        copy.recordedAt = recordedAt
        return copy == self && abs(recordedAt.timeIntervalSince(other.recordedAt)) < 60
    }
}

/// `latest` of `GET /api/motorcycles/{id}/battery`.
nonisolated struct ServerBatteryReading: Codable, Sendable {
    let recordedAt: String
    let voltage: Double
    let stateOfCharge: Int?
    let temperature: Double?
    let crankMinimum: Double?
    let isRunning: Bool?
    let isCharging: Bool?
    let isLow: Bool?
    let isCold: Bool?
    let isOvervoltage: Bool?

    var snapshot: BatterySnapshot? {
        guard let date = try? Date(recordedAt, strategy: .iso8601) else { return nil }
        var snapshot = BatterySnapshot(recordedAt: date, voltage: voltage)
        snapshot.stateOfCharge = stateOfCharge
        snapshot.temperature = temperature
        snapshot.crankMinimum = crankMinimum
        snapshot.isRunning = isRunning
        snapshot.isCharging = isCharging
        snapshot.isLow = isLow
        snapshot.isCold = isCold
        snapshot.isOvervoltage = isOvervoltage
        return snapshot
    }
}

/// One line about the battery, worst finding first: the same wording and
/// rules as the webapp's battery line.
nonisolated struct BatteryStatus: Equatable, Sendable {
    enum Tone: Sendable {
        case good, warning, bad, neutral

        var color: Color {
            switch self {
            case .good: .green
            case .warning: .orange
            case .bad: .red
            case .neutral: .secondary
            }
        }
    }

    var label: String
    var tone: Tone

    /// A parked board is relayed every 15 minutes; after an hour of silence
    /// the bike is away or nothing is listening.
    static let staleAfter: TimeInterval = 3600

    init(label: String, tone: Tone) {
        self.label = label
        self.tone = tone
    }

    init(_ snapshot: BatterySnapshot?, now: Date = Date()) {
        guard let snapshot else {
            self.init(label: "Noch keine Messwerte", tone: .neutral)
            return
        }
        // A stale reading is not judged: the bike may simply be out of range.
        if now.timeIntervalSince(snapshot.recordedAt) > Self.staleAfter {
            self.init(label: "Kein Signal", tone: .neutral)
        } else if snapshot.isOvervoltage == true {
            self.init(label: "Überspannung", tone: .bad)
        } else if snapshot.isLow == true {
            self.init(label: "Batterie schwach", tone: .bad)
        } else if snapshot.isCold == true {
            self.init(label: "Kalt und entladen", tone: .warning)
        } else if snapshot.isRunning == true {
            self.init(label: "Motor läuft", tone: .good)
        } else if snapshot.isCharging == true {
            self.init(label: "Am Ladegerät", tone: .good)
        } else if let soc = snapshot.stateOfCharge, soc < 75 {
            self.init(label: "Ladegerät anschliessen", tone: .warning)
        } else {
            self.init(label: "Geparkt", tone: .good)
        }
    }

    var color: Color { tone.color }
}

extension CrankRating {
    var tone: BatteryStatus.Tone {
        switch self {
        case .good: .good
        case .weak: .warning
        case .replace: .bad
        }
    }
}

/// The battery on the bike's Technik screen: state, voltage and state of
/// charge in one row. Everything else is behind it.
struct BatterySummaryRow: View {
    let snapshot: BatterySnapshot?
    /// A board is linked to the bike on this iPhone.
    let isLinked: Bool
    /// That board is connected right now, so the values are live.
    var isConnected = false
    /// The server has a newer firmware for the board.
    var hasFirmwareUpdate = false

    var body: some View {
        if snapshot == nil && !isLinked {
            Label("Monitor verbinden", systemImage: "minus.plus.batteryblock")
                .scaledFont(13, weight: .semibold)
        } else {
            let status = BatteryStatus(snapshot)
            HStack(spacing: 10) {
                Image(systemName: "minus.plus.batteryblock")
                    .foregroundStyle(status.color)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(status.label)
                            .scaledFont(13, weight: .semibold)
                            .foregroundStyle(status.color)
                        if hasFirmwareUpdate { FirmwareUpdateBadge(text: "Update") }
                    }
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isConnected ? Color.green : Color.secondary)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(connection)
                            .scaledFont(11, weight: .regular)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let snapshot {
                    Text(values(snapshot))
                        .scaledFont(13, weight: .medium)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var connection: String {
        if isConnected { return "Verbunden · Live" }
        guard let snapshot else { return "Nicht verbunden" }
        return "Nicht verbunden · "
            + snapshot.recordedAt.formatted(.relative(presentation: .named).locale(Formatters.displayLocale))
    }

    private func values(_ snapshot: BatterySnapshot) -> String {
        var text = MonitorFormat.volts(snapshot.voltage)
        if let soc = snapshot.stateOfCharge { text += " · \(soc) %" }
        return text
    }
}
