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

/// The battery monitor of one bike: live values while its board is connected,
/// the server's history otherwise. Configuration, recordings and the log are
/// one level down, in `MonitorSettingsView`. Opened as a sheet from the
/// Technik tab.
struct BatteryMonitorView: View {
    let motorcycle: Motorcycle
    /// The server has values of this bike, so there is something to show
    /// without a board linked on this iPhone.
    let serverHasValues: Bool

    @StateObject private var history: BatteryHistoryModel
    @State private var isPairing = false
    @ObservedObject private var hub = BatteryMonitorHub.shared
    @Environment(\.dismiss) private var dismiss

    init(motorcycle: Motorcycle, serverHasValues: Bool) {
        self.motorcycle = motorcycle
        self.serverHasValues = serverHasValues
        _history = StateObject(wrappedValue: BatteryHistoryModel(motorcycleId: motorcycle.id))
    }

    private var key: String { BatteryMonitorHub.bikeKey(motorcycleId: motorcycle.id) }
    private var bikeName: String { "\(motorcycle.make) \(motorcycle.model)" }

    var body: some View {
        NavigationStack {
            Group {
                if let connection = hub.connection(for: key, bikeName: bikeName) {
                    MonitorDashboard(connection: connection, history: history, heard: hub.latest[key],
                                     isDemo: hub.link(for: key)?.isDemo ?? false,
                                     onRename: { hub.renameDevice(for: key, to: $0) }) {
                        hub.removeLink(for: key)
                    }
                } else if serverHasValues {
                    UnlinkedBatteryView(history: history) { isPairing = true }
                } else {
                    MonitorPairingView(onPick: pick)
                }
            }
            .navigationTitle("Batteriemonitor")
            .navigationBarTitleDisplayMode(.inline)
            // Here, not on the unlinked view: that one is gone once a board is
            // picked, and the page would stay on top of the live values.
            .navigationDestination(isPresented: $isPairing) {
                MonitorPairingView(onPick: pick)
                    .navigationTitle("Monitor verbinden")
                    .navigationBarTitleDisplayMode(.inline)
            }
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
        // Also starts over when the connection comes or goes, so the history
        // has what was just measured.
        .task(id: HistoryRequest(days: history.days, isConnected: hub.connectedKeys.contains(key))) {
            await history.keepCurrent()
        }
    }

    private struct HistoryRequest: Equatable {
        var days: Int
        var isConnected: Bool
    }

    private func pick(_ found: DiscoveredMonitor) {
        hub.setLink(MonitorLink(peripheralId: found.id, deviceName: found.name, linkedAt: Date()), for: key)
        hub.connection(for: key, bikeName: bikeName)?.watch()
        isPairing = false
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

/// Whether the values on screen come straight from the board.
struct MonitorConnectionRow: View {
    /// `nil`: no board is linked on this iPhone.
    let state: MonitorLinkState?
    var deviceName: String?

    private var isConnected: Bool { state == .connected }

    private var detail: String {
        switch state {
        case nil: "Kein Monitor auf diesem iPhone verknüpft"
        case .connected: "Live-Daten vom Monitor"
        case .idle: "Anzeige aus dem Verlauf"
        case .searching: "Suche Monitor … Anzeige aus dem Verlauf"
        case .some(let blocked): blocked.label
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isConnected ? "antenna.radiowaves.left.and.right"
                  : "antenna.radiowaves.left.and.right.slash")
                .foregroundStyle(isConnected ? Color.green : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(isConnected ? "Verbunden" : "Nicht verbunden").fontWeight(.semibold)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if let deviceName {
                Text(deviceName).font(.footnote).foregroundStyle(.secondary)
            }
            if state == .searching { ProgressView().controlSize(.small) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("monitor.state")
    }
}

/// The battery of a bike without a board linked on this iPhone: what other
/// relays reported to the server.
struct UnlinkedBatteryView: View {
    @ObservedObject var history: BatteryHistoryModel
    let onPair: () -> Void

    var body: some View {
        List {
            Section {
                MonitorConnectionRow(state: nil)
                Button(action: onPair) {
                    Label("Monitor verbinden", systemImage: "minus.plus.batteryblock")
                }
                .tint(Theme.Colors.primary)
                .accessibilityIdentifier("monitor.pair")
            }
            LastValuesSection(heard: nil, history: history)
            BatteryHistorySections(history: history)
        }
        .scrollContentBackground(.hidden)
    }
}

struct MonitorDashboard: View {
    @ObservedObject var connection: BatteryMonitorConnection
    @ObservedObject var history: BatteryHistoryModel
    @ObservedObject private var catalog = MonitorFirmwareCatalog.shared
    /// The last values this iPhone heard, connected or from a broadcast.
    var heard: BatterySnapshot?
    /// The simulated board: its values are not passed on to the server.
    var isDemo = false
    var onRename: (String) -> Void = { _ in }
    let onUnlink: () -> Void

    init(connection: BatteryMonitorConnection, history: BatteryHistoryModel, heard: BatterySnapshot? = nil,
         isDemo: Bool = false, onRename: @escaping (String) -> Void = { _ in }, onUnlink: @escaping () -> Void) {
        self.connection = connection
        self.history = history
        self.heard = heard
        self.isDemo = isDemo
        self.onRename = onRename
        self.onUnlink = onUnlink
    }

    var body: some View {
        List {
            connectionSection
            if let update = catalog.update(for: connection.firmware) { updateSection(update) }
            if let measurement = connection.liveMeasurement {
                liveSection(measurement)
            } else {
                LastValuesSection(heard: heard, history: history)
            }
            if !connection.digest.traces.isEmpty { cranksSection }
            BatteryHistorySections(history: history)
            Section {
                NavigationLink {
                    MonitorSettingsView(connection: connection, isDemo: isDemo, onRename: onRename, onUnlink: onUnlink)
                } label: {
                    Label("Einstellungen und Diagnose", systemImage: "gearshape")
                }
                .accessibilityIdentifier("monitor.settings")
            }
        }
        .scrollContentBackground(.hidden)
        .task(id: connection.firmware) { try? await catalog.refresh(for: connection.firmware) }
    }

    private func updateSection(_ update: ServerFirmware) -> some View {
        Section {
            NavigationLink {
                MonitorFirmwareView(connection: connection)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Theme.Colors.primary, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Firmware \(update.version) verfügbar").fontWeight(.semibold)
                        if let running = connection.firmware?.version {
                            Text("Installiert ist \(running)").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            .accessibilityIdentifier("monitor.firmwareUpdate")
        }
    }

    // MARK: Connection

    private var connectionSection: some View {
        Section {
            MonitorConnectionRow(state: connection.state, deviceName: connection.deviceName)
            if let problem = connection.problem {
                Label(problem.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.Colors.accent)
            }
        }
    }

    // MARK: Live values

    private func liveSection(_ measurement: MonitorMeasurement) -> some View {
        Section("Live") {
            BatteryValues(voltage: measurement.voltage,
                          stamp: connection.digest.latestAt.map { MonitorFormat.time($0) } ?? "",
                          chips: BatteryChip.chips(measurement), stateOfCharge: measurement.stateOfCharge,
                          temperature: measurement.temperature, crankMinimum: measurement.crankMinimum,
                          chemistry: measurement.chemistry ?? history.chemistry)
            if let chemistry = measurement.chemistry {
                LabeledContent("Batterieart", value: chemistry.label)
            }
            if connection.digest.voltages.count > 1 {
                VoltageChart(points: connection.digest.voltages)
                    .frame(height: 120)
                    .padding(.vertical, 4)
            }
        }
    }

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
}

// MARK: - Settings and diagnostics

/// What a rider does not need day to day: passing values on, the board's
/// configuration and firmware, and recordings.
struct MonitorSettingsView: View {
    @ObservedObject var connection: BatteryMonitorConnection
    var isDemo = false
    @ObservedObject private var relay = BatteryTelemetryRelay.shared
    @ObservedObject private var catalog = MonitorFirmwareCatalog.shared
    var onRename: (String) -> Void = { _ in }
    let onUnlink: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingConfig = false
    @State private var confirmingUnlink = false
    @State private var pendingDelete: MonitorSessionFile?

    var body: some View {
        List {
            if !isDemo { relaySection }
            deviceSection
            recordingSection
            Section {
                Button {
                    confirmingUnlink = true
                } label: {
                    Label("Verknüpfung entfernen", systemImage: "minus.circle")
                }
                .tint(Theme.Colors.accent)
                .accessibilityIdentifier("monitor.unlink")
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("Einstellungen")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingConfig) {
            MonitorConfigView(client: connection.config, suggestedName: connection.bikeName, onRenamed: onRename)
                .glassSheet()
        }
        .confirmationDialog("Verknüpfung entfernen?", isPresented: $confirmingUnlink, titleVisibility: .visible) {
            Button("Entfernen", role: .destructive) {
                onUnlink()
                dismiss()
            }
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

    private var relaySection: some View {
        Section {
            Toggle("Messwerte an MotoManager senden", isOn: $relay.isEnabled)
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
            + "und Zustand an deinen MotoManager-Server, dazu die Firmware-Version des Monitors."
        if relay.pendingCount > 0 {
            text += " \(relay.pendingCount) Messwerte warten auf eine Verbindung."
        } else if let sent = relay.lastSentAt {
            text += " Zuletzt gesendet: \(sent.formatted(date: .abbreviated, time: .shortened))."
        }
        return text
    }

    private var deviceSection: some View {
        Section {
            Button {
                showingConfig = true
            } label: {
                Label("Monitor konfigurieren", systemImage: "slider.horizontal.3")
            }
            .tint(Theme.Colors.primary)
            .disabled(connection.state != .connected)
            .accessibilityIdentifier("monitor.configure")
            NavigationLink {
                MonitorFirmwareView(connection: connection)
            } label: {
                HStack {
                    Label("Firmware", systemImage: "cpu")
                    Spacer()
                    if let update = catalog.update(for: connection.firmware) {
                        FirmwareUpdateBadge(text: "Update \(update.version)")
                    } else if let running = connection.firmware?.version {
                        Text(running).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .accessibilityIdentifier("monitor.firmware")
        } header: {
            Text("Gerät")
        } footer: {
            Text("Der Monitor ist ab Werk richtig eingestellt. Ändern lässt er sich nur, solange er verbunden ist: "
                + "in den ersten 60 Sekunden nach dem Anschliessen und bei laufendem Motor.")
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
}

/// Running / charging / warnings as small capsules, in the words and colours
/// of the Technik row (`BatteryStatus`).
struct BatteryChip: Equatable {
    let label: String
    let tone: BatteryStatus.Tone

    static func chips(_ snapshot: BatterySnapshot, now: Date = Date()) -> [BatteryChip] {
        // An old reading says nothing about the bike now.
        if now.timeIntervalSince(snapshot.recordedAt) > BatteryStatus.staleAfter {
            return [BatteryChip(label: "Kein Signal", tone: .neutral)]
        }
        var result: [BatteryChip] = []
        let state = BatteryState(isRunning: snapshot.isRunning, isCharging: snapshot.isCharging)
        if state != .parked || snapshot.isRunning != nil {
            result.append(BatteryChip(label: state.label, tone: state == .parked ? .neutral : .good))
        }
        if snapshot.isRunning == true {
            if snapshot.isCharging == true {
                result.append(BatteryChip(label: "Lädt", tone: .good))
            } else if snapshot.isCharging == false {
                result.append(BatteryChip(label: "Lädt nicht", tone: .warning))
            }
        }
        if snapshot.isOvervoltage == true { result.append(BatteryChip(label: "Überspannung", tone: .bad)) }
        if snapshot.isLow == true { result.append(BatteryChip(label: "Batterie schwach", tone: .bad)) }
        if snapshot.isCold == true { result.append(BatteryChip(label: "Kalt und entladen", tone: .warning)) }
        // The remaining hint of the row, when it is what the row says.
        let status = BatteryStatus(snapshot, now: now)
        if status.tone == .warning, !result.contains(where: { $0.label == status.label }) {
            result.append(BatteryChip(label: status.label, tone: status.tone))
        }
        return result
    }

    /// What a connected board says right now.
    static func chips(_ measurement: MonitorMeasurement) -> [BatteryChip] {
        let now = Date()
        var snapshot = BatterySnapshot(recordedAt: now, voltage: measurement.voltage)
        snapshot.stateOfCharge = measurement.stateOfCharge
        snapshot.isRunning = measurement.isRunning
        snapshot.isCharging = measurement.isCharging
        snapshot.isLow = measurement.isLow
        snapshot.isCold = measurement.isCold
        snapshot.isOvervoltage = measurement.isOvervoltage
        return chips(snapshot, now: now)
    }
}

/// The rows of one set of values, live or past.
struct BatteryValues: View {
    let voltage: Double
    /// When it was measured.
    let stamp: String
    let chips: [BatteryChip]
    let stateOfCharge: Int?
    let temperature: Double?
    let crankMinimum: Double?
    /// `nil` when unknown: rated like lead-acid.
    let chemistry: MonitorChemistry?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(MonitorFormat.volts(voltage))
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.numericText())
                    .accessibilityIdentifier("monitor.voltage")
                Spacer()
                Text(stamp).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            if !chips.isEmpty { StatusChips(chips: chips) }
        }
        .padding(.vertical, 4)
        if let stateOfCharge {
            LabeledContent("Ladezustand", value: "\(stateOfCharge) %")
        }
        if let temperature {
            LabeledContent("Temperatur",
                           value: temperature.formatted(.number.precision(.fractionLength(1))
                               .locale(Formatters.displayLocale)) + " °C")
        }
        LabeledContent("Tiefste Startspannung") {
            VStack(alignment: .trailing, spacing: 2) {
                Text(crankMinimum.map { MonitorFormat.volts($0) } ?? "–")
                if let rating = CrankRating(voltage: crankMinimum, chemistry: chemistry) {
                    Text(rating.label).font(.footnote.weight(.semibold)).foregroundStyle(rating.tone.color)
                }
            }
        }
    }
}

private struct StatusChips: View {
    let chips: [BatteryChip]

    var body: some View {
        // Below each other where they do not fit: large text, several warnings.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { capsules }
            VStack(alignment: .leading, spacing: 6) { capsules }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("monitor.status")
    }

    private var capsules: some View {
        ForEach(chips, id: \.label) { chip in
            Text(chip.label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundStyle(chip.tone.color)
                .background(chip.tone.color.opacity(0.14), in: Capsule())
        }
    }
}

struct VoltageChart: View {
    let points: [MonitorLogDigest.VoltagePoint]

    private var ticks: [Double] {
        let values = points.map(\.voltage)
        return BatteryHistoryScale.voltageTicks(min: values.min() ?? 12, max: values.max() ?? 13)
    }

    var body: some View {
        Chart(points) { point in
            LineMark(x: .value("Zeit", point.date), y: .value("Spannung", point.voltage))
                .interpolationMethod(.monotone)
                .foregroundStyle(Theme.Colors.primary)
        }
        .voltageAxis(ticks)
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
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer()
            if let voltage = trace.crankVoltage {
                Text(MonitorFormat.volts(voltage, digits: 3)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String? {
        guard let summary = trace.summary else { return "unvollständig" }
        let rating = summary.rating.map { CrankRating.label(boardText: $0) }
        guard let attempt = trace.attempt else { return rating }
        // The board rates the battery on the first attempt only.
        return [attempt.number > 1 ? "\(attempt.number). Versuch" : nil, attempt.outcome.label,
                attempt.ratesBattery ? rating : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

extension CrankAttempt.Outcome {
    var label: String {
        switch self {
        case .started: "Motor gestartet"
        case .notStarted: "nicht angesprungen"
        case .unclear: "Ergebnis offen"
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
                    if let longer = summary.watchedLongerMilliseconds {
                        LabeledContent("Anlasser länger betätigt", value: "\(longer) ms")
                    }
                    if trace.attempt == nil, let voltage = summary.crankVoltage {
                        LabeledContent("Startspannung", value: MonitorFormat.volts(voltage, digits: 3))
                    }
                    if let rating = summary.rating {
                        LabeledContent(trace.attempt.map { !$0.ratesBattery } ?? false ? "Bewertung (1. Versuch)" : "Bewertung",
                                       value: CrankRating.label(boardText: rating))
                    }
                } else {
                    Text("Die Zusammenfassung fehlt (Verbindung unterbrochen oder unbekanntes Format).")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Messpunkte", value: "\(trace.samples.count)")
            }
            if let attempt = trace.attempt {
                Section("\(attempt.number). Versuch") {
                    LabeledContent("Ergebnis", value: attempt.outcome.label)
                    LabeledContent("Startspannung", value: MonitorFormat.volts(attempt.crankVoltage, digits: 3))
                    LabeledContent("Anlasser", value: "\(attempt.starterMilliseconds) ms")
                }
            }
            if let series = trace.series, series.attempts > 1 {
                Section {
                    LabeledContent("Ergebnis", value: series.started ? "Motor gestartet" : "nicht angesprungen")
                    LabeledContent("Versuche", value: "\(series.attempts)")
                    LabeledContent("Anlasser insgesamt", value: "\(series.starterMilliseconds) ms")
                    LabeledContent("Erster Versuch", value: MonitorFormat.volts(series.firstVoltage, digits: 3))
                    LabeledContent("Tiefste Startspannung", value: MonitorFormat.volts(series.lowestVoltage, digits: 3))
                } header: {
                    Text("Startserie")
                } footer: {
                    Text("Die Batterie wird nach dem ersten Versuch bewertet, weil jeder weitere sie zusätzlich entlädt.")
                }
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
