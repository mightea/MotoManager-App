import SwiftUI

/// A newer firmware is there: the same small mark wherever it is mentioned.
struct FirmwareUpdateBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Theme.Colors.primary, in: Capsule())
            .accessibilityLabel(text == "Update" ? "Firmware-Update verfügbar" : text)
    }
}

/// Firmware update of a board. The server lists the images for the board's
/// hardware; the app downloads one and loads it over Bluetooth. Reached from
/// the monitor and its settings.
struct MonitorFirmwareView: View {
    @ObservedObject var connection: BatteryMonitorConnection
    @ObservedObject private var catalog = MonitorFirmwareCatalog.shared
    @StateObject private var updater: MonitorFirmwareUpdater

    @State private var offerError: String?
    @State private var chosen: ServerFirmware?
    /// The image on its way from the server.
    @State private var downloading: ServerFirmware?
    /// What is being installed, for the texts during and after it.
    @State private var target: ServerFirmware?
    /// The version that ran before the update.
    @State private var previous: String?
    @State private var showsAllVersions = false

    init(connection: BatteryMonitorConnection) {
        self.connection = connection
        _updater = StateObject(wrappedValue: MonitorFirmwareUpdater(transport: connection.transport))
    }

    private var isConnected: Bool { connection.state == .connected }
    private var isBusy: Bool { updater.phase.isBusy || downloading != nil }
    private var activeSlot: FirmwareSlot? { updater.slots.first(where: \.isActive) }
    private var running: String? { activeSlot?.version ?? connection.firmware?.version }
    private var offered: [ServerFirmware]? { catalog.offered(for: connection.firmware) }
    private var update: ServerFirmware? {
        guard let running, let newest = offered?.first,
              FirmwareVersion.isNewer(newest.version, than: running) else { return nil }
        return newest
    }
    private var canInstall: Bool { isConnected && updater.isSupported == true && !isBusy }

