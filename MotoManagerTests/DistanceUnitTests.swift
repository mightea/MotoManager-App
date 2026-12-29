import Foundation
import Testing
@testable import MotoManager

struct DistanceUnitTests {
    @Test func wholeMilesSurviveTheRoundTrip() {
        #expect(DistanceUnit.mi.kilometers(48_000) == 77_249)
        #expect((0...300_000).allSatisfy {
            DistanceUnit.mi.value(fromKilometers: DistanceUnit.mi.kilometers($0)) == $0
        })
        #expect(DistanceUnit.km.kilometers(48_000) == 48_000)
        #expect(DistanceUnit.km.value(fromKilometers: 77_249) == 77_249)
    }

    @Test func untouchedInputKeepsTheStoredKilometers() {
        // 102 km shows as 63 mi, which on its own converts to 101 km.
        #expect(DistanceUnit.mi.value(fromKilometers: 102) == 63)
        #expect(DistanceUnit.mi.kilometers(fromInput: "63", stored: 102) == 102)
        #expect(DistanceUnit.mi.kilometers(fromInput: "63", stored: nil) == 101)
        #expect(DistanceUnit.mi.kilometers(fromInput: " 64 ", stored: 102) == 103)
        #expect(DistanceUnit.km.kilometers(fromInput: "120", stored: 100) == 120)
    }

    @Test func inputThatIsNoReadingIsRejected() {
        for text in ["", "abc", "-5", "99999999999999999"] {
            #expect(DistanceUnit.mi.kilometers(fromInput: text, stored: 102) == nil)
        }
    }

    @MainActor @Test func formatsInTheBikesUnit() {
        #expect(Formatters.distance(77_249, .mi).hasSuffix(" mi"))
        #expect(Formatters.distance(77_249, .mi).filter(\.isNumber) == "48000")
        #expect(Formatters.distance(77_249, .km) == Formatters.kilometers(77_249))
        #expect(Formatters.distanceWithKilometers(77_249, .mi).hasSuffix(Formatters.kilometers(77_249)))
        #expect(Formatters.distanceWithKilometers(77_249, .km) == Formatters.kilometers(77_249))
        // 10 Rp. per km are 16.1 Rp. per mile.
        #expect(Formatters.costPerKilometer(0.10, currency: "CHF") == "10.0 Rp.")
        #expect(Formatters.costPerKilometer(0.10, currency: "CHF", unit: .mi) == "16.1 Rp.")
        #expect(Formatters.costPerKilometer(0.10, currency: "SEK", unit: .mi) == "SEK 0.16/mi")
    }

    @MainActor @Test func motorcycleUnitDefaultsToKilometersAndSurvivesTheCache() throws {
        #expect(Motorcycle.mock.distanceUnit == .km)
        var bike = Motorcycle.mock
        bike.odometerUnit = "mi"
        let cached = try JSONDecoder().decode(Motorcycle.self, from: JSONEncoder().encode(bike))
        #expect(cached.distanceUnit == .mi)
        bike.odometerUnit = "furlong"
        #expect(bike.distanceUnit == .km)
    }

    @MainActor @Test func formsShowMilesAndHintKilometers() {
        var bike = Motorcycle.mock
        bike.odometerUnit = "mi"
        let vm = MotorcycleDetailViewModel(motorcycle: bike)
        #expect(vm.odometerFieldTitle == "Tachostand")
        #expect(vm.odometerFieldText(77_249) == "48000")
        #expect(vm.odometerHint(reading: 77_249, on: Date()) == "= \(Formatters.kilometers(77_249))")
        #expect(vm.odometerHint(reading: nil, on: Date()) == nil)

        let km = MotorcycleDetailViewModel(motorcycle: .mock)
        #expect(km.odometerFieldTitle == "Kilometerstand")
        #expect(km.odometerHint(reading: 77_249, on: Date()) == nil)
    }
}
