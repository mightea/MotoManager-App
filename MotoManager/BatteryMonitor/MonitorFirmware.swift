import Combine
import CryptoKit
import Foundation

// Firmware update over Bluetooth. The board runs MCUboot and speaks MCUmgr's
// SMP protocol (Zephyr's standard): the app uploads a signed image into the
// spare slot, marks it for a test boot and resets the board. MCUboot swaps
// the images; the app confirms the new one once the board is back. An image
// that is never confirmed is swapped back at the next reset, so a firmware
// that does not come up again undoes itself.
//
// Wire format: an 8-byte header (operation, flags, length, group, sequence,
// command), then a CBOR map.

// MARK: - CBOR (the part SMP uses)

nonisolated indirect enum CBORValue: Equatable, Sendable {
    case unsigned(UInt64)
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case array([CBORValue])
    case map([String: CBORValue])
    case bool(Bool)
    case null

    var intValue: Int? {
        switch self {
        case .unsigned(let value): Int(exactly: value)
        case .negative(let value): Int(exactly: value)
        default: nil
        }
    }

    subscript(key: String) -> CBORValue? {
        if case .map(let map) = self { return map[key] }
        return nil
    }
}

nonisolated enum CBOR {
    enum DecodeError: Error { case truncated, unsupported(UInt8) }

    /// A map with text keys, in the given order.
    static func encode(_ pairs: [(String, CBORValue)]) -> Data {
        var data = head(5, UInt64(pairs.count))
        for (key, value) in pairs {
            data.append(encode(.text(key)))
            data.append(encode(value))
        }
        return data
    }

    static func encode(_ value: CBORValue) -> Data {
        switch value {
        case .unsigned(let number): return head(0, number)
        case .negative(let number): return head(1, UInt64(-1 - number))
        case .bytes(let bytes): return head(2, UInt64(bytes.count)) + bytes
        case .text(let text): return head(3, UInt64(text.utf8.count)) + Data(text.utf8)
        case .array(let items): return items.reduce(head(4, UInt64(items.count))) { $0 + encode($1) }
        case .map(let map): return encode(map.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
        case .bool(let flag): return Data([flag ? 0xF5 : 0xF4])
        case .null: return Data([0xF6])
        }
    }

    private static func head(_ major: UInt8, _ value: UInt64) -> Data {
        let top = major << 5
        switch value {
        case 0..<24: return Data([top | UInt8(value)])
        case 24..<0x100: return Data([top | 24, UInt8(value)])
        case 0x100..<0x1_0000: return Data([top | 25, UInt8(value >> 8), UInt8(value & 0xFF)])
        case 0x1_0000..<0x1_0000_0000:
            return Data([top | 26] + (0..<4).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xFF) })
        default:
            return Data([top | 27] + (0..<8).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xFF) })
        }
    }

    static func decode(_ data: Data) throws -> CBORValue {
        var reader = Reader(bytes: [UInt8](data))
        return try reader.value()
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        mutating func byte() throws -> UInt8 {
            guard index < bytes.count else { throw DecodeError.truncated }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, index + count <= bytes.count else { throw DecodeError.truncated }
            defer { index += count }
            return Array(bytes[index..<(index + count)])
        }

        /// `nil` for an indefinite length.
        mutating func argument(_ info: UInt8) throws -> UInt64? {
            switch info {
            case 0..<24: return UInt64(info)
            case 24: return UInt64(try byte())
            case 25: return try take(2).reduce(0) { $0 << 8 | UInt64($1) }
            case 26: return try take(4).reduce(0) { $0 << 8 | UInt64($1) }
            case 27: return try take(8).reduce(0) { $0 << 8 | UInt64($1) }
            case 31: return nil
            default: throw DecodeError.unsupported(info)
            }
        }

        private var atBreak: Bool { index < bytes.count && bytes[index] == 0xFF }

        mutating func value() throws -> CBORValue {
            let initial = try byte()
            let major = initial >> 5, info = initial & 0x1F
            switch major {
            case 0:
                guard let number = try argument(info) else { throw DecodeError.unsupported(initial) }
                return .unsigned(number)
            case 1:
                guard let number = try argument(info), number <= UInt64(Int64.max) else {
                    throw DecodeError.unsupported(initial)
                }
                return .negative(-1 - Int64(number))
            case 2, 3:
                guard let count = try argument(info), count <= UInt64(bytes.count) else {
                    throw DecodeError.unsupported(initial)
                }
                let content = try take(Int(count))
                return major == 2 ? .bytes(Data(content)) : .text(String(decoding: content, as: UTF8.self))
            case 4:
                var items: [CBORValue] = []
                if let count = try argument(info) {
                    for _ in 0..<count { items.append(try value()) }
                } else {
                    while !atBreak { items.append(try value()) }
                    index += 1
                }
                return .array(items)
            case 5:
                var map: [String: CBORValue] = [:]
                func pair(_ reader: inout Reader) throws {
                    let key = try reader.value()
                    let content = try reader.value()
                    if case .text(let name) = key { map[name] = content }
                }
                if let count = try argument(info) {
                    for _ in 0..<count { try pair(&self) }
                } else {
                    while !atBreak { try pair(&self) }
                    index += 1
                }
                return .map(map)
            default:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22, 23: return .null
                // Floats do not occur in what the app reads; skip their bytes.
                case 25: _ = try take(2); return .null
                case 26: _ = try take(4); return .null
                case 27: _ = try take(8); return .null
                default: throw DecodeError.unsupported(initial)
                }
            }
        }
    }
}

