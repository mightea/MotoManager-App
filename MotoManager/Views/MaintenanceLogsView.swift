import SwiftUI

struct MaintenanceLogsView: View {
    @ObservedObject var viewModel: MotorcycleDetailViewModel
    @ObservedObject var partsVM: PartsViewModel
    @ObservedObject private var settingsStore = UserSettingsStore.shared
    @ObservedObject private var reminders = MaintenanceReminderScheduler.shared
    @ObservedObject private var quickActions = QuickActionRouter.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// The tab's single filter. "Alle" is one timeline of maintenance,
    /// defects and location moves; each other chip narrows it to one kind.
    /// (Replaces the former Mängel/Wartung switch plus a second chip row.)
    enum ServiceFilter: Hashable, CaseIterable {
        case alle, wartung, maengel, standort

        var label: String {
            switch self {
            case .alle: "Alle"
            case .wartung: "Wartung"
            case .maengel: "Mängel"
            case .standort: "Standort"
            }
        }
    }

    /// One row of the timeline: a maintenance group or a defect.
    enum TimelineEntry: Identifiable {
        case record(MaintenanceGroup)
        case issue(SDIssue)
        /// A replaced / rolled-over odometer, marked in the timeline.
        case odometerChange(OdometerChange)

        var id: String {
            switch self {
            case .record(let group): "record-\(group.id)"
            case .issue(let issue): "issue-\(issue.clientId)"
            case .odometerChange(let change): "odometer-change-\(change.id)"
            }
        }

        /// ISO day (`yyyy-MM-dd`) for sorting and year buckets.
        var day: String {
            switch self {
            case .record(let group): String(group.date.prefix(10))
            case .issue(let issue): String(issue.date.prefix(10))
            case .odometerChange(let change): String(change.date.prefix(10))
            }
        }

        /// Entries of the change's own day were read off the new instrument,
        /// so in the newest-first list the marker sits below them.
        var sortRank: Int {
            if case .odometerChange = self { 1 } else { 0 }
        }
    }

    @State private var filter: ServiceFilter = .alle
    @State private var showingSearch = false
    @State private var showingIntervals = false
    @State private var showingStatistics = false
    @EnvironmentObject private var fleetVM: MotorcycleViewModel
    @State private var searchText = ""
    @State private var selectedRecord: SDMaintenanceRecord?
    @State private var showingAddIssue = false
    @State private var editingIssue: SDIssue?
    @State private var pendingIssueDelete: SDIssue?
    @State private var showingAddMaintenance = false
    /// "Als Wartung erfassen": the defect the new maintenance entry resolves.
    @State private var resolvingIssue: SDIssue?
    /// Resolved defects stay out of the way until asked for.
    @State private var showingDoneIssues = false
    /// A spare part linked to a defect, opened from under the defect's row.
    @State private var openedPart: SDPart?
    @ObservedObject private var issueLinks = IssuePartLinkStore.shared

    private var serviceRecords: [SDMaintenanceRecord] {
        viewModel.serviceRecords
    }

    /// Records that are actual maintenance (location moves excluded) — the
    /// basis for the segment badge and the "Letzte Wartung" stat.
    private var wartungRecords: [SDMaintenanceRecord] {
        serviceRecords.filter { $0.category != .location }
    }

    /// The maintenance slice the current filter selects.
    private var historyRecords: [SDMaintenanceRecord] {
        switch filter {
        case .wartung: wartungRecords
        case .standort: serviceRecords.filter { $0.category == .location }
        case .alle: serviceRecords
        case .maengel: []
        }
    }

    private var openIssuesCount: Int {
        viewModel.openIssuesCount
    }

    private var currentYearShort: String {
        String(Calendar.current.component(.year, from: Date()))
    }

    /// Costs of the current year's service records (dates are ISO strings).
    private var yearCost: Double {
        wartungRecords
            .filter { $0.date.hasPrefix(currentYearShort) }
            .compactMap { $0.cost }
            .reduce(0, +)
    }

    private var intervalInsights: [MaintenanceInsight] {
        MaintenanceIntervalsEngine.insights(
            records: serviceRecords, currentOdo: currentOdo, settings: settingsStore.settings)
    }

    /// Cheap change key for the reminder rescheduling: the reminder dates
    /// only depend on each item's due date.
    private var reminderSignature: String {
        let items = intervalInsights.map { "\($0.key)@\(Int($0.nextDate.timeIntervalSince1970))" }
        return "\(reminders.isEnabled)|" + items.joined(separator: ",")
    }

    /// Most recent *real* maintenance — a location move must not read as
    /// "Letzte Wartung" in the stat strip.
    private var lastEntry: SDMaintenanceRecord? { wartungRecords.first }

    private var currency: String {
        lastEntry?.currency ?? viewModel.motorcycle.currencyCode ?? "EUR"
    }

