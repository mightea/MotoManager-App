import Foundation

// A recorded session is a plain text file, one log line per row, each with
// the phone's time in front:
//
//   # moto-monitor log
//   # bike: BMW R 100/7
//   # started: 2026-12-13T14:03:22.123+0100
//   2026-12-13T14:03:24.431+0100<TAB>[00:00:12.345,000] <inf> moto: #  11  14.204 V …
//   2026-12-13T14:07:02.118+0100<TAB>## disconnected
//
// Rows starting with "#" are the header; a "## …" message is an event the
// app noted (connection lost and found, recording resumed). The board's
// lines are stored as received, so a newer parser can read old recordings.

nonisolated enum MonitorSessionFormat {
    static let eventPrefix = "## "

    private static var style: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)
    }

    static func stamp(_ date: Date) -> String { date.formatted(style) }

    static func row(_ text: String, at date: Date) -> String { "\(stamp(date))\t\(text)\n" }

    /// Splits a row into its time and text; `nil` for header and broken rows.
    static func parseRow(_ row: Substring) -> (date: Date, text: String)? {
        guard !row.hasPrefix("#"), let tab = row.firstIndex(of: "\t"),
              let date = try? Date(String(row[..<tab]), strategy: style) else { return nil }
        return (date, String(row[row.index(after: tab)...]))
    }

    static func fileName(bikeName: String, startedAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let bike = bikeName.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        return "moto-monitor_\(bike.isEmpty ? "bike" : bike)_\(formatter.string(from: startedAt)).log"
    }
}

/// Appends the log to a file as it arrives. Every row is written at once, so
/// a session that ends without warning (app killed in the pocket) keeps
/// everything up to that moment.
@MainActor
final class MonitorSessionRecorder {
    let url: URL
    private(set) var lineCount = 0
    private var handle: FileHandle?

    /// Starts a new file in `directory`.
    init(directory: URL, bikeName: String, deviceName: String, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent(MonitorSessionFormat.fileName(bikeName: bikeName, startedAt: now))
        let header = """
            # moto-monitor log
            # bike: \(bikeName)
            # device: \(deviceName)
            # started: \(MonitorSessionFormat.stamp(now))
            # format: <phone time, ISO 8601><TAB><line as received>; "## …" are notes of the app

            """
        // Recording goes on while the phone is locked in a pocket: the file
        // must stay writable then.
        guard FileManager.default.createFile(
            atPath: url.path, contents: Data(header.utf8),
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        ) else { throw CocoaError(.fileWriteUnknown) }
        try open()
    }

    /// Continues an existing file (the app was relaunched during a recording).
    init(resuming url: URL) throws {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        try open()
    }

