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
    /// The board has the configuration service, but cannot be renamed.
    case nameUnavailable
    /// The board's firmware has no update service.
    case updateUnavailable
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
        case .nameUnavailable:
            "Diese Firmware kann dem Monitor noch keinen Namen geben."
        case .updateUnavailable:
            "Diese Firmware lässt sich noch nicht über Bluetooth aktualisieren."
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

    /// Firmware update (MCUmgr SMP): sends one request frame and returns the
    /// whole answer frame. Throws `updateUnavailable` if the board has no
    /// update service.
    func smpRequest(_ frame: Data) async throws -> Data
    /// The most bytes one request frame may have.
    var smpWriteLimit: Int { get }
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

    /// The board's name, or `nil` if its firmware cannot be renamed.
    func name() async throws -> String? {
        do {
            let data = try await transport.read(.name)
            guard let name = MonitorDeviceName.decode(data) else {
                throw MonitorError.unreadable("Name ist kein UTF-8")
            }
            return name
        } catch MonitorError.nameUnavailable {
            return nil
        }
    }

    /// Renames the board and returns the name it uses afterwards. An empty
    /// name gives it its default name back.
    func rename(_ name: String) async throws -> String {
        guard MonitorDeviceName.issue(name) == nil else { throw MonitorError.rejected(.outOfRange) }
        try await transport.write(MonitorDeviceName.encoded(name), to: .name)
        return try await self.name() ?? MonitorDeviceName.normalized(name)
    }

    private static func unreadable(_ error: Error) -> MonitorError {
        switch error as? MonitorCodecError {
        case .wrongLength(let expected, let actual): .unreadable("\(actual) statt \(expected) Bytes")
        case .unsupportedSettingsVersion(let version): .unreadable("Einstellungsversion \(version)")
        case .unsupportedProtocolVersion(let version): .unreadable("Protokollversion \(version), diese App erwartet \(MonitorDeviceInfo.protocolVersion)")
        case nil: .unreadable(error.localizedDescription)
        }
    }
}
