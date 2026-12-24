import Foundation

/// Which stretches of the history to offer, and round axis values for them:
/// the same rules as the webapp's battery page.
nonisolated enum BatteryHistoryScale {
    struct Range: Equatable, Sendable {
        let days: Int
        let label: String
        let spoken: String
    }

    /// Shortest first.
    static let ranges = [
        Range(days: 1, label: "24 h", spoken: "24 Stunden"),
        Range(days: 7, label: "7 T", spoken: "7 Tage"),
        Range(days: 30, label: "30 T", spoken: "30 Tage"),
        Range(days: 90, label: "90 T", spoken: "90 Tage"),
        Range(days: 365, label: "1 J", spoken: "1 Jahr")
    ]
    static let maxDays = 365
    static let defaultDays = 30

    private static let day: TimeInterval = 86_400

    /// Up to the first range that holds the whole history: a longer one would
    /// show the same readings, only averaged more.
    static func available(first: Date?, now: Date) -> [Range] {
        guard let first else { return [] }
        let age = now.timeIntervalSince(first)
        guard let covering = ranges.firstIndex(where: { age <= Double($0.days) * day }) else { return ranges }
        return Array(ranges[...covering])
    }

    /// The range to open with: 30 days, less if the history is shorter, more
    /// if the last reading is older than that (a bike in storage).
    static func initialDays(first: Date?, last: Date?, now: Date) -> Int {
        guard let longest = available(first: first, now: now).last?.days else { return defaultDays }
        if let last, now.timeIntervalSince(last) > Double(defaultDays) * day { return longest }
        return min(longest, defaultDays)
    }

    private static let tickMinutes = [15, 30, 60, 120, 180, 360, 720]
    private static let tickDays = [1, 2, 7, 14, 30, 60, 90]

    /// Round local times (quarter hours to days), at most about `max`.
    static func timeTicks(from: Date, to: Date, max: Int = 5, calendar: Calendar = .current) -> [Date] {
        let span = to.timeIntervalSince(from)
        guard span > 0 else { return [] }
        var ticks: [Date] = []
        var midnight = calendar.startOfDay(for: from)
        let minutes = tickMinutes.first { span / Double($0 * 60) <= Double(max) }
        let days = minutes != nil ? 1 : tickDays.first { span / (Double($0) * day) <= Double(max) } ?? tickDays.last!
        if minutes == nil, midnight < from { midnight = calendar.date(byAdding: .day, value: 1, to: midnight) ?? to }
        while midnight <= to {
            // Through the calendar, so ticks stay on round hours when the clocks change.
            for minute in stride(from: 0, to: 1440, by: minutes ?? 1440) {
                guard let tick = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: midnight),
                      tick >= from, tick <= to, tick > ticks.last ?? .distantPast else { continue }
                ticks.append(tick)
            }
            guard let next = calendar.date(byAdding: .day, value: days, to: midnight) else { break }
            midnight = next
        }
        return ticks
    }

    /// The date at midnight, otherwise the time: a day boundary reads as one.
    static func tickLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.day, .month, .hour, .minute], from: date)
        if parts.hour == 0 && parts.minute == 0 {
            return String(format: "%02d.%02d.", parts.day ?? 0, parts.month ?? 0)
        }
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private static let voltageSteps = [0.1, 0.2, 0.5, 1, 2, 5, 10]
    /// A flat line stays flat: the axis never spans less than this.
    private static let minVoltageSpan = 0.5

    /// Evenly spaced round voltages that enclose all values; the outer two
    /// bound the axis.
    static func voltageTicks(min low: Double, max high: Double) -> [Double] {
        let padding = Swift.max(0, minVoltageSpan - (high - low)) / 2
        let low = low - padding, high = high + padding
        let step = voltageSteps.first { (high - low) / $0 <= 5 } ?? 10
        let first = Int((low / step + 1e-6).rounded(.down)), last = Int((high / step - 1e-6).rounded(.up))
        return (first...Swift.max(first, last)).map { (Double($0) * step * 10).rounded() / 10 }
    }
}

/// What the bike was doing. The board reports "charging" both for the
/// alternator and for an external charger.
nonisolated enum BatteryState: Sendable {
    case running, onCharger, parked

    init(isRunning: Bool?, isCharging: Bool?) {
        self = isRunning == true ? .running : isCharging == true ? .onCharger : .parked
    }

    var label: String {
        switch self {
        case .running: "Motor läuft"
        case .onCharger: "Am Ladegerät"
        case .parked: "Geparkt"
        }
    }
}

/// A stretch of the history on a charger or with the engine running.
nonisolated struct BatteryStateSpan: Equatable, Sendable {
    let state: BatteryState
    let from: Date
    var to: Date

    /// A stretch lasts until the first later point in another state; one that
    /// is still on at the end stops at the last point.
    static func spans(_ points: [(date: Date, state: BatteryState)]) -> [BatteryStateSpan] {
        var spans: [BatteryStateSpan] = []
        var open: BatteryStateSpan?
        for point in points {
            if var span = open {
                span.to = point.date
                open = span
                if span.state == point.state { continue }
                spans.append(span)
                open = nil
            }
            if point.state != .parked { open = BatteryStateSpan(state: point.state, from: point.date, to: point.date) }
        }
        if let open { spans.append(open) }
        return spans
    }
}

/// How good the lowest voltage while starting was.
nonisolated enum CrankRating: Sendable {
    case good, weak, replace

    /// The board's default rating at 20 °C for lead-acid and AGM. LiFePO4
    /// has no rating yet.
    init?(voltage: Double?, chemistry: MonitorChemistry?) {
        guard let voltage, chemistry != .lifepo4 else { return nil }
        self = voltage >= 10 ? .good : voltage >= 9.6 ? .weak : .replace
    }

    /// From the board's log line.
    init?(boardText: String) {
        switch boardText.lowercased() {
        case "good": self = .good
        case "weak": self = .weak
        case "replace battery": self = .replace
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .good: "gut"
        case .weak: "schwach"
        case .replace: "Batterie ersetzen"
        }
    }

    /// The board's wording in German; a rating this app does not know stays as sent.
    static func label(boardText: String) -> String {
        if let rating = CrankRating(boardText: boardText) { return rating.label }
        guard boardText.hasPrefix("not a crank") else { return boardText }
        let reasons = [
            ("near 0 V", "Verbindung zur Batterie unterbrochen?"),
            ("lead came off", "Kabel gelöst?"),
            ("loose contact", "Wackelkontakt?"),
            ("ignition or lights", "Zündung oder Licht eingeschaltet?"),
            ("too short", "zu kurz"),
        ]
        let reason = reasons.first { boardText.contains($0.0) }?.1
        return "Kein Startvorgang" + (reason.map { ": \($0)" } ?? "")
    }
}
