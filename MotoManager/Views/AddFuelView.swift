import CoreLocation
import MapKit
import SwiftUI

/// Fuel-entry sheet on the shared `FormSheet` scaffold.
///
/// Native fields preserve complete values on focus. Price/L and total are
/// auto-coupled — typing into one derives the other from the entered liters.
/// Currency is the price field's unit menu; the sheet's own keyboard toolbar
/// (instead of FormSheet's plain "Fertig") moves between the odometer,
/// liters, per-liter price and total.
///
/// Location, notes, and fuelType are intentionally not shown in this sheet
/// (per design); when editing an existing record they are preserved from the
/// original record and round-tripped untouched. The date is editable via a
/// compact row so missed fill-ups can be backdated.
struct AddFuelView: View {
    @ObservedObject var viewModel: MotorcycleDetailViewModel
    let existingRecord: SDMaintenanceRecord?
    /// Instrument reading the field was prefilled with, in km.
    private let initialOdo: Int
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum Field: Hashable { case odo, liters, price, total }
    private enum PriceCouple: String { case perLiter, total }
    /// Fuel-station GPS detection lifecycle (new entries only).
    private enum StationState: Equatable { case idle, detecting, matched, suggestCreate, denied, failed }
    // Fields also seeded from `existingRecord` in init must not carry a
    // declaration default: iOS 27's @State macro discards the init value
    // when both are set.
    @State private var odo: String
    @State private var liters: String
    @State private var price: String
    @State private var total: String
    @State private var coupleSource: PriceCouple
    @State private var fullTank: Bool
    @State private var fuelAdditiveAdded: Bool
    @State private var leadSubstituteAdded: Bool
    @State private var showingOdoScanner = false
    @State private var errorMessage: String?
    @State private var currency: String
    @State private var currencies: [Currency]
    /// Hidden — preserved across edits but not user-editable in this sheet.
    @State private var fuelType: String
    @State private var locationName: String
    @State private var notes: String
    @State private var date: Date

    // Fuel-station detection (new entries): GPS → match an existing backend
    // location or propose creating one. `locationId` links the record server-side;
    // `stationCoord` is kept for the local detail map.
    @State private var locationId: Int?
    @State private var stationName: String = ""
    @State private var stationCoord: CLLocationCoordinate2D?
    @State private var stationState: StationState = .idle

    @FocusState private var focused: Field?

