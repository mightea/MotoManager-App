import Foundation

class NetworkManager {
    static let shared = NetworkManager()
    static let unauthorizedNotification = Notification.Name("com.motomanager.unauthorized")

    private let baseURLKey = "com.motomanager.baseURL"

    // Entered by the user on the login screen (self-hosted deployments) and
    // persisted across launches. Builds carry no default: the field starts
    // blank, so no release can point users at a server they don't own.
    var baseURL: String {
        get {
            UserDefaults.standard.string(forKey: baseURLKey) ?? ""
        }
        set {
            UserDefaults.standard.set(newValue, forKey: baseURLKey)
        }
    }

    private let tokenService = "com.motomanager.auth"
    private let tokenAccount = "jwt-token"

    /// Set by `AppUpgradeManager` when the backend declares this build below
    /// the hard upgrade requirement. While true, every request except the
    /// upgrade check itself is refused locally — an out-of-support app must
    /// not talk to the backend anymore.
    var isUpdateBlocked = false

    private static let appUpgradePath = "/api/app-upgrade"

    /// Marketing version and build number reported to the backend on every
    /// request (X-App-Version / X-App-Build). The backend stores the last
    /// seen pair per user so admins can tell which app build a user runs.
    private static let appVersion =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private static let appBuild =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

    private init() {}

    // MARK: - Token storage

    func saveToken(_ token: String) {
        if let data = token.data(using: .utf8) {
            KeychainHelper.shared.save(data, service: tokenService, account: tokenAccount)
        }
    }

