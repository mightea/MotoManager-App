import SwiftUI

/// Switches a bike between a km and a mile instrument. Stored distances are
/// kilometres; on the way to miles the user says whether the existing numbers
/// really are, or were mile readings typed into the km fields. Online-only.
struct OdometerUnitSheet: View {
    @ObservedObject var viewModel: MotorcycleViewModel
    let motorcycle: Motorcycle
    @EnvironmentObject private var connectivity: ConnectivityMonitor

    /// nil until the user has answered; there is no safe default.
    @State private var convert: Bool?
    @State private var errorMessage: String?

    private var toMiles: Bool { motorcycle.distanceUnit == .km }
    private var lastOdo: Int { motorcycle.latestOdo ?? motorcycle.initialOdo }

    var body: some View {
        FormSheet(
            title: toMiles ? "Auf Meilen umstellen" : "Auf Kilometer umstellen",
            canSave: connectivity.isOnline && (!toMiles || convert != nil),
            tracked: [convert],
            error: errorMessage,
            onSave: save
        ) {
            Text(toMiles
                ? "Der Tacho dieses Motorrads zählt Meilen. Eingaben und Anzeigen wechseln auf Meilen."
                : "Eingaben und Anzeigen wechseln auf Kilometer. Gespeicherte Werte ändern sich nicht.")
                .scaledFont(13)
                .foregroundStyle(.secondary)

            if toMiles {
                VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                    FormLabel("Was sind die bisher erfassten Stände?")
                    option(false, title: "Kilometer",
                           text: "Die Werte bleiben gespeichert und werden in Meilen angezeigt: "
                               + "\(Formatters.kilometers(lastOdo)) erscheint als \(Formatters.distance(lastOdo, .mi)).")
                        .accessibilityIdentifier("odometerUnit.keep")
                    option(true, title: "Meilen",
                           text: "Die Zahlen wurden vom Meilentacho abgelesen: aus \(Formatters.kilometers(lastOdo)) wird "
                               + "\(Formatters.distance(DistanceUnit.mi.kilometers(lastOdo), .mi)). Alle Stände werden "
                               + "einmalig umgerechnet und der Verbrauch neu berechnet.")
                        .accessibilityIdentifier("odometerUnit.convert")
                }
                if convert == true {
                    Label("Das Umrechnen lässt sich nicht rückgängig machen. Synchronisiere vorher alle anderen Geräte, "
                        + "damit dort keine Einträge mehr ausstehen.", systemImage: "exclamationmark.triangle")
                        .scaledFont(13)
                        .foregroundStyle(.orange)
                }
            }

            if !connectivity.isOnline {
                Label("Zum Umstellen ist eine Serververbindung erforderlich.", systemImage: "wifi.slash")
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func option(_ value: Bool, title: String, text: String) -> some View {
        let selected = convert == value
        return Button { convert = value } label: {
            HStack(alignment: .top, spacing: Theme.Spacing.m - 4) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .scaledFont(20)
                    .foregroundStyle(selected ? AnyShapeStyle(Theme.Colors.primary) : AnyShapeStyle(.tertiary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).scaledFont(15, weight: .semibold).foregroundStyle(.primary)
                    Text(text)
                        .scaledFont(13)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .formFieldBox(tint: selected ? Theme.Colors.primary : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func save() async -> Bool {
        errorMessage = nil
        let saved = await viewModel.setOdometerUnit(
            toMiles ? .mi : .km, convertReadings: toMiles && convert == true, for: motorcycle)
        if !saved { errorMessage = viewModel.errorMessage ?? "Umstellen fehlgeschlagen." }
        return saved
    }
}