    init(viewModel: MotorcycleDetailViewModel, existingRecord: SDMaintenanceRecord? = nil) {
        self.viewModel = viewModel
        self.existingRecord = existingRecord
        // The field holds what the instrument shows (see `Odometer`).
        initialOdo = existingRecord.map { viewModel.instrumentReading(total: $0.odo, on: $0.date) }
            ?? viewModel.currentInstrumentReading
        _odo = State(initialValue: viewModel.odometerFieldText(initialOdo))

        _currencies = State(initialValue: CacheStore.shared.load([Currency].self, key: CacheKey.currencies) ?? [])

        _liters = State(initialValue: "")
        _price = State(initialValue: "")
        _total = State(initialValue: "")
        _coupleSource = State(initialValue: .perLiter)
        _fullTank = State(initialValue: true)
        _fuelAdditiveAdded = State(initialValue: false)
        _leadSubstituteAdded = State(initialValue: false)
        _fuelType = State(initialValue: "98")
        _locationName = State(initialValue: "")
        _notes = State(initialValue: "")
        _date = State(initialValue: Date())

        if let record = existingRecord {
            _liters = State(initialValue: record.fuelAmount.map { Self.numberString($0) } ?? "")
            _fuelType = State(initialValue: record.fuelType ?? "98")
            _locationName = State(initialValue: record.locationName ?? "")
            _notes = State(initialValue: record.recordDescription ?? "")
            _currency = State(initialValue: record.currency ?? Self.defaultCurrency(for: viewModel))
            _fuelAdditiveAdded = State(initialValue: record.fuelAdditiveAdded)
            _leadSubstituteAdded = State(initialValue: record.leadSubstituteAdded)
            _fullTank = State(initialValue: record.fullTank)

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            _date = State(initialValue: formatter.date(from: record.date) ?? Date())

            // Prefer per-liter when both are present — that's the "source of truth"
            // the user typed.
            if let perUnit = record.pricePerUnit, perUnit > 0 {
                _price = State(initialValue: Self.numberString(perUnit))
                _coupleSource = State(initialValue: .perLiter)
                if let cost = record.cost, cost > 0 {
                    _total = State(initialValue: Self.numberString(cost))
                }
            } else if let cost = record.cost, cost > 0 {
                _total = State(initialValue: Self.numberString(cost))
                _coupleSource = State(initialValue: .total)
            }
        } else {
            _currency = State(initialValue: Self.defaultCurrency(for: viewModel))

            // Seed price from the previous fuel entry's per-liter cost so the
            // first tap on liters auto-derives the total.
            if let lastPerL = viewModel.lastFuelPerLiter, lastPerL > 0 {
                _price = State(initialValue: Self.numberString(lastPerL))
            }
        }

        // Restore an interrupted entry: a draft that survived until here means
        // the process was killed while this sheet was open (ordinary
        // backgrounding keeps @State alive; a background jettison does not).
        let draft = FuelEntryDraft.load(
            motorcycleId: viewModel.motorcycle.id,
            editingClientId: existingRecord?.clientId
        )
        if let draft {
            _odo = State(initialValue: draft.odo)
            _liters = State(initialValue: draft.liters)
            _price = State(initialValue: draft.price)
            _total = State(initialValue: draft.total)
            _coupleSource = State(initialValue: PriceCouple(rawValue: draft.coupleSource) ?? .perLiter)
            _fullTank = State(initialValue: draft.fullTank)
            _fuelAdditiveAdded = State(initialValue: draft.fuelAdditiveAdded)
            _leadSubstituteAdded = State(initialValue: draft.leadSubstituteAdded)
            _currency = State(initialValue: draft.currency)
            _date = State(initialValue: draft.date)
        }

    }

    // MARK: - Body

    var body: some View {
        FormSheet(
            title: isEditing ? "Tankung bearbeiten" : "Tankung erfassen",
            canSave: canSave,
            // Station fields are left out on purpose: GPS detection fills them
            // on open, which must not count as an unsaved user change.
            // coupleSource is bookkeeping (which price field was typed last)
            // that flips on focus alone — not a user change.
            tracked: [odo, liters, price, total, fullTank,
                      fuelAdditiveAdded, leadSubstituteAdded, currency, date],
            error: errorMessage,
            delete: existingRecord.map { record in
                FormSheetDelete(
                    title: "Tankung löschen?",
                    message: "Diese Tankung kann nicht wiederhergestellt werden."
                ) { viewModel.deleteFuelRecord(record) }
            },
            // Own keyboard toolbar with field chaining (see `fieldStack`).
            showsKeyboardDone: false,
            scrollTarget: focused,
            onSave: save
        ) {
            fieldStack
            if existingRecord == nil {
                stationRow
            }
            optionsGroup
            if let l100 = derivedConsumption {
                consumptionChip(l100)
            }
        }
        .sheet(isPresented: $showingOdoScanner) {
            OdometerScanSheet(onResult: { value in
                odo = "\(value)"
            })
            .glassSheet()
        }
        .task {
            // Mirrors FuelEntrySheet.jsx setActiveField("liters") on open —
            // but only after the presentation transition has settled. Focusing
            // during presentation makes the sheet wait for the keyboard, which
            // visibly delays it on device (worst on the first open).
            try? await Task.sleep(for: .milliseconds(500))
            if focused == nil {
                focused = .liters
            }
        }
        .task {
            await refreshCurrencies()
        }
        .task {
            // Detect the fuel station on open (new entries only).
            if existingRecord == nil { await detectStation() }
        }
        .onChange(of: odo) { _, newValue in
            let sanitized = newValue.filter { $0.isNumber }
            if sanitized != newValue {
                odo = sanitized
                return
            }
        }
        .onChange(of: liters) { _, newValue in
            let sanitized = sanitizeDecimal(newValue)
            if sanitized != newValue {
                liters = sanitized
            } else {
                recomputeFromLiters()
            }
        }
        .onChange(of: price) { _, newValue in
            let sanitized = sanitizeDecimal(newValue)
            if sanitized != newValue {
                price = sanitized
            } else if focused == .price {
                coupleSource = .perLiter
                recomputeTotalFromPrice()
            }
        }
        .onChange(of: total) { _, newValue in
            let sanitized = sanitizeDecimal(newValue)
            if sanitized != newValue {
                total = sanitized
            } else if focused == .total {
                coupleSource = .total
                recomputePriceFromTotal()
            }
        }
        .onChange(of: draftSnapshot) { _, draft in
            // Keep an on-disk draft while the sheet is open so a process kill
            // in the background can't lose a half-typed entry.
            draft.persist()
        }
        .onDisappear {
            // Every normal close path (saved, cancelled, swiped away, deleted)
            // retires the draft; only a mid-entry process death leaves it for
            // restore.
            FuelEntryDraft.clear()
        }
    }

