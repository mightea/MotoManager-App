import Combine
import CoreBluetooth
import Foundation

// The real Bluetooth side. None of this runs in the simulator (no Bluetooth
// there) and none of it is covered by unit tests: it needs the board.

/// A board seen while scanning.
struct DiscoveredMonitor: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
    var preview: BTHomePreview?
    var lastSeen: Date
}

/// The values of an unencrypted BTHome v2 advertisement: for the scan list
/// ("which of these is my bike?") and for passing them on to the server.
/// Encrypted packets yield `nil`.
nonisolated struct BTHomePreview: Equatable, Sendable {
    var voltage: Double?
    var stateOfCharge: Int?
    var temperature: Double?
    /// The second voltage object; the board sends 0 V until the first crank.
    var crankMinimum: Double?
    var isRunning: Bool?
    var isCharging: Bool?
    var isLow: Bool?
    var isCold: Bool?
    var isOvervoltage: Bool?

    /// `serviceData` is the value for UUID 0xFCD2: device info byte, then objects.
    init?(serviceData: Data) {
        let bytes = [UInt8](serviceData)
        guard let info = bytes.first, info & 0x01 == 0, info >> 5 == 2 else { return nil }
        var index = 1
        while index < bytes.count {
            let id = bytes[index]
            let length: Int
            switch id {
            case 0x00, 0x01, 0x15, 0x16, 0x18, 0x26, 0x27, 0x28: length = 1
            case 0x02, 0x0C: length = 2
            default: return // unknown object: its length is unknown too
            }
            guard index + length < bytes.count else { return }
            let value = bytes[(index + 1)...(index + length)].reversed().reduce(0) { $0 << 8 | Int($1) }
            switch id {
            case 0x01: stateOfCharge = value
            case 0x02: temperature = Double(Int16(truncatingIfNeeded: value)) / 100
            case 0x0C where voltage == nil: voltage = Double(value) / 1000
            case 0x0C: crankMinimum = value == 0 ? nil : Double(value) / 1000
            case 0x15: isLow = value != 0
            case 0x16: isCharging = value != 0
            case 0x18: isCold = value != 0
            case 0x27: isRunning = value != 0
            case 0x28: isOvervoltage = value != 0
            default: break
            }
            index += 1 + length
        }
    }
}

/// The app's one `CBCentralManager`. Created on first use, because creating
/// it is what makes iOS ask for the Bluetooth permission.
@MainActor
final class MonitorCentral: NSObject, ObservableObject {
    static let shared = MonitorCentral()

    /// iOS relaunches the app for Bluetooth events of this manager after it
    /// was removed from memory in the background.
    private static let restoreIdentifier = "ltd.herrmann.MotoManager.batteryMonitor"

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var discovered: [DiscoveredMonitor] = []
    /// Measurements of devices that have not shown the moto-monitor marker (yet).
    private var unidentifiedPreviews: [UUID: BTHomePreview] = [:]
    @Published private(set) var isScanning = false

    /// The user has allowed Bluetooth for the app.
    static var isAuthorized: Bool { CBCentralManager.authorization == .allowedAlways }

    /// The user (or a restriction) has refused Bluetooth for the app.
    static var isDenied: Bool { [.denied, .restricted].contains(CBCentralManager.authorization) }

    private var manager: CBCentralManager?
    private var transports: [UUID: CoreBluetoothMonitorTransport] = [:]
    private var wantsScan = false
    /// Scanning without the scan list: only to hear the linked boards.
    private var wantsListen = false
    /// Every BTHome measurement heard, with the sender and its signal strength.
    var onMeasurement: ((UUID, BTHomePreview, Int) -> Void)?

