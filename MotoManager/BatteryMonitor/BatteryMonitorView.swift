import Charts
import SwiftUI

enum MonitorFormat {
    static func volts(_ value: Double, digits: Int = 2) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(Formatters.displayLocale)) + " V"
    }

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().second().locale(Formatters.displayLocale))
    }

    static func dateTime(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.twoDigits).year().hour().minute().locale(Formatters.displayLocale))
    }
}

/// The battery monitor of one bike: link a board, watch its values and log,
/// record a ride, configure the board. Opened as a sheet from the Technik tab.
struct BatteryMonitorView: View {
    let motorcycle: Motorcycle

    @ObservedObject private var hub = BatteryMonitorHub.shared
    @Environment(\.dismiss) private var dismiss

    private var key: String { BatteryMonitorHub.bikeKey(motorcycleId: motorcycle.id) }
    private var bikeName: String { "\(motorcycle.make) \(motorcycle.model)" }

    var body: some View {
        NavigationStack {
            Group {
                if let connection = hub.connection(for: key, bikeName: bikeName) {
                    MonitorDashboard(connection: connection, isDemo: hub.link(for: key)?.isDemo ?? false,
                                     onRename: { hub.renameDevice(for: key, to: $0) }) {
                        hub.removeLink(for: key)
                    }
                } else {
                    MonitorPairingView { found in
                        hub.setLink(MonitorLink(peripheralId: found.id, deviceName: found.name, linkedAt: Date()),
                                    for: key)
                        hub.connection(for: key, bikeName: bikeName)?.watch()
                    }
                }
            }
            .navigationTitle("Batteriemonitor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("Schliessen")
                }
            }
        }
        // On the stack, not the dashboard: pushing the log must not disconnect.
        .onAppear { hub.connection(for: key, bikeName: bikeName)?.watch() }
        .onDisappear { hub.connection(for: key, bikeName: bikeName)?.unwatch() }
    }
}

// MARK: - Linking

/// Lists the boards in range; picking one links it to the bike.
struct MonitorPairingView: View {
    let onPick: (DiscoveredMonitor) -> Void

    @ObservedObject private var central = MonitorCentral.shared

    private var found: [DiscoveredMonitor] {
        central.discovered.sorted { $0.rssi > $1.rssi }
    }

