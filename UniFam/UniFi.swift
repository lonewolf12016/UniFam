import Darwin
import Foundation
import Security

struct Console: Codable, Identifiable, Sendable {
    let id: String
    let reportedState: State?
    struct State: Codable, Sendable { let hostname: String? }
    var label: String { reportedState?.hostname ?? id }
}

struct Site: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var internalReference: String? = nil
}

struct Client: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let macAddress: String?
    let ipAddress: String?
    var connectedAt: String? = nil
    var type: String? = nil
}

struct DetectedApplication: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
}

struct ConsoleHardware: Codable, Sendable, Equatable {
    struct Artwork: Codable, Sendable, Equatable {
        struct Images: Codable, Sendable, Equatable {
            let nopadding: String?
            let `default`: String?
        }

        let id: UUID
        let images: Images?

        var url: URL? {
            let variant = images?.nopadding != nil ? "nopadding" : "default"
            guard let hash = images?.nopadding ?? images?.default,
                  hash.range(of: "^[0-9A-Fa-f]{32}$", options: .regularExpression) != nil
            else { return nil }
            return URL(string: "https://static.ui.com/fingerprint/ui/images/\(id.uuidString.lowercased())/\(variant)/\(hash).png")
        }
    }

    let model: String
    let artwork: Artwork?

    init(model: String, artwork: Artwork?) {
        self.model = model
        self.artwork = artwork
    }
}

struct Connection: Codable, Sendable, Equatable {
    let consoleID: String
    let site: Site
    var hardware: ConsoleHardware?
    var networkScope: NetworkScope?

    func matchesSite(_ other: Connection) -> Bool {
        consoleID == other.consoleID && site.id == other.site.id
    }
}

struct SiteNetwork: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let name: String
    let vlanId: Int
    let enabled: Bool
    let management: String
    var subnets: [String]?

    var canIdentifyDevices: Bool { enabled && subnets?.isEmpty == false }

    private enum CodingKeys: String, CodingKey { case id, name, vlanId, enabled, management, subnets }
}

struct NetworkScope: Codable, Sendable, Equatable {
    let selectedIDs: Set<String>
    let networks: [SiteNetwork]

    func includes(_ client: Client) -> Bool {
        Self.networkID(for: client, among: networks).map(selectedIDs.contains) ?? false
    }

    static func networkID(for client: Client, among networks: [SiteNetwork]) -> String? {
        if let type = client.type, type != "WIRED", type != "WIRELESS" { return nil }
        guard let address = client.ipAddress else { return nil }
        let matches = networks.filter { $0.enabled }.compactMap { network -> (String, Int)? in
            let longest = (network.subnets ?? []).compactMap { IPSubnet($0)?.matchLength(for: address) }.max()
            return longest.map { (network.id, $0) }
        }
        guard let best = matches.map(\.1).max() else { return nil }
        let candidates = matches.filter { $0.1 == best }
        return candidates.count == 1 ? candidates[0].0 : nil
    }
}

private struct IPSubnet {
    let network: [UInt8]
    let prefix: Int

    init?(_ cidr: String) {
        let parts = cidr.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let prefix = Int(parts[1]),
              let bytes = Self.addressBytes(String(parts[0])),
              (1...(bytes.count * 8)).contains(prefix) else { return nil }
        network = bytes
        self.prefix = prefix
    }

    func matchLength(for address: String) -> Int? {
        guard let bytes = Self.addressBytes(address), bytes.count == network.count else { return nil }
        let wholeBytes = prefix / 8
        guard network.prefix(wholeBytes).elementsEqual(bytes.prefix(wholeBytes)) else { return nil }
        let remainingBits = prefix % 8
        if remainingBits > 0 {
            let mask = UInt8.max << (8 - remainingBits)
            guard network[wholeBytes] & mask == bytes[wholeBytes] & mask else { return nil }
        }
        return prefix
    }

    private static func addressBytes(_ input: String) -> [UInt8]? {
        let address = input.split(separator: "%", maxSplits: 1).first.map(String.init) ?? input
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }

    static func isValid(_ cidr: String) -> Bool { Self(cidr) != nil }
}

struct TrafficReading: Sendable {
    let downloadMbps: Double
    let uploadMbps: Double
    var sampledAt: Date = .now

    func appending(to history: [Self]) -> [Self] {
        let cutoff = sampledAt.addingTimeInterval(-120)
        return history.filter { $0.sampledAt >= cutoff } + [self]
    }
}

struct ClientActivityHistory: Codable, Sendable {
    struct App: Identifiable, Codable, Sendable {
        let id: Int
        let name: String
        let bytes: Double
    }

    struct Domain: Identifiable, Sendable {
        let name: String
        let connections: Int
        var id: String { name }
    }

    struct Sample<Value: Codable & Sendable>: Codable, Sendable {
        let value: Value
        let date: Date
    }

    struct DomainLog: Codable, Sendable {
        struct Flow: Codable, Sendable {
            let id: String
            let time: Int64
            let domains: [String]
        }

        let flows: [Flow]
        let date: Date
        let start: Date
        let truncated: Bool

        var rows: [Domain] {
            var counts: [String: Int] = [:]
            for flow in flows {
                for domain in flow.domains { counts[domain, default: 0] += 1 }
            }
            return counts.map { Domain(name: $0.key, connections: $0.value) }.sorted {
                $0.connections == $1.connections ? $0.name < $1.name : $0.connections > $1.connections
            }
        }
    }

    var usage: Sample<Double?>?
    var appActivity: Sample<[App]>?
    var domainLog: DomainLog?

    var internetBytes: Double? { usage?.value }
    var apps: [App]? { appActivity?.value }
    var domains: [Domain]? { domainLog?.rows }
    var domainsTruncated: Bool { domainLog?.truncated ?? false }
}

struct UniFi: Sendable {
    let key: String
    private let session: URLSession
    private let pauseZones: PauseZoneCache?
    private let requestBudget: UniFiRequestBudget?
    private let activitySiteIDs = ActivitySiteIDs()

    init(key: String, session: URLSession = .shared, pauseZones: PauseZoneCache? = nil,
         requestBudget: UniFiRequestBudget? = nil) {
        self.key = key
        self.session = session
        self.pauseZones = pauseZones
        self.requestBudget = requestBudget ?? (session === URLSession.shared ? .shared : nil)
    }

    private struct Envelope<T: Decodable>: Decodable {
        let data: [T]
        let totalCount: Int?
    }

    enum Failure: LocalizedError {
        case response(Int), keychain(OSStatus), missingKey
        var errorDescription: String? {
            switch self {
            case .response(401), .response(403):
                "UniFi refused access. Check the API key and your console permissions."
            case .response(429): "UniFi is rate limiting requests. Try again shortly."
            case .response(let status): "UniFi returned HTTP \(status). Check that Remote Management is enabled and the console is online."
            case .keychain(let status): "Keychain operation failed (\(status))."
            case .missingKey: "Reconnect UniFi to restore your API key."
            }
        }
    }

    func consoles() async throws -> [Console] {
        let result: Envelope<Console> = try await get("/v1/hosts")
        return result.data
    }