    /// Everything the crash-safe draft mirrors (see `FuelEntryDraft`).
    /// `savedAt` stays constant here so `onChange` only fires on real edits.
    private var draftSnapshot: FuelEntryDraft {
        FuelEntryDraft(
            motorcycleId: viewModel.motorcycle.id,
            editingClientId: existingRecord?.clientId,
            odo: odo, liters: liters, price: price, total: total,
            coupleSource: coupleSource.rawValue,
            fullTank: fullTank,
            fuelAdditiveAdded: fuelAdditiveAdded,
            leadSubstituteAdded: leadSubstituteAdded,
            currency: currency, date: date,
            savedAt: .distantPast
        )
    }

    // MARK: - Sections

    /// The four chained numeric inputs. Carries the sheet's keyboard toolbar
    /// (previous/next field + "Fertig"); it sits inside FormSheet's
    /// NavigationStack, so the items land in the keyboard bar.
    private var fieldStack: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            numericField(viewModel.odometerFieldTitle, unit: viewModel.distanceUnit.rawValue, text: $odo, field: .odo, hint: odoHint) {
                Button {
                    focused = nil
                    showingOdoScanner = true
                } label: {
                    Image(systemName: "camera.viewfinder")
                        .scaledFont(20, weight: .semibold)
                        .foregroundStyle(Theme.Colors.primary)
                        .frame(width: 36, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Kilometerstand scannen")
            }
            numericField("Tankmenge", unit: "L", text: $liters, field: .liters, hint: litersHint)
            let priceLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.m))
                : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Spacing.m))
            priceLayout {
                priceField
                totalField
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Button("Vorheriges Feld", systemImage: "chevron.up") { moveFocus(by: -1) }
                    .labelStyle(.iconOnly)
                    .disabled(focused == .odo)
                Button("Nächstes Feld", systemImage: "chevron.down") { moveFocus(by: 1) }
                    .labelStyle(.iconOnly)
                    .disabled(focused == .total)
                Spacer()
                Button("Fertig") { focused = nil }
            }
        }
    }

    /// The currency is the price field's unit menu instead of a row of
    /// its own.
    private var priceField: some View {
        numericField("Preis / Liter", unit: nil, text: $price, field: .price,
            hint: coupleSource == .total && !price.isEmpty ? "Berechnet" : nil) {
            currencyMenu
        }
    }

    private var totalField: some View {
        numericField("Gesamtpreis", unit: currency, text: $total, field: .total,
            hint: coupleSource == .perLiter && !total.isEmpty ? "Berechnet" : nil)
    }

    private func numericField(
        _ title: String,
        unit: String?,
        text: Binding<String>,
        field: Field,
        hint: String? = nil
    ) -> some View {
        numericField(title, unit: unit, text: text, field: field, hint: hint) { EmptyView() }
    }

    /// A `FormField` with a large monospaced value; `accessory` sits at the
    /// trailing edge of the input (e.g. the odometer scan button).
    private func numericField<Accessory: View>(
        _ title: String,
        unit: String?,
        text: Binding<String>,
        field: Field,
        hint: String? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        let accessoryView = accessory()
        return FormField(title, unit: unit, hint: hint, isComputed: hint == "Berechnet" && focused != field) {
            HStack(spacing: Theme.Spacing.s) {
                TextField("", text: text, prompt: formPrompt("0"))
                    .scaledFont(20, weight: .bold)
                    .monospacedDigit()
                    .keyboardType(field == .odo ? .numberPad : .decimalPad)
                    .focused($focused, equals: field)
                    .submitLabel(field == .total ? .done : .next)
                    .onSubmit { moveFocus(by: 1) }
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("fuel.\(field)")
                accessoryView
            }
        }
        .id(field)
    }

    private func moveFocus(by offset: Int) {
        let fields: [Field] = [.odo, .liters, .price, .total]
        guard let focused, let index = fields.firstIndex(of: focused) else {
            focused = .odo
            return
        }
        let next = index + offset
        self.focused = fields.indices.contains(next) ? fields[next] : nil
    }

    // MARK: - Currency

    private var currencyMenu: some View {
        Menu {
            Picker("Currency", selection: $currency) {
                ForEach(currencyOptions, id: \.self) { code in
                    Text(currencyMenuLabel(code)).tag(code)
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text("\(currency)/L")
                    .scaledFont(12, weight: .bold)
                Image(systemName: "chevron.up.chevron.down")
                    .scaledFont(9, weight: .bold)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, Theme.Spacing.s)
            .frame(minHeight: 28)
            .background(Theme.Colors.background, in: RoundedRectangle(cornerRadius: Theme.Radius.badge))
            .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel("Währung, \(currency)")
        .accessibilityIdentifier("fuel.currency")
    }

    private func consumptionChip(_ value: Double) -> some View {
        // Compared with this bike's average, like the colours in the list.
        let color: Color = switch FuelStats.consumptionLevel(value, average: averageConsumption ?? 0) {
        case .high: .orange
        case .low: .green
        case .normal, nil: .secondary
        }
        return HStack(spacing: 5) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .scaledFont(10, weight: .heavy)
            Text(String(format: "%.1f L/100 km", value))
                .scaledFont(11, weight: .heavy)
                .monospacedDigit()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.18)))
    }

    // MARK: - Derived values

    private var isEditing: Bool { existingRecord != nil }

    private var litersValue: Double {
        Double(liters.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private var priceValue: Double {
        Double(price.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private var totalValue: Double {
        Double(total.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    /// Instrument reading in km.
    private var odoValue: Int {
        viewModel.distanceUnit.kilometers(fromInput: odo, stored: initialOdo) ?? 0
    }

    private var canSave: Bool {
        odoValue > 0 && litersValue > 0 && totalValue > 0 && !viewModel.isLoading
    }

    private var previousFuelEntry: SDMaintenanceRecord? {
        viewModel.previousFuelRecord(before: date, editing: existingRecord)
    }

    private var odoHint: String? {
        var parts: [String] = []
        // After an odometer change the typed value is the instrument reading;
        // say what it amounts to.
        if let total = viewModel.odometerHint(reading: odo.isEmpty ? nil : odoValue, on: date) {
            parts.append(total)
        }
        if let prev = previousFuelEntry {
            // Compared as the instrument showed it, like the typed value.
            let prevReading = viewModel.instrumentReading(total: prev.odo, on: prev.date)
            var hint = "vorherige Tankung \(Formatters.distance(prevReading, viewModel.distanceUnit))"
            if existingRecord == nil, odoValue + viewModel.odometerOffset(on: date) > prev.odo {
                hint += " · +\(Formatters.distance(odoValue + viewModel.odometerOffset(on: date) - prev.odo, viewModel.distanceUnit))"
            }
            parts.append(hint)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var litersHint: String? {
        var parts: [String] = []
        if let tank = viewModel.motorcycle.fuelTankSize {
            parts.append("Tank max \(String(format: "%g", tank)) L")
        }
        if let avg = averageConsumption {
            parts.append("Ø \(String(format: "%.1f", avg)) L/100 km")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Same robust trailing average the fuel list headlines, so the hint and
    /// the stat strip never show two different "Ø" values.
    private var averageConsumption: Double? {
        let avg = FuelStats.trailingAverageConsumption(
            viewModel.fuelRecords, count: 10)
        return avg > 0 ? avg : nil
    }

    /// Live L/100 km preview, full tank to full tank like the server: none for
    /// a partial fill, and partial fills since the last full one add their litres.
    private var derivedConsumption: Double? {
        let earlier = viewModel.fuelRecords
            .filter { $0.clientId != existingRecord?.clientId }
            .map { FuelStats.Fill(odo: $0.odo, liters: $0.fuelAmount, fullTank: $0.fullTank) }
        // Earlier fills are stored totals, so compare against the total.
        return FuelStats.fullToFullConsumption(
            odo: odoValue + viewModel.odometerOffset(on: date),
            liters: litersValue, fullTank: fullTank, earlier: earlier)
    }

    private var currencyOptions: [String] {
        if !currencies.isEmpty {
            return currencies.map { $0.code }
        }
        return ["CHF", "EUR", "USD", "GBP", "AUD"]
    }

    // MARK: - Date

    /// Compact date row so a missed fill-up can be backdated right when it's
    /// entered (defaults to today; future dates make no sense for a fill-up).
    /// Date and the three switches in one grouped card, like a settings
    /// list, instead of four separate boxes.
    private var optionsGroup: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Datum").scaledFont(14, weight: .semibold)
                Spacer(minLength: Theme.Spacing.s)
                DatePicker("Datum der Tankung", selection: $date, in: ...Date(), displayedComponents: .date)
                    .labelsHidden()
                    .environment(\.locale, Formatters.displayLocale)
                    .tint(Theme.Colors.primary)
            }
            .optionRow()
            Divider().padding(.leading, FormField<EmptyView>.paddingH)
            optionToggle("Voll getankt", isOn: $fullTank)
            Divider().padding(.leading, FormField<EmptyView>.paddingH)
            optionToggle("Additiv", isOn: $fuelAdditiveAdded)
            Divider().padding(.leading, FormField<EmptyView>.paddingH)
            optionToggle("Bleiersatz", isOn: $leadSubstituteAdded)
        }
        .background(RoundedRectangle(cornerRadius: Theme.Radius.field).fill(Theme.Colors.backgroundElevated))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field).stroke(Theme.Glass.border, lineWidth: 0.5))
    }

    private func optionToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).scaledFont(14, weight: .semibold)
        }
        .tint(Theme.Colors.primary)
        .optionRow()
    }

    // MARK: - Fuel station (GPS detection)

    private var stationRow: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "fuelpump.fill")
                .scaledFont(14, weight: .semibold)
                .foregroundStyle(Theme.Colors.primary)
                .frame(width: 22)
            stationContent
        }
        .frame(minHeight: 30)
        .formFieldBox()
    }

    @ViewBuilder
    private var stationContent: some View {
        switch stationState {
        case .idle:
            Button { Task { await detectStation() } } label: {
                Text("Tankstelle in der Nähe suchen")
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Theme.Colors.primary)
            }
            Spacer(minLength: 0)
        case .detecting:
            ProgressView().controlSize(.small)
            Text("Tankstelle wird gesucht…")
                .scaledFont(13)
                .foregroundStyle(Theme.Glass.mutedText)
            Spacer(minLength: 0)
        case .matched:
            VStack(alignment: .leading, spacing: 1) {
                FormLabel("Tankstelle")
                Text(stationName)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(.primary).lineLimit(1)
            }
            Spacer(minLength: 0)
            stationClearButton(label: "Tankstelle entfernen")
        case .suggestCreate:
            // No known station nearby: it is created automatically on save
            // (see `save()`), so the name stays editable until then. The
            // xmark opts out.
            VStack(alignment: .leading, spacing: 2) {
                FormLabel("Neue Tankstelle · wird beim Speichern angelegt")
                TextField("Name der Tankstelle", text: $stationName)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(.primary)
                    .textFieldStyle(.plain)
            }
            Spacer(minLength: 0)
            stationClearButton(label: "Keine Tankstelle anlegen")
        case .denied:
            Text("Standortzugriff verweigert")
                .scaledFont(13).foregroundStyle(Theme.Glass.mutedText)
            Spacer(minLength: 0)
        case .failed:
            Text("Keine Tankstelle gefunden")
                .scaledFont(13).foregroundStyle(Theme.Glass.mutedText)
            Spacer(minLength: 0)
            Button { Task { await detectStation() } } label: {
                Image(systemName: "arrow.clockwise").foregroundStyle(Theme.Colors.primary)
            }
        }
    }

    /// Clear button for the station row: a larger glyph with a full 44pt tap
    /// target. The negative padding keeps the row from growing to 44pt.
    private func stationClearButton(label: String) -> some View {
        Button { clearStation() } label: {
            Image(systemName: "xmark.circle.fill")
                .scaledFont(22)
                .foregroundStyle(Theme.Glass.mutedText)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -7)
        .padding(.trailing, -10)
        .accessibilityLabel(label)
    }

    /// Watchdog against an endless "Tankstelle wird gesucht…" spinner: offline
    /// (or with a slow GPS fix) the row must degrade to the retryable state
    /// instead of spinning forever. Cancel once the lookup resolves.
    private func stationWatchdog(timeout: Duration = .seconds(6)) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, stationState == .detecting else { return }
            stationState = .failed
        }
    }

    private func detectStation() async {
        guard existingRecord == nil else { return }
        stationState = .detecting
        let watchdog = stationWatchdog()
        defer { watchdog.cancel() }
        do {
            let location = try await LocationManager.shared.requestCurrentLocation()
            let coord = location.coordinate
            // If the watchdog already gave up, a late result must not yank the
            // row back while the user may be doing something else with it.
            guard stationState == .detecting else { return }
            stationCoord = coord
            let nearby = try await NetworkManager.shared.fetchNearbyLocations(
                latitude: coord.latitude, longitude: coord.longitude, radiusMeters: 250)
            guard stationState == .detecting else { return }
            if let match = nearby.first {
                locationId = match.id
                stationName = match.name
                if let la = match.latitude, let lo = match.longitude {
                    stationCoord = CLLocationCoordinate2D(latitude: la, longitude: lo)
                }
                stationState = .matched
            } else {
                stationName = (try? await reverseGeocodedName(coord)) ?? ""
                guard stationState == .detecting else { return }
                stationState = .suggestCreate
            }
        } catch LocationManager.LocationError.denied {
            stationState = .denied
        } catch {
            if stationState == .detecting { stationState = .failed }
        }
    }

    /// Creates the unmatched station on the backend so the fuel record gets
    /// linked by `locationId`. Best effort: capped at a few seconds so saving
    /// never hangs offline — on failure the record still keeps the name and
    /// coordinates, just without a station link.
    private func createPendingStation() async {
        guard existingRecord == nil, locationId == nil, stationState == .suggestCreate,
              let coord = stationCoord else { return }
        let name = stationName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let created = await withTaskGroup(of: Location?.self) { group in
            group.addTask {
                try? await NetworkManager.shared.createLocation(
                    name: name, latitude: coord.latitude, longitude: coord.longitude)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let created else { return }
        locationId = created.id
        stationName = created.name
        stationState = .matched
    }

    private func clearStation() {
        locationId = nil
        stationName = ""
        stationState = .idle
    }

    private func reverseGeocodedName(_ coord: CLLocationCoordinate2D) async throws -> String {
        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return "" }
        let items = try await request.mapItems
        guard let item = items.first else { return "" }
        if let name = item.name, !name.isEmpty { return name }
        if let address = item.address?.shortAddress, !address.isEmpty { return address }
        return item.addressRepresentations?.cityWithContext ?? ""
    }

    // MARK: - Coupling logic

    private func recomputeFromLiters() {
        guard litersValue > 0 else { return }
        switch coupleSource {
        case .perLiter:
            if priceValue > 0 {
                total = String(format: "%.2f", priceValue * litersValue)
            }
        case .total:
            if totalValue > 0 {
                price = String(format: "%.2f", totalValue / litersValue)
            }
        }
    }

    private func recomputeTotalFromPrice() {
        guard litersValue > 0, priceValue > 0 else { return }
        total = String(format: "%.2f", priceValue * litersValue)
    }

    private func recomputePriceFromTotal() {
        guard litersValue > 0, totalValue > 0 else { return }
        price = String(format: "%.2f", totalValue / litersValue)
    }

    // MARK: - Helpers

    private static func numberString(_ value: Double) -> String {
        String(format: "%g", value)
    }

    private static func defaultCurrency(for viewModel: MotorcycleDetailViewModel) -> String {
        if let recent = viewModel.fuelRecords
            .first(where: { $0.currency?.isEmpty == false })?
            .currency {
            return recent
        }
        return viewModel.motorcycle.currencyCode ?? "EUR"
    }

    private func currencyMenuLabel(_ code: String) -> String {
        if let match = currencies.first(where: { $0.code == code }), let label = match.label, !label.isEmpty {
            return "\(code) · \(label)"
        }
        return code
    }

    private func refreshCurrencies() async {
        if let fresh = try? await NetworkManager.shared.fetchCurrencies() {
            currencies = fresh
        }
    }

    private func sanitizeDecimal(_ input: String) -> String {
        var result = ""
        var sawSeparator = false
        for char in input {
            if char.isNumber {
                result.append(char)
            } else if (char == "." || char == ",") && !sawSeparator {
                result.append(char)
                sawSeparator = true
            }
        }
        return result
    }

    // MARK: - Save

    private func save() async -> Bool {
        errorMessage = nil
        guard canSave else { return false }
        let pricePerLiter = priceValue
        let totalCost = totalValue

        // Optimistic, offline-first: writes to the local store and queues sync.
        let saved: Bool
        if let record = existingRecord {
            saved = viewModel.updateFuelRecord(
                record,
                odo: odoValue, amount: litersValue, cost: totalCost, pricePerUnit: pricePerLiter,
                currency: currency, date: date, fuelType: fuelType,
                locationName: locationName.isEmpty ? nil : locationName,
                notes: notes.isEmpty ? nil : notes,
                fullTank: fullTank,
                fuelAdditiveAdded: fuelAdditiveAdded,
                leadSubstituteAdded: leadSubstituteAdded
            )
        } else {
            await createPendingStation()
            saved = viewModel.createFuelRecord(
                odo: odoValue, amount: litersValue, cost: totalCost, pricePerUnit: pricePerLiter,
                currency: currency, date: date, fuelType: fuelType,
                locationName: stationName.isEmpty ? (locationName.isEmpty ? nil : locationName) : stationName,
                notes: notes.isEmpty ? nil : notes,
                fullTank: fullTank,
                fuelAdditiveAdded: fuelAdditiveAdded,
                leadSubstituteAdded: leadSubstituteAdded,
                locationId: locationId,
                latitude: stationCoord?.latitude,
                longitude: stationCoord?.longitude
            )
        }
        if !saved {
            errorMessage = "Speichern fehlgeschlagen."
        }
        return saved
    }
}

struct AddFuelView_Previews: PreviewProvider {
    static var previews: some View {
        Color.clear
            .sheet(isPresented: .constant(true)) {
                AddFuelView(viewModel: .mock)
                    .presentationDetents([.large])
                    .presentationCornerRadius(Theme.Radius.sheet)
                    .presentationBackground(.regularMaterial)
            }
    }
}

private extension View {
    /// One row of the grouped options card.
    func optionRow() -> some View {
        padding(.horizontal, FormField<EmptyView>.paddingH)
            .frame(minHeight: 52)
    }
}