    /// Free-text filter over the current history slice (summary, notes,
    /// location) — long histories span years, and "the entry where I changed
    /// the fork oil" shouldn't require scrolling through them.
    private var searchedRecords: [SDMaintenanceRecord] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return historyRecords }
        return historyRecords.filter { record in
            [record.summary, record.recordDescription, record.locationName]
                .compactMap { $0?.lowercased() }
                .contains { $0.contains(query) }
        }
    }

    private var searchedIssues: [SDIssue] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.issues }
        return viewModel.issues.filter {
            "\($0.title) \($0.recordDescription ?? "")".localizedStandardContains(query)
        }
    }

    private var openIssues: [SDIssue] { searchedIssues.filter { !Self.isDone($0) } }
    private var doneIssues: [SDIssue] { searchedIssues.filter { Self.isDone($0) } }

    private static func isDone(_ issue: SDIssue) -> Bool { issue.status.lowercased() == "done" }

    /// Composite maintenance groups (same date+odo+category merge, children
    /// folded in) plus — under "Alle" — the defects, newest first, bucketed by
    /// year. Each year carries its maintenance cost for the section header.
    private var timeline: [(year: String, entries: [TimelineEntry], cost: Double)] {
        let groups = MaintenanceGrouper.group(searchedRecords, locations: viewModel.userLocations)
        var entries = groups.map(TimelineEntry.record)
        if filter == .alle {
            entries += searchedIssues.map(TimelineEntry.issue)
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                entries += viewModel.motorcycle.odometerChangeList.map(TimelineEntry.odometerChange)
            }
        }
        entries.sort { ($0.day, $1.sortRank) > ($1.day, $0.sortRank) }

        var sections: [(year: String, entries: [TimelineEntry], cost: Double)] = []
        for entry in entries {
            let year = String(entry.day.prefix(4))
            var cost: Double = 0
            if case .record(let group) = entry { cost = group.cost }
            if sections.last?.year == year {
                sections[sections.count - 1].entries.append(entry)
                sections[sections.count - 1].cost += cost
            } else {
                sections.append((year: year, entries: [entry], cost: cost))
            }
        }
        return sections
    }

    private var currentOdo: Int {
        viewModel.motorcycle.latestOdo
            ?? serviceRecords.map(\.odo).max()
            ?? viewModel.motorcycle.initialOdo
    }

    var body: some View {
        MotorcycleWorkspace(motorcycle: viewModel.motorcycle, type: .service, menuActions: filter == .maengel ? [] : [
            WorkspaceMenuAction(title: "Mangel erfassen", systemImage: "exclamationmark.bubble") { showingAddIssue = true }
        ]) {
            WorkspaceAction(filter == .maengel ? "Mangel erfassen" : "Wartung erfassen", systemImage: "plus",
                            prominent: true) {
                if filter == .maengel { showingAddIssue = true } else { showingAddMaintenance = true }
            }
            .keyboardShortcut("n", modifiers: .command)
        } content: {
            RecordBrowser(selection: $selectedRecord, title: "Wartung & Mängel",
                          emptyTitle: "Wartung auswählen", systemImage: "checklist",
                          overview: AnyView(attentionOverview)) {
                serviceList
            } detail: { record in
                MaintenanceDetailView(record: record, viewModel: viewModel, partsVM: partsVM)
            }
        }
        .onChange(of: filter) { _, _ in selectedRecord = nil }
        // Consume the "Mangel erfassen" App Shortcut. `initial: true` covers
        // a cold launch where the intent fired before this view existed.
        .onChange(of: quickActions.pending, initial: true) { _, action in
            guard action == .addIssue else { return }
            quickActions.pending = nil
            filter = .maengel
            showingAddIssue = true
        }
        // Local reminders follow the insights shown here; this is the only
        // place that has the bike's records, so each bike is (re)scheduled
        // when its Wartung tab is on screen.
        .onChange(of: reminderSignature, initial: true) { _, _ in
            reminders.schedule(for: viewModel.motorcycle, insights: intervalInsights)
        }
        .onReceive(viewModel.$serviceRecords) { records in
            if let selectedRecord, !records.contains(where: { $0.clientId == selectedRecord.clientId }) {
                self.selectedRecord = nil
            }
        }
        .alert("Mangel löschen?", isPresented: Binding(
            get: { pendingIssueDelete != nil },
            set: { if !$0 { pendingIssueDelete = nil } }
        ), presenting: pendingIssueDelete) { issue in
            Button("Abbrechen", role: .cancel) {}
            Button("Löschen", role: .destructive) { _ = viewModel.deleteIssue(issue) }
        } message: { issue in
            Text(issue.title)
        }
        .sheet(isPresented: $showingAddIssue) {
            AddIssueView(viewModel: viewModel)
                .glassSheet()
        }
        .sheet(item: $editingIssue) { issue in
            AddIssueView(viewModel: viewModel, existingIssue: issue, partsVM: partsVM)
                .glassSheet()
        }
        .sheet(isPresented: $showingAddMaintenance) {
            AddMaintenanceView(viewModel: viewModel)
                .glassSheet()
        }
        .sheet(isPresented: $showingIntervals) {
            intervalsSheet
                .glassSheet()
        }
        .sheet(item: $resolvingIssue) { issue in
            AddMaintenanceView(viewModel: viewModel, resolvingIssue: issue) { _ in
                _ = viewModel.setIssueStatus(issue, status: "done")
            }
            .glassSheet()
        }
    }

    private var serviceList: some View {
        List {
            // Search is on demand on phones (the icon in the filter row);
            // wide layouts keep the column title and field as before.
            if sizeClass == .regular || showingSearch || !searchText.isEmpty {
                WorkspaceListHeader(searchText: $searchText, prompt: filter == .maengel ? "Mängel durchsuchen …" : "Verlauf durchsuchen …")
            }
            if sizeClass != .regular {
                // Wide layouts show this in the overview column instead.
                attentionCard
            }
            Section {
                filterBar
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if filter == .maengel {
                issuesContent
            } else {
                timelineContent
            }
            WorkspaceListFooter()
        }
        .accessibilityIdentifier("service.history")
        .navigationDestination(isPresented: $showingStatistics) {
            StatisticsView(fleetVM: fleetVM, detailVM: viewModel, pushed: true)
        }
        .navigationDestination(item: $openedPart) { part in
            PartDetailView(part: part, viewModel: partsVM)
        }
        // The linked-part lines under defects read the inventory.
        .onAppear { if partsVM.parts.isEmpty { partsVM.reloadLocal() } }
        .alignsWorkspaceColumn(.list)
        .tracksWorkspaceHeader()
        .workspaceListStyle()
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.Colors.background)
        .refreshable {
            await viewModel.reconnect()
        }
    }

    private var attentionOverview: some View {
        List {
            OverviewTitle("Wartung im Blick")
            Section { StatTileGrid(statTiles).cardRow() }
            if filter != .maengel && !unresolvedIssues.isEmpty {
                Section { unresolvedIssuesCard }
                    .cardRow()
            }
            if !intervalInsights.isEmpty {
                Section {
                    ForEach(intervalInsights.sorted { $0.nextDate < $1.nextDate }) { insight in
                        IntervalProgressRow(insight: insight, currentOdo: currentOdo, unit: viewModel.distanceUnit)
                    }
                } header: {
                    HStack {
                        Text("Service-Intervalle")
                        Spacer()
                        Text("nach Fälligkeit").textCase(nil)
                    }
                }
            }
        }
        .accessibilityIdentifier("service.overview")
        .alignsWorkspaceColumn(.overview)
        .workspaceListStyle()
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.Colors.background)
        // The title is the first row, on the list column's baseline.
        .toolbar(.hidden, for: .navigationBar)
    }

    /// Every unresolved issue, regardless of the list's search.
    private var unresolvedIssues: [SDIssue] {
        viewModel.issues.filter { !Self.isDone($0) }
    }

    /// Open issues in one bordered card, each with a one-tap "Erledigt".
    private var unresolvedIssuesCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.m - 4) {
            Text(unresolvedIssues.count == 1 ? "1 OFFENER MANGEL" : "\(unresolvedIssues.count) OFFENE MÄNGEL")
                .font(.caption.weight(.heavy))
                .foregroundStyle(.orange)
            ForEach(unresolvedIssues, id: \.clientId) { issue in
                HStack(spacing: Theme.Spacing.m - 4) {
                    Button { editingIssue = issue } label: {
                        HStack(spacing: Theme.Spacing.m - 4) {
                            Image(systemName: "exclamationmark")
                                .font(.headline.weight(.heavy))
                                .foregroundStyle(.orange)
                                .frame(width: 36, height: 36)
                                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: Theme.Radius.controlInner))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.title)
                                    .font(.subheadline.weight(.bold))
                                    .lineLimit(2)
                                Text(issueSubtitle(issue))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("service.issue.\(issue.clientId)")
                    Button("Erledigt") { _ = viewModel.setIssueStatus(issue, status: "done") }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(Theme.Colors.primary)
                        .accessibilityLabel("\(issue.title) als erledigt markieren")
                }
            }
        }
        .padding(Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.backgroundElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(Color.orange.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("service.unresolvedIssues")
    }

    private func issueSubtitle(_ issue: SDIssue) -> String {
        var parts = ["seit \(Formatters.dayMonthName(issue.date))"]
        if let note = issue.recordDescription?.split(separator: "\n").first, !note.isEmpty {
            parts.append(String(note))
        }
        return parts.joined(separator: " · ")
    }

    private var statTiles: [StatTile] {
        [
            StatTile(
                eyebrow: "Kosten \(currentYearShort)",
                value: Formatters.currency(yearCost, code: currency, fractionDigits: 0),
                accent: Theme.Colors.primary
            ),
            StatTile(
                eyebrow: "Letzte Wartung",
                value: lastEntry.map { Formatters.dayMonth($0.date) } ?? "—",
                unit: lastEntry.map { "bei \(Formatters.distance($0.odo, viewModel.distanceUnit))" }
            ),
            intervalTile
        ]
    }

    /// Interval health at a glance, colored like `ServiceIntervalsCard`:
    /// overdue beats due beats all-ok.
    private var intervalTile: StatTile {
        let overdue = intervalInsights.filter { $0.status == .overdue }.count
        let due = intervalInsights.filter { $0.status == .due }.count
        if overdue > 0 {
            return StatTile(
                eyebrow: "Intervalle", value: "\(overdue)",
                unit: "überfällig", accent: Theme.Colors.accent)
        }
        if due > 0 {
            return StatTile(
                eyebrow: "Intervalle", value: "\(due)",
                unit: "fällig", accent: .orange)
        }
        return StatTile(
            eyebrow: "Intervalle", value: "OK",
            unit: "alles im Plan", accent: .green)
    }

    @ViewBuilder
    private var issuesContent: some View {
        if viewModel.showsLoadingPlaceholders && viewModel.issues.isEmpty {
            Section {
                ForEach(0..<3, id: \.self) { _ in
                    IssueRow.placeholder
                        .redacted(reason: .placeholder)
                }
            }
        } else if viewModel.issues.isEmpty {
            Section {
                ListEmptyState {
                    Label("Super! Keine Mängel", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } description: {
                    Text("Es sind keine offenen Mängel für \(viewModel.motorcycle.make) \(viewModel.motorcycle.model) erfasst.")
                } actions: {
                    Button("Mangel erfassen", systemImage: "plus") { showingAddIssue = true }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else if searchedIssues.isEmpty {
            Section { ContentUnavailableView.search(text: searchText) }
        } else {
            if openIssues.isEmpty {
                // Everything is resolved: say so instead of showing nothing
                // above the collapsed "Erledigt" section.
                Section {
                    Label("Keine offenen Mängel", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.subheadline.weight(.semibold))
                }
            } else {
                Section {
                    ForEach(openIssues, id: \.clientId) { issue in
                        issueRow(issue)
                    }
                }
                .listRowInsets(denseRowInsets)
            }
            if !doneIssues.isEmpty {
                doneIssuesSection
            }
        }
    }

    /// Resolved defects, collapsed by default — they're history, not a to-do.
    private var doneIssuesSection: some View {
        Section {
            if showingDoneIssues {
                ForEach(doneIssues, id: \.clientId) { issue in
                    issueRow(issue)
                        .opacity(0.75)
                }
                .listRowInsets(denseRowInsets)
            }
        } header: {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { showingDoneIssues.toggle() }
            } label: {
                HStack {
                    Text("Erledigt")
                    Spacer()
                    Text("\(doneIssues.count)")
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .scaledFont(11, weight: .semibold)
                        .rotationEffect(.degrees(showingDoneIssues ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingDoneIssues ? "Erledigte Mängel ausblenden" : "\(doneIssues.count) erledigte Mängel anzeigen")
        }
    }

    /// One defect row: tap edits; swipe leading toggles done/open; the
    /// context menu adds "Als Wartung erfassen" (repair entry that closes
    /// the defect) and delete.
    private func issueRow(_ issue: SDIssue) -> some View {
        let done = Self.isDone(issue)
        let linkedParts = issueLinks.parts(forIssue: issue.clientId)
            .compactMap { partsVM.part(clientId: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 6) {
            Button { editingIssue = issue } label: {
                IssueRow(issue: issue, unit: viewModel.distanceUnit)
            }
            .buttonStyle(.plain)
            ForEach(linkedParts, id: \.clientId) { part in
                linkedPartLine(part)
            }
        }
        // Explicit, like the maintenance rows: the wide-layout list column
        // otherwise paints unstyled rows grey.
        .cardRowBackground(Theme.Colors.backgroundElevated)
        .accessibilityIdentifier("service.issue.\(issue.clientId)")
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if done {
                Button {
                    _ = viewModel.setIssueStatus(issue, status: "new")
                } label: {
                    Label("Wieder öffnen", systemImage: "arrow.uturn.backward.circle.fill")
                }
                .tint(.orange)
            } else {
                Button {
                    _ = viewModel.setIssueStatus(issue, status: "done")
                } label: {
                    Label("Erledigt", systemImage: "checkmark.circle.fill")
                }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                pendingIssueDelete = issue
            } label: {
                Label("Löschen", systemImage: "trash")
            }
            .tint(.red)
        }
        .contextMenu {
            if done {
                Button("Wieder öffnen", systemImage: "arrow.uturn.backward.circle") {
                    _ = viewModel.setIssueStatus(issue, status: "new")
                }
            } else {
                Button("Erledigt", systemImage: "checkmark.circle") {
                    _ = viewModel.setIssueStatus(issue, status: "done")
                }
                Button("Als Wartung erfassen", systemImage: "wrench.and.screwdriver") {
                    resolvingIssue = issue
                }
            }
            Button("Bearbeiten", systemImage: "pencil") { editingIssue = issue }
            Divider()
            Button("Löschen", systemImage: "trash", role: .destructive) { pendingIssueDelete = issue }
        }
        .sensoryFeedback(.success, trigger: issue.status) { _, new in new.lowercased() == "done" }
    }


    /// "Teil auf Lager: Bremsbeläge · 2 Stk →" / "Teil verknüpft: … · nicht
    /// auf Lager" under a defect, like the webapp; opens the part.
    private func linkedPartLine(_ part: SDPart) -> some View {
        let onHand = partsVM.onHand(for: part)
        let text = onHand > 0
            ? "Teil auf Lager: \(part.name) · \(onHand) Stk →"
            : "Teil verknüpft: \(part.name) · nicht auf Lager"
        return Button { openedPart = part } label: {
            Text(text.uppercased())
                .scaledFont(11, weight: .semibold)
                .monospaced()
                .foregroundStyle(onHand > 0 ? Theme.Colors.primary : Color.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 42) // under the title, past the status icon
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(text)
        .accessibilityIdentifier("service.issue.part.\(part.clientId)")
    }

    // MARK: - Attention card

    /// The phone summary: open defects and interval health, one line each.
    /// Replaces the cost/last-service stat card, the intervals card and the
    /// Mängel/Wartung switch that used to stack above the history.
    private var attentionCard: some View {
        Section {
            Button { filter = .maengel } label: {
                AttentionRow(color: openIssuesCount > 0 ? .orange : .green,
                             title: openIssuesTitle, detail: openIssuesDetail)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("service.attention.issues")

            if !intervalInsights.isEmpty {
                let status = intervalStatus
                Button { showingIntervals = true } label: {
                    AttentionRow(color: status.color, title: status.title, detail: status.detail)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("service.attention.intervals")
            }
            if !StatisticsPlacement.usesTab {
                Button { showingStatistics = true } label: { StatisticsLinkRow(detailVM: viewModel) }
                    .buttonStyle(.plain)
            }
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    }

    private var openIssuesTitle: String {
        switch openIssuesCount {
        case 0: "Keine offenen Mängel"
        case 1: "1 offener Mangel"
        default: "\(openIssuesCount) offene Mängel"
        }
    }

    /// First word of the newest open defects: "Vergaser, Rücklicht".
    private var openIssuesDetail: String? {
        let titles = viewModel.issues
            .filter { !Self.isDone($0) }
            .prefix(2)
            .map { $0.title.split(separator: " ").first.map(String.init) ?? $0.title }
        return titles.isEmpty ? nil : titles.joined(separator: ", ")
    }

    /// Worst bucket wins: overdue, then due, then "all in plan".
    private var intervalStatus: (color: Color, title: String, detail: String?) {
        let overdue = intervalInsights.filter { $0.status == .overdue }.sorted { $0.nextDate < $1.nextDate }
        if let worst = overdue.first {
            let title = overdue.count == 1 ? "1 Intervall überfällig" : "\(overdue.count) Intervalle überfällig"
            return (Theme.Colors.accent, title, worst.label)
        }
        let due = intervalInsights.filter { $0.status == .due }.sorted { $0.nextDate < $1.nextDate }
        if let next = due.first {
            let title = due.count == 1 ? "1 Intervall bald fällig" : "\(due.count) Intervalle bald fällig"
            return (.orange, title, "\(next.label) \(Self.shortMonthYear(next.nextDate))")
        }
        let count = intervalInsights.count
        let next = intervalInsights.min { $0.nextDate < $1.nextDate }
        return (.green,
                count == 1 ? "1 Intervall im Plan" : "\(count) Intervalle im Plan",
                next.map { "\($0.label) \(Self.shortMonthYear($0.nextDate))" })
    }

    private static let shortMonthYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Formatters.displayLocale
        f.dateFormat = "MM/yy"
        return f
    }()

    private static func shortMonthYear(_ date: Date) -> String {
        shortMonthYearFormatter.string(from: date)
    }

    private var intervalsSheet: some View {
        NavigationStack {
            // Same rows as the iPad overview: progress bar, rule and due date,
            // soonest first.
            List {
                Section {
                    ForEach(intervalInsights.sorted { $0.nextDate < $1.nextDate }) { insight in
                        IntervalProgressRow(insight: insight, currentOdo: currentOdo, unit: viewModel.distanceUnit)
                    }
                } header: {
                    HStack {
                        Text("Nach Fälligkeit")
                        Spacer()
                        Text(intervalInsights.count == 1 ? "1 Intervall" : "\(intervalInsights.count) Intervalle")
                    }
                }
            }
            .workspaceListStyle()
            .scrollContentBackground(.hidden)
            .background(Theme.Colors.background)
            .navigationTitle("Service-Intervalle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { showingIntervals = false }
                }
            }
        }
    }

    // MARK: - Filter

    /// "Alle · Wartung · Mängel · Standort" chips plus the search toggle.
    /// `.plain` buttons are load-bearing — multiple non-plain Buttons in one
    /// List row fire *all* their actions on a row tap, so the last one always
    /// won and the filter stuck.
    private var filterBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(ServiceFilter.allCases, id: \.self) { option in
                        filterChip(option)
                    }
                }
            }
            .scrollIndicators(.hidden)

            if sizeClass != .regular {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showingSearch.toggle()
                        if !showingSearch { searchText = "" }
                    }
                } label: {
                    Image(systemName: showingSearch ? "xmark" : "magnifyingglass")
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Theme.Colors.backgroundElevated))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showingSearch ? "Suche schliessen" : "Verlauf durchsuchen")
                .accessibilityIdentifier("service.search")
            }
        }
        .animation(.easeOut(duration: 0.18), value: filter)
        .sensoryFeedback(.selection, trigger: filter)
    }

    private func chipCount(_ option: ServiceFilter) -> Int? {
        switch option {
        case .wartung: wartungRecords.isEmpty ? nil : wartungRecords.count
        case .maengel: openIssuesCount == 0 ? nil : openIssuesCount
        case .alle, .standort: nil
        }
    }

    private func filterChip(_ option: ServiceFilter) -> some View {
        let isActive = filter == option
        let count = chipCount(option)
        return Button {
            filter = option
        } label: {
            HStack(spacing: 4) {
                Text(option.label)
                if let count {
                    Text("\(count)")
                        .monospacedDigit()
                        .opacity(0.7)
                }
            }
            .scaledFont(13, weight: .semibold)
            .lineLimit(1)
            .foregroundStyle(isActive ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(
                Capsule().fill(isActive ? AnyShapeStyle(Theme.Colors.primary) : AnyShapeStyle(Theme.Colors.backgroundElevated))
            )
            // Keep the ~44pt hit target (HIG) without the visual bulk.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(option.label), \($0)" } ?? option.label)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityIdentifier("service.filter.\(option)")
    }

    // MARK: - Timeline

    private var denseRowInsets: EdgeInsets {
        EdgeInsets(top: Theme.Spacing.rowV, leading: 12, bottom: Theme.Spacing.rowV, trailing: 12)
    }

    private func yearHeader(_ year: String, cost: Double) -> some View {
        HStack {
            Text(year)
            Spacer()
            if cost > 0 {
                Text(Formatters.currency(cost, code: currency, fractionDigits: 0))
                    .monospacedDigit()
            }
        }
        .scaledFont(13, weight: .semibold)
        .foregroundStyle(.secondary)
        .textCase(nil)
    }

    @ViewBuilder
    private var timelineContent: some View {
        let sections = timeline
        if viewModel.showsLoadingPlaceholders && serviceRecords.isEmpty {
            Section {
                ForEach(0..<4, id: \.self) { _ in
                    MaintenanceGroupRow.placeholder
                        .redacted(reason: .placeholder)
                }
            }
            .listRowInsets(denseRowInsets)
        } else if sections.isEmpty {
            Section {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ListEmptyState {
                        Label(
                            filter == .standort ? "Keine Standortwechsel" : "Keine Wartung erfasst",
                            systemImage: filter == .standort ? "mappin.and.ellipse" : "wrench.and.screwdriver.fill"
                        )
                    } description: {
                        Text(filter == .standort
                            ? "Standortwechsel tauchen hier auf."
                            : "Reparaturen und Wartungen tauchen hier auf.")
                    } actions: {
                        Button("Eintrag erfassen", systemImage: "plus") { showingAddMaintenance = true }
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else {
            ForEach(sections, id: \.year) { section in
                Section {
                    ForEach(section.entries) { entry in
                        switch entry {
                        case .record(let group):
                            Button {
                                selectedRecord = group.primary
                            } label: {
                                MaintenanceGroupRow(group: group, fallbackCurrency: currency, unit: viewModel.distanceUnit)
                            }
                            .buttonStyle(.plain)
                            .selectedRecord(selectedRecord?.clientId == group.primary?.clientId)
                        case .issue(let issue):
                            issueRow(issue)
                        case .odometerChange(let change):
                            OdometerChangeRow(change: change, unit: viewModel.distanceUnit)
                        }
                    }
                } header: {
                    yearHeader(section.year, cost: section.cost)
                }
                .listRowInsets(denseRowInsets)
            }
        }
    }

}

// MARK: - Odometer change row

/// Timeline marker for a replaced / rolled-over odometer. Entries above it
/// were read off the new instrument. Edited from "Motorrad bearbeiten".
private struct OdometerChangeRow: View {
    let change: OdometerChange
    let unit: DistanceUnit

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.badge)
                    .fill(Theme.Colors.primary)
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(change.isRollover ? "Tacho übergelaufen" : "Tacho ersetzt")
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(.primary)
                Text("\(Formatters.dayMonthName(change.date)) · \(Formatters.distance(change.readingBefore, unit)) → "
                    + "\(Formatters.distance(change.readingAfter, unit)) · seither "
                    + "\(change.offset >= 0 ? "+" : "−") \(Formatters.distance(abs(change.offset), unit))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .cardRowBackground(Theme.Colors.primary.opacity(0.10))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Attention row

private struct AttentionRow: View {
    let color: Color
    let title: String
    let detail: String?

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .scaledFont(15, weight: .semibold)
                .foregroundStyle(.primary)
                .lineLimit(1)
                // The status must stay whole on an SE; the detail truncates.
                .layoutPriority(1)
            Spacer(minLength: 8)
            if let detail {
                Text(detail)
                    .scaledFont(13)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .scaledFont(11, weight: .semibold)
                .foregroundStyle(.tertiary)
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}


// MARK: - Issue row

private struct IssueRow: View {
    let issue: SDIssue
    let unit: DistanceUnit

    /// Skeleton stand-in for the loading state (rendered `.redacted`).
    static var placeholder: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: Theme.Radius.controlInner)
                .fill(.quaternary)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text("Bremslicht flackert")
                Text("OFFEN · 15. Aug. 2026 · 12'345 km")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    /// Two lines, like the maintenance rows: what's wrong, then date and the
    /// first line of the note. The status sits in a pill on the right.
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.badge)
                    .fill(statusColor.opacity(0.16))
                Image(systemName: statusIcon)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(statusColor)
            }
            .frame(width: 32, height: 32)
            .overlay(alignment: .topTrailing) {
                if issue.syncState.isPending { PendingBadge().offset(x: 5, y: -5) }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(subtitle)
                    .scaledFont(12.5)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(statusLabel)
                .scaledFont(11, weight: .bold)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(statusColor.opacity(0.16)))
                .foregroundStyle(pillTextColor)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(statusLabel) Mangel: \(issue.title), \(Formatters.mediumDate(issue.date)), \(Formatters.spokenOdometer(issue.odo, unit))")
    }

    /// Color follows the *status*, not the priority: elsewhere in the app
    /// green means "ok/done", so an open defect must never render green.
    /// Open defects are orange (red for high priority), in-progress is the
    /// app accent, and only resolved defects turn green.
    private var statusColor: Color {
        switch issue.status.lowercased() {
        case "done": return .green
        case "in_progress": return Theme.Colors.primary
        default: return issue.priority.lowercased() == "high" ? Theme.Colors.accent : .orange
        }
    }

    /// Darker shade of the status color, so the pill text keeps contrast on
    /// its tinted background.
    private var pillTextColor: Color {
        switch issue.status.lowercased() {
        case "done": return Color(light: Color(hex: 0x166534), dark: .green)
        case "in_progress": return Theme.Colors.primary
        default:
            return issue.priority.lowercased() == "high"
                ? Theme.Colors.accent
                : Color(light: Color(hex: 0x9A3412), dark: .orange)
        }
    }

    private var subtitle: String {
        let note = issue.recordDescription?
            .split(whereSeparator: \.isNewline).first
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        return [Formatters.dayMonthName(issue.date), note]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")
    }

    private var statusIcon: String {
        switch issue.status.lowercased() {
        case "done": return "checkmark.circle.fill"
        case "in_progress": return "wrench.adjustable.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var statusLabel: String {
        switch issue.status.lowercased() {
        case "in_progress": return "In Arbeit"
        case "done": return "Erledigt"
        default: return "Offen"
        }
    }
}

// MARK: - Composite group row (webapp maintenance-list style)

private struct MaintenanceGroupRow: View {
    let group: MaintenanceGroup
    let fallbackCurrency: String
    let unit: DistanceUnit

    /// Skeleton stand-in for the loading state (rendered `.redacted`).
    static var placeholder: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: Theme.Radius.badge)
                .fill(.quaternary)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Ölwechsel, Kette gespannt")
                Text("15. Aug. · 12'345 km")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    /// Two lines: what was done (the summaries), then when and where on the
    /// odometer. Cost sits on the right; the year header carries the total.
    /// The category is the icon alone, in neutral grey — colour is reserved
    /// for defects, so orange keeps meaning "needs attention".
    var body: some View {
        let category = group.category
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.badge)
                    .fill(Color.primary.opacity(0.06))
                Image(systemName: category.icon)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 32, height: 32)
            .overlay(alignment: .topTrailing) {
                if group.isPending { PendingBadge().offset(x: 5, y: -5) }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(subtitle)
                    .scaledFont(12.5)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if group.cost > 0 {
                Text(Formatters.currency(group.cost, code: group.currency ?? fallbackCurrency, fractionDigits: 0))
                    .scaledFont(14, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var title: String {
        group.summaries.isEmpty ? group.category.label : group.summaries.joined(separator: ", ")
    }

    /// "2. Aug. · 83'420 km · Reparatur": the category name only where the
    /// summary is free text and doesn't already say what kind of job it was.
    private var subtitle: String {
        var parts = [Formatters.dayMonthName(group.date)]
        if group.odo > 0 { parts.append(Formatters.distance(group.odo, unit)) }
        if group.count > 1 { parts.append("\(group.count) Einträge") }
        if let positions = MaintenanceGrouper.tirePositions(group) { parts.append(positions) }
        switch group.category {
        case .repair, .general, .brakepad, .brakerotor, .chain:
            if title != group.category.label { parts.append(group.category.label) }
        default:
            break
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = ["\(group.category.label): \(group.summaries.joined(separator: ", "))"]
        parts.append("am \(Formatters.mediumDate(group.date))")
        parts.append(Formatters.spokenOdometer(group.odo, unit))
        if group.count > 1 { parts.append("\(group.count) Einträge") }
        if group.cost > 0 {
            parts.append("Kosten \(Formatters.currency(group.cost, code: group.currency ?? fallbackCurrency, fractionDigits: 0))")
        }
        return parts.joined(separator: ", ")
    }
}

struct MaintenanceLogsView_Previews: PreviewProvider {
    static var previews: some View {
        ZStack {
            LiquidBackgroundView().ignoresSafeArea()
            MaintenanceLogsView(viewModel: .mock, partsVM: PartsViewModel())
        }
    }
}

/// One interval with how much of it is used up and when it is due.
private struct IntervalProgressRow: View {
    let insight: MaintenanceInsight
    let currentOdo: Int
    let unit: DistanceUnit

    private var months: (used: Int, total: Int) {
        let calendar = Calendar.current
        let total = max(1, calendar.dateComponents([.month], from: insight.lastDate, to: insight.nextDate).month ?? 12)
        let used = max(0, calendar.dateComponents([.month], from: insight.lastDate, to: Date()).month ?? 0)
        return (used, total)
    }

    /// Time or km, whichever is further along.
    private var fraction: Double {
        let byTime = Double(months.used) / Double(months.total)
        var byKm = 0.0
        if let interval = insight.intervalKms, interval > 0, let since = insight.kmsSinceLast {
            byKm = Double(since) / Double(interval)
        }
        return min(1, max(byTime, byKm))
    }

    private var tint: Color {
        switch insight.status {
        case .overdue: Theme.Colors.accent
        case .due: .orange
        case .ok: Theme.Colors.primary
        }
    }

    private var rule: String {
        var parts = [insight.intervalYears == 1 ? "jedes Jahr" : "alle \(insight.intervalYears) Jahre"]
        if let kms = insight.intervalKms { parts.append(Formatters.distance(kms, unit)) }
        return parts.joined(separator: " · ")
    }

    private var progressText: String {
        var text = "\(min(months.used, months.total)) von \(months.total) Monaten"
        if let since = insight.kmsSinceLast, since > 0 { text += " · \(Formatters.distance(since, unit))" }
        return text
    }

    private var due: String {
        insight.nextDate.formatted(.dateTime.month(.abbreviated).year().locale(Formatters.displayLocale))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.m) {
                titles.frame(width: 150, alignment: .leading)
                bar
                Text(due)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(insight.status == .ok ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
                    .frame(width: 96, alignment: .trailing)
            }
            .frame(minWidth: 420)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    titles
                    Spacer()
                    Text(due).font(.subheadline.weight(.bold))
                        .foregroundStyle(insight.status == .ok ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
                }
                bar
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(insight.label), \(rule), \(progressText), fällig \(due)")
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(insight.label).font(.subheadline.weight(.bold)).lineLimit(1)
            Text(rule).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var bar: some View {
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(tint).frame(width: max(8, proxy.size.width * fraction))
                }
            }
            .frame(height: 8)
            Text(progressText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}