// MARK: - SMP

nonisolated enum SMP {
    enum Operation: UInt8 { case read = 0, readResponse = 1, write = 2, writeResponse = 3 }

    static let groupOS: UInt16 = 0
    static let groupImage: UInt16 = 1
    static let commandReset: UInt8 = 5
    static let commandImageState: UInt8 = 0
    static let commandImageUpload: UInt8 = 1

    static let headerLength = 8

    static func frame(_ operation: Operation, group: UInt16, command: UInt8, sequence: UInt8, payload: Data) -> Data {
        var data = Data([operation.rawValue, 0, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF),
                         UInt8(group >> 8), UInt8(group & 0xFF), sequence, command])
        data.append(payload)
        return data
    }

    /// The whole length of the frame that starts with these bytes, once the
    /// header is there.
    static func frameLength(of start: Data) -> Int? {
        guard start.count >= headerLength else { return nil }
        let bytes = [UInt8](start.prefix(4))
        return headerLength + Int(bytes[2]) << 8 + Int(bytes[3])
    }

    static func payload(of frame: Data) throws -> CBORValue {
        guard frame.count >= headerLength else { throw CBOR.DecodeError.truncated }
        return try CBOR.decode(frame.dropFirst(headerLength))
    }
}

/// One image slot as the board reports it.
nonisolated struct FirmwareSlot: Equatable, Sendable, Identifiable {
    var slot: Int
    var version: String
    var hash: Data
    var isActive: Bool
    var isConfirmed: Bool
    var isPending: Bool

    var id: Int { slot }
}

/// A firmware file: an MCUboot image as the build writes it
/// (`zephyr.signed.bin`).
nonisolated struct FirmwareImage: Equatable, Sendable {
    var data: Data
    var version: String
    var name: String

    enum Problem: Error, Equatable { case notAnImage, tooSmall }

    static let magic: [UInt8] = [0x3D, 0xB8, 0xF3, 0x96]

    init(data: Data, name: String) throws {
        let bytes = [UInt8](data.prefix(32))
        guard bytes.count == 32 else { throw Problem.tooSmall }
        guard Array(bytes.prefix(4)) == Self.magic else { throw Problem.notAnImage }
        // Header: magic, load address, header size, TLV size, image size,
        // flags (4 bytes each, sizes 2), then the version at offset 20.
        let revision = Int(bytes[22]) | Int(bytes[23]) << 8
        version = "\(bytes[20]).\(bytes[21]).\(revision)"
        self.data = data
        self.name = name
    }

    var sha256: Data { Data(SHA256.hash(data: data)) }
}

/// A firmware image the server offers.
nonisolated struct ServerFirmware: Decodable, Equatable, Sendable, Identifiable {
    var id: Int
    var hardware: Int
    var version: String
    var size: Int
    var sha256: String
    /// What is new; see `FirmwareChangelog`.
    var notes: String?
    var publishedAt: String?

    @MainActor var publishedOn: String? {
        guard let publishedAt, let date = try? Date(publishedAt, strategy: .iso8601) else { return nil }
        return date.formatted(.dateTime.day().month(.wide).year().locale(Formatters.displayLocale))
    }

    /// Checks a download against what the server listed and reads it.
    func image(from data: Data) throws -> FirmwareImage {
        let image = try FirmwareImage(data: data, name: "moto-monitor-\(version).bin")
        guard image.sha256.map({ String(format: "%02x", $0) }).joined() == sha256.lowercased() else {
            throw FirmwareUpdateError.damagedDownload
        }
        return image
    }
}

