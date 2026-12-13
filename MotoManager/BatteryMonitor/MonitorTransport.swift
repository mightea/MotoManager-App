import Foundation

/// Where the link to a board stands.
nonisolated enum MonitorLinkState: Equatable, Sendable {
    /// Not asked to connect.
    case idle
    case bluetoothOff
    case bluetoothUnauthorized
    case bluetoothUnsupported
    /// Asked to connect; waiting for the board to come into range. This is
    /// also the state after a loss of signal: the request stays open.
    case searching
    /// Connected and the log stream is on.
    case connected

    var label: String {
        switch self {
        case .idle: "Nicht verbunden"
        case .bluetoothOff: "Bluetooth ist ausgeschaltet"
        case .bluetoothUnauthorized: "Bluetooth ist für MotoManager nicht erlaubt"
        case .bluetoothUnsupported: "Bluetooth ist hier nicht verfügbar"
        case .searching: "Suche Monitor …"
        case .connected: "Verbunden"
        }
    }
}

nonisolated enum MonitorError: Error, Equatable, LocalizedError {
    case notConnected
    /// The board has no configuration service (today's test firmware).
    case configurationUnavailable
    /// The board wants an encrypted link and did not accept pairing now.
    case pairingRequired
    /// The phone still has a bond the board has deleted.
    case bondLost
    case rejected(MonitorRejection)
    case timeout
    case unreadable(String)
    case other(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            "Der Monitor ist nicht verbunden."
        case .configurationUnavailable:
            "Diese Firmware lässt sich noch nicht konfigurieren."
        case .pairingRequired:
            "Der Monitor muss zuerst mit diesem iPhone gekoppelt werden. Sicherung ziehen und wieder "
                + "einsetzen, dann innerhalb von 60 Sekunden erneut verbinden."
        case .bondLost:
            "Der Monitor kennt dieses iPhone nicht mehr. In den iOS-Einstellungen unter Bluetooth "
                + "«moto-monitor» ignorieren, dann neu koppeln (Sicherung ziehen, innerhalb von 60 Sekunden verbinden)."
        case .rejected(let rejection):
            rejection.message
        case .timeout:
            "Der Monitor hat nicht geantwortet."
        case .unreadable(let detail):
            "Die Antwort des Monitors ist nicht lesbar (\(detail))."
        case .other(let detail):
            detail
        }
    }
}

nonisolated enum MonitorTransportEvent: Sendable {
    case state(MonitorLinkState)
    /// Bytes from the log stream, in arrival order. Not aligned to lines.
    case log(Data)
    /// Something the user should know about that does not end the link
    /// attempt (pairing refused, bond lost).
    case problem(MonitorError)
}

/// The link to one board: the log stream plus raw access to the
/// configuration characteristics. `CoreBluetoothMonitorTransport` talks to
/// hardware, `MockMonitorTransport` simulates a board.
@MainActor
protocol MonitorTransport: AnyObject {
    var onEvent: ((MonitorTransportEvent) -> Void)? { get set }
    var state: MonitorLinkState { get }

    /// Connects and stays connected: after a loss of signal the transport
    /// reconnects by itself until `stop()`.
    func start()
    func stop()

    func read(_ characteristic: MonitorConfigCharacteristic) async throws -> Data
    func write(_ data: Data, to characteristic: MonitorConfigCharacteristic) async throws
}

/// The configuration service in app terms, on top of any transport.
@MainActor
struct MonitorConfigClient {
    let transport: MonitorTransport

    func deviceInfo() async throws -> MonitorDeviceInfo {
        let data = try await transport.read(.deviceInfo)
        do {
            return try MonitorDeviceInfo(decoding: data)
        } catch {
            throw Self.unreadable(error)
        }
    }

    func settings() async throws -> MonitorSettings {
        let data = try await transport.read(.settings)
        do {
            return try MonitorSettings(decoding: data)
        } catch {
            throw Self.unreadable(error)
        }
    }

    /// Writes all settings. Invalid values never reach the board.
    func save(_ settings: MonitorSettings) async throws {
        guard settings.isValid else { throw MonitorError.rejected(.outOfRange) }
        try await transport.write(settings.encoded(), to: .settings)
    }

    /// Resets the board and returns what it uses afterwards.
    func resetToDefaults() async throws -> MonitorSettings {
        try await transport.write(Data([MonitorCommand.resetToDefaults.rawValue]), to: .command)
        return try await settings()
    }

    private static func unreadable(_ error: Error) -> MonitorError {
        switch error as? MonitorCodecError {
        case .wrongLength(let expected, let actual): .unreadable("\(actual) statt \(expected) Bytes")
        case .unsupportedSettingsVersion(let version): .unreadable("Einstellungsversion \(version)")
        case .unsupportedProtocolVersion(let version): .unreadable("Protokollversion \(version)")
        case nil: .unreadable(error.localizedDescription)
        }
    }
}
