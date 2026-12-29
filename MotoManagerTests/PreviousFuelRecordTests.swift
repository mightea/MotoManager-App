import Foundation
import Testing
@testable import MotoManager

@MainActor
struct PreviousFuelRecordTests {
    private func day(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: "\(string)T12:00:00Z")!
    }

    private func fill(_ date: String, _ odo: Int) -> SDMaintenanceRecord {
        SDMaintenanceRecord(motorcycleId: 1, date: date, odo: odo, recordType: "fuel")
    }

    /// Newest first, like the fuel list.
    private func viewModel(_ fills: [SDMaintenanceRecord]) -> MotorcycleDetailViewModel {
        let vm = MotorcycleDetailViewModel(motorcycle: .mock)
        vm.fuelRecords = fills
        return vm
    }

    @Test func editingShowsTheFillBeforeTheEntry() {
        let fills = [fill("2026-06-10", 1_300), fill("2026-05-20", 1_150), fill("2026-05-01", 1_000)]
        let vm = viewModel(fills)
        #expect(vm.previousFuelRecord(before: day("2026-06-10"), editing: fills[0])?.odo == 1_150)
        #expect(vm.previousFuelRecord(before: day("2026-05-20"), editing: fills[1])?.odo == 1_000)
        #expect(vm.previousFuelRecord(before: day("2026-05-01"), editing: fills[2]) == nil)
    }

    @Test func aNewEntryFollowsItsDate() {
        let vm = viewModel([fill("2026-06-10", 1_300), fill("2026-05-20", 1_150)])
        #expect(vm.previousFuelRecord(before: day("2026-06-10"), editing: nil)?.odo == 1_300)
        #expect(vm.previousFuelRecord(before: day("2026-06-01"), editing: nil)?.odo == 1_150)
    }

    @Test func fillsOnTheSameDayAreOrderedByOdometer() {
        let fills = [fill("2026-06-10T08:00:00", 1_100), fill("2026-06-10T18:00:00", 1_300), fill("2026-05-01", 1_000)]
        let vm = viewModel(fills)
        #expect(vm.previousFuelRecord(before: day("2026-06-10"), editing: fills[1])?.odo == 1_100)
        #expect(vm.previousFuelRecord(before: day("2026-06-10"), editing: fills[0])?.odo == 1_000)
    }
}