/// Version numbers as the board and the server write them ("0.2.8",
/// "0.10.0", also with a build number behind).
nonisolated enum FirmwareVersion {
    static func isNewer(_ candidate: String, than running: String) -> Bool {
        let (new, old) = (parts(candidate), parts(running))
        for index in 0..<3 where new[index] != old[index] { return new[index] > old[index] }
        return false
    }

    static func isSame(_ one: String, _ other: String) -> Bool { parts(one) == parts(other) }

    private static func parts(_ version: String) -> [Int] {
        let numbers = version.split(whereSeparator: { !$0.isNumber }).prefix(3).map { Int($0) ?? 0 }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }
}

nonisolated enum FirmwareUpdateError: Error, Equatable, LocalizedError {
    /// The board answered with an MCUmgr error code.
    case refused(Int)
    case unexpectedAnswer
    case didNotReturn
    case wrongImageRunning
    case damagedDownload

    var errorDescription: String? {
        switch self {
        case .refused(let code): "Der Monitor hat die Anfrage abgelehnt (Fehler \(code))."
        case .unexpectedAnswer: "Die Antwort des Monitors ist nicht lesbar."
        case .didNotReturn:
            "Der Monitor hat sich nach dem Neustart nicht wieder gemeldet. Ohne Bestätigung startet er beim "
                + "nächsten Einschalten wieder mit der alten Firmware."
        case .damagedDownload: "Die Firmware ist unvollständig angekommen. Bitte noch einmal versuchen."
        case .wrongImageRunning:
            "Der Monitor läuft nach dem Neustart mit der alten Firmware: Er hat die neue nicht angenommen."
        }
    }
}

/// The update commands, on top of any transport.
@MainActor
struct FirmwareClient {
    let transport: MonitorTransport
    private static var sequence: UInt8 = 0

    private func request(_ operation: SMP.Operation, group: UInt16, command: UInt8,
                         _ pairs: [(String, CBORValue)]) async throws -> CBORValue {
        Self.sequence &+= 1
        let frame = SMP.frame(operation, group: group, command: command, sequence: Self.sequence,
                              payload: CBOR.encode(pairs))
        let answer: CBORValue
        do {
            answer = try SMP.payload(of: try await transport.smpRequest(frame))
        } catch is CBOR.DecodeError {
            throw FirmwareUpdateError.unexpectedAnswer
        }
        if let code = answer["rc"]?.intValue, code != 0 { throw FirmwareUpdateError.refused(code) }
        return answer
    }

    func slots() async throws -> [FirmwareSlot] {
        Self.slots(in: try await request(.read, group: SMP.groupImage, command: SMP.commandImageState, []))
    }

    static func slots(in answer: CBORValue) -> [FirmwareSlot] {
        guard case .array(let images)? = answer["images"] else { return [] }
        return images.compactMap { image in
            guard let slot = image["slot"]?.intValue, case .bytes(let hash)? = image["hash"] else { return nil }
            var version = "?"
            if case .text(let text)? = image["version"] { version = text }
            func flag(_ key: String) -> Bool { image[key] == .bool(true) }
            return FirmwareSlot(slot: slot, version: version, hash: hash, isActive: flag("active"),
                                isConfirmed: flag("confirmed"), isPending: flag("pending"))
        }
    }