    func consoleHardware(consoleID: String) async throws -> ConsoleHardware? {
        struct InventoryHost: Decodable {
            struct Device: Decodable {
                let model: String?
                let isConsole: Bool?
                let uidb: ConsoleHardware.Artwork?

                init(from decoder: Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    model = try? values.decode(String.self, forKey: .model)
                    isConsole = try? values.decode(Bool.self, forKey: .isConsole)
                    uidb = try? values.decode(ConsoleHardware.Artwork.self, forKey: .uidb)
                }

                private enum CodingKeys: String, CodingKey { case model, isConsole, uidb }
            }

            let hostId: String
            let devices: [Device]
        }

        let inventory: Envelope<InventoryHost> = try await get("/v1/devices", query: [
            URLQueryItem(name: "hostIds[]", value: consoleID)
        ])
        let consoles = inventory.data.filter { $0.hostId == consoleID }
            .flatMap(\.devices).filter { $0.isConsole == true }
        guard consoles.count == 1, let device = consoles.first, let model = device.model, !model.isEmpty else {
            return nil
        }
        return ConsoleHardware(model: model, artwork: device.uidb)
    }

    func sites(consoleID: String) async throws -> [Site] {
        try await pages(consolePath(consoleID) + "/sites")
    }

    func clients(connection: Connection) async throws -> [Client] {
        try await pages(consolePath(connection.consoleID) + "/sites/\(connection.site.id)/clients")
    }

    func clientTrafficSiteReference(connection: Connection) async throws -> String? {
        if let reference = connection.site.internalReference { return reference }
        let sites = try await sites(consoleID: connection.consoleID)
        return sites.first { $0.id == connection.site.id }?.internalReference
    }

    func activeClientArtwork(connection: Connection, siteReference: String) async throws -> [String: Int] {
        guard Self.validHistoryIdentifier(siteReference) else { return [:] }
        let clients: ClientArtworkList = try await get(networkProxyPath(connection.consoleID) + "/v2/api/site/\(siteReference)/clients/active",
            query: [URLQueryItem(name: "include_traffic_usage", value: "false"),
                    URLQueryItem(name: "include_unifi_devices", value: "false")])
        var artwork: [String: Int] = [:]
        for client in clients.rows {
            if let mac = client.mac?.lowercased(), Self.validMAC(mac), let id = client.imageID {
                artwork[mac] = id
            }
        }
        return artwork
    }

    func savedClientArtwork(connection: Connection, siteReference: String, macAddress: String) async throws -> Int? {
        guard Self.validMAC(macAddress), Self.validHistoryIdentifier(siteReference) else { return nil }
        let path = networkProxyPath(connection.consoleID) + "/api/s/\(siteReference)/stat/user/\(macAddress)"
        let clients: ClientArtworkList = try await get(path)
        return clients.rows.first { $0.mac?.lowercased() == macAddress }?.imageID
    }

    private enum HistoryUpdate: Sendable {
        case usage(Double?)
        case apps([ClientActivityHistory.App])
        case domains(ClientActivityHistory.DomainLog)
        case rateLimited
    }

    private struct LegacySite: Decodable {
        let name: String
        let _id: String
    }

    private actor ActivitySiteIDs {
        var ids: [String: String] = [:]

        func id(for key: String) -> String? { ids[key] }
        func remember(_ id: String, for key: String) { ids[key] = id }
    }

    private func historySiteID(root: String, reference: String) async throws -> String {
        let key = root + "/" + reference
        if let cached = await activitySiteIDs.id(for: key) { return cached }
        let sites: Envelope<LegacySite> = try await get(root + "/api/stat/sites", timeout: 8)
        guard let siteID = sites.data.first(where: { $0.name == reference })?._id,
              Self.validHistoryIdentifier(siteID) else { throw HistoryFailure.siteUnavailable }
        await activitySiteIDs.remember(siteID, for: key)
        return siteID
    }

    func clientDataUsage(connection: Connection, macAddress: String, interval: DateInterval) async throws -> Double? {
        guard Self.validMAC(macAddress), let reference = try await clientTrafficSiteReference(connection: connection),
              Self.validHistoryIdentifier(reference) else { throw HistoryFailure.deviceUnavailable }
        let root = networkProxyPath(connection.consoleID)
        let id = try await historySiteID(root: root, reference: reference)
        return try await clientDataUsage(root: root, siteID: id, macAddress: macAddress, interval: interval)
    }

    private func clientDataUsage(root: String, siteID: String, macAddress: String, interval: DateInterval) async throws -> Double? {
        let buckets: [HistoryWANBucket] = try await historySeries(
            root: root, siteID: siteID, mac: macAddress, interval: interval,
            schema: "wanTrafficBySiteByClient",
            projection: "values(rxApplicationBytes,txApplicationBytes,rxOtherBytes,txOtherBytes)"
        )
        return buckets.isEmpty ? nil : buckets.reduce(0) { $0 + $1.bytes }
    }

    private func historyUpdate(_ fetch: () async throws -> HistoryUpdate) async -> HistoryUpdate? {
        do { return try await fetch() }
        catch Failure.response(429) { return .rateLimited }
        catch { return nil }
    }

    func clientActivityHistory(connection: Connection, macAddress: String, interval: DateInterval,
                               previous: ClientActivityHistory? = nil,
                               onUpdate: @Sendable (ClientActivityHistory) async -> Void = { _ in })
        async throws -> ClientActivityHistory {
        guard Self.validMAC(macAddress),
              let reference = try await clientTrafficSiteReference(connection: connection),
              Self.validHistoryIdentifier(reference) else { throw HistoryFailure.deviceUnavailable }
        let root = networkProxyPath(connection.consoleID)
        let legacySite = Task { try await historySiteID(root: root, reference: reference) }
        defer { legacySite.cancel() }

        return try await withThrowingTaskGroup(of: HistoryUpdate?.self) { group in
            group.addTask {
                await historyUpdate {
                    try await .usage(clientDataUsage(root: root, siteID: legacySite.value,
                                                     macAddress: macAddress, interval: interval))
                }
            }
            group.addTask {
                await historyUpdate {
                    let buckets: [HistoryAppsBucket] = try await historySeries(
                        root: root, siteID: legacySite.value, mac: macAddress, interval: interval,
                        schema: "applicationTrafficBySiteByClient",
                        projection: "nested(byApplication(values(rxBytes,txBytes)))"
                    )
                    return .apps(await rankedApps(buckets, connection: connection, previous: previous?.apps ?? []))
                }
            }
            group.addTask {
                await historyUpdate {
                    let path = root + "/v2/api/site/\(reference)/traffic-flows"
                    return try await .domains(historyDomains(path: path, mac: macAddress, interval: interval,
                                                              previous: previous?.domainLog))
                }
            }
            var history = previous ?? ClientActivityHistory()
            var receivedUpdate = false
            var rateLimited = false
            for try await update in group {
                guard let update, !Task.isCancelled else { continue }
                switch update {
                case .usage(let bytes): history.usage = .init(value: bytes, date: interval.end)
                case .apps(let apps): history.appActivity = .init(value: apps, date: interval.end)
                case .domains(let log): history.domainLog = log
                case .rateLimited:
                    rateLimited = true
                    continue
                }
                receivedUpdate = true
                await onUpdate(history)
            }
            try Task.checkCancellation()
            if rateLimited { throw Failure.response(429) }
            guard receivedUpdate else { throw HistoryFailure.unavailable }
            return history
        }
    }

