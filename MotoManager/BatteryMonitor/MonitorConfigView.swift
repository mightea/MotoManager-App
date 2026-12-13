import SwiftUI

/// Reads the board's settings, lets the user edit them within the ranges of
/// the protocol, and writes them back as a whole. Works against any
/// `MonitorTransport`, so it runs with the simulated board too.
struct MonitorConfigView: View {
    let client: MonitorConfigClient
    /// Offered as the board's name, usually the bike it is linked to.
    var suggestedName = ""
    /// The board has a new name.
    var onRenamed: (String) -> Void = { _ in }

    private enum Phase: Equatable {
        case loading
        case failed(String)
        case ready
    }

    @State private var phase = Phase.loading
    @State private var info: MonitorDeviceInfo?
    /// What the board has.
    @State private var stored = MonitorSettings.defaults
    @State private var chemistry = MonitorChemistrySetting.automatic
    /// Field id → what the user typed.
    @State private var texts: [String: String] = [:]
    @State private var profileShown = MonitorChemistry.leadAcid
    /// The board's name; `nil` if its firmware cannot be renamed.
    @State private var storedName: String?
    @State private var nameText = ""
    @State private var errorMessage: String?
    @State private var confirmingReset = false
    @State private var isResetting = false

    /// The settings as edited; `nil` while a field does not hold a number.
    private var draft: MonitorSettings? {
        var settings = stored
        settings.chemistry = chemistry.rawValue
        for field in MonitorSettingsField.all {
            guard let raw = field.raw(from: texts[field.id] ?? "") else { return nil }
            settings[keyPath: field.keyPath] = raw
        }
        return settings
    }

    /// Field id → why it cannot be written.
    private var problems: [String: String] {
        var result: [String: String] = [:]
        for field in MonitorSettingsField.all where field.raw(from: texts[field.id] ?? "") == nil {
            result[field.id] = "Zahl eingeben (\(field.rangeText))"
        }
        for issue in draft?.issues ?? [] where result[issue.field] == nil {
            result[issue.field] = issue.message
        }
        return result
    }

    private var nameChanged: Bool {
        guard let storedName else { return false }
        return MonitorDeviceName.normalized(nameText) != storedName
    }

    private var nameProblem: String? { storedName == nil ? nil : MonitorDeviceName.issue(nameText) }

    private var hasEdits: Bool { draft != stored || nameChanged }

    private var canSave: Bool {
        guard phase == .ready, !isResetting, let draft, nameProblem == nil else { return false }
        return draft.isValid && hasEdits
    }

