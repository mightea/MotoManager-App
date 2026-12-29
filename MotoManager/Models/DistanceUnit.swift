import Foundation

/// What a bike's instrument counts in (backend migration 070).
///
/// Every stored distance, on the server and in SwiftData, is in kilometres.
/// A mile bike is shown and edited in miles; conversion happens only at that
/// edge: `Formatters.distance` for display, `kilometers(fromInput:stored:)`
/// for the forms.
enum DistanceUnit: String, CaseIterable {
    case km, mi

    private static let kmPerMile = 1.609344

    /// Kilometres in one unit; factor for "cost per km" → "cost per mile".
    var kilometersPerUnit: Double { self == .mi ? Self.kmPerMile : 1 }

    var name: String { self == .mi ? "Meilen" : "Kilometer" }

    /// A stored distance in whole units.
    func value(fromKilometers km: Int) -> Int {
        self == .mi ? Int((Double(km) / Self.kmPerMile).rounded()) : km
    }

    /// Whole kilometres for a distance in this unit. Whole miles survive the
    /// round trip: `value(fromKilometers: kilometers(x)) == x`.
    func kilometers(_ value: Int) -> Int {
        self == .mi ? Int((Double(value) * Self.kmPerMile).rounded()) : value
    }

    /// Kilometres for what a field holds, or nil when it is not a number.
    /// Text left as the form prefilled it keeps the stored value: a reading
    /// recorded in km is usually no whole number of miles, and re-saving an
    /// entry must not move it.
    func kilometers(fromInput text: String, stored: Int?) -> Int? {
        guard let typed = Int(text.trimmingCharacters(in: .whitespaces)),
              typed >= 0, typed < 100_000_000 else { return nil }
        if let stored, value(fromKilometers: stored) == typed { return stored }
        return kilometers(typed)
    }
}