    /// Creates the manager if needed.
    @discardableResult
    func activate() -> CBCentralManager {
        if let manager { return manager }
        let manager = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
        ])
        self.manager = manager
        return manager
    }

    /// Makes iOS ask for the permission, unless it has been answered already.
    func requestPermission() {
        if CBCentralManager.authorization == .notDetermined { activate() }
    }

    var linkState: MonitorLinkState? {
        switch bluetoothState {
        case .poweredOff: .bluetoothOff
        case .unauthorized: .bluetoothUnauthorized
        case .unsupported: .bluetoothUnsupported
        default: nil
        }
    }

    // MARK: Scanning (foreground, for linking a board to a bike)

    func startScan() {
        wantsScan = true
        discovered = []
        unidentifiedPreviews = [:]
        activate()
        refreshScan()
    }

    func stopScan() {
        wantsScan = false
        refreshScan()
    }

    /// Hears the boards' broadcasts while the app is open, so their values
    /// can be passed on. Only call once Bluetooth is allowed: this creates
    /// the manager, which is what makes iOS ask.
    func setListening(_ listening: Bool) {
        guard listening != wantsListen else { return }
        wantsListen = listening
        if listening { activate() }
        refreshScan()
    }

    private func refreshScan() {
        guard let manager, manager.state == .poweredOn else {
            isScanning = false
            return
        }
        if wantsScan || wantsListen {
            // The UART service is not advertised, so there is no UUID to filter by.
            manager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else {
            manager.stopScan()
        }
        isScanning = wantsScan
    }

    // MARK: Transports

    func register(_ transport: CoreBluetoothMonitorTransport) { transports[transport.identifier] = transport }
    func unregister(_ transport: CoreBluetoothMonitorTransport) {
        if transports[transport.identifier] === transport { transports[transport.identifier] = nil }
    }

    func peripheral(_ identifier: UUID) -> CBPeripheral? {
        manager?.retrievePeripherals(withIdentifiers: [identifier]).first
    }
}

extension MonitorCentral: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        refreshScan()
        transports.values.forEach { $0.bluetoothStateChanged() }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // The restored peripherals are found again through
        // `retrievePeripherals` once the transports start; nothing to keep.
        let count = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.count ?? 0
        AppLog.debug("Monitor central restored with \(count) peripheral(s)")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?[CBUUID(string: MonitorUUID.btHome)]
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let isMonitor = MonitorAdvertising.isMonitor(
            name: name, manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
        let preview = serviceData.flatMap(BTHomePreview.init(serviceData:))
        if let preview { onMeasurement?(peripheral.identifier, preview, RSSI.intValue) }
        // The list is only kept while the user is picking a board.
        guard wantsScan else { return }
        let known = discovered.contains { $0.id == peripheral.identifier }
        // Only moto-monitors are listed, not every BTHome sensor in range. The
        // marker and the name come in the scan response, which may arrive after
        // the measurement: keep that until the board has identified itself.
        guard isMonitor || known else {
            if let preview { unidentifiedPreviews[peripheral.identifier] = preview }
            return
        }
        if let index = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            var entry = discovered[index]
            // The name comes in the scan response and may arrive later.
            if let name { entry.name = name }
            entry.rssi = RSSI.intValue
            entry.preview = preview ?? entry.preview
            entry.lastSeen = Date()
            if entry != discovered[index] { discovered[index] = entry }
        } else {
            discovered.append(DiscoveredMonitor(id: peripheral.identifier, name: name ?? "moto-monitor",
                                                rssi: RSSI.intValue,
                                                preview: preview ?? unidentifiedPreviews[peripheral.identifier],
                                                lastSeen: Date()))
            unidentifiedPreviews[peripheral.identifier] = nil
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        transports[peripheral.identifier]?.didConnect()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        transports[peripheral.identifier]?.didDisconnect(error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        transports[peripheral.identifier]?.didDisconnect(error: error)
    }
}

/// The link to one board over CoreBluetooth.
///
/// Reconnecting: after `start()` there is always either a connection or an
/// open connection request. iOS keeps such a request without a time limit,
/// also while the app is in the background (`bluetooth-central` background
/// mode), and completes it when the board is in range again. So a loss of
/// signal on a ride needs nothing but a new `connect` call.
@MainActor
final class CoreBluetoothMonitorTransport: NSObject, MonitorTransport {
    let identifier: UUID
    var onEvent: ((MonitorTransportEvent) -> Void)?
    private(set) var state: MonitorLinkState = .idle

    private let central: MonitorCentral
    private var peripheral: CBPeripheral?
    private var wantsLink = false
    private var logCharacteristic: CBCharacteristic?
    private var configCharacteristics: [MonitorConfigCharacteristic: CBCharacteristic] = [:]
    private var configDiscovered = false
    private var retry: Task<Void, Never>?
    private var smpCharacteristic: CBCharacteristic?
    /// The service list has arrived, so a missing update service is known.
    private var servicesDiscovered = false
    private var hasSmpService = false
    private var smpPending: CheckedContinuation<Data, Error>?
    private var smpBuffer = Data()
    private var smpTimeout: Task<Void, Never>?

    /// One request at a time per characteristic; who asks for a value that is
    /// already on its way gets the same answer.
    private var pendingReads: [CBUUID: [CheckedContinuation<Data, Error>]] = [:]
    private var pendingWrites: [CBUUID: CheckedContinuation<Void, Error>] = [:]

    /// Pairing shows a system dialog, so requests get time.
    private static let requestTimeout: Duration = .seconds(30)