    var body: some View {
        FormSheet(
            title: "Monitor konfigurieren",
            canSave: canSave,
            // Only edits count: the values arrive after the sheet opened.
            tracked: [phase == .ready && hasEdits],
            error: errorMessage,
            onSave: save
        ) {
            switch phase {
            case .loading:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Lese Einstellungen …").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.xl)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Nicht lesbar", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Erneut versuchen") { Task { await load() } }
                        .buttonStyle(.bordered)
                        .tint(Theme.Colors.primary)
                }
            case .ready:
                form
            }
        }
        .task { await load() }
        .confirmationDialog("Auf Werkseinstellungen zurücksetzen?", isPresented: $confirmingReset,
                            titleVisibility: .visible) {
            Button("Zurücksetzen", role: .destructive) { Task { await reset() } }
            Button("Abbrechen", role: .cancel) { }
        } message: {
            Text("Alle Einstellungen des Monitors werden durch die Vorgaben der Firmware ersetzt. Der Name bleibt.")
        }
    }

    // MARK: Form

    @ViewBuilder
    private var form: some View {
        if let info { deviceInfo(info) }
        if storedName != nil { nameField }

        VStack(alignment: .leading, spacing: 6) {
            FormLabel("Batterieart")
            GlassSegmentedControl(
                segments: [
                    .init(value: MonitorChemistrySetting.automatic, label: "Jumper"),
                    .init(value: MonitorChemistrySetting.leadAcid, label: "Blei/AGM"),
                    .init(value: MonitorChemistrySetting.lifepo4, label: "LiFePO4"),
                ],
                selection: $chemistry
            )
            Text("«Jumper» folgt dem Jumper JP1 auf der Platine.")
                .scaledFont(11, weight: .medium)
                .foregroundStyle(.secondary)
        }

        group("Motor läuft", MonitorSettingsField.general)
        group("Startvorgang", MonitorSettingsField.crank)

        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            VStack(alignment: .leading, spacing: 6) {
                FormLabel("Grenzwerte je Batterieart")
                GlassSegmentedControl(
                    segments: [
                        .init(value: MonitorChemistry.leadAcid, label: "Blei/AGM"),
                        .init(value: MonitorChemistry.lifepo4, label: "LiFePO4"),
                    ],
                    selection: $profileShown
                )
            }
            ForEach(MonitorSettingsField.profile(profileShown)) { field in
                input(field)
            }
            let hidden: MonitorChemistry = profileShown == .leadAcid ? .lifepo4 : .leadAcid
            if MonitorSettingsField.profile(hidden).contains(where: { problems[$0.id] != nil }) {
                Label("Auch bei \(hidden.label) ist ein Wert ungültig.", systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(Theme.Colors.accent)
            }
        }

        group("Funk", MonitorSettingsField.radio)
        group("Kalibrierung", MonitorSettingsField.calibration)

        Button {
            confirmingReset = true
        } label: {
            HStack {
                if isResetting { ProgressView().controlSize(.small) }
                Text("Auf Werkseinstellungen zurücksetzen").frame(maxWidth: .infinity)
            }
        }
        .glassActionButton(.danger, in: .roundedRectangle(radius: Theme.Radius.control))
        .disabled(isResetting)
        .accessibilityIdentifier("monitorConfig.reset")
    }

    private func deviceInfo(_ info: MonitorDeviceInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            FormLabel("Gerät")
            VStack(spacing: 8) {
                infoRow("Firmware", info.firmwareVersion + (info.buildLabel.map { " (\($0))" } ?? ""))
                infoRow("Hardware", info.hardwareLabel)
                infoRow("Läuft seit", info.uptimeLabel)
                infoRow("Letzter Neustart", info.resetReasonLabel)
                infoRow("Batterieart aktiv", (info.activeChemistry?.label ?? "unbekannt")
                    + (info.jumperClosed ? " · JP1 geschlossen" : " · JP1 offen"))
            }
            .formFieldBox(computed: true)
            if info.settingsWereDiscarded {
                Label("Der Monitor hat gespeicherte Einstellungen verworfen und verwendet die Vorgaben.",
                      systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var nameField: some View {
        let suggestion = MonitorDeviceName.suggestion(from: suggestedName)
        return VStack(alignment: .leading, spacing: 4) {
            FormField("Name", hint: nameProblem == nil
                ? "So erscheint der Monitor bei der Suche. Höchstens \(MonitorDeviceName.maxLength) Bytes; leer = Standardname."
                : nil) {
                TextField("", text: $nameText, prompt: formPrompt(MonitorDeviceName.defaultPrefix))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("monitorConfig.name")
            }
            if let nameProblem {
                Text(nameProblem)
                    .scaledFont(11, weight: .semibold)
                    .foregroundStyle(Theme.Colors.accent)
                    .accessibilityIdentifier("monitorConfig.name.error")
            }
            if !suggestion.isEmpty, MonitorDeviceName.normalized(nameText) != suggestion {
                Button("«\(suggestion)» übernehmen") { nameText = suggestion }
                    .scaledFont(12, weight: .semibold)
                    .tint(Theme.Colors.primary)
                    .accessibilityIdentifier("monitorConfig.name.suggestion")
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .scaledFont(13, weight: .medium)
        .accessibilityElement(children: .combine)
    }

    private func group(_ title: String, _ fields: [MonitorSettingsField]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            Text(title).font(.headline)
            ForEach(fields) { field in input(field) }
        }
    }

    private func input(_ field: MonitorSettingsField) -> some View {
        let problem = problems[field.id]
        return VStack(alignment: .leading, spacing: 4) {
            FormField(field.label, unit: field.unit, hint: problem == nil ? hint(field) : nil) {
                TextField("", text: Binding(
                    get: { texts[field.id] ?? "" },
                    set: { texts[field.id] = $0 }
                ), prompt: formPrompt(field.text(MonitorSettings.defaults[keyPath: field.keyPath])))
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("monitorConfig.\(field.id)")
            }
            if let problem {
                Text(problem)
                    .scaledFont(11, weight: .semibold)
                    .foregroundStyle(Theme.Colors.accent)
                    .accessibilityIdentifier("monitorConfig.\(field.id).error")
            }
        }
    }

    private func hint(_ field: MonitorSettingsField) -> String {
        [field.hint, "Erlaubt: \(field.rangeText)"].compactMap { $0 }.joined(separator: " ")
    }

    // MARK: Actions

    private func show(_ settings: MonitorSettings) {
        stored = settings
        chemistry = MonitorChemistrySetting(rawValue: settings.chemistry) ?? .automatic
        texts = Dictionary(uniqueKeysWithValues: MonitorSettingsField.all.map {
            ($0.id, $0.text(settings[keyPath: $0.keyPath]))
        })
    }

    private func load() async {
        phase = .loading
        errorMessage = nil
        do {
            // Device info first: on rev A this read is what makes iOS pair.
            let info = try await client.deviceInfo()
            guard info.settingsVersion == MonitorSettings.version else {
                phase = .failed("Die Firmware verwendet Einstellungsversion \(info.settingsVersion); "
                    + "diese App kennt Version \(MonitorSettings.version). Bitte die App aktualisieren.")
                return
            }
            let settings = try await client.settings()
            storedName = try await client.name()
            nameText = storedName ?? ""
            self.info = info
            show(settings)
            if let active = info.activeChemistry { profileShown = active }
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func save() async -> Bool {
        errorMessage = nil
        guard let draft else { return false }
        do {
            if nameChanged {
                let name = try await client.rename(nameText)
                storedName = name
                nameText = name
                onRenamed(name)
            }
            if draft != stored {
                try await client.save(draft)
                stored = draft
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func reset() async {
        isResetting = true
        errorMessage = nil
        defer { isResetting = false }
        do {
            show(try await client.resetToDefaults())
            info = try? await client.deviceInfo()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