    func getToken() -> String? {
        if let data = KeychainHelper.shared.read(service: tokenService, account: tokenAccount) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    func deleteToken() {
        KeychainHelper.shared.delete(service: tokenService, account: tokenAccount)
    }

    // MARK: - Request building & execution

    /// Builds a request against `baseURL` (or an absolute URL if `path` already
    /// starts with `http`). When `authorized` is true a bearer token is required
    /// and `APIError.notAuthenticated` is thrown if none is stored — removing the
    /// per-endpoint token boilerplate that used to be copy-pasted everywhere.
    private func makeRequest(
        path: String,
        method: String = "GET",
        authorized: Bool,
        jsonBody: Data? = nil
    ) throws -> URLRequest {
        if isUpdateBlocked && path != Self.appUpgradePath {
            throw APIError.unsupportedVersion
        }

        let urlString = path.hasPrefix("http") ? path : "\(baseURL)\(path)"
        guard let url = URL(string: urlString) else {
            throw APIError.badURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.addValue(Self.appVersion, forHTTPHeaderField: "X-App-Version")
        request.addValue(Self.appBuild, forHTTPHeaderField: "X-App-Build")

        if let jsonBody {
            request.addValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = jsonBody
        }

        if authorized {
            if path.hasPrefix("http"),
               let requestOrigin = Self.origin(of: url),
               let base = URL(string: baseURL),
               requestOrigin != Self.origin(of: base) {
                // Never forward the bearer token to a host supplied through a
                // document/image URL in an API response.
                throw APIError.badURL
            }
            guard let token = getToken() else {
                throw APIError.notAuthenticated
            }
            request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        return request
    }

    private static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    /// Builds a small multipart/form-data request for the backend's upload
    /// endpoints. Keeping this here preserves the shared auth/version/error
    /// handling used by JSON requests.
    private func makeMultipartRequest(
        path: String,
        method: String = "POST",
        fields: [(name: String, value: String)],
        file: (field: String, name: String, mimeType: String, data: Data)? = nil
    ) throws -> URLRequest {
        let boundary = "MotoManager-\(UUID().uuidString)"
        var body = Data()

        func append(_ string: String) {
            body.append(Data(string.utf8))
        }

        for field in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n")
            append("\(field.value)\r\n")
        }
        if let file {
            let safeName = file.name
                .replacingOccurrences(of: "\r", with: "-")
                .replacingOccurrences(of: "\n", with: "-")
                .replacingOccurrences(of: "\"", with: "'")
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(file.field)\"; filename=\"\(safeName)\"\r\n")
            append("Content-Type: \(file.mimeType)\r\n\r\n")
            body.append(file.data)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")

        var request = try makeRequest(path: path, method: method, authorized: true)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// Executes a request, mapping transport and HTTP errors to `APIError`.
    /// Posts `unauthorizedNotification` on 401 so the session can be cleared.
    /// Login requests pass `mapsConnectivityErrors: false` to get the raw
    /// `URLError`, so the login screen can tell "no internet" from "server
    /// unreachable" instead of a blanket "Offline".
    private func performRequest(_ request: URLRequest, mapsConnectivityErrors: Bool = true) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let urlError as URLError where mapsConnectivityErrors && Self.isOffline(urlError) {
            // No connection or the backend is unreachable — surface as "Offline"
            // rather than leaking Foundation's raw transport message.
            throw APIError.offline
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.http(status: -1, message: nil)
        }

        if httpResponse.statusCode == 401 {
            // Only a rejected token means the session is gone. A 401 on an
            // unauthenticated request (e.g. login with a wrong password) must
            // not trigger the logout, which would also wipe the login error.
            if request.value(forHTTPHeaderField: "Authorization") != nil {
                NotificationCenter.default.post(name: NetworkManager.unauthorizedNotification, object: nil)
            }
            throw APIError.unauthorized
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw APIError.http(status: httpResponse.statusCode, message: Self.serverMessage(from: data))
        }

        return data
    }

    /// GET `path` and decode the body into `T`.
    private func get<T: Decodable>(_ path: String, authorized: Bool = true) async throws -> T {
        let request = try makeRequest(path: path, authorized: authorized)
        let data = try await performRequest(request)
        return try Self.decode(T.self, from: data)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw APIError.decoding(underlying: error)
        }
    }

    /// Connectivity-class transport failures: the device is offline or the
    /// backend can't be reached (DNS/host/timeout). These map to `APIError.offline`
    /// so the whole app can show "Offline"; other `URLError`s propagate unchanged.
    private static func isOffline(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .timedOut, .dataNotAllowed,
             .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    /// Best-effort extraction of a human-readable error message from a non-2xx body.
    private static func serverMessage(from data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["message", "error", "detail"] {
                if let msg = obj[key] as? String, !msg.isEmpty { return msg }
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty, raw.count <= 300 { return raw }
        return nil
    }

    // MARK: - App upgrade requirements

    /// Unauthenticated on purpose: the route must stay reachable while the
    /// app is hard-blocked (to detect recovery) and regardless of session
    /// state. This is the only path exempt from the `isUpdateBlocked` gate.
    func fetchAppUpgradeInfo() async throws -> AppUpgradeInfo {
        try await get(Self.appUpgradePath, authorized: false)
    }

    // MARK: - Auth

    /// Login requests give up after this long without a response, instead of
    /// URLSession's 60 s default, so a wrong server address fails quickly.
    private static let loginTimeout: TimeInterval = 15

    private func makeLoginRequest(path: String, method: String = "GET", jsonBody: Data? = nil) throws -> URLRequest {
        var request = try makeRequest(path: path, method: method, authorized: false, jsonBody: jsonBody)
        request.timeoutInterval = Self.loginTimeout
        return request
    }

    /// First login step: checks that the server address answers and runs a
    /// MotoManager API. A web page answering instead (e.g. the webapp's
    /// address) fails to decode and surfaces as `APIError.decoding`. A 404 is
    /// accepted, so servers that predate the upgrade endpoint still work.
    func checkServer() async throws {
        let request = try makeLoginRequest(path: Self.appUpgradePath)
        do {
            let data = try await performRequest(request, mapsConnectivityErrors: false)
            _ = try Self.decode(AppUpgradeInfo.self, from: data)
        } catch APIError.http(status: 404, _) {
            return
        }
    }

    /// Checks that `base` is the server the stored session belongs to, without
    /// adopting it. A rejected token is reported as `.unauthorized` but does
    /// NOT post `unauthorizedNotification`: a mistyped address must not log
    /// the user out and wipe changes that are still waiting to sync.
    func verifySession(at base: String) async throws {
        guard let token = getToken() else { throw APIError.notAuthenticated }
        guard let url = URL(string: "\(base)/api/motorcycles") else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.loginTimeout
        request.addValue(Self.appVersion, forHTTPHeaderField: "X-App-Version")
        request.addValue(Self.appBuild, forHTTPHeaderField: "X-App-Build")
        request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.http(status: -1, message: nil)
        }
        if http.statusCode == 401 { throw APIError.unauthorized }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.http(status: http.statusCode, message: Self.serverMessage(from: data))
        }
        _ = try Self.decode(MotorcycleListResponse.self, from: data)
    }

    func login(credentials: LoginRequest) async throws -> String {
        let body = try JSONEncoder().encode(credentials)
        let request = try makeLoginRequest(path: "/api/auth/login", method: "POST", jsonBody: body)
        let data = try await performRequest(request, mapsConnectivityErrors: false)
        let loginResponse = try Self.decode(LoginResponse.self, from: data)
        saveToken(loginResponse.token)
        return loginResponse.token
    }

    // MARK: - Fleet & records

    func fetchMotorcycles() async throws -> [Motorcycle] {
        let wrapper: MotorcycleListResponse = try await get("/api/motorcycles")

        // Prepend baseURL to each image path if it's just a path.
        let motorcycles = wrapper.motorcycles.map { m -> Motorcycle in
            var moto = m
            if let imagePath = moto.image, !imagePath.hasPrefix("http") {
                let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
                let path = imagePath.hasPrefix("/") ? imagePath : "/\(imagePath)"
                moto.image = base + path
            }
            return moto
        }

        CacheStore.shared.save(motorcycles, key: CacheKey.motorcycles)
        AppLog.debug("Fetched \(motorcycles.count) motorcycles")
        return motorcycles
    }

    func createMotorcycle(
        make: String,
        model: String,
        fabricationDate: String?,
        initialOdo: Int,
        odometerUnit: DistanceUnit = .km,
        currencyCode: String,
        isVeteran: Bool
    ) async throws -> Motorcycle {
        var fields: [(name: String, value: String)] = [
            ("make", make),
            ("model", model),
            ("initialOdo", String(initialOdo)),
            ("odometerUnit", odometerUnit.rawValue),
            ("currencyCode", currencyCode),
            ("isVeteran", String(isVeteran)),
        ]
        if let fabricationDate, !fabricationDate.isEmpty {
            fields.append(("fabricationDate", fabricationDate))
        }
        let request = try makeMultipartRequest(path: "/api/motorcycles", fields: fields)
        let data = try await performRequest(request)
        var motorcycle = try Self.decode(MotorcycleResponse.self, from: data).motorcycle
        if let imagePath = motorcycle.image, !imagePath.hasPrefix("http") {
            let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
            motorcycle.image = base + (imagePath.hasPrefix("/") ? imagePath : "/\(imagePath)")
        }
        return motorcycle
    }

    /// Multipart PUT: absent fields keep their value, empty strings clear
    /// optional ones, a non-empty `image` replaces the photo.
    func updateMotorcycle(
        id: Int,
        fields: [(name: String, value: String)],
        image: (data: Data, mimeType: String)? = nil
    ) async throws -> Motorcycle {
        let file = image.map { (field: "image", name: "motorcycle.jpg", mimeType: $0.mimeType, data: $0.data) }
        let request = try makeMultipartRequest(path: "/api/motorcycles/\(id)", method: "PUT", fields: fields, file: file)
        let data = try await performRequest(request)
        var motorcycle = try Self.decode(MotorcycleResponse.self, from: data).motorcycle
        if let imagePath = motorcycle.image, !imagePath.hasPrefix("http") {
            let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
            motorcycle.image = base + (imagePath.hasPrefix("/") ? imagePath : "/\(imagePath)")
        }
        return motorcycle
    }

    func deleteMotorcycle(id: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(id)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    /// Server-side VIN / frame-number decode against the model-series catalog.
    func decodeVin(_ vin: String) async throws -> VinDecodeResult {
        var components = URLComponents(string: "\(baseURL)/api/vin/decode")
        components?.queryItems = [URLQueryItem(name: "vin", value: vin)]
        guard let url = components?.url else { throw APIError.badURL }
        return try await get(url.absoluteString)
    }

    func fetchMaintenance(motorcycleId: Int, since: String? = nil) async throws -> [MaintenanceRecord] {
        let wrapper: MaintenanceListResponse = try await get(syncPath(
            "/api/motorcycles/\(motorcycleId)/maintenance", since: since))
        // Only the full (no-since) fetch represents the complete set worth caching.
        if since == nil {
            CacheStore.shared.save(wrapper.maintenanceRecords, key: CacheKey.maintenance(motorcycleId: motorcycleId))
        }
        AppLog.debug("Fetched \(wrapper.maintenanceRecords.count) maintenance records for \(motorcycleId)")
        return wrapper.maintenanceRecords
    }

    func fetchTorqueSpecs(motorcycleId: Int, since: String? = nil) async throws -> [TorqueSpec] {
        let wrapper: TorqueSpecListResponse = try await get(syncPath(
            "/api/motorcycles/\(motorcycleId)/torque-specs", since: since))
        if since == nil {
            CacheStore.shared.save(wrapper.torqueSpecs, key: CacheKey.torque(motorcycleId: motorcycleId))
        }
        AppLog.debug("Fetched \(wrapper.torqueSpecs.count) torque specs for \(motorcycleId)")
        return wrapper.torqueSpecs
    }

    func fetchMotorcycleDetails(motorcycleId: Int, since: String? = nil) async throws -> [MotorcycleDetail] {
        let wrapper: MotorcycleDetailListResponse = try await get(syncPath(
            "/api/motorcycles/\(motorcycleId)/details", since: since))
        if since == nil {
            CacheStore.shared.save(wrapper.motorcycleDetails, key: CacheKey.details(motorcycleId: motorcycleId))
        }
        AppLog.debug("Fetched \(wrapper.motorcycleDetails.count) motorcycle details for \(motorcycleId)")
        return wrapper.motorcycleDetails
    }

    /// Tire pressures are a 1:1 record without sync metadata — plain
    /// fetch + cache like documents, not SwiftData/SyncEngine.
    func fetchTirePressure(motorcycleId: Int) async throws -> TirePressure? {
        let wrapper: TirePressureResponse = try await get("/api/motorcycles/\(motorcycleId)/tire-pressure")
        let key = CacheKey.tirePressure(motorcycleId: motorcycleId)
        if let pressure = wrapper.tirePressure {
            CacheStore.shared.save(pressure, key: key)
        } else {
            CacheStore.shared.remove(key: key)
        }
        return wrapper.tirePressure
    }

    /// Full-record upsert: configurations absent from the payload are cleared.
    func upsertTirePressure(motorcycleId: Int, payload: [String: Any]) async throws -> TirePressure {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/tire-pressure", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        let wrapper = try Self.decode(TirePressureResponse.self, from: data)
        guard let pressure = wrapper.tirePressure else {
            throw APIError.decoding(underlying: NSError(domain: "TirePressure", code: 0))
        }
        CacheStore.shared.save(pressure, key: CacheKey.tirePressure(motorcycleId: motorcycleId))
        return pressure
    }

    func deleteTirePressure(motorcycleId: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/tire-pressure", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
        CacheStore.shared.remove(key: CacheKey.tirePressure(motorcycleId: motorcycleId))
    }

    // MARK: Odometer changes (online-only; they live on the motorcycle DTO)

    /// Records a replaced / rolled-over odometer, or updates one when
    /// `changeId` is given. The server re-bases every record dated on or after
    /// the change, so callers refresh the fleet and sync afterwards. Returns
    /// the motorcycle's full, current list.
    func saveOdometerChange(
        motorcycleId: Int, changeId: Int?, payload: [String: Any]
    ) async throws -> [OdometerChange] {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let base = "/api/motorcycles/\(motorcycleId)/odometer-changes"
        let request = try makeRequest(
            path: changeId.map { "\(base)/\($0)" } ?? base,
            method: changeId == nil ? "POST" : "PUT",
            authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(OdometerChangeListResponse.self, from: data).odometerChanges
    }

    func deleteOdometerChange(motorcycleId: Int, changeId: Int) async throws -> [OdometerChange] {
        let request = try makeRequest(
            path: "/api/motorcycles/\(motorcycleId)/odometer-changes/\(changeId)",
            method: "DELETE", authorized: true)
        let data = try await performRequest(request)
        return try Self.decode(OdometerChangeListResponse.self, from: data).odometerChanges
    }

    /// Switches the instrument unit; `convertReadings` additionally converts
    /// the stored readings from miles to km. The server refuses to do that
    /// twice.
    func setOdometerUnit(motorcycleId: Int, unit: DistanceUnit, convertReadings: Bool) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "unit": unit.rawValue, "convertReadings": convertReadings,
        ] as [String: Any])
        let request = try makeRequest(
            path: "/api/motorcycles/\(motorcycleId)/odometer-unit",
            method: "PUT", authorized: true, jsonBody: body)
        _ = try await performRequest(request)
    }