    /// Sends the image in pieces that fit one Bluetooth write. `progress`
    /// gets the bytes the board has.
    func upload(_ image: FirmwareImage, progress: (Int) -> Void) async throws {
        let data = image.data
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            var pairs: [(String, CBORValue)] = []
            if offset == 0 {
                pairs += [("image", .unsigned(0)), ("len", .unsigned(UInt64(data.count))),
                          ("sha", .bytes(image.sha256))]
            }
            pairs.append(("off", .unsigned(UInt64(offset))))
            // What is left of one write after the header, the other fields
            // and the framing of the data itself.
            let overhead = SMP.headerLength + CBOR.encode(pairs).count + 8
            let size = max(16, min(data.count - offset, transport.smpWriteLimit - overhead))
            let start = data.startIndex + offset
            pairs.append(("data", .bytes(data.subdata(in: start..<(start + size)))))
            let answer = try await request(.write, group: SMP.groupImage, command: SMP.commandImageUpload, pairs)
            guard let next = answer["off"]?.intValue, next > offset else {
                throw FirmwareUpdateError.unexpectedAnswer
            }
            offset = next
            progress(min(offset, data.count))
        }
    }

    /// Boots this image once at the next reset.
    func markForTest(hash: Data) async throws {
        _ = try await request(.write, group: SMP.groupImage, command: SMP.commandImageState,
                              [("hash", .bytes(hash)), ("confirm", .bool(false))])
    }

    /// Keeps the image that is running.
    func confirmRunning() async throws {
        _ = try await request(.write, group: SMP.groupImage, command: SMP.commandImageState,
                              [("confirm", .bool(true))])
    }

    func reset() async throws {
        _ = try await request(.write, group: SMP.groupOS, command: SMP.commandReset, [])
    }
}

/// One firmware update from start to end.
@MainActor
final class MonitorFirmwareUpdater: ObservableObject {
    enum Phase: Equatable {
        case idle
        case uploading(sent: Int, total: Int)
        case restarting
        case confirming
        case done(version: String)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .uploading, .restarting, .confirming: true
            default: false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var slots: [FirmwareSlot] = []
    /// `nil` until asked; `false` for a firmware without the update service.
    @Published private(set) var isSupported: Bool?
    @Published private(set) var loadError: String?

    private let transport: MonitorTransport
    private let restartTimeout: Duration
    private let restartGrace: Duration
    private var task: Task<Void, Never>?

    init(transport: MonitorTransport, restartTimeout: Duration = .seconds(90), restartGrace: Duration = .seconds(15)) {
        self.transport = transport
        self.restartTimeout = restartTimeout
        self.restartGrace = restartGrace
    }

    private var client: FirmwareClient { FirmwareClient(transport: transport) }

    /// Reads what the board has in its slots.
    func load() async {
        loadError = nil
        do {
            slots = try await client.slots()
            isSupported = true
        } catch MonitorError.updateUnavailable {
            isSupported = false
            slots = []
        } catch MonitorError.notConnected {
            // Unknown until it is connected.
        } catch {
            loadError = error.localizedDescription
        }
    }

    func install(_ image: FirmwareImage) {
        guard !phase.isBusy else { return }
        phase = .uploading(sent: 0, total: image.data.count)
        task = Task { [weak self] in await self?.run(image) }
    }

    func cancel() {
        task?.cancel()
    }

    private func run(_ image: FirmwareImage) async {
        do {
            try await client.upload(image) { [weak self] sent in
                self?.phase = .uploading(sent: sent, total: image.data.count)
            }
            // The board names the image by the hash in its trailer, not by
            // the hash of the file: ask which one arrived.
            let uploaded = try await client.slots()
            guard let target = uploaded.first(where: { !$0.isActive }) else {
                throw FirmwareUpdateError.unexpectedAnswer
            }
            try await client.markForTest(hash: target.hash)

            phase = .restarting
            // The board may reset before its answer is out.
            do { try await client.reset() } catch MonitorError.notConnected {} catch MonitorError.timeout {}
            try await waitForRestart()

            phase = .confirming
            let running = try await client.slots()
            guard running.first(where: \.isActive)?.hash == target.hash else {
                slots = running
                throw FirmwareUpdateError.wrongImageRunning
            }
            try await client.confirmRunning()
            slots = try await client.slots()
            phase = .done(version: target.version)
        } catch is CancellationError {
            phase = .failed("Abgebrochen. Der Monitor läuft unverändert weiter.")
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Waits for the link to drop and come back. The swap takes the board
    /// some seconds, and it is connectable for a minute after it starts.
    private func waitForRestart() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        var sawDisconnect = false
        while clock.now - start < restartTimeout {
            try await Task.sleep(for: .milliseconds(100))
            if transport.state != .connected {
                sawDisconnect = true
            } else if sawDisconnect {
                return
            } else if clock.now - start > restartGrace {
                // Still connected: either the restart was too quick to see,
                // or there was none. Which image runs tells them apart.
                return
            }
        }
        throw FirmwareUpdateError.didNotReturn
    }
}
