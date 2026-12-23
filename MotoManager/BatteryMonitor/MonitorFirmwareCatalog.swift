import Combine
import Foundation

/// What a board said it is: its firmware and its hardware variant. Decides
/// which update fits.
nonisolated struct BoardFirmware: Codable, Equatable, Sendable {
    var version: String
    var hardware: Int
}

/// The firmware the server offers, by board variant. Shared, so the bike's
/// screen, the monitor and the update screen say the same.
@MainActor
final class MonitorFirmwareCatalog: ObservableObject {
    static let shared = MonitorFirmwareCatalog()

    typealias Fetcher = (_ hardware: Int) async throws -> [ServerFirmware]

    /// Releases are rare; the screens ask far more often.
    static let refreshInterval: TimeInterval = 15 * 60

    @Published private var offers: [String: [ServerFirmware]] = [:]
    private var loadedAt: [String: Date] = [:]
    private let fetch: Fetcher
    private let serverPrefix: () -> String
    private let now: () -> Date

    init(fetch: Fetcher? = nil, serverPrefix: (() -> String)? = nil, now: @escaping () -> Date = { Date() }) {
        self.fetch = fetch ?? { try await NetworkManager.shared.fetchMonitorFirmware(hardware: $0) }
        self.serverPrefix = serverPrefix ?? { BatteryMonitorHub.serverPrefix() }
        self.now = now
    }

    private func key(_ hardware: Int) -> String { "\(serverPrefix())\(hardware)" }

    /// Newest version first; `nil` until the server was asked.
    func offered(for board: BoardFirmware?) -> [ServerFirmware]? {
        board.flatMap { offers[key($0.hardware)] }
    }

    /// The newest version, if the board runs an older one.
    func update(for board: BoardFirmware?) -> ServerFirmware? {
        guard let board, let newest = offered(for: board)?.first,
              FirmwareVersion.isNewer(newest.version, than: board.version) else { return nil }
        return newest
    }

    /// Asks the server, unless it was asked a moment ago.
    func refresh(for board: BoardFirmware?, force: Bool = false) async throws {
        guard let board else { return }
        let key = key(board.hardware)
        if !force, let at = loadedAt[key], now().timeIntervalSince(at) < Self.refreshInterval { return }
        let list = try await fetch(board.hardware)
        if offers[key] != list { offers[key] = list }
        loadedAt[key] = now()
    }
}

/// A changelog as the server has it: plain text, where a line starting with
/// a dash is a point and any other line a paragraph. The webapp reads it the
/// same way.
nonisolated enum FirmwareChangelog {
    enum Line: Equatable {
        case point(String)
        case text(String)
    }

    static func lines(_ notes: String?) -> [Line] {
        (notes ?? "").split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let first = line.first else { return nil }
            let rest = line.dropFirst()
            if "-*•".contains(first), rest.first?.isWhitespace == true {
                return .point(rest.trimmingCharacters(in: .whitespaces))
            }
            return .text(line)
        }
    }

    /// The versions an update brings: everything newer than what runs, up to
    /// the one offered. A board may skip several.
    static func versions(in offered: [ServerFirmware], after running: String, upTo target: String) -> [ServerFirmware] {
        offered.filter {
            FirmwareVersion.isNewer($0.version, than: running) && !FirmwareVersion.isNewer($0.version, than: target)
        }
    }
}