    var body: some View {
        List {
            Section {
                hero
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.s)
            } footer: {
                if update != nil, !isBusy, updater.isSupported != false {
                    Text("Die neue Firmware startet zuerst zur Probe. Meldet sich der Monitor danach nicht, startet er "
                        + "beim nächsten Einschalten wieder mit der bisherigen.")
                }
            }
            if isBusy {
                stepsSection
            } else {
                changelogSections
                if let offered, !offered.isEmpty { allVersionsSection(offered) }
            }
        }
        .navigationTitle("Firmware")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isBusy)
        .interactiveDismissDisabled(isBusy)
        .animation(.default, value: isBusy)
        .task(id: isConnected) {
            guard isConnected, !updater.phase.isBusy else { return }
            await updater.load()
        }
        .task(id: connection.firmware) { await loadOffer(force: false) }
        .onChange(of: updater.phase) { _, phase in
            // The restart may have been too quick for the link to notice.
            if case .done = phase { Task { await connection.readFirmware() } }
        }
        .sensoryFeedback(trigger: updater.phase) { _, phase in
            switch phase {
            case .done: .success
            case .failed: .error
            default: nil
            }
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

    // MARK: Hero

    /// The state of the board in one glance, and the one thing to do about it.
    private var hero: some View {
        VStack(spacing: Theme.Spacing.m) {
            FirmwareEmblem(state: emblem)
            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(titleIdentifier)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("firmware.running")
                }
            }
            if let hint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(hintIsError ? Theme.Colors.accent : .secondary)
                    .multilineTextAlignment(.center)
            }
            action
        }
    }

    private var emblem: FirmwareEmblem.State {
        if downloading != nil { return .working }
        switch updater.phase {
        case .uploading(let sent, let total): return .progress(Double(sent) / Double(max(total, 1)))
        case .restarting, .confirming: return .working
        case .done: return .good
        case .failed: return .bad
        case .idle: break
        }
        if update != nil { return .update }
        return running != nil && offered?.isEmpty == false ? .good : .board
    }

    private var title: String {
        if let downloading { return "Firmware \(downloading.version) wird geladen" }
        switch updater.phase {
        case .uploading, .restarting, .confirming: return "Firmware \(target?.version ?? "") wird installiert"
        case .done(let version): return "Firmware \(version) ist installiert"
        case .failed: return "Update fehlgeschlagen"
        case .idle: break
        }
        if updater.isSupported == false { return "Update nicht möglich" }
        if let update { return "Firmware \(update.version) ist verfügbar" }
        if let offered, running != nil {
            return offered.isEmpty ? "Keine Firmware auf dem Server" : "Auf dem neuesten Stand"
        }
        return connection.deviceName
    }

    private var titleIdentifier: String {
        switch updater.phase {
        case .done: return "firmware.done"
        case .failed: return "firmware.failed"
        case .uploading, .restarting, .confirming: return "firmware.progress"
        case .idle: break
        }
        if updater.isSupported == false { return "firmware.unsupported" }
        return update == nil ? "firmware.current" : "firmware.available"
    }

    private var subtitle: String? {
        if isBusy, let previous, let target { return "\(previous) → \(target.version)" }
        var parts: [String] = []
        if let running { parts.append("Installiert: \(running)") }
        if activeSlot?.isConfirmed == false { parts.append("im Test") }
        if let hardware = connection.firmware?.hardware { parts.append(MonitorDeviceInfo.hardwareLabel(hardware)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var hintIsError: Bool {
        if isBusy { return false }
        if case .failed = updater.phase { return true }
        return offerError != nil || (updater.isSupported != false && updater.loadError != nil && isConnected)
    }

    private var hint: String? {
        if isBusy { return "Bleib in der Nähe und lass die App geöffnet." }
        if case .failed(let message) = updater.phase { return message }
        if let offerError { return offerError }
        if updater.isSupported == false { return MonitorError.updateUnavailable.localizedDescription }
        if !isConnected {
            return "Der Monitor ist nicht verbunden. Verbinden lässt er sich in den ersten 60 Sekunden nach dem "
                + "Anschliessen und bei laufendem Motor."
        }
        return updater.loadError
    }

    @ViewBuilder
    private var action: some View {
        if isBusy {
            if case .uploading = updater.phase {
                Button("Abbrechen", role: .cancel) { updater.cancel() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("firmware.cancel")
            }
        } else if offerError != nil, offered == nil {
            Button("Erneut versuchen") { Task { await loadOffer(force: true) } }
                .buttonStyle(.bordered)
                .tint(Theme.Colors.primary)
        } else if let update, updater.isSupported != false {
            Button { chosen = update } label: {
                Text("Jetzt aktualisieren")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.Colors.primary)
            .disabled(!canInstall)
            .accessibilityIdentifier("firmware.install.\(update.version)")
        } else if isConnected, offered == nil, updater.isSupported != false {
            ProgressView()
        }
    }

    // MARK: Steps

    private var stepsSection: some View {
        Section {
            step(0, "Vom Server laden")
            step(1, "Auf den Monitor übertragen", detail: uploadDetail)
            step(2, "Monitor startet neu", detail: currentStep == 2 ? "Er tauscht dabei die Firmware." : nil)
            step(3, "Neue Firmware bestätigen")
        }
    }

    private var currentStep: Int {
        switch updater.phase {
        case .uploading: 1
        case .restarting: 2
        case .confirming: 3
        default: 0
        }
    }

    private var uploadDetail: String? {
        guard case .uploading(let sent, let total) = updater.phase else { return nil }
        return "\(sent / 1024) von \(total / 1024) KB"
    }

    private func step(_ index: Int, _ text: String, detail: String? = nil) -> some View {
        HStack(spacing: 12) {
            Group {
                if index < currentStep {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if index == currentStep {
                    ProgressView()
                } else {
                    Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .fontWeight(index == currentStep ? .semibold : .regular)
                    .foregroundStyle(index > currentStep ? .secondary : .primary)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(index < currentStep ? "erledigt" : index == currentStep ? "läuft" : "steht aus")
    }

    // MARK: Changelog

    /// Before an update what it brings, including the versions skipped;
    /// afterwards what the installed one brought.
    @ViewBuilder
    private var changelogSections: some View {
        if let offered, let running {
            if let update {
                let versions = FirmwareChangelog.versions(in: offered, after: running, upTo: update.version)
                ForEach(versions) { firmware in
                    changelogSection(firmware, title: versions.count == 1 ? "Was ist neu" : "Neu in \(firmware.version)")
                }
            } else if let current = offered.first(where: { FirmwareVersion.isSame($0.version, running) }) {
                changelogSection(current, title: "Neu in \(current.version)")
            }
        }
    }

    private func changelogSection(_ firmware: ServerFirmware, title: String) -> some View {
        Section {
            FirmwareChangelogView(notes: firmware.notes)
        } header: {
            HStack {
                Text(title)
                Spacer()
                if let date = firmware.publishedOn { Text(date).font(.footnote).fontWeight(.regular) }
            }
        }
        .accessibilityIdentifier("firmware.changelog.\(firmware.version)")
    }

    // MARK: All versions

    private func allVersionsSection(_ offered: [ServerFirmware]) -> some View {
        Section {
            DisclosureGroup("Alle Versionen", isExpanded: $showsAllVersions) {
                ForEach(offered) { firmware in row(firmware) }
            }
            .tint(.secondary)
            .accessibilityIdentifier("firmware.all")
        }
    }

    private func row(_ firmware: ServerFirmware) -> some View {
        let isRunning = running.map { FirmwareVersion.isSame($0, firmware.version) } ?? false
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(firmware.version).fontWeight(.semibold).monospacedDigit()
                    Text([firmware.publishedOn, "\(firmware.size / 1024) KB"].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if isRunning {
                    Label("Installiert", systemImage: "checkmark").font(.footnote).foregroundStyle(.secondary)
                } else if firmware.id != update?.id {
                    // The update itself has the button at the top.
                    Button("Installieren") { chosen = firmware }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.secondary)
                        .disabled(!canInstall)
                        .accessibilityIdentifier("firmware.install.\(firmware.version)")
                }
            }
            FirmwareChangelogView(notes: firmware.notes).font(.footnote)
        }
        .padding(.vertical, 2)
    }

    // MARK: Loading

    private func loadOffer(force: Bool) async {
        offerError = nil
        do {
            try await catalog.refresh(for: connection.firmware, force: force)
        } catch is CancellationError {
            // The board said something new: asked again with that.
        } catch {
            // A list from earlier is good enough.
            if offered == nil { offerError = error.localizedDescription }
        }
    }

    private func install(_ firmware: ServerFirmware) {
        offerError = nil
        previous = running
        target = firmware
        downloading = firmware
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
}

/// The points of a changelog.
struct FirmwareChangelogView: View {
    let notes: String?

    var body: some View {
        let lines = FirmwareChangelog.lines(notes)
        if lines.isEmpty {
            Text("Zu dieser Version ist nichts beschrieben.").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    switch line {
                    case .text(let text):
                        Text(text)
                    case .point(let text):
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle()
                                .fill(Theme.Colors.primary)
                                .frame(width: 5, height: 5)
                                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                                .accessibilityHidden(true)
                            Text(text)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The board as a round mark whose ring fills while it takes a new firmware.
private struct FirmwareEmblem: View {
    enum State: Equatable {
        case board, update, working, good, bad
        case progress(Double)
    }

    let state: State
    @ScaledMetric private var size: CGFloat = 92
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color {
        switch state {
        case .good: .green
        case .bad: Theme.Colors.accent
        case .board: .secondary
        default: Theme.Colors.primary
        }
    }

    private var fraction: Double {
        switch state {
        case .progress(let value): value
        case .good, .bad, .update: 1
        case .board, .working: 0
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.12))
            Circle().stroke(color.opacity(0.18), lineWidth: 5)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .smooth, value: fraction)
            content
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(!isProgress)
        .accessibilityLabel("Übertragung")
        .accessibilityValue("\(Int(fraction * 100)) Prozent")
    }

    private var isProgress: Bool {
        if case .progress = state { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .progress(let value):
            Text("\(Int(value * 100)) %")
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(color)
        case .working:
            ProgressView().controlSize(.large)
        case .board: symbol("cpu")
        case .update: symbol("arrow.down")
        case .good: symbol("checkmark")
        case .bad: symbol("exclamationmark")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
    }
}