    func fetchIssues(motorcycleId: Int, since: String? = nil) async throws -> [Issue] {
        let wrapper: IssueListResponse = try await get(syncPath(
            "/api/motorcycles/\(motorcycleId)/issues", since: since))
        AppLog.debug("Fetched \(wrapper.issues.count) issues for \(motorcycleId)")
        return wrapper.issues
    }

    /// Appends a percent-encoded `?since=` cursor when present.
    private func syncPath(_ path: String, since: String?) -> String {
        guard let since, let encoded = since.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return path
        }
        return "\(path)?since=\(encoded)"
    }

    func fetchDocuments() async throws -> [Document] {
        let wrapper: DocumentListResponse = try await get("/api/documents")
        CacheStore.shared.save(wrapper.docs, key: CacheKey.documents)
        AppLog.debug("Fetched \(wrapper.docs.count) documents")
        return wrapper.docs
    }

    func createDocument(
        title: String,
        motorcycleIds: [Int],
        docType: DocumentType? = nil,
        fileName: String,
        mimeType: String,
        data: Data
    ) async throws -> Document {
        var fields: [(name: String, value: String)] = [
            ("title", title),
            ("isPrivate", "false"),
        ]
        if let docType { fields.append(("docType", docType.key)) }
        fields.append(contentsOf: motorcycleIds.map { ("motorcycleIds", String($0)) })
        let request = try makeMultipartRequest(
            path: "/api/documents",
            fields: fields,
            file: ("file", fileName, mimeType, data)
        )
        let response = try await performRequest(request)
        return try Self.decode(DocumentResponse.self, from: response).document
    }

    /// Owner-only edit of a document's title and type (`PUT /api/documents/{id}`,
    /// multipart). Fields left out keep their value; an empty `docType`
    /// clears the type. Assignments and the file are untouched.
    func updateDocument(id: Int, title: String, docType: DocumentType?) async throws -> Document {
        let request = try makeMultipartRequest(
            path: "/api/documents/\(id)",
            method: "PUT",
            fields: [("title", title), ("docType", DocumentType.formValue(docType))]
        )
        let response = try await performRequest(request)
        return try Self.decode(DocumentResponse.self, from: response).document
    }

    func fetchCurrencies() async throws -> [Currency] {
        let wrapper: CurrencyListResponse = try await get("/api/currencies")
        CacheStore.shared.save(wrapper.currencies, key: CacheKey.currencies)
        return wrapper.currencies
    }

    /// Authenticated GET for arbitrary binary blobs (documents, attachments).
    func fetchBlob(url: String) async throws -> Data {
        let request = try makeRequest(path: url, authorized: true)
        return try await performRequest(request)
    }

    /// Streams a potentially large document to a temporary file instead of
    /// materializing the entire PDF/manual in memory.
    func downloadBlob(url: String) async throws -> URL {
        let request = try makeRequest(path: url, authorized: true)
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await URLSession.shared.download(for: request)
        } catch let urlError as URLError where Self.isOffline(urlError) {
            throw APIError.offline
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.http(status: -1, message: nil)
        }
        if http.statusCode == 401 {
            NotificationCenter.default.post(name: Self.unauthorizedNotification, object: nil)
            throw APIError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.http(status: http.statusCode, message: nil)
        }

        // URLSession owns its download URL; move it to a caller-owned temp URL
        // before returning so it stays valid while the cache persists it.
        let owned = FileManager.default.temporaryDirectory
            .appendingPathComponent("MotoDownload-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: temporary, to: owned)
        return owned
    }

    /// The battery of a bike as the server knows it, whoever reported it:
    /// latest values, history and events. Kept for the next time offline.
    func fetchBattery(motorcycleId: Int, days: Int) async throws -> ServerBattery {
        let battery: ServerBattery = try await get("/api/motorcycles/\(motorcycleId)/battery?days=\(days)")
        CacheStore.shared.save(battery, key: CacheKey.battery(motorcycleId: motorcycleId, days: days))
        return battery
    }

    func cachedBattery(motorcycleId: Int, days: Int) -> ServerBattery? {
        CacheStore.shared.load(ServerBattery.self, key: CacheKey.battery(motorcycleId: motorcycleId, days: days))
    }

    /// The firmware images the server has for a board variant, newest first.
    func fetchMonitorFirmware(hardware: Int) async throws -> [ServerFirmware] {
        try await get("/api/battery-firmware?hardware=\(hardware)")
    }

    /// Tells the server which firmware the board on a bike runs.
    func reportMonitorFirmware(motorcycleId: Int, firmware: BoardFirmware, name: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "firmwareVersion": firmware.version, "hardware": firmware.hardware, "name": name,
        ])
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/battery/firmware", method: "PUT",
                                      authorized: true, jsonBody: body)
        _ = try await performRequest(request)
    }

    func downloadMonitorFirmware(id: Int) async throws -> Data {
        try await fetchBlob(url: "/api/battery-firmware/\(id)/download")
    }

    /// Passes battery-monitor readings on to the server. It drops what
    /// another relay already reported.
    func postBatteryReadings(_ readings: [[String: Any]]) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["readings": readings])
        let request = try makeRequest(path: "/api/telemetry/battery", method: "POST", authorized: true, jsonBody: body)
        _ = try await performRequest(request)
    }

    func createMaintenance(motorcycleId: Int, record: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: record)
        let request = try makeRequest(
            path: "/api/motorcycles/\(motorcycleId)/maintenance",
            method: "POST",
            authorized: true,
            jsonBody: body
        )
        _ = try await performRequest(request)
    }

    func updateMaintenance(motorcycleId: Int, recordId: Int, record: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: record)
        let request = try makeRequest(
            path: "/api/motorcycles/\(motorcycleId)/maintenance/\(recordId)",
            method: "PUT",
            authorized: true,
            jsonBody: body
        )
        _ = try await performRequest(request)
    }

    // MARK: - Sync mutations
    //
    // These return the server's stored record (with serverId/clientId/updatedAt)
    // so the SyncEngine can reconcile the local SwiftData row. Creates carry a
    // clientId in the payload, making retries idempotent (backend migration 011).

    func createMaintenanceRecord(motorcycleId: Int, payload: [String: Any]) async throws -> MaintenanceRecord {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/maintenance", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(MaintenanceRecordResponse.self, from: data).maintenanceRecord
    }

    func updateMaintenanceRecord(motorcycleId: Int, recordId: Int, payload: [String: Any]) async throws -> MaintenanceRecord {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/maintenance/\(recordId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(MaintenanceRecordResponse.self, from: data).maintenanceRecord
    }

    func deleteMaintenanceRecord(motorcycleId: Int, recordId: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/maintenance/\(recordId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    func createTorqueSpec(motorcycleId: Int, payload: [String: Any]) async throws -> TorqueSpec {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/torque-specs", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(TorqueSpecResponse.self, from: data).torqueSpec
    }

    func updateTorqueSpec(motorcycleId: Int, specId: Int, payload: [String: Any]) async throws -> TorqueSpec {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/torque-specs/\(specId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(TorqueSpecResponse.self, from: data).torqueSpec
    }

    func deleteTorqueSpec(motorcycleId: Int, specId: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/torque-specs/\(specId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    func createMotorcycleDetail(motorcycleId: Int, payload: [String: Any]) async throws -> MotorcycleDetail {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/details", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(MotorcycleDetailResponse.self, from: data).motorcycleDetail
    }

    func updateMotorcycleDetail(motorcycleId: Int, detailId: Int, payload: [String: Any]) async throws -> MotorcycleDetail {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/details/\(detailId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(MotorcycleDetailResponse.self, from: data).motorcycleDetail
    }

    func deleteMotorcycleDetail(motorcycleId: Int, detailId: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/details/\(detailId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    func createIssue(motorcycleId: Int, payload: [String: Any]) async throws -> Issue {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/issues", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(IssueResponse.self, from: data).issue
    }

    func updateIssue(motorcycleId: Int, issueId: Int, payload: [String: Any]) async throws -> Issue {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/issues/\(issueId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(IssueResponse.self, from: data).issue
    }

    func deleteIssue(motorcycleId: Int, issueId: Int) async throws {
        let request = try makeRequest(path: "/api/motorcycles/\(motorcycleId)/issues/\(issueId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    // MARK: - Personal API tokens (MCP)

    /// The MCP endpoint AI clients connect to with a personal API token.
    var mcpEndpointURL: String {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return base + "/mcp"
    }

    // MARK: - User settings (service intervals)

    func fetchUserSettings() async throws -> UserSettings {
        let wrapper: UserSettingsResponse = try await get("/api/settings")
        return wrapper.settings
    }

    func updateUserSettings(_ settings: UserSettings) async throws -> UserSettings {
        let body = try JSONSerialization.data(withJSONObject: settings.updatePayload)
        let request = try makeRequest(path: "/api/settings", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(UserSettingsResponse.self, from: data).settings
    }

    func fetchApiTokens() async throws -> [ApiToken] {
        let wrapper: ApiTokenListResponse = try await get("/api/settings/api-tokens")
        return wrapper.apiTokens
    }

    /// Creates a token. The returned secret is shown exactly once by the
    /// backend — the caller must present it immediately.
    func createApiToken(name: String, scope: ApiTokenScope, expiresInDays: Int?) async throws -> ApiTokenCreated {
        var payload: [String: Any] = ["name": name, "scope": scope.rawValue]
        if let expiresInDays { payload["expiresInDays"] = expiresInDays }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/settings/api-tokens", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(ApiTokenCreated.self, from: data)
    }

    func revokeApiToken(id: Int) async throws {
        let request = try makeRequest(path: "/api/settings/api-tokens/\(id)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    /// Most recent MCP tool calls made with the user's tokens, newest first.
    func fetchMcpAudit(limit: Int = 50) async throws -> [McpAuditEntry] {
        let wrapper: McpAuditListResponse = try await get("/api/settings/mcp-audit?limit=\(limit)")
        return wrapper.entries
    }

    // MARK: - Part ↔ defect links (server ids)

    /// Every link of the user (`GET /api/issue-parts`).
    func fetchIssuePartLinks() async throws -> [ServerIssuePartLink] {
        let wrapper: IssuePartLinksResponse = try await get("/api/issue-parts")
        return wrapper.links
    }

    /// Idempotent on the server.
    func linkIssuePart(issueId: Int, partId: Int) async throws {
        let request = try makeRequest(path: "/api/issues/\(issueId)/parts/\(partId)", method: "PUT", authorized: true)
        _ = try await performRequest(request)
    }

    /// 404 when there was no such link.
    func unlinkIssuePart(issueId: Int, partId: Int) async throws {
        let request = try makeRequest(path: "/api/issues/\(issueId)/parts/\(partId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    // MARK: - Parts inventory (user-scoped, not motorcycle-scoped)

    /// Prefix a server-relative image path ("/images/x.jpg") with the base URL.
    private func absolutizeImage(_ path: String?) -> String? {
        guard let path, !path.hasPrefix("http") else { return path }
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return base + (path.hasPrefix("/") ? path : "/\(path)")
    }

    func fetchParts(since: String? = nil) async throws -> [Part] {
        let wrapper: PartListResponse = try await get(syncPath("/api/parts", since: since))
        AppLog.debug("Fetched \(wrapper.parts.count) parts")
        return wrapper.parts.map { part in
            var p = part
            p.image = absolutizeImage(p.image)
            return p
        }
    }

    func createPart(payload: [String: Any]) async throws -> Part {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/parts", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartResponse.self, from: data).part
    }

    func updatePart(partId: Int, payload: [String: Any]) async throws -> Part {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/parts/\(partId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartResponse.self, from: data).part
    }

    func deletePart(partId: Int) async throws {
        let request = try makeRequest(path: "/api/parts/\(partId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    /// BMWBike catalog data for a BMW part number (server-side lookup; the
    /// server also maps fitment onto catalog ids). nil = BMWBike doesn't
    /// carry the number. Online-only.
    func lookupBmwbikePart(partNumber: String) async throws -> BmwbikeLookup? {
        // Separators carry no meaning (the server normalizes) — sending only
        // alphanumerics sidesteps path encoding entirely.
        let normalized = String(partNumber.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII
        })
        let wrapper: BmwbikeLookupResponse = try await get("/api/part-imports/bmwbike/\(normalized)")
        return wrapper.part
    }

    /// Server-side download of a remote image (allow-listed hosts such as
    /// BMWBike) as the part photo.
    func importPartImage(partId: Int, url: String) async throws -> Part {
        let body = try JSONSerialization.data(withJSONObject: ["url": url])
        let request = try makeRequest(
            path: "/api/parts/\(partId)/image-from-url", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        var part = try Self.decode(PartResponse.self, from: data).part
        part.image = absolutizeImage(part.image)
        return part
    }

    /// Other users' shared parts (catalog + availability only). Online-only —
    /// results are not cached.
    func fetchPublicParts(query: String? = nil, seriesId: Int? = nil) async throws -> [PublicPart] {
        var items: [String] = []
        if let query, !query.isEmpty,
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            items.append("query=\(encoded)")
        }
        if let seriesId { items.append("seriesId=\(seriesId)") }
        let path = "/api/parts/public" + (items.isEmpty ? "" : "?" + items.joined(separator: "&"))
        let wrapper: PublicPartListResponse = try await get(path)
        return wrapper.parts.map { part in
            var p = part
            p.image = absolutizeImage(p.image)
            return p
        }
    }

    func fetchPartStocks(since: String? = nil) async throws -> [PartStock] {
        let wrapper: PartStockListResponse = try await get(syncPath("/api/part-stocks", since: since))
        return wrapper.partStocks
    }

    func createPartStock(payload: [String: Any]) async throws -> PartStock {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/part-stocks", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartStockResponse.self, from: data).partStock
    }

    func updatePartStock(stockId: Int, payload: [String: Any]) async throws -> PartStock {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/part-stocks/\(stockId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartStockResponse.self, from: data).partStock
    }

    func deletePartStock(stockId: Int) async throws {
        let request = try makeRequest(path: "/api/part-stocks/\(stockId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    func fetchPartConsumptions(since: String? = nil) async throws -> [PartConsumption] {
        let wrapper: PartConsumptionListResponse = try await get(syncPath("/api/part-consumptions", since: since))
        return wrapper.partConsumptions
    }

    func createPartConsumption(payload: [String: Any]) async throws -> PartConsumption {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/part-consumptions", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartConsumptionResponse.self, from: data).partConsumption
    }

    func updatePartConsumption(consumptionId: Int, payload: [String: Any]) async throws -> PartConsumption {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/part-consumptions/\(consumptionId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(PartConsumptionResponse.self, from: data).partConsumption
    }

    func deletePartConsumption(consumptionId: Int) async throws {
        let request = try makeRequest(path: "/api/part-consumptions/\(consumptionId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    func fetchStorageLocations(since: String? = nil) async throws -> [StorageLocation] {
        let wrapper: StorageLocationListResponse = try await get(syncPath("/api/storage-locations", since: since))
        return wrapper.storageLocations
    }

    func createStorageLocation(payload: [String: Any]) async throws -> StorageLocation {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/storage-locations", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(StorageLocationResponse.self, from: data).storageLocation
    }

    func updateStorageLocation(locationId: Int, payload: [String: Any]) async throws -> StorageLocation {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/storage-locations/\(locationId)", method: "PUT", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(StorageLocationResponse.self, from: data).storageLocation
    }

    func deleteStorageLocation(locationId: Int) async throws {
        let request = try makeRequest(path: "/api/storage-locations/\(locationId)", method: "DELETE", authorized: true)
        _ = try await performRequest(request)
    }

    // MARK: - Locations (GPS places, e.g. fuel stations)

    /// All user locations (garages, MFK stations, fuel stops, …), cached for
    /// offline display of location names on maintenance records.
    func fetchLocations() async throws -> [Location] {
        let wrapper: LocationListResponse = try await get("/api/locations")
        CacheStore.shared.save(wrapper.locations, key: CacheKey.locations)
        return wrapper.locations
    }

    /// Fuel stations (or other `types`) within `radiusMeters` of a point, nearest
    /// first. Backed by the `/api/locations` proximity params.
    func fetchNearbyLocations(
        latitude: Double, longitude: Double, radiusMeters: Double, types: String = "fuelStation"
    ) async throws -> [Location] {
        let path = String(
            format: "/api/locations?types=%@&lat=%.6f&lon=%.6f&radius=%.0f",
            types, latitude, longitude, radiusMeters
        )
        let wrapper: LocationListResponse = try await get(path)
        return wrapper.locations
    }

    func createLocation(
        name: String, type: String = "fuelStation", latitude: Double, longitude: Double
    ) async throws -> Location {
        let payload: [String: Any] = [
            "name": name, "type": type, "latitude": latitude, "longitude": longitude,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeRequest(path: "/api/locations", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(LocationResponse.self, from: data).location
    }

    /// Series lookup, cached like currencies.
    func fetchModelSeries() async throws -> [ModelSeries] {
        let wrapper: ModelSeriesListResponse = try await get("/api/model-series")
        CacheStore.shared.save(wrapper.modelSeries, key: CacheKey.modelSeries)
        return wrapper.modelSeries
    }

    func createModelSeries(name: String, manufacturer: String) async throws -> ModelSeries {
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "manufacturer": manufacturer])
        let request = try makeRequest(path: "/api/model-series", method: "POST", authorized: true, jsonBody: body)
        let data = try await performRequest(request)
        return try Self.decode(ModelSeriesResponse.self, from: data).modelSeries
    }

    // MARK: - Passkey

    func fetchPasskeyLoginOptions(username: String?) async throws -> PasskeyOptionsResponse {
        var path = "/api/auth/passkey/login-options"
        if let username,
           let encoded = username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?username=\(encoded)"
        }
        let request = try makeLoginRequest(path: path)
        let data = try await performRequest(request, mapsConnectivityErrors: false)
        return try Self.decode(PasskeyOptionsResponse.self, from: data)
    }

    func verifyPasskeyLogin(challengeId: String, response: PasskeyResponse) async throws -> String {
        let body = try JSONEncoder().encode(PasskeyVerifyRequest(challengeId: challengeId, response: response))
        let request = try makeLoginRequest(path: "/api/auth/passkey/login-verify", method: "POST", jsonBody: body)
        let data = try await performRequest(request, mapsConnectivityErrors: false)
        let loginResponse = try Self.decode(LoginResponse.self, from: data)
        saveToken(loginResponse.token)
        return loginResponse.token
    }
}