    var body: some View {
        List {
            Section {
                Text("Wähle den Monitor dieses Motorrads. Er sendet, sobald er an der Batterie hängt; "
                    + "verbinden lässt er sich in den ersten 60 Sekunden nach dem Anschliessen und bei laufendem Motor.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if MockMonitorTransport.isOffered {
                Section("Simulation") {
                    row(DiscoveredMonitor(id: MockMonitorTransport.demoIdentifier, name: "Demo-Monitor", rssi: -50,
                                          preview: nil, lastSeen: Date()),
                        detail: "Simuliertes Gerät, ohne Bluetooth")
                    .accessibilityIdentifier("monitor.pair.demo")
                }
            }
            Section {
                if Self.isSimulator {
                    Label("Im Simulator gibt es kein Bluetooth.", systemImage: "antenna.radiowaves.left.and.right.slash")
                        .foregroundStyle(.secondary)
                } else if let blocked = central.linkState {
                    Label(blocked.label, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else if found.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Suche nach Monitoren …").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(found) { monitor in
                        row(monitor, detail: detail(monitor))
                    }
                }
            } header: {
                Text("In der Nähe")
            }
        }
        .scrollContentBackground(.hidden)
        .onAppear { if !Self.isSimulator { central.startScan() } }
        .onDisappear { central.stopScan() }
    }

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    private func detail(_ monitor: DiscoveredMonitor) -> String {
        var parts: [String] = []
        if let voltage = monitor.preview?.voltage { parts.append(MonitorFormat.volts(voltage)) }
        if let running = monitor.preview?.isRunning { parts.append(running ? "Motor läuft" : "geparkt") }
        parts.append("\(monitor.rssi) dBm")
        return parts.joined(separator: " · ")
    }

    private func row(_ monitor: DiscoveredMonitor, detail: String) -> some View {
        Button { onPick(monitor) } label: {
            HStack {
                Image(systemName: "minus.plus.batteryblock")
                    .foregroundStyle(Theme.Colors.primary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.name).foregroundStyle(.primary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Text("Verknüpfen").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.Colors.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Dashboard

struct MonitorDashboard: View {
    @ObservedObject var connection: BatteryMonitorConnection
    /// The simulated board: its values are not passed on to the server.
    var isDemo = false
    @ObservedObject private var relay = BatteryTelemetryRelay.shared
    var onRename: (String) -> Void = { _ in }
    let onUnlink: () -> Void

    @State private var showingConfig = false
    @State private var confirmingUnlink = false
    @State private var pendingDelete: MonitorSessionFile?

    private var measurement: MonitorMeasurement? { connection.digest.latest }

    var body: some View {
        List {
            connectionSection
            liveSection
            recordingSection
            if !connection.digest.traces.isEmpty { cranksSection }
            logSection
            if !isDemo { relaySection }
            deviceSection
        }
        .scrollContentBackground(.hidden)
        .sheet(isPresented: $showingConfig) {
            MonitorConfigView(client: connection.config, suggestedName: connection.bikeName, onRenamed: onRename)
                .glassSheet()
        }
        .confirmationDialog("Verknüpfung entfernen?", isPresented: $confirmingUnlink, titleVisibility: .visible) {
            Button("Entfernen", role: .destructive, action: onUnlink)
            Button("Abbrechen", role: .cancel) { }
        } message: {
            Text("Die Aufzeichnungen bleiben auf diesem Gerät.")
        }
        .alert("Aufzeichnung löschen?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { session in
            Button("Abbrechen", role: .cancel) { }
            Button("Löschen", role: .destructive) { connection.deleteSession(session) }
        } message: { session in
            Text(MonitorFormat.dateTime(session.startedAt))
        }
    }

    // MARK: Connection

    private var connectionSection: some View {
        Section {
            HStack(spacing: 10) {
                if connection.state == .searching {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(connection.state == .connected ? Color.green : Color.orange)
                }
                Text(connection.state.label)
                Spacer()
                Text(connection.deviceName).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("monitor.state")
            if let problem = connection.problem {
                Label(problem.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.accent)
            }
        }
    }

    // MARK: Live values

    private var liveSection: some View {
        Section("Aktuell") {
            if let measurement {
                VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(MonitorFormat.volts(measurement.voltage))
                            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .accessibilityIdentifier("monitor.voltage")
                        Spacer()
                        if let at = connection.digest.latestAt {
                            Text(MonitorFormat.time(at)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    StatusChips(measurement: measurement)
                }
                .padding(.vertical, 4)
                if let soc = measurement.stateOfCharge {
                    LabeledContent("Ladezustand", value: "\(soc) %")
                }
                if let temperature = measurement.temperature {
                    LabeledContent("Temperatur",
                                   value: temperature.formatted(.number.precision(.fractionLength(1))
                                       .locale(Formatters.displayLocale)) + " °C")
                }
                LabeledContent("Tiefste Startspannung",
                               value: measurement.crankMinimum.map { MonitorFormat.volts($0) } ?? "–")
                if let chemistry = measurement.chemistry {
                    LabeledContent("Batterieart", value: chemistry.label)
                }
                if connection.digest.voltages.count > 1 {
                    VoltageChart(points: connection.digest.voltages)
                        .frame(height: 120)
                        .padding(.vertical, 4)
                }
            } else {
                Text(connection.state == .connected ? "Warte auf die erste Messung …" : "Noch keine Messwerte")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Recording

    private var recordingSection: some View {
        Section {
            if connection.isRecording {
                HStack {
                    Image(systemName: "record.circle.fill").foregroundStyle(Theme.Colors.accent)
                        .symbolEffect(.pulse)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Aufzeichnung läuft")
                        Text("\(connection.recordedLineCount) Zeilen"
                            + (connection.recordingStartedAt.map { " · seit \(MonitorFormat.time($0))" } ?? ""))
                            .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    Button("Stopp") { connection.stopRecording() }
                        .buttonStyle(.bordered)
                        .tint(Theme.Colors.accent)
                        .accessibilityIdentifier("monitor.record.stop")
                }
            } else {
                Button {
                    connection.startRecording()
                } label: {
                    Label("Aufzeichnung starten", systemImage: "record.circle")
                }
                .tint(Theme.Colors.primary)
                .accessibilityIdentifier("monitor.record.start")
            }
            if let error = connection.recordingError {
                Text(error).font(.footnote).foregroundStyle(Theme.Colors.accent)
            }
            ForEach(sessions) { session in
                NavigationLink {
                    MonitorSessionView(session: session)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MonitorFormat.dateTime(session.startedAt))
                        Text(ByteCountFormatter.string(fromByteCount: Int64(session.byteCount), countStyle: .file))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button("Löschen", systemImage: "trash") { pendingDelete = session }
                        .tint(.red)
                }
            }
        } header: {
            Text("Aufzeichnung")
        } footer: {
            Text("Die Aufzeichnung läuft weiter, wenn die App im Hintergrund oder das iPhone gesperrt ist, "
                + "und nach einem Funkunterbruch. Die App dabei nicht im App-Umschalter schliessen.")
        }
    }

    /// Finished recordings; the one being written is listed once it is stopped.
    private var sessions: [MonitorSessionFile] {
        _ = connection.sessionsVersion
        let all = connection.sessions
        return connection.isRecording ? Array(all.dropFirst()) : all
    }

    // MARK: Cranks, log, device

    private var cranksSection: some View {
        Section("Startvorgänge") {
            ForEach(connection.digest.traces.reversed()) { trace in
                NavigationLink {
                    CrankTraceView(trace: trace)
                } label: {
                    CrankTraceRow(trace: trace)
                }
            }
        }
    }

    private var logSection: some View {
        Section("Protokoll") {
            ForEach(connection.lines.suffix(4)) { entry in
                Text(entry.line.message)
                    .font(.caption.monospaced())
                    .foregroundStyle(entry.line.isWarning ? AnyShapeStyle(Theme.Colors.accent) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
            }
            NavigationLink {
                MonitorLiveLogView(connection: connection)
            } label: {
                Label("Ganzes Protokoll", systemImage: "text.alignleft")
            }
            .accessibilityIdentifier("monitor.log")
        }
    }

    private var relaySection: some View {
        Section {
            Toggle("Messwerte an MotoManager senden", isOn: $relay.isEnabled)
                .onChange(of: relay.isEnabled) { BatteryMonitorHub.shared.relaySettingChanged() }
                .accessibilityIdentifier("monitor.relay")
        } header: {
            Text("Verlauf")
        } footer: {
            Text(relayStatus)
        }
    }

    private var relayStatus: String {
        guard relay.isEnabled else {
            return "Die Werte bleiben auf diesem iPhone. Der Verlauf in MotoManager füllt sich dann nur über "
                + "ein anderes Relais."
        }
        var text = "Solange die App geöffnet ist oder der Monitor verbunden ist, gehen Spannung, Ladezustand "
            + "und Zustand an deinen MotoManager-Server."
        if relay.pendingCount > 0 {
            text += " \(relay.pendingCount) Messwerte warten auf eine Verbindung."
        } else if let sent = relay.lastSentAt {
            text += " Zuletzt gesendet: \(sent.formatted(date: .abbreviated, time: .shortened))."
        }
        return text
    }

    private var deviceSection: some View {
        Section("Gerät") {
            Button {
                showingConfig = true
            } label: {
                Label("Monitor konfigurieren", systemImage: "slider.horizontal.3")
            }
            .tint(Theme.Colors.primary)
            .disabled(connection.state != .connected)
            .accessibilityIdentifier("monitor.configure")
            Button {
                confirmingUnlink = true
            } label: {
                Label("Verknüpfung entfernen", systemImage: "minus.circle")
            }
            .tint(Theme.Colors.accent)
        }
    }
}

/// Running / charging / warnings as small capsules.
private struct StatusChips: View {
    let measurement: MonitorMeasurement

    private var chips: [(String, Color)] {
        var result: [(String, Color)] = []
        if let running = measurement.isRunning {
            result.append(running ? ("Motor läuft", .green) : ("Geparkt", .secondary))
        }
        if measurement.isCharging { result.append(("Lädt", .green)) }
        if measurement.isRunning == true && !measurement.isCharging { result.append(("Lädt nicht", .orange)) }
        if measurement.isLow { result.append(("Batterie tief", .orange)) }
        if measurement.isCold { result.append(("Kalt", Theme.Colors.primary)) }
        if measurement.isOvervoltage { result.append(("Überspannung", Theme.Colors.accent)) }
        return result
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(chips, id: \.0) { chip in
                Text(chip.0)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .foregroundStyle(chip.1)
                    .background(chip.1.opacity(0.14), in: Capsule())
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("monitor.status")
    }
}

struct VoltageChart: View {
    let points: [MonitorLogDigest.VoltagePoint]

    private var domain: ClosedRange<Double> {
        let values = points.map(\.voltage)
        let low = (values.min() ?? 11) - 0.2, high = (values.max() ?? 15) + 0.2
        return low...max(high, low + 0.5)
    }

    var body: some View {
        Chart(points) { point in
            LineMark(x: .value("Zeit", point.date), y: .value("Spannung", point.voltage))
                .interpolationMethod(.monotone)
                .foregroundStyle(Theme.Colors.primary)
        }
        .chartYScale(domain: domain)
        .accessibilityLabel("Verlauf der Batteriespannung")
    }
}

// MARK: - Crank traces

struct CrankTraceRow: View {
    let trace: CrankTrace

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(MonitorFormat.time(trace.receivedAt))
                if let rating = trace.summary?.rating {
                    Text(rating).font(.footnote).foregroundStyle(.secondary)
                } else if trace.summary == nil {
                    Text("unvollständig").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let minimum = trace.minimum {
                Text(MonitorFormat.volts(minimum, digits: 3)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}

struct CrankTraceView: View {
    let trace: CrankTrace

    var body: some View {
        List {
            if !trace.samples.isEmpty {
                Section {
                    Chart {
                        ForEach(trace.samples, id: \.milliseconds) { sample in
                            LineMark(x: .value("ms", sample.milliseconds), y: .value("V", sample.voltage))
                                .foregroundStyle(Theme.Colors.primary)
                        }
                        if let minimum = trace.minimum {
                            RuleMark(y: .value("Minimum", minimum))
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                                .foregroundStyle(Theme.Colors.accent)
                        }
                    }
                    .chartXAxisLabel("ms seit Auslösung")
                    .chartYAxisLabel("V")
                    .chartYScale(domain: .automatic(includesZero: false))
                    .chartXScale(domain: (trace.samples.first?.milliseconds ?? 0)...(trace.samples.last?.milliseconds ?? 1))
                    .frame(height: 240)
                    .padding(.vertical, 4)
                    .accessibilityLabel("Spannungsverlauf beim Starten")
                }
            }
            Section("Auswertung des Monitors") {
                if let summary = trace.summary {
                    LabeledContent("Vor dem Start", value: MonitorFormat.volts(summary.before, digits: 3))
                    LabeledContent("Minimum", value: MonitorFormat.volts(summary.minimum, digits: 3)
                        + (summary.minimumAtMilliseconds.map { " bei \($0) ms" } ?? ""))
                    if let below = summary.belowVoltage, let duration = summary.belowMilliseconds {
                        LabeledContent("Unter \(MonitorFormat.volts(below, digits: 2))", value: "\(duration) ms")
                    }
                    if let rating = summary.rating { LabeledContent("Bewertung", value: rating) }
                } else {
                    Text("Die Zusammenfassung fehlt (Verbindung unterbrochen oder unbekanntes Format).")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Messpunkte", value: "\(trace.samples.count)")
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("Start \(MonitorFormat.time(trace.receivedAt))")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Log

struct MonitorLogRow: Identifiable, Equatable {
    let id: Int
    let date: Date
    let text: String
    var isWarning = false
    /// A note of the app, not a line of the board.
    var isNote = false
}

/// Monospaced log, newest at the bottom, following new lines while at the end.
struct MonitorLogList: View {
    let rows: [MonitorLogRow]
    var follows = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(MonitorFormat.time(row.date))
                                .foregroundStyle(.tertiary)
                            Text(row.text)
                                .foregroundStyle(row.isWarning ? AnyShapeStyle(Theme.Colors.accent)
                                                 : row.isNote ? AnyShapeStyle(Theme.Colors.primary)
                                                 : AnyShapeStyle(.primary))
                                .textSelection(.enabled)
                        }
                        .font(.caption2.monospaced())
                        .id(row.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.pageH)
                .padding(.vertical, Theme.Spacing.s)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: rows.last?.id) { _, last in
                if follows, let last { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }
}

struct MonitorLiveLogView: View {
    @ObservedObject var connection: BatteryMonitorConnection
    @State private var follows = true

    var body: some View {
        MonitorLogList(rows: connection.lines.map {
            MonitorLogRow(id: $0.id, date: $0.date, text: $0.line.message, isWarning: $0.line.isWarning)
        }, follows: follows)
        .overlay {
            if connection.lines.isEmpty {
                ContentUnavailableView("Noch keine Zeilen", systemImage: "text.alignleft",
                                       description: Text(connection.state.label))
            }
        }
        .navigationTitle("Protokoll")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Toggle("Neuen Zeilen folgen", isOn: $follows)
                    Button("Anzeige leeren", systemImage: "trash") { connection.clearLog() }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Optionen")
            }
        }
    }
}

// MARK: - Recorded session

/// A finished recording: what it adds up to, its crank captures, the full
/// log, and the file to share.
struct MonitorSessionView: View {
    let session: MonitorSessionFile

    @State private var recorded: RecordedSession?
    @State private var failed = false

    var body: some View {
        List {
            if let recorded {
                Section("Übersicht") {
                    if let first = recorded.digest.firstAt, let last = recorded.digest.lastAt {
                        LabeledContent("Dauer", value: Duration.seconds(last.timeIntervalSince(first))
                            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                    }
                    LabeledContent("Messungen", value: "\(recorded.digest.measurementCount)")
                    if let low = recorded.digest.minimumVoltage, let high = recorded.digest.maximumVoltage {
                        LabeledContent("Spannung", value: "\(MonitorFormat.volts(low)) – \(MonitorFormat.volts(high))")
                    }
                    LabeledContent("Funkunterbrüche", value: "\(recorded.disconnects)")
                    if recorded.digest.voltages.count > 1 {
                        VoltageChart(points: recorded.digest.voltages)
                            .frame(height: 140)
                            .padding(.vertical, 4)
                    }
                }
                if !recorded.digest.traces.isEmpty {
                    Section("Startvorgänge") {
                        ForEach(recorded.digest.traces) { trace in
                            NavigationLink {
                                CrankTraceView(trace: trace)
                            } label: {
                                CrankTraceRow(trace: trace)
                            }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        MonitorLogList(rows: recorded.rows.map {
                            MonitorLogRow(id: $0.id, date: $0.date, text: $0.line?.message ?? $0.text,
                                          isWarning: $0.line?.isWarning ?? false, isNote: $0.line == nil)
                        })
                        .navigationTitle("Protokoll")
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("\(recorded.rows.count) Zeilen", systemImage: "text.alignleft")
                    }
                    ShareLink(item: session.url) {
                        Label("Datei teilen", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("monitor.session.share")
                }
            } else if failed {
                Text("Die Aufzeichnung konnte nicht gelesen werden.").foregroundStyle(.secondary)
                ShareLink(item: session.url) { Label("Datei teilen", systemImage: "square.and.arrow.up") }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Lese Aufzeichnung …").foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(MonitorFormat.dateTime(session.startedAt))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: session.url)
            }
        }
        .task {
            let url = session.url
            // A ride of a few hours is some megabytes of text: parse off the main thread.
            recorded = await Task.detached { try? RecordedSession(contentsOf: url) }.value
            failed = recorded == nil
        }
    }
}