    private func rankedApps(_ buckets: [HistoryAppsBucket], connection: Connection,
                            previous: [ClientActivityHistory.App]) async -> [ClientActivityHistory.App] {
        var appBytes: [Int: Double] = [:]
        for bucket in buckets {
            for app in bucket.byApplication ?? [] {
                let bytes = (app.rxBytes ?? 0) + (app.txBytes ?? 0)
                if let id = app.catalogueID, bytes > 0, bytes.isFinite { appBytes[id, default: 0] += bytes }
            }
        }
        let topAppIDs = appBytes.keys.sorted { lhs, rhs in
            let left = appBytes[lhs, default: 0]
            let right = appBytes[rhs, default: 0]
            return left == right ? lhs < rhs : left > right
        }.prefix(15)
        var names: [Int: String] = [:]
        for app in previous where app.name != "App \(app.id)" { names[app.id] = app.name }
        let missing = topAppIDs.filter { names[$0] == nil }
        if !missing.isEmpty {
            let values = missing.map(String.init).joined(separator: ",")
            let path = consolePath(connection.consoleID) + "/dpi/applications"
            let catalogue: Envelope<DetectedApplication>? = try? await get(path, query: [
                URLQueryItem(name: "filter", value: "id.in(\(values))"),
                URLQueryItem(name: "limit", value: String(missing.count))
            ], timeout: 8)
            for app in catalogue?.data ?? [] { names[app.id] = app.name }
        }
        return topAppIDs.map { id in
            ClientActivityHistory.App(id: id, name: names[id] ?? "App \(id)", bytes: appBytes[id, default: 0])
        }
    }

    private func historySeries<Bucket: HistoryBucket>(root: String, siteID: String, mac: String, interval: DateInterval,
                                                  schema: String, projection: String) async throws -> [Bucket] {
        let start = Self.epochMilliseconds(interval.start)
        let end = Self.epochMilliseconds(interval.end)
        let series: [HistorySeries<Bucket>] = try await get(root + "/v2/api/stats/recent/series", query: [
            URLQueryItem(name: "schema", value: schema),
            URLQueryItem(name: "start", value: String(start)),
            URLQueryItem(name: "end", value: String(end)),
            URLQueryItem(name: "filter", value: "and(siteId.eq('\(siteID)'),clientId.eq('\(mac)'))"),
            URLQueryItem(name: "projection", value: projection)
        ], timeout: 8)
        return series.filter { $0.siteId == siteID && $0.clientId.lowercased() == mac }
            .flatMap(\.series).filter { (start..<end).contains($0.timestamp) }
    }

