import SwiftUI

/// Sectioned settings sheet: server + connection info, sync status with
/// a manual trigger, and the logout action. Logout sits at the bottom behind
/// a confirmation — it wipes local data, so it must not be the first thing a
/// stray tap can hit. The server URL is chosen on the login screen, not here.
struct SettingsView: View {
    @EnvironmentObject var authVM: AuthViewModel
    @EnvironmentObject private var engine: SyncEngine
    @EnvironmentObject private var connectivity: ConnectivityMonitor
    @Environment(\.dismiss) var dismiss
    @ObservedObject private var reminders = MaintenanceReminderScheduler.shared
    @ObservedObject private var offlineStore = DocumentOfflineStore.shared
    @ObservedObject private var monitorHub = BatteryMonitorHub.shared
    /// Publishes when the Bluetooth permission has been answered.
    @ObservedObject private var monitorCentral = MonitorCentral.shared
    @State private var confirmingLogout = false

    /// "v0.2.0 (302)" — CI stamps MARKETING_VERSION and the build number
    /// into the archive; local builds show the project defaults.
    private var versionString: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "MotoManager · v\(version) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                serverSection
                syncSection
                maintenanceSection
                documentsSection
                batteryMonitorSection
                aiAccessSection
                logoutSection
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("Schliessen")
                }
            }
        }
        .confirmationDialog("Abmelden?", isPresented: $confirmingLogout, titleVisibility: .visible) {
            Button("Abmelden", role: .destructive) {
                authVM.logout()
            }
            Button("Abbrechen", role: .cancel) { }
        } message: {
            Text("Lokale Daten werden entfernt. Noch nicht synchronisierte Änderungen gehen verloren.")
        }
    }

    // MARK: - Server

    private var serverSection: some View {
        Section("Server") {
            LabeledContent("Adresse", value: serverDisplay)
            LabeledContent("Verbindung") {
                Text(connectivity.isOnline ? "Online" : "Offline")
                    .foregroundStyle(connectivity.isOnline ? Color.green : Color.orange)
            }
        }
    }

    /// The host is the part worth reading; the scheme is noise unless it's
    /// a non-standard setup (plain http / custom port), which stays visible.
    private var serverDisplay: String {
        let base = NetworkManager.shared.baseURL
        guard let url = URL(string: base), let host = url.host() else { return base }
        var display = host
        if let port = url.port { display += ":\(port)" }
        if url.scheme == "http" { display = "http://" + display }
        return display
    }

    // MARK: - Sync

    private var syncSection: some View {
        Section("Synchronisierung") {
            LabeledContent("Status") {
                Text(syncStatusText)
                    .foregroundStyle(syncStatusColor ?? .secondary)
            }
            LabeledContent("Letzte Synchronisierung", value: lastSyncText)
            Button {
                engine.requestSync(motorcycleIds: [])
            } label: {
                HStack(spacing: 8) {
                    if case .syncing = engine.status {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text("Jetzt synchronisieren")
                }
            }
            .tint(Theme.Colors.primary)
            .disabled(!connectivity.isOnline || { if case .syncing = engine.status { return true }; return false }())
        }
    }

    private var syncStatusText: String {
        switch engine.status {
        case .idle: "Synchron"
        case .syncing: "Synchronisiere …"
        case .pending(let n): "\(n) ausstehend"
        case .offline(let n): n > 0 ? "Offline · \(n) ausstehend" : "Offline"
        case .error: "Fehler"
        }
    }

    private var syncStatusColor: Color? {
        switch engine.status {
        case .idle: .green
        case .syncing, .pending: Theme.Colors.primary
        case .offline: .orange
        case .error: Theme.Colors.accent
        }
    }

    private var lastSyncText: String {
        guard let date = engine.lastSyncDate else { return "—" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Formatters.displayLocale
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - Wartung (intervals + reminders)

    private var maintenanceSection: some View {
        Section {
            NavigationLink {
                ServiceIntervalsSettingsView()
            } label: {
                Label("Service-Intervalle", systemImage: "calendar.badge.clock")
            }
            Toggle(isOn: Binding(
                get: { reminders.isEnabled },
                set: { enabled in Task { await reminders.setEnabled(enabled) } }
            )) {
                Label("Erinnerungen", systemImage: "bell.badge")
            }
            .tint(Theme.Colors.primary)
            if reminders.isDenied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Mitteilungen in den iOS-Einstellungen erlauben", systemImage: "arrow.up.forward.app")
                        .font(.footnote)
                }
            }
        } header: {
            Text("Wartung")
        } footer: {
            Text("Erinnert dich, wenn ein Service-Intervall in die Fälligkeit rückt und am Fälligkeitstag. Berechnet auf dem Gerät für Motorräder, deren Wartungs-Tab du geöffnet hast.")
        }
    }

    // MARK: - Offline documents

    private var documentsSection: some View {
        Section {
            NavigationLink {
                OfflineDocumentsView()
            } label: {
                LabeledContent {
                    Text(offlineSummary).monospacedDigit()
                } label: {
                    Label("Offline-Dokumente", systemImage: "arrow.down.doc")
                }
            }
            .accessibilityIdentifier("settings.offlineDocuments")
        } header: {
            Text("Dokumente")
        } footer: {
            Text("Was auf diesem Gerät gespeichert ist und wann Dokumente für die Offline-Nutzung geladen werden.")
        }
    }

    /// "6 · 14.2 MB" — count and size right on the row.
    private var offlineSummary: String {
        let entries = Array(offlineStore.entries.values)
        guard !entries.isEmpty else { return "Keine" }
        let bytes = entries.reduce(Int64(0)) { $0 + offlineStore.size(of: $1) }
        return "\(entries.count) · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Battery monitor

    private var batteryMonitorSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { monitorHub.isEnabled },
                set: { monitorHub.setEnabled($0) }
            )) {
                Label("Batteriemonitor", systemImage: "minus.plus.batteryblock")
            }
            .tint(Theme.Colors.primary)
            .accessibilityIdentifier("settings.batteryMonitor")
            if monitorHub.isEnabled && MonitorCentral.isDenied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Bluetooth in den iOS-Einstellungen erlauben", systemImage: "arrow.up.forward.app")
                        .font(.footnote)
                }
            }
        } header: {
            Text("Zubehör")
        } footer: {
            Text("Für Motorräder mit einem Bluetooth-Batteriemonitor. Zeigt den Batteriestatus im Tab Technik und benötigt Bluetooth.")
        }
    }

    // MARK: - AI access (MCP)

    private var aiAccessSection: some View {
        Section {
            NavigationLink {
                ApiTokensView()
            } label: {
                Label("KI-Zugriff (MCP)", systemImage: "sparkles")
            }
        } footer: {
            Text("Persönliche Zugangs-Tokens für KI-Assistenten wie Claude.")
        }
    }

    // MARK: - Logout

    private var logoutSection: some View {
        Section {
            Button(role: .destructive) {
                confirmingLogout = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                    Text("Abmelden")
                }
                .frame(maxWidth: .infinity)
            }
        } footer: {
            Text(versionString)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
        }
    }
}

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView()
            .environmentObject(AuthViewModel())
            .environmentObject(SyncEngine.shared)
            .environmentObject(ConnectivityMonitor.shared)
    }
}
