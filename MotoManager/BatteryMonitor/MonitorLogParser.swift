import Foundation

// The moto-monitor test firmware streams its Zephyr log as text over the
// Nordic UART Service. This file turns that text into values. The format is
// not a contract and will change (a binary format is planned), so everything
// here is best-effort: a line that does not match stays plain text, and a
// measurement line with missing or unknown parts still yields what it has.

nonisolated enum MonitorChemistry: String, Equatable, Sendable {
    /// Flooded lead-acid.
    case leadAcid
    case lifepo4
    /// AGM, also pure-lead TPPL.
    case agm

    /// In the order of the wire values.
    static let all: [MonitorChemistry] = [.leadAcid, .lifepo4, .agm]

    var label: String {
        switch self {
        case .leadAcid: "Blei-Säure"
        case .lifepo4: "LiFePO4"
        case .agm: "AGM"
        }
    }

    /// The battery type byte of the configuration protocol.
    var wireValue: Int {
        switch self {
        case .leadAcid: 1
        case .lifepo4: 2
        case .agm: 3
        }
    }

    init?(wireValue: Int) {
        guard let match = Self.all.first(where: { $0.wireValue == wireValue }) else { return nil }
        self = match
    }
}

/// One "# 11  14.204 V …" line: the board's measurement every 2 s.
nonisolated struct MonitorMeasurement: Equatable, Sendable {
    var sequence: Int
    /// Battery voltage in volts (corrected reading).
    var voltage: Double
    var rawVoltage: Double?
    var referenceMillivolts: Int?
    var chemistry: MonitorChemistry?
    /// 0…100 %.
    var stateOfCharge: Int?
    /// Die temperature in °C.
    var temperature: Double?
    /// `nil` if the line names neither state.
    var isRunning: Bool?
    var isCharging = false
    var isLow = false
    var isCold = false
    var isOvervoltage = false
    /// Lowest voltage of the last crank capture; `nil` before the first crank.
    var crankMinimum: Double?
}

/// One "  t   120 ms   9.612 V" line of a crank capture.
nonisolated struct CrankSample: Equatable, Sendable {
    /// Relative to the trigger; negative for the samples before it.
    var milliseconds: Int
    var voltage: Double
}

/// The "crank: before …" line that closes a capture.
nonisolated struct CrankSummary: Equatable, Sendable {
    var before: Double
    var minimum: Double
    var minimumAtMilliseconds: Int?
    var belowVoltage: Double?
    var belowMilliseconds: Int?
    /// The firmware's verdict ("good", "weak", "replace battery", …).
    var rating: String?
}

nonisolated enum MonitorLogContent: Equatable, Sendable {
    case measurement(MonitorMeasurement)
    case crankSample(CrankSample)
    case crankSummary(CrankSummary)
    /// Anything else; the text is in `MonitorLogLine.message`.
    case text
}

nonisolated struct MonitorLogLine: Equatable, Sendable {
    /// The line as received, without colour codes and line ending.
    var raw: String
    /// Board uptime from the "[hh:mm:ss.mmm,uuu]" prefix.
    var uptime: TimeInterval?
    /// "inf", "wrn", "err", "dbg".
    var level: String?
    var module: String?
    /// The text after the Zephyr prefix.
    var message: String
    var content: MonitorLogContent

    var isWarning: Bool { level == "wrn" || level == "err" }
}