    private func historyDomains(path: String, mac: String, interval: DateInterval,
                                previous: ClientActivityHistory.DomainLog?) async throws -> ClientActivityHistory.DomainLog {
        // Use a small overlap for late flows. A long gap gets a fresh view of the retained log.
        let canContinue = previous.map {
            $0.start <= interval.start && $0.date <= interval.end && interval.end.timeIntervalSince($0.date) <= 3600
        } ?? false
        let cached = canContinue ? previous : nil
        let from = Self.epochMilliseconds(max(interval.start, cached?.date.addingTimeInterval(-300) ?? interval.start))
        let start = Self.epochMilliseconds(interval.start)
        let to = Self.epochMilliseconds(interval.end)
        var fetched: [String: ClientActivityHistory.DomainLog.Flow] = [:]
        var hasNext = false
        for page in 0..<3 {
            try Task.checkCancellation()
            let payload = HistoryFlowRequest(pageNumber: page, timestampFrom: from, timestampTo: to, searchText: mac)
            let result: HistoryFlowPage = try await get(path, method: "POST", body: JSONEncoder().encode(payload), timeout: 8)
            for flow in result.data where flow.source.matches(mac) && flow.action == "allowed" && flow.direction == "outgoing" {
                guard (from...to).contains(flow.time), fetched[flow.id] == nil else { continue }
                let domains = Set((flow.destination.domains ?? []).map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
                fetched[flow.id] = .init(id: flow.id, time: flow.time, domains: domains.filter { !$0.isEmpty }.sorted())
            }
            hasNext = result.hasNext
            if !hasNext { break }
        }
        // A capped delta may leave a gap before the cached entries. In that case keep only the recent batch.
        if !hasNext, let cached {
            for flow in cached.flows where (start...to).contains(flow.time) && fetched[flow.id] == nil {
                fetched[flow.id] = flow
            }
        }
        let latest = fetched.values.sorted { $0.time == $1.time ? $0.id < $1.id : $0.time > $1.time }
        return .init(flows: Array(latest.prefix(300)), date: interval.end, start: interval.start,
                     truncated: hasNext || latest.count > 300 || cached?.truncated == true)
    }

    private static func validHistoryIdentifier(_ value: String) -> Bool {
        value.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil
    }

    private static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1_000)
    }

    private struct Station: Decodable {
        let mac: String?
        let received: Double?
        let sent: Double?
        let wiredReceived: Double?
        let wiredSent: Double?
        let wired: Bool?

        enum CodingKeys: String, CodingKey {
            case mac, wired = "is_wired"
            case received = "rx_bytes-r", sent = "tx_bytes-r"
            case wiredReceived = "wired-rx_bytes-r", wiredSent = "wired-tx_bytes-r"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            mac = try? values.decode(String.self, forKey: .mac)
            wired = try? values.decode(Bool.self, forKey: .wired)
            func rate(_ key: CodingKeys) -> Double? {
                if let value = try? values.decode(Double.self, forKey: key) { return value }
                return (try? values.decode(String.self, forKey: key)).flatMap(Double.init)
            }
            received = rate(.received)
            sent = rate(.sent)
            wiredReceived = rate(.wiredReceived)
            wiredSent = rate(.wiredSent)
        }
    }

    func clientTraffic(consoleID: String, siteReference: String, macAddress: String) async throws -> TrafficReading? {
        guard Self.validMAC(macAddress), Self.validHistoryIdentifier(siteReference) else { return nil }
        let path = networkProxyPath(consoleID) + "/api/s/\(siteReference)/stat/sta/\(macAddress)"
        do {
            let response: Envelope<Station> = try await get(path, timeout: 8, telemetry: true)
            return response.data.first { $0.mac?.lowercased() == macAddress }.flatMap(trafficReading(for:))
        } catch Failure.response(404) {
            return nil
        }
    }

    func clientTrafficReadings(consoleID: String, siteReference: String,
                               addresses: Set<String>) async throws -> [String: TrafficReading] {
        let linked = addresses.filter(Self.validMAC)
        guard !linked.isEmpty, Self.validHistoryIdentifier(siteReference) else { return [:] }
        if let address = linked.first, linked.count == 1 {
            let reading = try await clientTraffic(consoleID: consoleID, siteReference: siteReference, macAddress: address)
            return reading.map { [address: $0] } ?? [:]
        }
        let path = networkProxyPath(consoleID) + "/api/s/\(siteReference)/stat/sta"
        let response: Envelope<Station> = try await get(path, timeout: 8, telemetry: true)
        var readings: [String: TrafficReading] = [:]
        for station in response.data {
            guard let address = station.mac?.lowercased(), linked.contains(address) else { continue }
            if readings[address] == nil { readings[address] = trafficReading(for: station) }
        }
        return readings
    }

    private func trafficReading(for station: Station) -> TrafficReading? {
        let received = station.wired == true ? station.wiredReceived ?? station.received : station.received ?? station.wiredReceived
        let sent = station.wired == true ? station.wiredSent ?? station.sent : station.sent ?? station.wiredSent
        guard let received, let sent, received.isFinite, sent.isFinite, received >= 0, sent >= 0 else { return nil }
        // Station statistics use the access point or switch perspective.
        return TrafficReading(downloadMbps: sent * 8 / 1_000_000, uploadMbps: received * 8 / 1_000_000)
    }

    func gatewayDeviceID(connection: Connection) async throws -> UUID? {
        struct AdoptedDevice: Decodable {
            let id: UUID
            let features: [String]
            let model: String?
            let state: String
        }
        let devices: [AdoptedDevice] = try await pages(sitePath(connection) + "/devices")
        let online = devices.filter { $0.state == "ONLINE" }
        let gateways = online.filter { $0.features.contains("gateway") }
        if gateways.count == 1 { return gateways.first?.id }
        guard !online.isEmpty else { return nil }

        // Some Dream Machines are listed with only the switching feature.
        let hardware: ConsoleHardware?
        if let savedHardware = connection.hardware {
            hardware = savedHardware
        } else {
            hardware = try await consoleHardware(consoleID: connection.consoleID)
        }
        guard let model = hardware?.model else { return nil }
        let candidates = gateways.isEmpty ? online : gateways
        let matches = candidates.filter { $0.model?.caseInsensitiveCompare(model) == .orderedSame }
        return matches.count == 1 ? matches.first?.id : nil
    }

    func gatewayTraffic(connection: Connection, deviceID: UUID) async throws -> TrafficReading? {
        struct DeviceStatistics: Decodable {
            struct Uplink: Decodable {
                let rxRateBps: Int64?
                let txRateBps: Int64?
            }
            let uplink: Uplink?
        }
        let statistics: DeviceStatistics = try await get(
            sitePath(connection) + "/devices/\(deviceID.uuidString)/statistics/latest", telemetry: true
        )
        guard let rx = statistics.uplink?.rxRateBps, let tx = statistics.uplink?.txRateBps,
              rx >= 0, tx >= 0 else { return nil }
        // The integration endpoint reports bits per second.
        return TrafficReading(downloadMbps: Double(rx) / 1_000_000,
                              uploadMbps: Double(tx) / 1_000_000)
    }

    private func sitePath(_ connection: Connection) -> String {
        consolePath(connection.consoleID) + "/sites/\(connection.site.id)"
    }

    func networks(connection: Connection) async throws -> [SiteNetwork] {
        let path = consolePath(connection.consoleID) + "/sites/\(connection.site.id)/networks"
        var networks: [SiteNetwork] = try await pages(path)
        let managed = networks.indices.filter {
            networks[$0].enabled && ["GATEWAY", "SWITCH"].contains(networks[$0].management)
        }
        for start in stride(from: 0, to: managed.count, by: 4) {
            let requests = managed.dropFirst(start).prefix(4).map { ($0, networks[$0].id) }
            let updates = try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
                for (index, id) in requests {
                    group.addTask {
                        let details: NetworkAddressDetails = try await get(path + "/\(id)")
                        return (index, details.subnets)
                    }
                }
                var result: [(Int, [String])] = []
                for try await update in group { result.append(update) }
                return result
            }
            for (index, subnets) in updates { networks[index].subnets = subnets }
        }
        return networks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func applications(consoleID: String) async throws -> [DetectedApplication] {
        try await pages(consolePath(consoleID) + "/dpi/applications", limit: 100)
    }

    func appBlockStatus(connection: Connection, target: AppBlockTarget) async throws -> AppBlockStatus? {
        let policy = try await appBlockRule(connection: connection, target: target)
        guard let policy, policy.enabled else { return nil }
        return policy.schedule.map(AppBlockStatus.scheduled) ?? .manual
    }

    func setAppBlock(connection: Connection, target: AppBlockTarget, device: Client,
                     minutes: Int?) async throws -> AppBlockStatus {
        guard Self.validMAC(target.mac), device.macAddress?.lowercased() == target.mac,
              (1...Int(Int32.max)).contains(target.applicationID) else { throw AppBlockFailure.deviceUnavailable }
        let path = firewallPath(connection)
        let existing = try await appBlockRule(connection: connection, target: target)
        let knownNetworks = connection.networkScope?.networks ?? []
        let networkID: String
        if let known = NetworkScope.networkID(for: device, among: knownNetworks) {
            networkID = known
        } else if let resolved = NetworkScope.networkID(for: device, among: try await networks(connection: connection)) {
            networkID = resolved
        } else {
            throw AppBlockFailure.networkUnavailable
        }
        let zones: [PauseZone] = try await pages(path + "/zones")
        let sources = zones.filter { $0.networkIds?.contains(where: { $0.uuidString.lowercased() == networkID.lowercased() }) == true }
        guard sources.count == 1, let source = sources.first,
              let external = zones.first(where: { $0.isBuiltIn("External") }), source.id != external.id else {
            throw AppBlockFailure.networkUnavailable
        }
        let schedule: AppBlockSchedule?
        if let minutes {
            let zone = try await appBlockTimeZone(connection: connection)
            schedule = try AppBlockSchedule(minutes: minutes, now: .now, timeZone: zone)
        } else {
            schedule = nil
        }
        let request = AppBlockPolicy(target: target, sourceZone: source.id, destinationZone: external.id, schedule: schedule)
        try Task.checkCancellation()
        let policies = path + "/policies"
        let body = try JSONEncoder().encode(request)
        let policy: AppBlockRule
        if let existing {
            policy = try await get(policies + "/\(existing.id.uuidString)", method: "PUT", body: body)
        } else {
            policy = try await get(policies, method: "POST", body: body)
        }
        guard policy.matches(target), policy.enabled, policy.source.zoneId == source.id,
              policy.destination.zoneId == external.id, policy.schedule == schedule else {
            throw AppBlockFailure.unconfirmed
        }
        return schedule.map(AppBlockStatus.scheduled) ?? .manual
    }

    func removeAppBlock(connection: Connection, target: AppBlockTarget) async throws {
        guard let rule = try await appBlockRule(connection: connection, target: target) else { return }
        let path = firewallPath(connection) + "/policies/\(rule.id.uuidString)"
        do {
            _ = try await requestData(path, method: "DELETE")
        } catch Failure.response(404) {
            // The other parent may already have removed this rule.
        }
        guard try await appBlockRule(connection: connection, target: target) == nil else {
            throw AppBlockFailure.unconfirmed
        }
    }

    private func appBlockRule(connection: Connection, target: AppBlockTarget) async throws -> AppBlockRule? {
        let path = firewallPath(connection) + "/policies"
        let summaries: [FirewallPolicySummary] = try await pages(path, limit: 200)
        let matches = summaries.filter { $0.description == target.marker }
        guard matches.count <= 1 else { throw AppBlockFailure.conflictingRule }
        guard let match = matches.first else { return nil }
        let rule: AppBlockRule = try await get(path + "/\(match.id.uuidString)")
        guard rule.matches(target) else { throw AppBlockFailure.conflictingRule }
        return rule
    }

    private func appBlockTimeZone(connection: Connection) async throws -> TimeZone {
        struct SitePage: Decodable {
            struct Entry: Decodable {
                struct Metadata: Decodable {
                    let name: String?
                    let timezone: String?
                }
                let hostId: String
                let meta: Metadata?
            }
            let data: [Entry]
            let nextToken: String?
        }

        guard let reference = try await clientTrafficSiteReference(connection: connection) else {
            throw AppBlockFailure.timeZoneUnavailable
        }
        var nextToken: String?
        var seen: Set<String> = []
        repeat {
            let query = nextToken.map { [URLQueryItem(name: "nextToken", value: $0)] } ?? []
            let page: SitePage = try await get("/v1/sites", query: query)
            if let identifier = page.data.first(where: {
                $0.hostId == connection.consoleID && $0.meta?.name == reference
            })?.meta?.timezone, let zone = TimeZone(identifier: identifier) {
                return zone
            }
            nextToken = page.nextToken
        } while nextToken.map({ seen.insert($0).inserted }) == true
        throw AppBlockFailure.timeZoneUnavailable
    }

    func pauseIsEnabled(connection: Connection, profileID: UUID, polling: Bool = false) async throws -> Bool {
        try await pauseRuleStatus(connection: connection, profileID: profileID, polling: polling) ?? false
    }

    func pauseRuleStatus(connection: Connection, profileID: UUID, polling: Bool = false) async throws -> Bool? {
        try await pauseRule(at: firewallPath(connection) + "/policies", profileID: profileID, polling: polling)?.enabled
    }

    func familyPauseState(connection: Connection, targets: [UUID: Set<String>]) async throws -> FamilyPauseState {
        let path = firewallPath(connection) + "/policies"
        let policies: [FirewallPolicySummary] = try await pages(path, limit: 200, telemetry: true)
        var enabledRules: [(rule: PauseRule, addresses: Set<String>)] = []
        for (profileID, addresses) in targets {
            if let rule = try await pauseRule(at: path, profileID: profileID, polling: true, listed: policies),
               rule.enabled {
                enabledRules.append((rule, addresses))
            }
        }
        guard let first = enabledRules.first else { return .unblocked }
        let zones = try await builtInPauseZones(at: firewallPath(connection), existing: first.rule, polling: true)
        let fullyBlocked = enabledRules.filter { rule, addresses in
            rule.matches(sourceZone: zones.source, destinationZone: zones.destination)
                && rule.sourceMACs == addresses
        }.count
        return fullyBlocked == targets.count ? .blocked : .mixed
    }

    func setPause(_ enabled: Bool, connection: Connection, profileID: UUID, profileName: String,
                  devices: [Client], preparing: Bool = false, allowCreate: Bool = true,
                  verifyDeviceTargets: Bool = false) async throws -> Bool {
        let path = firewallPath(connection)
        let policies = path + "/policies"
        let existing = try await pauseRule(at: policies, profileID: profileID)
        let name = Self.pauseRuleName(profileName: profileName, profileID: profileID)
        let marker = Self.pauseRuleMarker(profileID)
        let matchesLabel = existing?.name == name && existing?.description == marker
        let targetEnabled = preparing ? existing?.enabled == true : enabled
        if preparing && targetEnabled && matchesLabel { return true }
        if !preparing && enabled == (existing?.enabled == true) && !(enabled && verifyDeviceTargets) {
            return enabled
        }
        guard existing != nil || allowCreate else { throw PauseFailure.ownerMustPrepareRule }

        let zones = try await builtInPauseZones(at: path, existing: existing)

        let macs: [String]
        if enabled || (preparing && !targetEnabled) {
            macs = devices.compactMap { $0.macAddress?.lowercased() }
            guard !devices.isEmpty, macs.count == devices.count, macs.allSatisfy(Self.validMAC) else {
                throw PauseFailure.missingDeviceAddresses
            }
        } else {
            macs = existing?.sourceMACs.sorted() ?? []
        }

        if let existing, !existing.matches(sourceZone: zones.source, destinationZone: zones.destination) {
            throw PauseFailure.conflictingRule
        }
        if !allowCreate, let existing,
           existing.sourceMACs != Set(macs) {
            throw PauseFailure.ownerMustPrepareRule
        }
        if matchesLabel, let existing, existing.enabled == targetEnabled,
           existing.sourceMACs == Set(macs) {
            return targetEnabled
        }
        let request = PauseRuleRequest(
            name: name, description: marker, enabled: targetEnabled,
            source: .init(zoneId: zones.source, trafficFilter: .init(
                type: "MAC_ADDRESS", macAddressFilter: .init(macAddresses: Array(Set(macs)).sorted())
            )),
            destination: .init(zoneId: zones.destination, trafficFilter: nil)
        )
        func confirms(_ rule: PauseRule) -> Bool {
            return rule.name == name && rule.description == marker && rule.enabled == targetEnabled
                && rule.matches(sourceZone: zones.source, destinationZone: zones.destination)
                && rule.sourceMACs == Set(macs)
        }
        let ruleID: UUID
        if let existing {
            ruleID = existing.id
            let response = try await requestData(policies + "/\(ruleID.uuidString)", method: "PUT",
                                                 body: JSONEncoder().encode(request))
            if let updated = try? JSONDecoder().decode(PauseRule.self, from: response),
               updated.id == ruleID, confirms(updated) {
                return updated.enabled
            }
        } else {
            let created: PauseRule = try await get(policies, method: "POST", body: JSONEncoder().encode(request))
            ruleID = created.id
        }
        let confirmed: PauseRule = try await get(policies + "/\(ruleID.uuidString)")
        guard confirmed.id == ruleID, confirms(confirmed) else { throw PauseFailure.unconfirmed }
        return confirmed.enabled
    }

    private func builtInPauseZones(at path: String, existing: PauseRule?,
                                   polling: Bool = false) async throws -> PauseZoneCache.Zones {
        // Reuse built-in IDs only when they still match the rule read from UniFi.
        if let existing, let cached = await pauseZones?.zones(at: path),
           existing.matches(sourceZone: cached.source, destinationZone: cached.destination) {
            return cached
        }
        let zones: [PauseZone] = try await pages(path + "/zones", telemetry: polling)
        guard let internalZone = zones.first(where: { $0.isBuiltIn("Internal") }),
              let externalZone = zones.first(where: { $0.isBuiltIn("External") })
        else { throw PauseFailure.zonesUnavailable }
        let resolved = PauseZoneCache.Zones(source: internalZone.id, destination: externalZone.id)
        await pauseZones?.remember(resolved, at: path)
        return resolved
    }

    func deletePauseRule(connection: Connection, profileID: UUID) async throws {
        let path = firewallPath(connection) + "/policies"
        guard let rule = try await pauseRule(at: path, profileID: profileID) else { return }
        do {
            _ = try await requestData(path + "/\(rule.id.uuidString)", method: "DELETE")
        } catch Failure.response(404) {
            // Another admin may have already deleted this rule.
        }
        guard try await pauseRule(at: path, profileID: profileID) == nil else {
            throw PauseFailure.deletionUnconfirmed
        }
    }

    private func firewallPath(_ connection: Connection) -> String {
        consolePath(connection.consoleID) + "/sites/\(connection.site.id)/firewall"
    }

    private static func pauseRuleName(profileName: String, profileID: UUID) -> String {
        let name = profileName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "UniFam Control - \(name.prefix(40)) (\(profileID.uuidString.prefix(8)))"
    }

    private static func pauseRuleMarker(_ id: UUID) -> String {
        "Managed by UniFam. Profile ID: \(id.uuidString)"
    }

    private func pauseRule(at path: String, profileID: UUID, polling: Bool = false,
                           listed: [FirewallPolicySummary]? = nil) async throws -> PauseRule? {
        let marker = Self.pauseRuleMarker(profileID)
        let oldName = "UniFam Pause \(profileID.uuidString)"
        let rules: [FirewallPolicySummary]
        if let listed {
            rules = listed
        } else {
            rules = try await pages(path, limit: 200, telemetry: polling)
        }
        let matches = rules.filter { $0.description == marker || $0.name == oldName }
        guard matches.count <= 1 else { throw PauseFailure.conflictingRule }
        guard let match = matches.first else { return nil }
        let rule: PauseRule
        if let listedRule = listed == nil ? nil : match.rule {
            rule = listedRule
        } else {
            rule = try await get(path + "/\(match.id.uuidString)", telemetry: polling)
        }
        guard (rule.description == marker || rule.name == oldName), rule.isManagedPause else {
            throw PauseFailure.conflictingRule
        }
        return rule
    }

    static func validMAC(_ value: String) -> Bool {
        value.range(of: #"^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$"#, options: .regularExpression) != nil
    }

    private func consolePath(_ id: String) -> String {
        networkProxyPath(id) + "/integration/v1"
    }

    private func networkProxyPath(_ id: String) -> String {
        "/v1/connector/consoles/\(id)/proxy/network"
    }

    private func pages<T: Decodable>(_ path: String, limit: Int = 25,
                                     query: [URLQueryItem] = [], telemetry: Bool = false) async throws -> [T] {
        var items: [T] = []
        while true {
            let page: Envelope<T> = try await get(path, query: query + [
                URLQueryItem(name: "offset", value: String(items.count)),
                URLQueryItem(name: "limit", value: String(limit))
            ], telemetry: telemetry && items.isEmpty)
            items.append(contentsOf: page.data)
            if page.data.isEmpty || items.count >= (page.totalCount ?? items.count) {
                return items
            }
        }
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [],
                                   method: String = "GET", body: Data? = nil, timeout: TimeInterval = 20,
                                   telemetry: Bool = false) async throws -> T {
        let data = try await requestData(path, query: query, method: method, body: body, timeout: timeout, telemetry: telemetry)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func requestData(_ path: String, query: [URLQueryItem] = [],
                             method: String, body: Data? = nil, timeout: TimeInterval = 20,
                             telemetry: Bool = false) async throws -> Data {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.ui.com"
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(key, forHTTPHeaderField: "X-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let console = UniFiRequestBudget.consoleID(for: path)
        if let console { try await requestBudget?.admit(console: console, telemetry: telemetry) }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 429, let console {
            await requestBudget?.limited(console: console, retryAfter: http?.value(forHTTPHeaderField: "Retry-After"))
        }
        guard (200..<300).contains(status) else { throw Failure.response(status) }
        return data
    }
}

/// One Cloud Connector budget per console, shared across all UniFi clients in this app.
actor UniFiRequestBudget {
    static let shared = UniFiRequestBudget()

    private struct State {
        var blockedUntil: ContinuousClock.Instant?
        var nextTelemetry: ContinuousClock.Instant?
    }

    private var states: [String: State] = [:]
    private let telemetrySpacing: Duration

    init(telemetrySpacing: Duration = .seconds(4)) {
        self.telemetrySpacing = telemetrySpacing
    }

    static func consoleID(for path: String) -> String? {
        let parts = path.split(separator: "/", maxSplits: 4)
        guard parts.count == 5, parts[0] == "v1", parts[1] == "connector", parts[2] == "consoles" else { return nil }
        return String(parts[3])
    }

    func admit(console: String, telemetry: Bool) async throws {
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            var state = states[console] ?? State()
            if let until = state.blockedUntil, now < until {
                guard telemetry else { throw UniFi.Failure.response(429) }
                try await ContinuousClock().sleep(until: until)
                continue
            }
            guard telemetry else { return }
            if let next = state.nextTelemetry, now < next {
                try await ContinuousClock().sleep(until: next)
                continue
            }
            state.nextTelemetry = now.advanced(by: telemetrySpacing)
            states[console] = state
            return
        }
    }

    func limited(console: String, retryAfter: String?) {
        let now = ContinuousClock.now
        var state = states[console] ?? State()
        let retry = now.advanced(by: .seconds(Self.retrySeconds(retryAfter)))
        state.blockedUntil = max(state.blockedUntil ?? now, retry)
        states[console] = state
    }

    private static func retrySeconds(_ header: String?) -> TimeInterval {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines) else { return 60 }
        if let seconds = Double(header), seconds.isFinite, seconds >= 0, seconds < Double(Int64.max / 2) {
            return max(1, seconds)
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let date = format.date(from: header) { return max(1, date.timeIntervalSinceNow) }
        return 60
    }
}

private struct ClientArtworkList: Decodable {
    let rows: [ClientArtworkRecord]

    init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer()
        if let entries = try? values.decode([ClientArtworkRecord].self) {
            rows = entries
        } else {
            rows = try values.decode(Envelope.self).data
        }
    }

    private struct Envelope: Decodable {
        let data: [ClientArtworkRecord]
    }
}

