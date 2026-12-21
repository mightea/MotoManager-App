import SwiftUI

/// Firmware update of a board. The server lists the images for the board's
/// hardware; the app downloads one and loads it over Bluetooth. Reached from
/// the monitor's settings.
struct MonitorFirmwareView: View {
    @ObservedObject var connection: BatteryMonitorConnection
    @StateObject private var updater: MonitorFirmwareUpdater

    /// What the server offers; `nil` until asked.
    @State private var offered: [ServerFirmware]?
    @State private var offerError: String?
    @State private var chosen: ServerFirmware?
    @State private var downloading: Int?

    init(connection: BatteryMonitorConnection) {
        self.connection = connection
        _updater = StateObject(wrappedValue: MonitorFirmwareUpdater(transport: connection.transport))
    }

    private var isConnected: Bool { connection.state == .connected }
    private var isBusy: Bool { updater.phase.isBusy || downloading != nil }
    private var running: String? { updater.slots.first(where: \.isActive)?.version }

    var body: some View {
        List {
            boardSection
            if updater.isSupported != false {
                offerSection
                if updater.phase != .idle { progressSection }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("Firmware")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isBusy)
        .interactiveDismissDisabled(isBusy)
        .task(id: isConnected) {
            guard isConnected, !updater.phase.isBusy else { return }
            await updater.load()
            if offered == nil { await loadOffer() }
        }
        .confirmationDialog(
            "Firmware \(chosen?.version ?? "") installieren?",
            isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
            titleVisibility: .visible,
            presenting: chosen
        ) { firmware in
            Button("Installieren") { install(firmware) }
            Button("Abbrechen", role: .cancel) { }
        } message: { _ in
            Text("Der Monitor startet neu. Bleib in der Nähe und lass die App geöffnet, bis die neue Firmware "
                + "bestätigt ist.")
        }
    }

    // MARK: Board

    private var boardSection: some View {
        Section {
            if !isConnected && !updater.phase.isBusy {
                Label("Der Monitor ist nicht verbunden. Verbinden lässt er sich in den ersten 60 Sekunden nach "
                    + "dem Anschliessen und bei laufendem Motor.", systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if updater.isSupported == false {
                Label(MonitorError.updateUnavailable.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("firmware.unsupported")
            } else if updater.slots.isEmpty {
                if let error = updater.loadError {
                    Text(error).font(.subheadline).foregroundStyle(Theme.Colors.accent)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Lese Firmware …").foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(updater.slots.filter(\.isActive)) { slot in
                LabeledContent {
                    Text(slot.version).monospacedDigit()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Installiert")
                        if !slot.isConfirmed {
                            Text("im Test, noch nicht bestätigt").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("firmware.running")
            }
        } header: {
            Text(connection.deviceName)
        }
    }

    // MARK: Offer

    @ViewBuilder
    private var offerSection: some View {
        Section {
            if let offerError {
                Text(offerError).font(.subheadline).foregroundStyle(Theme.Colors.accent)
                Button("Erneut versuchen") { Task { await loadOffer() } }
                    .tint(Theme.Colors.primary)
            } else if let offered {
                if offered.isEmpty {
                    Text("Der Server hat keine Firmware für diesen Monitor.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if let running, let newest = offered.first, !FirmwareVersion.isNewer(newest.version, than: running) {
                    Label("Der Monitor ist auf dem neuesten Stand.", systemImage: "checkmark.circle")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("firmware.current")
                }
                ForEach(offered) { firmware in
                    row(firmware)
                }
            } else if isConnected {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Suche Firmware …").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Verfügbar")
        } footer: {
            Text("Die neue Firmware startet zuerst zur Probe. Meldet sich der Monitor danach nicht, oder wird sie "
                + "nicht bestätigt, startet er beim nächsten Einschalten wieder mit der bisherigen.")
        }
    }

    private func row(_ firmware: ServerFirmware) -> some View {
        let isRunning = running.map { FirmwareVersion.isSame($0, firmware.version) } ?? false
        let isNewer = running.map { FirmwareVersion.isNewer(firmware.version, than: $0) } ?? false
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Version \(firmware.version)").monospacedDigit()
                if let notes = firmware.notes, !notes.isEmpty {
                    Text(notes).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if downloading == firmware.id {
                ProgressView()
            } else if isRunning {
                Text("Installiert").font(.footnote).foregroundStyle(.secondary)
            } else {
                Button(isNewer ? "Aktualisieren" : "Installieren") { chosen = firmware }
                    .buttonStyle(.bordered)
                    .tint(isNewer ? Theme.Colors.primary : .secondary)
                    .disabled(isBusy || !isConnected || updater.isSupported != true)
                    .accessibilityIdentifier("firmware.install.\(firmware.version)")
            }
        }
    }

    /// Asks the board what it is, then the server what it has for it.
    private func loadOffer() async {
        offerError = nil
        do {
            let info = try await connection.config.deviceInfo()
            offered = try await NetworkManager.shared.fetchMonitorFirmware(hardware: info.hardwareRevision)
        } catch MonitorError.notConnected {
            // Asked again once it is connected.
        } catch {
            offerError = error.localizedDescription
        }
    }

    private func install(_ firmware: ServerFirmware) {
        downloading = firmware.id
        Task {
            defer { downloading = nil }
            do {
                let data = try await NetworkManager.shared.downloadMonitorFirmware(id: firmware.id)
                updater.install(try firmware.image(from: data))
            } catch {
                offerError = (error as? FirmwareUpdateError)?.localizedDescription
                    ?? "Die Firmware liess sich nicht laden: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Progress

    private var progressSection: some View {
        Section {
            switch updater.phase {
            case .idle:
                EmptyView()
            case .uploading(let sent, let total):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(sent), total: Double(max(total, 1)))
                    Text("Übertrage … \(Int(Double(sent) / Double(max(total, 1)) * 100)) %")
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityIdentifier("firmware.progress")
                Button("Abbrechen", role: .cancel) { updater.cancel() }
            case .restarting:
                step("Monitor startet neu und tauscht die Firmware …")
            case .confirming:
                step("Bestätige die neue Firmware …")
            case .done(let version):
                Label("Firmware \(version) läuft und ist bestätigt.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("firmware.done")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Colors.accent)
                    .accessibilityIdentifier("firmware.failed")
            }
        }
    }

    private func step(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text).foregroundStyle(.secondary)
        }
    }
}