    init(identifier: UUID, central: MonitorCentral? = nil) {
        self.identifier = identifier
        self.central = central ?? .shared
    }

    // MARK: Link

    func start() {
        guard !wantsLink else { return }
        wantsLink = true
        central.register(self)
        central.activate()
        connect()
    }

    func stop() {
        wantsLink = false
        retry?.cancel()
        if let peripheral { central.activate().cancelPeripheralConnection(peripheral) }
        central.unregister(self)
        resetLink(error: MonitorError.notConnected)
        set(.idle)
    }

    func bluetoothStateChanged() {
        guard wantsLink else { return }
        if central.bluetoothState == .poweredOn {
            connect()
        } else {
            resetLink(error: MonitorError.notConnected)
            set(central.linkState ?? .searching)
        }
    }

    private func connect() {
        guard wantsLink else { return }
        let manager = central.activate()
        guard manager.state == .poweredOn else {
            set(central.linkState ?? .searching)
            return
        }
        guard let peripheral = central.peripheral(identifier) else {
            // iOS no longer knows the board (Bluetooth settings were reset):
            // it has to be linked again.
            set(.searching)
            onEvent?(.problem(.other("Der Monitor ist diesem iPhone nicht mehr bekannt. Bitte neu verknüpfen.")))
            return
        }
        self.peripheral = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            // Restored by iOS after a background relaunch.
            didConnect()
        } else {
            set(.searching)
            manager.connect(peripheral, options: nil)
        }
    }

    func didConnect() {
        guard let peripheral else { return }
        peripheral.discoverServices([CBUUID(string: MonitorUUID.uartService), CBUUID(string: MonitorUUID.configService),
                                     CBUUID(string: MonitorUUID.smpService)])
    }

    func didDisconnect(error: Error?) {
        resetLink(error: MonitorError.notConnected)
        guard wantsLink else { return }
        set(.searching)
        if let error, Self.map(error) == .bondLost {
            // Connecting again would fail the same way until the user has
            // removed the stale pairing; try now and then.
            onEvent?(.problem(.bondLost))
            retry?.cancel()
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.connect()
            }
        } else {
            connect()
        }
    }

    private func resetLink(error: Error) {
        logCharacteristic = nil
        configCharacteristics = [:]
        configDiscovered = false
        smpCharacteristic = nil
        servicesDiscovered = false
        hasSmpService = false
        smpTimeout?.cancel()
        smpPending?.resume(throwing: error)
        smpPending = nil
        smpBuffer = Data()
        pendingReads.values.joined().forEach { $0.resume(throwing: error) }
        pendingReads = [:]
        pendingWrites.values.forEach { $0.resume(throwing: error) }
        pendingWrites = [:]
    }

    private func set(_ new: MonitorLinkState) {
        guard new != state else { return }
        state = new
        onEvent?(.state(new))
    }

    // MARK: Configuration

    func read(_ characteristic: MonitorConfigCharacteristic) async throws -> Data {
        let (peripheral, target) = try target(characteristic)
        if pendingReads[target.uuid] != nil {
            return try await withCheckedThrowingContinuation { pendingReads[target.uuid]?.append($0) }
        }
        let timeout = startTimeout(for: target.uuid)
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            pendingReads[target.uuid] = [continuation]
            peripheral.readValue(for: target)
        }
    }

    func write(_ data: Data, to characteristic: MonitorConfigCharacteristic) async throws {
        let (peripheral, target) = try target(characteristic)
        guard pendingWrites[target.uuid] == nil else { throw MonitorError.other("Anfrage läuft bereits.") }
        let timeout = startTimeout(for: target.uuid)
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pendingWrites[target.uuid] = continuation
            peripheral.writeValue(data, for: target, type: .withResponse)
        }
    }

    // MARK: Firmware update

    var smpWriteLimit: Int {
        peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
    }

    func smpRequest(_ frame: Data) async throws -> Data {
        guard state == .connected, let peripheral else { throw MonitorError.notConnected }
        guard let target = smpCharacteristic else {
            throw servicesDiscovered && !hasSmpService ? MonitorError.updateUnavailable : MonitorError.notConnected
        }
        guard smpPending == nil else { throw MonitorError.other("Anfrage läuft bereits.") }
        smpBuffer = Data()
        smpTimeout = Task { [weak self] in
            // The first piece of an upload erases the slot, which takes a while.
            try? await Task.sleep(for: Self.requestTimeout)
            guard !Task.isCancelled, let self else { return }
            self.smpPending?.resume(throwing: MonitorError.timeout)
            self.smpPending = nil
        }
        defer { smpTimeout?.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            smpPending = continuation
            peripheral.writeValue(frame, for: target, type: .withoutResponse)
        }
    }

    /// An answer may come in several notifications; its header says how long it is.
    private func smpReceived(_ data: Data) {
        guard smpPending != nil else { return }
        smpBuffer.append(data)
        guard let length = SMP.frameLength(of: smpBuffer), smpBuffer.count >= length else { return }
        smpPending?.resume(returning: smpBuffer.prefix(length))
        smpPending = nil
        smpBuffer = Data()
    }

    private func target(_ characteristic: MonitorConfigCharacteristic) throws -> (CBPeripheral, CBCharacteristic) {
        guard state == .connected, let peripheral else { throw MonitorError.notConnected }
        guard let target = configCharacteristics[characteristic] else {
            guard configDiscovered else { throw MonitorError.notConnected }
            // An older firmware has the service without the name.
            throw characteristic == .name && !configCharacteristics.isEmpty
                ? MonitorError.nameUnavailable : MonitorError.configurationUnavailable
        }
        return (peripheral, target)
    }

    private func startTimeout(for uuid: CBUUID) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: Self.requestTimeout)
            guard !Task.isCancelled, let self else { return }
            self.pendingReads.removeValue(forKey: uuid)?.forEach { $0.resume(throwing: MonitorError.timeout) }
            self.pendingWrites.removeValue(forKey: uuid)?.resume(throwing: MonitorError.timeout)
        }
    }

    /// CoreBluetooth's errors in the app's terms.
    nonisolated static func map(_ error: Error) -> MonitorError {
        let nsError = error as NSError
        if nsError.domain == CBATTErrorDomain {
            switch nsError.code {
            case CBATTError.insufficientEncryption.rawValue, CBATTError.insufficientAuthentication.rawValue,
                 CBATTError.insufficientAuthorization.rawValue:
                return .pairingRequired
            default:
                if let rejection = MonitorRejection(rawValue: nsError.code) { return .rejected(rejection) }
            }
        }
        if nsError.domain == CBErrorDomain {
            switch nsError.code {
            case CBError.peerRemovedPairingInformation.rawValue: return .bondLost
            case CBError.encryptionTimedOut.rawValue: return .pairingRequired
            case CBError.notConnected.rawValue, CBError.peripheralDisconnected.rawValue: return .notConnected
            default: break
            }
        }
        return .other(error.localizedDescription)
    }
}

extension CoreBluetoothMonitorTransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
        if !(peripheral.services ?? []).contains(where: { $0.uuid == CBUUID(string: MonitorUUID.configService) }) {
            configDiscovered = true // looked, and it is not there
        }
        hasSmpService = (peripheral.services ?? []).contains { $0.uuid == CBUUID(string: MonitorUUID.smpService) }
        servicesDiscovered = true
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == CBUUID(string: MonitorUUID.uartTX) {
                logCharacteristic = characteristic
                // The board starts its log when notifications are enabled.
                peripheral.setNotifyValue(true, for: characteristic)
            }
            for known in MonitorConfigCharacteristic.allCases where characteristic.uuid == CBUUID(string: known.uuid) {
                configCharacteristics[known] = characteristic
            }
            if characteristic.uuid == CBUUID(string: MonitorUUID.smpCharacteristic) {
                smpCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
        if service.uuid == CBUUID(string: MonitorUUID.configService) { configDiscovered = true }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: MonitorUUID.uartTX) else { return }
        if let error {
            // Rev A protects the stream: iOS pairs on this error if the board
            // allows it now (boot window), otherwise it ends up here.
            onEvent?(.problem(Self.map(error)))
        } else if characteristic.isNotifying {
            set(.connected)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == CBUUID(string: MonitorUUID.uartTX) {
            if let value = characteristic.value, error == nil { onEvent?(.log(value)) }
            return
        }
        if characteristic.uuid == CBUUID(string: MonitorUUID.smpCharacteristic) {
            if let value = characteristic.value, error == nil { smpReceived(value) }
            return
        }
        guard let waiting = pendingReads.removeValue(forKey: characteristic.uuid) else { return }
        if let error {
            waiting.forEach { $0.resume(throwing: Self.map(error)) }
        } else {
            let value = characteristic.value ?? Data()
            waiting.forEach { $0.resume(returning: value) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let continuation = pendingWrites.removeValue(forKey: characteristic.uuid) else { return }
        if let error {
            continuation.resume(throwing: Self.map(error))
        } else {
            continuation.resume()
        }
    }
}