private struct ClientArtworkRecord: Decodable {
    private struct Fingerprint: Decodable {
        let overrideID: Int?
        let identifiedID: Int?
        let computedID: Int?

        enum CodingKeys: String, CodingKey {
            case overrideID = "dev_id_override"
            case identifiedID = "dev_id"
            case computedID = "computed_dev_id"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            overrideID = try? values.decode(Int.self, forKey: .overrideID)
            identifiedID = try? values.decode(Int.self, forKey: .identifiedID)
            computedID = try? values.decode(Int.self, forKey: .computedID)
        }
    }

    let mac: String?
    private let overrideID: Int?
    private let identifiedID: Int?
    private let fingerprint: Fingerprint?

    var imageID: Int? {
        [overrideID, fingerprint?.overrideID, fingerprint?.identifiedID, identifiedID, fingerprint?.computedID]
            .compactMap { $0 }.first { $0 > 0 }
    }

    enum CodingKeys: String, CodingKey {
        case mac, fingerprint
        case overrideID = "dev_id_override"
        case identifiedID = "dev_id"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mac = try? values.decode(String.self, forKey: .mac)
        overrideID = try? values.decode(Int.self, forKey: .overrideID)
        identifiedID = try? values.decode(Int.self, forKey: .identifiedID)
        fingerprint = try? values.decode(Fingerprint.self, forKey: .fingerprint)
    }
}