    private func open() throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        self.handle = handle
    }

    /// One line of the board's log.
    func write(line: String, at date: Date = Date()) {
        append(MonitorSessionFormat.row(line, at: date))
        lineCount += 1
    }

    /// A note of the app ("connected", "disconnected", …).
    func mark(_ event: String, at date: Date = Date()) {
        append(MonitorSessionFormat.row(MonitorSessionFormat.eventPrefix + event, at: date))
    }

    private func append(_ row: String) {
        do {
            try handle?.write(contentsOf: Data(row.utf8))
        } catch {
            AppLog.error("Monitor recording write failed: \(error.localizedDescription)")
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

/// A recording on disk.
nonisolated struct MonitorSessionFile: Identifiable, Hashable, Sendable {
    let url: URL
    let startedAt: Date
    let byteCount: Int

    var id: URL { url }

    /// Newest first.
    static func list(in directory: URL) -> [MonitorSessionFile] {
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.filter { $0.pathExtension == "log" }.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return MonitorSessionFile(url: url, startedAt: values?.creationDate ?? .distantPast,
                                      byteCount: values?.fileSize ?? 0)
        }
        .sorted { $0.startedAt > $1.startedAt }
    }
}

/// What a stretch of log adds up to: the latest values, the voltage curve and
/// the crank captures. Fed line by line, live and when a recording is opened.
nonisolated struct MonitorLogDigest: Sendable {
    struct VoltagePoint: Equatable, Identifiable, Sendable {
        var date: Date
        var voltage: Double
        var id: Date { date }
    }

    private(set) var latest: MonitorMeasurement?
    private(set) var latestAt: Date?
    private(set) var voltages: [VoltagePoint] = []
    private(set) var traces: [CrankTrace] = []
    private(set) var measurementCount = 0
    private(set) var firstAt: Date?
    private(set) var lastAt: Date?
    private var assembler = CrankTraceAssembler()
    /// The last trace is a crank whose attempt line is still to come.
    private var awaitsAttempt = false

    /// Oldest points are dropped beyond this (live view); `nil` keeps all.
    var voltageLimit: Int?

    init(voltageLimit: Int? = nil) { self.voltageLimit = voltageLimit }

    var minimumVoltage: Double? { voltages.map(\.voltage).min() }
    var maximumVoltage: Double? { voltages.map(\.voltage).max() }

    mutating func consume(_ line: MonitorLogLine, at date: Date) {
        if firstAt == nil { firstAt = date }
        lastAt = date
        if case .measurement(let measurement) = line.content {
            latest = measurement
            latestAt = date
            measurementCount += 1
            voltages.append(VoltagePoint(date: date, voltage: measurement.voltage))
            if let voltageLimit, voltages.count > voltageLimit {
                voltages.removeFirst(voltages.count - voltageLimit)
            }
        }
        switch line.content {
        case .crankAttempt(let attempt):
            if awaitsAttempt { traces[traces.count - 1].attempt = attempt }
            awaitsAttempt = false
        case .crankSeries(let series):
            close(series)
        default:
            if let trace = assembler.consume(line, at: date) {
                traces.append(trace)
                awaitsAttempt = trace.summary != nil && trace.isCrank
            }
        }
    }

    /// Gives the attempts of the series its result. The board can report a
    /// series again if the engine died and was cranked once more: then the
    /// earlier attempts get the new report too.
    private mutating func close(_ series: CrankSeries) {
        var previous = series.attempts + 1
        for index in traces.indices.reversed() {
            guard let attempt = traces[index].attempt else { continue }
            // The numbers rise within a series and all name the same first
            // voltage. Anything else is an older series, which can lack a result.
            guard attempt.number < previous, attempt.firstVoltage == series.firstVoltage else { break }
            if attempt.number == series.attempts {
                // The last attempt decided it.
                traces[index].attempt?.outcome = series.started ? .started : .notStarted
            }
            traces[index].series = series
            previous = attempt.number
        }
    }

    /// The stream stopped: a capture without its summary still counts.
    mutating func endOfStream() {
        awaitsAttempt = false
        if let trace = assembler.flush() { traces.append(trace) }
    }
}

/// A recording read back from its file.
nonisolated struct RecordedSession: Sendable {
    struct Row: Identifiable, Sendable {
        let id: Int
        let date: Date
        /// `nil` for a note of the app.
        let line: MonitorLogLine?
        let text: String
    }

    var header: [String] = []
    var rows: [Row] = []
    var digest = MonitorLogDigest()
    /// How often the connection dropped during the recording.
    var disconnects = 0

    init(contentsOf url: URL) throws {
        self.init(text: try String(contentsOf: url, encoding: .utf8))
    }

    init(text: String) {
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("#") {
                header.append(String(raw))
                continue
            }
            guard let (date, body) = MonitorSessionFormat.parseRow(raw) else { continue }
            if body.hasPrefix(MonitorSessionFormat.eventPrefix) {
                let event = String(body.dropFirst(MonitorSessionFormat.eventPrefix.count))
                if event.hasPrefix("disconnected") {
                    disconnects += 1
                    digest.endOfStream()
                }
                rows.append(Row(id: rows.count, date: date, line: nil, text: event))
            } else {
                let line = MonitorLogParser.parse(body)
                digest.consume(line, at: date)
                rows.append(Row(id: rows.count, date: date, line: line, text: line.raw))
            }
        }
        digest.endOfStream()
    }
}