nonisolated enum MonitorLogParser {
    static func parse(_ line: String) -> MonitorLogLine {
        let raw = clean(line)
        var uptime: TimeInterval?
        var level: String?
        var module: String?
        var message = raw

        // "[00:00:12.345,000] <inf> moto: message"; every part is optional.
        if let match = message.firstMatch(of: #/^\s*\[(\d+):(\d+):(\d+)\.(\d+)(?:,(\d+))?\]\s?/#) {
            let h = Double(match.1) ?? 0, m = Double(match.2) ?? 0, s = Double(match.3) ?? 0
            let ms = Double(match.4) ?? 0
            let us = match.5.flatMap { Double($0) } ?? 0
            uptime = h * 3600 + m * 60 + s + ms / 1000 + us / 1_000_000
            message = String(message[match.range.upperBound...])
        }
        if let match = message.firstMatch(of: #/^<(\w+)>\s?/#) {
            level = String(match.1)
            message = String(message[match.range.upperBound...])
            if let match = message.firstMatch(of: #/^([A-Za-z_][\w.]*):\s/#) {
                module = String(match.1)
                message = String(message[match.range.upperBound...])
            }
        }
        return MonitorLogLine(raw: raw, uptime: uptime, level: level, module: module,
                              message: message, content: content(of: message))
    }

    /// Drops the line ending and the ANSI colour codes Zephyr adds to
    /// warnings and errors.
    static func clean(_ line: String) -> String {
        var text = line
        if text.contains("\u{1B}") {
            text = text.replacing(#/\x1B\[[0-9;]*[A-Za-z]/#, with: "")
        }
        // By scalar: "\r\n" is a single Character.
        while let last = text.unicodeScalars.last, last == "\r" || last == "\n" {
            text.unicodeScalars.removeLast()
        }
        return text
    }

    private static func content(of message: String) -> MonitorLogContent {
        if let sample = crankSample(message) { return .crankSample(sample) }
        if let summary = crankSummary(message) { return .crankSummary(summary) }
        if let measurement = measurement(message) { return .measurement(measurement) }
        return .text
    }

    // "#  11  14.204 V (raw 14.238, VREF 1253 mV)  lead-acid SoC 100 %  die 18.00 C  RUNNING charging  crank min 9.479 V"
    private static func measurement(_ message: String) -> MonitorMeasurement? {
        // The counter and the first voltage identify the line; the rest is optional.
        guard let head = message.firstMatch(of: #/^\s*#\s*(\d+)\s+(\d+(?:\.\d+)?)\s*V\b/#),
              let sequence = Int(head.1), let voltage = Double(head.2) else { return nil }
        var result = MonitorMeasurement(sequence: sequence, voltage: voltage)
        let rest = message[head.range.upperBound...]

        // The crank minimum comes last and also reads "… V": take it out first.
        var body = Substring(rest)
        if let crank = rest.firstMatch(of: #/crank(?: min)?\s+(?:(\d+(?:\.\d+)?)\s*V|-)/#) {
            result.crankMinimum = crank.1.flatMap { Double($0) }
            body = rest[..<crank.range.lowerBound]
        }
        if let match = body.firstMatch(of: #/raw\s+(\d+(?:\.\d+)?)/#) { result.rawVoltage = Double(match.1) }
        if let match = body.firstMatch(of: #/VREF\s+(\d+)\s*mV/#) { result.referenceMillivolts = Int(match.1) }
        if body.contains("LiFePO4") {
            result.chemistry = .lifepo4
        } else if body.contains(#/\bAGM\b/#) {
            result.chemistry = .agm
        } else if body.contains("lead-acid") {
            result.chemistry = .leadAcid
        }
        if let match = body.firstMatch(of: #/SoC\s+(\d+)\s*%/#) { result.stateOfCharge = Int(match.1) }
        if let match = body.firstMatch(of: #/die\s+(-?\d+(?:\.\d+)?)\s*C\b/#) { result.temperature = Double(match.1) }
        if body.contains(#/\bRUNNING\b/#) {
            result.isRunning = true
        } else if body.contains(#/\b(?:parked|on charger)\b/#) {
            result.isRunning = false
        }
        result.isCharging = body.contains(#/\bcharging\b/#)
        result.isLow = body.contains(#/\bLOW\b/#)
        result.isCold = body.contains(#/\bCOLD\b/#)
        result.isOvervoltage = body.contains(#/\bOVERVOLTAGE\b/#)
        return result
    }

    // "  t   120 ms   9.612 V"
    private static func crankSample(_ message: String) -> CrankSample? {
        guard let match = message.firstMatch(of: #/^\s*t\s+(-?\d+)\s*ms\s+(\d+(?:\.\d+)?)\s*V\s*$/#),
              let ms = Int(match.1), let voltage = Double(match.2) else { return nil }
        return CrankSample(milliseconds: ms, voltage: voltage)
    }

    // "crank: before 12.650 V, minimum 9.479 V at 35 ms, below 11.650 V for 870 ms,
    //  after 3 s 12.410 V, 0 late samples -> good"
    private static func crankSummary(_ message: String) -> CrankSummary? {
        guard message.hasPrefix("crank:"),
              let before = message.firstMatch(of: #/before\s+(\d+(?:\.\d+)?)\s*V/#).flatMap({ Double($0.1) }),
              let minimum = message.firstMatch(of: #/minimum\s+(\d+(?:\.\d+)?)\s*V(?:\s+at\s+(-?\d+)\s*ms)?/#)
        else { return nil }
        guard let minimumVoltage = Double(minimum.1) else { return nil }
        var summary = CrankSummary(before: before, minimum: minimumVoltage)
        summary.minimumAtMilliseconds = minimum.2.flatMap { Int($0) }
        if let below = message.firstMatch(of: #/below\s+(\d+(?:\.\d+)?)\s*V\s+for\s+(\d+)\s*ms/#) {
            summary.belowVoltage = Double(below.1)
            summary.belowMilliseconds = Int(below.2)
        }
        if let rating = message.firstMatch(of: #/->\s*(.+?)\s*$/#) { summary.rating = String(rating.1) }
        return summary
    }
}

/// Cuts the notification stream into lines. A notification can end in the
/// middle of a line (or of a UTF-8 character), so bytes are kept until their
/// newline arrives.
nonisolated struct MonitorLineSplitter: Sendable {
    private var buffer = Data()
    /// A line that never ends is cut here, so a broken stream cannot grow the
    /// buffer without limit.
    static let maxLineLength = 1024

    mutating func append(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(Self.text(buffer[buffer.startIndex..<newline]))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        if buffer.count > Self.maxLineLength {
            lines.append(Self.text(buffer))
            buffer.removeAll()
        }
        return lines
    }

    /// The unfinished line, if any (at the end of a session).
    mutating func flush() -> String? {
        guard !buffer.isEmpty else { return nil }
        defer { buffer.removeAll() }
        return Self.text(buffer)
    }

    /// After a disconnect the rest of the cut-off line will never arrive.
    mutating func reset() { buffer.removeAll() }

    private static func text(_ bytes: Data) -> String {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.unicodeScalars.last == "\r" { text.unicodeScalars.removeLast() }
        return text
    }
}

/// A complete crank capture: its samples and, once it arrived, the summary.
nonisolated struct CrankTrace: Equatable, Identifiable, Sendable {
    var id = UUID()
    /// When the first sample reached the phone.
    var receivedAt: Date
    var samples: [CrankSample] = []
    var summary: CrankSummary?

    var minimum: Double? { summary?.minimum ?? samples.map(\.voltage).min() }

    static func == (lhs: CrankTrace, rhs: CrankTrace) -> Bool {
        lhs.id == rhs.id && lhs.samples.count == rhs.samples.count && lhs.summary == rhs.summary
    }
}

/// Collects the crank sample lines into traces. A trace ends with its
/// summary line; if that never comes (lost connection, changed format), it
/// ends when the next capture starts or the stream is flushed.
nonisolated struct CrankTraceAssembler: Sendable {
    private(set) var current: CrankTrace?

    /// Returns a trace when `line` completes one.
    mutating func consume(_ line: MonitorLogLine, at date: Date) -> CrankTrace? {
        switch line.content {
        case .crankSample(let sample):
            var finished: CrankTrace?
            // Time runs forwards within a capture: a step back is a new one.
            if let last = current?.samples.last, sample.milliseconds <= last.milliseconds {
                finished = current
                current = nil
            }
            if current == nil { current = CrankTrace(receivedAt: date) }
            current?.samples.append(sample)
            return finished
        case .crankSummary(let summary):
            var trace = current ?? CrankTrace(receivedAt: date)
            trace.summary = summary
            current = nil
            return trace
        case .measurement, .text:
            return nil
        }
    }

    /// The unfinished trace (stream ended without a summary).
    mutating func flush() -> CrankTrace? {
        defer { current = nil }
        return current
    }
}