private struct HistorySeries<Bucket: Decodable>: Decodable {
    let siteId: String
    let clientId: String
    let series: [Bucket]
}

private protocol HistoryBucket: Decodable {
    var timestamp: Int64 { get }
}

private struct HistoryWANBucket: HistoryBucket {
    let timestamp: Int64
    let rxApplicationBytes: Double?
    let txApplicationBytes: Double?
    let rxOtherBytes: Double?
    let txOtherBytes: Double?

    var bytes: Double {
        (rxApplicationBytes ?? 0) + (txApplicationBytes ?? 0) + (rxOtherBytes ?? 0) + (txOtherBytes ?? 0)
    }
}

private struct HistoryAppsBucket: HistoryBucket {
    struct Application: Decodable {
        let applicationId: Int
        let categoryId: Int
        let rxBytes: Double?
        let txBytes: Double?

        var catalogueID: Int? {
            guard (0..<65_535).contains(applicationId), (0...32_767).contains(categoryId) else { return nil }
            return (categoryId << 16) | applicationId
        }
    }

    let timestamp: Int64
    let byApplication: [Application]?
}

private struct HistoryFlowRequest: Encodable {
    let pageNumber: Int
    let pageSize = 100
    let timestampFrom: Int64
    let timestampTo: Int64
    let searchText: String
    let direction = ["outgoing"]

    enum CodingKeys: String, CodingKey {
        case pageNumber, pageSize, timestampFrom, timestampTo, direction
        case searchText = "search_text"
    }
}

private struct HistoryFlowPage: Decodable {
    struct Flow: Decodable {
        struct Endpoint: Decodable {
            let id: String?
            let mac: String?
            let domains: [String]?

            func matches(_ address: String) -> Bool {
                (mac ?? id)?.lowercased() == address
            }
        }

        let id: String
        let time: Int64
        let action: String
        let direction: String
        let source: Endpoint
        let destination: Endpoint
    }

    let data: [Flow]
    let hasNext: Bool

    enum CodingKeys: String, CodingKey {
        case data
        case hasNext = "has_next"
    }
}

private enum HistoryFailure: LocalizedError {
    case deviceUnavailable, siteUnavailable, unavailable

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable: "UniFi couldn’t identify this device."
        case .siteUnavailable: "UniFi couldn’t identify the connected site for history."
        case .unavailable: "UniFi didn’t return activity history. Try refreshing."
        }
    }
}

private struct NetworkAddressDetails: Decodable {
    struct Configuration: Decodable {
        let hostIpAddress: String?
        let prefixLength: Int?
        let additionalHostIpSubnets: [String]?

        var subnets: [String] {
            var candidates = additionalHostIpSubnets ?? []
            if let hostIpAddress, let prefixLength { candidates.insert("\(hostIpAddress)/\(prefixLength)", at: 0) }
            return candidates.filter(IPSubnet.isValid)
        }
    }

    let ipv4Configuration: Configuration?
    let ipv6Configuration: Configuration?

    var subnets: [String] {
        (ipv4Configuration?.subnets ?? []) + (ipv6Configuration?.subnets ?? [])
    }
}

actor PauseZoneCache {
    struct Zones: Sendable {
        let source: UUID
        let destination: UUID
    }

    private var last: (path: String, zones: Zones, expires: ContinuousClock.Instant)?

    func zones(at path: String) -> Zones? {
        guard let last, last.path == path, .now < last.expires else { return nil }
        return last.zones
    }

    func remember(_ zones: Zones, at path: String) {
        last = (path, zones, .now + .seconds(300))
    }
}

enum FamilyPauseState: Equatable {
    case unblocked, mixed, blocked
}

enum PauseFailure: LocalizedError {
    case notConnected, missingDeviceAddresses, zonesUnavailable, conflictingRule, unconfirmed, updateInProgress, deletionUnconfirmed
    case ownerMustPrepareRule

    var errorDescription: String? {
        switch self {
        case .ownerMustPrepareRule: "Ask the household owner to open this profile and prepare its UniFi pause rule."
        case .updateInProgress: "UniFam is already updating this profile’s pause rule."
        case .notConnected: "Connect UniFi to manage internet access."
        case .missingDeviceAddresses: "Each linked device needs a MAC address. Refresh connected devices in Settings and try again."
        case .zonesUnavailable: "UniFam couldn’t find the built-in Internal and External firewall zones."
        case .conflictingRule: "UniFam found a duplicate or modified pause rule. Check the UniFam rules in UniFi before retrying."
        case .deletionUnconfirmed: "UniFi still lists this profile’s pause rule. Try deleting the profile again."
        case .unconfirmed: "UniFi didn’t confirm the requested rule state. Check the pause rule in UniFi before retrying."
        }
    }
}

struct AppBlockTarget: Sendable {
    let name: String
    let applicationID: Int
    let mac: String

    var marker: String { "Managed by UniFam. App block: \(applicationID) / \(mac)" }
}

enum AppBlockStatus {
    case manual
    case scheduled(AppBlockSchedule)
}

enum AppBlockFailure: LocalizedError {
    case deviceUnavailable, networkUnavailable, timeZoneUnavailable, invalidDuration, conflictingRule, unconfirmed

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable: "UniFam couldn’t verify the app and this device’s MAC address."
        case .networkUnavailable: "UniFam couldn’t verify the device’s firewall zone. Connect the device to its UniFi network and refresh."
        case .timeZoneUnavailable: "UniFam couldn’t read the gateway’s time zone. Timed blocks require a time zone in UniFi Site Manager."
        case .invalidDuration: "Choose a shorter duration. UniFi’s one-time rule must end on the same day in the gateway’s time zone and can’t span a clock change."
        case .conflictingRule: "UniFam found a duplicate or modified rule for this app and device. Check the rules in UniFi."
        case .unconfirmed: "UniFi didn’t confirm the app rule. Check the rule in UniFi before retrying."
        }
    }
}

struct AppBlockSchedule: Codable, Equatable {
    struct TimeFilter: Codable, Equatable {
        let startTime: String
        let stopTime: String
    }

    let mode: String
    let date: String
    let timeFilter: TimeFilter

    init(minutes: Int, now: Date, timeZone: TimeZone) throws {
        guard (1..<1440).contains(minutes) else { throw AppBlockFailure.invalidDuration }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let stop = Date(timeIntervalSince1970: ceil(now.addingTimeInterval(Double(minutes) * 60).timeIntervalSince1970 / 60) * 60)
        guard calendar.isDate(now, inSameDayAs: stop),
              timeZone.secondsFromGMT(for: now) == timeZone.secondsFromGMT(for: stop),
              let startHour = calendar.dateInterval(of: .hour, for: now)?.start,
              let stopHour = calendar.dateInterval(of: .hour, for: stop)?.start,
              calendar.component(.hour, from: startHour.addingTimeInterval(-3600)) != calendar.component(.hour, from: startHour),
              calendar.component(.hour, from: stopHour.addingTimeInterval(3600)) != calendar.component(.hour, from: stopHour) else {
            throw AppBlockFailure.invalidDuration
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        date = formatter.string(from: now)
        formatter.dateFormat = "HH:mm"
        timeFilter = .init(startTime: formatter.string(from: now), stopTime: formatter.string(from: stop))
        mode = "ONE_TIME_ONLY"
    }
}

private struct AppBlockEndpoint: Codable {
    struct Filter: Codable {
        struct MACs: Codable { let macAddresses: [String] }
        struct Applications: Codable { let applicationIds: [Int] }
        struct Port: Codable {}

        let type: String
        var macAddressFilter: MACs?
        var applicationFilter: Applications?
        var portFilter: Port?
    }

    let zoneId: UUID
    let trafficFilter: Filter
}

private struct AppBlockPolicy: Encodable {
    struct ScheduleValue: Encodable {
        let value: AppBlockSchedule?
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(value)
        }
    }

    let name: String
    let description: String
    let enabled = true
    let action = PauseRuleRequest.Action()
    let ipProtocolScope = PauseRuleRequest.ProtocolScope()
    let loggingEnabled = false
    let source: AppBlockEndpoint
    let destination: AppBlockEndpoint
    let schedule: ScheduleValue

    init(target: AppBlockTarget, sourceZone: UUID, destinationZone: UUID, schedule: AppBlockSchedule?) {
        let name = target.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.name = "UniFam App Block - \(name.prefix(40)) (\(target.mac.suffix(8)))"
        description = target.marker
        source = .init(zoneId: sourceZone, trafficFilter: .init(type: "MAC_ADDRESS", macAddressFilter: .init(macAddresses: [target.mac])))
        destination = .init(zoneId: destinationZone, trafficFilter: .init(type: "APPLICATION", applicationFilter: .init(applicationIds: [target.applicationID])))
        self.schedule = .init(value: schedule)
    }
}

private struct AppBlockRule: Decodable {
    struct Action: Decodable { let type: String }
    let id: UUID
    let description: String?
    let enabled: Bool
    let metadata: FirewallOrigin
    let action: Action
    let source: AppBlockEndpoint
    let destination: AppBlockEndpoint
    let schedule: AppBlockSchedule?

    func matches(_ target: AppBlockTarget) -> Bool {
        description == target.marker && metadata.origin == "USER_DEFINED" && action.type == "BLOCK"
            && source.trafficFilter.type == "MAC_ADDRESS"
            && source.trafficFilter.macAddressFilter?.macAddresses.map { $0.lowercased() } == [target.mac]
            && source.trafficFilter.portFilter == nil
            && destination.trafficFilter.type == "APPLICATION"
            && destination.trafficFilter.applicationFilter?.applicationIds == [target.applicationID]
            && destination.trafficFilter.portFilter == nil
            && (schedule == nil || schedule?.mode == "ONE_TIME_ONLY")
    }
}

private struct PauseRuleRequest: Encodable {
    struct Action: Encodable { let type = "BLOCK" }
    struct ProtocolScope: Encodable { let ipVersion = "IPV4_AND_IPV6" }

    let name: String
    let description: String
    let enabled: Bool
    let source: PauseEndpoint
    let destination: PauseEndpoint
    let action = Action()
    let ipProtocolScope = ProtocolScope()
    let loggingEnabled = false
}

private struct PauseEndpoint: Codable {
    struct Filter: Codable {
        struct MACs: Codable { let macAddresses: [String] }
        let type: String
        let macAddressFilter: MACs?
    }

    let zoneId: UUID
    let trafficFilter: Filter?
}

private struct FirewallOrigin: Decodable { let origin: String }

private struct PauseZone: Decodable {
    let id: UUID
    let name: String
    let metadata: FirewallOrigin
    let networkIds: [UUID]?

    func isBuiltIn(_ name: String) -> Bool {
        metadata.origin == "SYSTEM_DEFINED" && self.name.caseInsensitiveCompare(name) == .orderedSame
    }
}

private struct FirewallPolicySummary: Decodable {
    private enum CodingKeys: String, CodingKey { case id, name, description }

    let id: UUID
    let name: String
    let description: String?
    let rule: PauseRule?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        rule = try? PauseRule(from: decoder)
    }
}

private struct PauseRule: Decodable {
    struct Action: Decodable { let type: String }
    let id: UUID
    let name: String
    let description: String?
    let enabled: Bool
    let action: Action
    let metadata: FirewallOrigin
    let source: PauseEndpoint
    let destination: PauseEndpoint

    var sourceMACs: Set<String> {
        Set(source.trafficFilter?.macAddressFilter?.macAddresses.map { $0.lowercased() } ?? [])
    }

    var isManagedPause: Bool {
        metadata.origin == "USER_DEFINED" && action.type == "BLOCK"
            && source.trafficFilter?.type == "MAC_ADDRESS"
            && source.trafficFilter?.macAddressFilter?.macAddresses.isEmpty == false
            && destination.trafficFilter == nil
    }

    func matches(sourceZone: UUID, destinationZone: UUID) -> Bool {
        isManagedPause && source.zoneId == sourceZone && destination.zoneId == destinationZone
    }
}

enum Keychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.unifam.UniFam",
            kSecAttrAccount as String: "unifi-cloud-connector"
        ]
    }

    static func read() throws -> String { try read(query) }

    static func readSyncedKey(for connection: Connection) throws -> String {
        try read(syncQuery(for: connection))
    }

    static func saveSyncedKey(_ key: String, for connection: Connection) throws {
        try save(key, matching: syncQuery(for: connection), accessibility: kSecAttrAccessibleWhenUnlocked)
    }

    static func removeSyncedKey(for connection: Connection) throws {
        try remove(syncQuery(for: connection))
    }

    private static func syncQuery(for connection: Connection) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.unifam.UniFam.icloud",
            kSecAttrAccount as String: "\(connection.consoleID)/\(connection.site.id)",
            kSecAttrSynchronizable as String: true
        ]
    }

    private static func read(_ query: [String: Any]) throws -> String {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { throw UniFi.Failure.missingKey }
        guard status == errSecSuccess else { throw UniFi.Failure.keychain(status) }
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw UniFi.Failure.missingKey
        }
        return key
    }

    static func save(_ key: String) throws {
        try save(key, matching: query, accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    }

    private static func save(_ key: String, matching query: [String: Any], accessibility: CFString) throws {
        let attributes = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: accessibility
        ] as [String: Any]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw UniFi.Failure.keychain(status) }
    }

    static func remove() throws { try remove(query) }

    private static func remove(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw UniFi.Failure.keychain(status)
        }
    }
}
