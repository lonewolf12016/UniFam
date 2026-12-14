import Charts
import CryptoKit
import SwiftUI

struct TrafficHistoryView: View {
    let samples: [TrafficReading]
    let downloadColor: Color
    let uploadColor: Color
    var compact = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let latest = samples.last {
            VStack(alignment: .leading, spacing: compact ? 3 : 7) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { rates(latest) }
                    VStack(alignment: .leading, spacing: 4) { rates(latest) }
                }
                if samples.count > 1 && !dynamicTypeSize.isAccessibilitySize {
                    chart
                }
            }
        }
    }

    @ViewBuilder
    private func rates(_ traffic: TrafficReading) -> some View {
        rate("Down", icon: "arrow.down", value: traffic.downloadMbps, color: downloadColor)
        rate("Up", icon: "arrow.up", value: traffic.uploadMbps, color: uploadColor)
    }

    @ViewBuilder
    private func rate(_ title: String, icon: String, value: Double, color: Color) -> some View {
        let amount = value.formatted(.number.precision(.fractionLength(0...2)))
        if compact {
            Label {
                Text("\(amount) Mbps").monospacedDigit()
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
            .font(.caption2.weight(.semibold))
            .accessibilityLabel("\(title), \(amount) megabits per second")
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: icon).foregroundStyle(color)
                Text("\(amount) Mbps").monospacedDigit()
            }
            .font(.caption.weight(.semibold))
            .accessibilityElement(children: .combine)
        }
    }

    private var chart: some View {
        Chart {
            ForEach(samples.indices, id: \.self) { index in
                LineMark(x: .value("Reading", samples[index].sampledAt), y: .value("Mbps", samples[index].downloadMbps),
                         series: .value("Direction", "Download"))
                    .foregroundStyle(downloadColor)
                LineMark(x: .value("Reading", samples[index].sampledAt), y: .value("Mbps", samples[index].uploadMbps),
                         series: .value("Direction", "Upload"))
                    .foregroundStyle(uploadColor)
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...max(0.1, samples.map { max($0.downloadMbps, $0.uploadMbps) }.max() ?? 0.1))
        .frame(height: compact ? 11 : 23)
        .accessibilityHidden(true)
    }
}

struct ProfileTrafficView: View {
    let devices: [Client]
    let store: FamilyStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var history: [String: [TrafficReading]] = [:]
    @State private var cachedSite: [String]?
    @State private var status: [String: String] = [:]

    private var site: [String]? {
        store.connection.map { [$0.consoleID, $0.site.id] }
    }

    private var pollingID: [String]? {
        guard scenePhase == .active, !store.demo, let site else { return nil }
        let addresses = Set(devices.compactMap(address(for:))).sorted()
        guard !addresses.isEmpty else { return nil }
        return site + addresses
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(devices) { device in
                if device.id != devices.first?.id { Divider() }
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.displayName(for: device)).font(.caption.weight(.semibold))
                    if store.demo {
                        LabeledContent("Sample usage", value: DemoUsage.summary(for: device.id, period: .day).data)
                            .font(.caption2)
                    } else if let address = address(for: device), site != nil {
                        if cachedSite == site, let samples = history[address], let last = samples.last {
                            TrafficHistoryView(samples: samples, downloadColor: .blue, uploadColor: .purple, compact: true)
                            if status[address] != nil || scenePhase != .active {
                                TimelineView(.periodic(from: .now, by: 15)) { _ in
                                    Text("Last reading \(last.sampledAt, format: .relative(presentation: .named))")
                                        .accessibilityHint("Latest live reading could not be confirmed")
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                        } else {
                            Text((cachedSite == site ? status[address] : nil) ?? "Checking UniFi…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(site == nil ? "Connect UniFi to see live usage" : "Device address unavailable")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .task(id: pollingID) { await monitorTraffic() }
    }

    private func address(for device: Client) -> String? {
        guard let address = store.currentAddress(for: device),
              UniFi.validMAC(address) else { return nil }
        return address
    }

    private func monitorTraffic() async {
        guard let pollingID, let connection = store.connection else { return }
        let currentSite = Array(pollingID.prefix(2))
        if cachedSite != currentSite {
            history = [:]
            status = [:]
            cachedSite = currentSite
        }
        let addresses = Set(pollingID.dropFirst(2))
        history = store.cachedClientTraffic(for: connection).filter { addresses.contains($0.key) }
        status = history.mapValues { _ in "Waiting for the next reading" }
        do {
            let api = UniFi(key: try Keychain.read())
            var siteReference: String?
            while !Task.isCancelled {
                var delay = 10
                do {
                    if siteReference == nil {
                        siteReference = try await api.clientTrafficSiteReference(connection: connection)
                    }
                    try Task.checkCancellation()
                    guard let siteReference else {
                        for address in addresses { status[address] = "UniFi site reference unavailable" }
                        try await Task.sleep(for: .seconds(30))
                        continue
                    }
                    let readings = try await api.clientTrafficReadings(consoleID: connection.consoleID,
                        siteReference: siteReference, addresses: addresses)
                    try Task.checkCancellation()
                    guard self.pollingID == pollingID else { return }
                    let seenAddresses = Set(devices.filter { store.currentClient(id: $0.id) != nil }.compactMap(address(for:)))
                    for address in addresses {
                        if let reading = readings[address] {
                            history[address] = reading.appending(to: history[address] ?? [])
                            status[address] = nil
                        } else {
                            status[address] = seenAddresses.contains(address) || store.clientsRefreshedAt == nil
                                ? "UniFi has no current reading" : "Not seen at last device refresh"
                        }
                    }
                    store.cacheClientTraffic(history, for: connection)
                    if readings.isEmpty { delay = 20 }
                } catch UniFi.Failure.response(429) {
                    try Task.checkCancellation()
                    for address in addresses { status[address] = "UniFi rate limit · Retrying automatically…" }
                } catch {
                    try Task.checkCancellation()
                    for address in addresses { status[address] = "Live reading unavailable" }
                    delay = 30
                }
                try await Task.sleep(for: .seconds(delay))
            }
        } catch where Task.isCancelled {
            return
        } catch {
            for address in addresses { status[address] = "Live reading unavailable" }
        }
    }
}

enum UsagePeriod: String, Codable, CaseIterable, Identifiable, Sendable {
    case day = "Today", week = "7 days", month = "30 days"
    var id: Self { self }

    func interval(ending now: Date = .now, calendar: Calendar = .current) -> DateInterval {
        let start = switch self {
        case .day: calendar.startOfDay(for: now)
        case .week: calendar.date(byAdding: .day, value: -7, to: now) ?? now
        case .month: calendar.date(byAdding: .day, value: -30, to: now) ?? now
        }
        return DateInterval(start: start, end: now)
    }
}

struct DeviceArtworkIcon: View {
    let device: Client
    let store: FamilyStore
    var size: CGFloat = 30

    var body: some View {
        Group {
            if let url = store.artworkURL(for: device) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                    } else {
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        Image(systemName: device.type == "WIRED" ? "cable.connector" : "wifi")
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(.tint)
    }
}

struct DeviceDetailView: View {
    let device: Client
    let store: FamilyStore
    @Environment(\.dismiss) private var dismiss
    @State private var period = UsagePeriod.day
    @State private var renaming = false
    @State private var draftName = ""
    @State private var usage: (ActivityRequest, ClientActivityHistory.Sample<Double?>)?
    @State private var usageIssue: (ActivityRequest, String)?
    @State private var loadingUsage: ActivityRequest?
    @State private var usageToken: UUID?

    private var current: Client? { store.currentClient(id: device.id) }

    private var usageRequest: ActivityRequest? {
        guard !store.demo, let connection = store.connection else { return nil }
        return ActivityRequest(store: store, connection: connection, device: device, period: period)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Device") {
                    DeviceArtworkIcon(device: device, store: store, size: 72)
                        .frame(maxWidth: .infinity)
                    if store.friendlyName(for: device) != nil {
                        LabeledContent("Original name", value: store.reportedName(for: device))
                    }
                    Button("Rename device", systemImage: "pencil") {
                        draftName = store.displayName(for: device)
                        renaming = true
                    }
                    if let refreshed = store.clientsRefreshedAt, !store.demo {
                        LabeledContent("At last refresh", value: current == nil ? "Not reporting" : "Connected")
                        LabeledContent("Refreshed") { Text(refreshed, style: .relative) }
                    }
                    if let type = current?.type ?? device.type { LabeledContent("Type", value: type.capitalized) }
                    if let address = current?.ipAddress ?? device.ipAddress {
                        LabeledContent(current == nil ? "Last known IP address" : "IP address", value: address)
                    }
                    if let mac = current?.macAddress ?? device.macAddress { LabeledContent("MAC address", value: mac) }
                    if let connected = current?.connectionDate {
                        LabeledContent("Connected since") {
                            Text(connected.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let refreshed = store.clientsRefreshedAt, refreshed >= connected {
                            LabeledContent("Session at last refresh", value:
                                Duration.seconds(refreshed.timeIntervalSince(connected))
                                    .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated)))
                        }
                    }
                }
                Section {
                    Picker("Usage period", selection: $period) {
                        ForEach(UsagePeriod.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if store.demo {
                        let sample = DemoUsage.summary(for: device.id, period: period)
                        LabeledContent("Time online", value: sample.time)
                        LabeledContent("Total data", value: sample.data)
                    } else {
                        usageRows
                    }
                } header: { Text("Network usage") } footer: {
                    Text(store.demo ? "Sample usage for this device." :
                         "Data totals come from UniFi. The session duration above reflects the last device refresh.")
                }
            }
            .themedSurface()
            .navigationTitle(store.displayName(for: device))
            .task(id: usageRequest) { await loadUsage() }
            .refreshable { await loadUsage(force: true) }
            .toolbar { Button("Done") { dismiss() } }
            .alert("Rename device", isPresented: $renaming) {
                TextField("Friendly name", text: $draftName)
                    .textInputAutocapitalization(.words)
                Button("Cancel", role: .cancel) {}
                Button("Save") { store.renameDevice(device, to: draftName) }
            } message: {
                Text("This name is used in UniFam. Clear the field to restore the original name.")
            }
        }
    }

    @ViewBuilder
    private var usageRows: some View {
        if let request = usageRequest {
            if let usage, usage.0 == request {
                if let bytes = usage.1.value {
                    LabeledContent("Total data", value: formattedActivityBytes(bytes))
                } else if loadingUsage != request {
                    Text("UniFi reported no data total for this period.")
                        .foregroundStyle(.secondary)
                }
                Text("Updated \(usage.1.date, format: .relative(presentation: .named))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let usageIssue, usageIssue.0 == request {
                Text(usageIssue.1).font(.footnote).foregroundStyle(.secondary)
            } else if loadingUsage == request || usage?.0 != request {
                ProgressView("Updating data usage…")
            }
        } else {
            Text("Connect UniFi and refresh devices to confirm this device’s address.")
                .foregroundStyle(.secondary)
        }
    }

    private func loadUsage(force: Bool = false) async {
        guard !Task.isCancelled, let request = usageRequest, let connection = store.connection,
              !force || loadingUsage != request else { return }
        loadingUsage = request
        let token = UUID()
        usageToken = token
        defer { if usageToken == token { loadingUsage = nil } }

        let interval = request.period.interval()
        let entry = await ActivityCache.entry(for: request, interval: interval)
        guard !Task.isCancelled, usageRequest == request, usageToken == token else { return }
        let previous = entry.previous?.history.usage
        usage = previous.map { (request, $0) }
        usageIssue = nil
        if !force, let previous, (0..<60).contains(interval.end.timeIntervalSince(previous.date)) { return }
        do {
            let bytes = try await UniFi(key: Keychain.read()).clientDataUsage(connection: connection,
                macAddress: request.address, interval: interval)
            guard !Task.isCancelled, usageRequest == request, usageToken == token else { return }
            let sample = ClientActivityHistory.Sample(value: bytes, date: interval.end)
            usage = (request, sample)
            var updated = ClientActivityHistory()
            updated.usage = sample
            await entry.cache?.merge(updated, for: interval)
        } catch {
            guard !Task.isCancelled, usageRequest == request, usageToken == token else { return }
            usageIssue = (request, error.localizedDescription)
        }
    }

}

private extension Client {
    var connectionDate: Date? {
        guard let connectedAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: connectedAt) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: connectedAt)
    }
}

struct ActivityView: View {
    let store: FamilyStore
    let isActive: Bool
    @State private var period = UsagePeriod.day
    @State private var loader = ActivitySummaryLoader()
    @State private var selectedApp: ActivityAppSelection?

    private var devices: [Client] {
        var seen: Set<String> = []
        return store.profiles.flatMap { store.visibleLinkedDevices(for: $0) }
            .filter { seen.insert($0.id).inserted }
    }

    private var requests: [ActivityRequest] {
        ActivityRequest.linkedDevices(devices, store: store, period: period)
    }

    private var taskRequests: [ActivityRequest] { isActive ? requests : [] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Period", selection: $period) {
                        ForEach(UsagePeriod.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if devices.isEmpty {
                    ContentUnavailableView("No linked devices", systemImage: "network",
                        description: Text("Link devices to child profiles to see household activity."))
                } else if store.demo {
                    DemoActivitySummary(devices: devices, period: period, title: "Household usage", selectApp: { selectedApp = $0 }) {
                        EmptyView()
                    }
                } else if store.connection == nil || requests.isEmpty {
                    ContentUnavailableView("Activity unavailable", systemImage: "network",
                        description: Text("Connect UniFi and refresh devices to confirm their network addresses."))
                } else {
                    LiveActivitySummary(requests: requests, loader: loader, title: "Household usage",
                        scope: "Includes linked devices across all profiles on the selected networks. Devices require a known network address.",
                        selectApp: { selectedApp = $0 }) {
                        EmptyView()
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Activity")
            .sheet(item: $selectedApp) { app in
                ActivityAppBlockSheet(app: app, store: store)
            }
            .task(id: taskRequests) { await loader.load(taskRequests, connection: store.connection) }
            .refreshable { await loader.load(taskRequests, connection: store.connection, force: true) }
        }
    }
}

private struct DemoActivitySummary<DeviceRows: View>: View {
    let devices: [Client]
    let period: UsagePeriod
    let title: LocalizedStringKey
    let selectApp: (ActivityAppSelection) -> Void
    @ViewBuilder let deviceRows: () -> DeviceRows

    var body: some View {
        let rows = DemoUsage.activity(deviceIDs: Set(devices.map(\.id)), period: period)
        return Group {
            Section {
                LabeledContent("Total data", value: formattedActivityBytes(Double(rows.apps.reduce(0) { $0 + $1.count })))
                LabeledContent("Linked devices", value: devices.count.formatted())
            } header: {
                Text(title)
            } footer: {
                Text("Demo activity")
            }
            deviceRows()
            Section("Top apps") {
                ForEach(rows.apps) { row in
                    ActivityAppButton(name: row.name, value: formattedActivityBytes(Double(row.count))) {
                        selectApp(.demo(name: row.name, devices: devices, period: period))
                    }
                }
            }
            Section("Detected domains") {
                ForEach(rows.domains) { row in
                    ActivityArtworkRow(name: row.name, value: row.count.formatted(), isDomain: true)
                }
            }
        }
    }
}

private struct LiveActivitySummary<DeviceRows: View>: View {
    let requests: [ActivityRequest]
    let loader: ActivitySummaryLoader
    let title: LocalizedStringKey
    let scope: LocalizedStringKey
    let selectApp: (ActivityAppSelection) -> Void
    @ViewBuilder let deviceRows: () -> DeviceRows

    var body: some View {
        let reports = loader.reports(for: requests)
        let loading = loader.isLoading(requests)
        let summary = CombinedActivity(reports)
        let deviceCount = requests.count
        return Group {
            Section {
                if !summary.usage.isEmpty {
                    LabeledContent("Total data", value: formattedActivityBytes(summary.usage.reduce(0, +)))
                    if summary.usage.count < deviceCount {
                        Text("Usage from \(summary.usage.count) of \(deviceCount) devices.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if !loading {
                    Text("No usage totals reported for this period.").foregroundStyle(.secondary)
                }
                LabeledContent("Devices with activity reports", value: "\(reports.count) of \(deviceCount)")
                if loading {
                    ProgressView("Updating activity…")
                } else if loader.rateLimited {
                    Text("UniFi is rate limiting requests. Showing available reports. Pull to refresh later.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(title)
            } footer: {
                Text(scope)
            }
            deviceRows()
            Section {
                ForEach(summary.apps.prefix(15)) { app in
                    ActivityAppButton(name: app.name, value: formattedActivityBytes(app.bytes)) {
                        selectApp(.init(name: app.name, applicationID: app.id,
                                        deviceIDs: loader.devicesReporting(app.id, in: requests)))
                    }
                }
                if summary.apps.isEmpty && !loading {
                    Text("No apps reported for this period.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Top apps")
            } footer: {
                if summary.appReportCount < deviceCount {
                    Text("Ranked by data transferred. App reports from \(summary.appReportCount) of \(deviceCount) devices.")
                } else {
                    Text("Ranked by data transferred across available device reports.")
                }
            }
            Section {
                ForEach(summary.domains.prefix(20)) { domain in
                    ActivityArtworkRow(name: domain.name, value: domain.connections.formatted(), isDomain: true)
                }
                if summary.domains.isEmpty && !loading {
                    Text("No domains reported for this period.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Detected domains")
            } footer: {
                if summary.domainReportCount < deviceCount {
                    Text("Domain logs from \(summary.domainReportCount) of \(deviceCount) devices.")
                } else {
                    Text("Counts reflect logged flows available from UniFi.")
                }
            }
        }
    }
}

@MainActor
@Observable
private final class ActivitySummaryLoader {
    private var loadedRequests: [ActivityRequest] = []
    private var histories: [ActivityRequest: ClientActivityHistory] = [:]
    private var loading: UUID?
    private(set) var rateLimited = false

    func reports(for requests: [ActivityRequest]) -> [ClientActivityHistory] {
        loadedRequests == requests ? requests.compactMap { histories[$0] } : []
    }

    func isLoading(_ requests: [ActivityRequest]) -> Bool {
        loading != nil && loadedRequests == requests
    }

    func devicesReporting(_ applicationID: Int, in requests: [ActivityRequest]) -> Set<String> {
        guard loadedRequests == requests else { return [] }
        return Set(requests.filter { request in
            histories[request]?.apps?.contains { $0.id == applicationID } == true
        }.map(\.deviceID))
    }

    func dataUsage(for deviceID: String, in requests: [ActivityRequest]) -> Double? {
        guard loadedRequests == requests, let request = requests.first(where: { $0.deviceID == deviceID }) else {
            return nil
        }
        return histories[request]?.internetBytes
    }

    func load(_ requested: [ActivityRequest], connection: Connection?, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        guard let period = requested.first?.period, let connection else {
            loading = nil
            return
        }
        guard !force || loading == nil else { return }
        let token = UUID()
        loading = token
        rateLimited = false
        defer { if loading == token { loading = nil } }

        if loadedRequests != requested {
            loadedRequests = requested
            histories = [:]
        }
        let interval = period.interval()
        let entries = await ActivityCache.entries(for: requested, interval: interval)
        guard !Task.isCancelled, loading == token else { return }
        histories = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.previous.map { (entry.request, $0.history) }
        })
        guard let key = try? Keychain.read() else { return }
        let api = UniFi(key: key)
        var fetchedDevice = false
        for (request, cache, previous) in entries {
            if !force, let previous, previous.isFresh(at: interval.end) { continue }
            if fetchedDevice {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled, loading == token else { return }
            fetchedDevice = true
            do {
                let history = try await api.clientActivityHistory(connection: connection, macAddress: request.address,
                                                                  interval: interval, previous: previous?.history) { history in
                    await showHistory(history, for: request, token: token)
                }
                guard !Task.isCancelled, loading == token else { return }
                await cache?.merge(history, for: interval)
            } catch UniFi.Failure.response(429) {
                guard !Task.isCancelled, loading == token else { return }
                rateLimited = true
                if let partial = histories[request] { await cache?.merge(partial, for: interval) }
                return
            } catch {
                // Keep the saved report and continue to the other linked devices.
            }
        }
    }

    private func showHistory(_ history: ClientActivityHistory, for request: ActivityRequest, token: UUID) {
        guard !Task.isCancelled, loading == token, loadedRequests.contains(request) else { return }
        histories[request] = history
    }
}

private struct CombinedActivity {
    let usage: [Double]
    let apps: [ClientActivityHistory.App]
    let domains: [ClientActivityHistory.Domain]
    let appReportCount: Int
    let domainReportCount: Int

    init(_ histories: [ClientActivityHistory]) {
        usage = histories.compactMap(\.internetBytes)
        appReportCount = histories.count { $0.appActivity != nil }
        domainReportCount = histories.count { $0.domainLog != nil }
        var appsByID: [Int: ClientActivityHistory.App] = [:]
        var domainCounts: [String: Int] = [:]
        for history in histories {
            for app in history.apps ?? [] {
                let existing = appsByID[app.id]
                let fallback = "App \(app.id)"
                let name = existing.map { $0.name == fallback ? app.name : $0.name } ?? app.name
                appsByID[app.id] = .init(id: app.id, name: name, bytes: (existing?.bytes ?? 0) + app.bytes)
            }
            for domain in history.domains ?? [] {
                domainCounts[domain.name.lowercased(), default: 0] += domain.connections
            }
        }
        apps = appsByID.values.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        domains = domainCounts.map { .init(name: $0.key, connections: $0.value) }.sorted {
            $0.connections == $1.connections ? $0.name < $1.name : $0.connections > $1.connections
        }
    }
}

private func formattedActivityBytes(_ bytes: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(exactly: bytes.rounded()) ?? .max, countStyle: .file)
}

private struct ActivityRequest: Hashable, Codable, Sendable {
    let consoleID: String
    let siteID: String
    let deviceID: String
    let address: String
    let period: UsagePeriod

    @MainActor
    static func linkedDevices(_ devices: [Client], store: FamilyStore, period: UsagePeriod) -> [Self] {
        guard !store.demo, let connection = store.connection else { return [] }
        var seen: Set<String> = []
        return devices.sorted { $0.id < $1.id }
            .compactMap { Self(store: store, connection: connection, device: $0, period: period) }
            .filter { seen.insert($0.address).inserted }
    }

    @MainActor
    init?(store: FamilyStore, connection: Connection, device: Client, period: UsagePeriod) {
        guard let address = store.currentAddress(for: device),
              UniFi.validMAC(address) else { return nil }
        self.consoleID = connection.consoleID
        self.siteID = connection.site.id
        self.deviceID = device.id
        self.address = address
        self.period = period
    }
}

@globalActor
private actor ActivityCacheIO {
    static let shared = ActivityCacheIO()
}

private struct ActivityCache: Sendable {
    struct Snapshot: Codable, Sendable {
        let start: Date
        let history: ClientActivityHistory

        func isFresh(at date: Date) -> Bool {
            [history.usage?.date, history.appActivity?.date, history.domainLog?.date].allSatisfy { timestamp in
                guard let timestamp else { return false }
                return (0..<60).contains(date.timeIntervalSince(timestamp))
            }
        }
    }

    private static let directory = URL.cachesDirectory.appending(path: "UniFamActivity-v1", directoryHint: .isDirectory)
    let url: URL
    let period: UsagePeriod

    @ActivityCacheIO
    static func entry(for request: ActivityRequest, interval: DateInterval) -> (cache: Self?, previous: Snapshot?) {
        let cache = Self(request: request)
        return (cache, cache?.read(for: interval))
    }

    @ActivityCacheIO
    static func entries(for requests: [ActivityRequest], interval: DateInterval)
        -> [(request: ActivityRequest, cache: Self?, previous: Snapshot?)] {
        requests.map { request in
            let entry = entry(for: request, interval: interval)
            return (request, entry.cache, entry.previous)
        }
    }

    private init?(request: ActivityRequest) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let key = try? encoder.encode(request) else { return nil }
        let hash = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        period = request.period
        url = Self.directory.appending(path: hash + ".json")
    }

    private func read() -> Snapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        return snapshot
    }

    private func read(for interval: DateInterval) -> Snapshot? {
        guard let snapshot = read(), period != .day || snapshot.start == interval.start else { return nil }
        return snapshot
    }

    @ActivityCacheIO
    func merge(_ history: ClientActivityHistory, for interval: DateInterval) {
        let snapshot = read()
        if period == .day, let snapshot, snapshot.start > interval.start { return }
        var merged = snapshot.flatMap { period != .day || $0.start == interval.start ? $0.history : nil }
            ?? ClientActivityHistory()
        if let usage = history.usage, usage.date >= (merged.usage?.date ?? .distantPast) { merged.usage = usage }
        if let apps = history.appActivity, apps.date >= (merged.appActivity?.date ?? .distantPast) { merged.appActivity = apps }
        if let domains = history.domainLog, domains.date >= (merged.domainLog?.date ?? .distantPast) { merged.domainLog = domains }
        save(.init(start: interval.start, history: merged))
    }

    private func save(_ snapshot: Snapshot) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtection])
            let files = try manager.contentsOfDirectory(at: Self.directory,
                includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
            guard files.count > 256 else { return }
            let newestFirst = files.map { file in
                (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
            for (file, _) in newestFirst.dropFirst(256) { try? manager.removeItem(at: file) }
        } catch {
            // Rendering and refresh still work when iOS clears or locks the cache.
        }
    }
}

struct ProfileHistoryView: View {
    let profileID: UUID
    let store: FamilyStore
    @State private var deviceID: String?
    @State private var period = UsagePeriod.day
    @State private var summaryLoader = ActivitySummaryLoader()
    @State private var selectedApp: ActivityAppSelection?
    @State private var loaded: (ActivityRequest, ClientActivityHistory)?
    @State private var failure: (ActivityRequest, String)?
    @State private var inFlight: (ActivityRequest, UUID)?

    private var profile: Profile? { store.profiles.first { $0.id == profileID } }

    private var devices: [Client] {
        profile.map { store.visibleLinkedDevices(for: $0) } ?? []
    }

    private var selectedDevice: Client? {
        devices.first { $0.id == deviceID }
    }

    private var summaryRequests: [ActivityRequest] {
        guard selectedDevice == nil else { return [] }
        return ActivityRequest.linkedDevices(devices, store: store, period: period)
    }

    private var request: ActivityRequest? {
        guard !store.demo, let connection = store.connection, let device = selectedDevice else { return nil }
        return ActivityRequest(store: store, connection: connection, device: device, period: period)
    }

    var body: some View {
        List {
            if !devices.isEmpty {
                Section {
                    Picker("Device", selection: Binding(get: { selectedDevice?.id }, set: { deviceID = $0 })) {
                        Text("All devices").tag(nil as String?)
                        ForEach(devices) { Text(store.displayName(for: $0)).tag(Optional($0.id)) }
                    }
                    Picker("Period", selection: $period) {
                        ForEach(UsagePeriod.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if let device = selectedDevice {
                    deviceHistory(device)
                } else if store.demo {
                    DemoActivitySummary(devices: devices, period: period, title: "Profile usage", selectApp: { selectedApp = $0 }) {
                        deviceRows
                    }
                } else if summaryRequests.isEmpty {
                    ContentUnavailableView("History unavailable", systemImage: "network",
                        description: Text("Connect UniFi and refresh devices to confirm their network addresses."))
                    deviceRows
                } else {
                    LiveActivitySummary(requests: summaryRequests, loader: summaryLoader, title: "Profile usage",
                        scope: "Includes this profile’s linked devices on the selected networks. Devices require a known network address.",
                        selectApp: { selectedApp = $0 }) {
                        deviceRows
                    }
                }
            } else {
                ContentUnavailableView("No linked devices", systemImage: "network",
                    description: Text("Link a device to this profile to see its activity."))
            }
        }
        .themedSurface()
        .navigationTitle(profile.map { "\($0.name)’s activity" } ?? "Activity history")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedApp) { app in
            ActivityAppBlockSheet(app: app, store: store, profileID: profileID)
        }
        .task(id: summaryRequests) { await summaryLoader.load(summaryRequests, connection: store.connection) }
        .task(id: request) { await loadHistory() }
        .refreshable {
            if selectedDevice == nil {
                await summaryLoader.load(summaryRequests, connection: store.connection, force: true)
            } else {
                await loadHistory(force: true)
            }
        }
    }

    private var deviceRows: some View {
        Section("Linked devices") {
            ForEach(devices) { device in
                Button {
                    deviceID = device.id
                } label: {
                    HStack {
                        DeviceArtworkIcon(device: device, store: store)
                        Text(store.displayName(for: device))
                        Spacer()
                        if store.demo {
                            Text(DemoUsage.summary(for: device.id, period: period).data)
                                .foregroundStyle(.secondary)
                        } else if let bytes = summaryLoader.dataUsage(for: device.id, in: summaryRequests) {
                            Text(formattedActivityBytes(bytes)).foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
            }
        }
    }

    @ViewBuilder
    private func deviceHistory(_ device: Client) -> some View {
        if store.demo {
            let sample = DemoUsage.activity(deviceIDs: [device.id], period: period)
            Section("Sample activity") {
                ForEach(sample.apps) { app in
                    ActivityAppButton(name: app.name, value: formattedActivityBytes(Double(app.count))) {
                        selectedApp = .demo(name: app.name, devices: [device], period: period)
                    }
                }
                ForEach(sample.domains) { ActivityArtworkRow(name: $0.name, isDomain: true) }
                if sample.apps.isEmpty && sample.domains.isEmpty {
                    Text("No sample activity for this device.").foregroundStyle(.secondary)
                }
            }
        } else if let request {
            if let (loadedRequest, history) = loaded, loadedRequest == request {
                historySections(history, deviceID: device.id, refreshing: inFlight?.0 == request)
                if let failure, failure.0 == request {
                    Text("Showing available history. \(failure.1)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if inFlight?.0 == request {
                    ProgressView("Updating history…")
                }
            } else if let (failedRequest, message) = failure, failedRequest == request {
                ContentUnavailableView("History unavailable", systemImage: "chart.bar.xaxis",
                    description: Text(message))
            } else {
                ProgressView("Loading UniFi history…")
            }
        } else {
            ContentUnavailableView("History unavailable", systemImage: "network",
                description: Text("Connect UniFi and refresh connected devices to confirm this device’s address."))
        }
    }

    @ViewBuilder
    private func historySections(_ history: ClientActivityHistory, deviceID: String, refreshing: Bool) -> some View {
        Section("Internet usage") {
            if let bytes = history.internetBytes {
                LabeledContent("Total data", value: formattedActivityBytes(bytes))
            } else if refreshing && history.usage == nil {
                ProgressView("Loading usage…")
            } else {
                Text("No usage totals reported for this period.").foregroundStyle(.secondary)
            }
            activityTimestamp(history.usage?.date)
        }
        Section("Top apps") {
            if let apps = history.apps {
                ForEach(apps.prefix(15)) { app in
                    ActivityAppButton(name: app.name, value: formattedActivityBytes(app.bytes)) {
                        selectedApp = .init(name: app.name, applicationID: app.id, deviceIDs: [deviceID])
                    }
                }
                if apps.isEmpty { Text("No apps identified in this period.").foregroundStyle(.secondary) }
            } else if refreshing {
                ProgressView("Loading apps…")
            } else {
                Text("App history unavailable.").foregroundStyle(.secondary)
            }
            activityTimestamp(history.appActivity?.date)
        }
        Section {
            if let domains = history.domains {
                ForEach(domains.prefix(20)) { domain in
                    ActivityArtworkRow(name: domain.name, value: domain.connections.formatted(), isDomain: true)
                }
                if domains.isEmpty { Text("No domains recorded in this period.").foregroundStyle(.secondary) }
            } else if refreshing {
                ProgressView("Loading domains…")
            } else {
                Text("UniFi traffic logs are unavailable.").foregroundStyle(.secondary)
            }
            activityTimestamp(history.domainLog?.date)
        } header: {
            Text("Detected domains")
        } footer: {
            if history.domainLog != nil {
                Text(history.domainsTruncated
                     ? "Counts cover the most recent 300 logged flows for this device."
                     : "Counts reflect logged flows retained by UniFi.")
            }
        }
    }

    private func activityTimestamp(_ date: Date?) -> some View {
        Group {
            if let date {
                Text("Updated \(date, format: .relative(presentation: .named))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadHistory(force: Bool = false) async {
        guard !Task.isCancelled, let request, let connection = store.connection,
              !force || inFlight?.0 != request else { return }
        let token = UUID()
        inFlight = (request, token)
        defer {
            if inFlight?.1 == token { inFlight = nil }
        }

        let interval = request.period.interval()
        let entry = await ActivityCache.entry(for: request, interval: interval)
        guard !Task.isCancelled, self.request == request, inFlight?.1 == token else { return }
        let cached = entry.previous?.history
        loaded = cached.map { (request, $0) }
        failure = nil
        if !force, let previous = entry.previous, previous.isFresh(at: interval.end) { return }
        do {
            let api = UniFi(key: try Keychain.read())
            let history = try await api.clientActivityHistory(connection: connection, macAddress: request.address,
                                                              interval: interval, previous: cached) { history in
                await showHistory(history, for: request, token: token)
            }
            guard !Task.isCancelled, self.request == request, inFlight?.1 == token else { return }
            await entry.cache?.merge(history, for: interval)
        } catch {
            guard !Task.isCancelled, self.request == request, inFlight?.1 == token else { return }
            failure = (request, error.localizedDescription)
            if let (loadedRequest, partial) = loaded, loadedRequest == request {
                await entry.cache?.merge(partial, for: interval)
            }
        }
    }

    private func showHistory(_ history: ClientActivityHistory, for request: ActivityRequest, token: UUID) {
        guard !Task.isCancelled, self.request == request, inFlight?.1 == token else { return }
        loaded = (request, history)
    }
}

private struct ActivityAppSelection: Identifiable {
    let name: String
    let applicationID: Int?
    let deviceIDs: Set<String>
    var id: String { applicationID.map(String.init) ?? name }

    static func demo(name: String, devices: [Client], period: UsagePeriod) -> Self {
        let matches = devices.filter { device in
            DemoUsage.activity(deviceIDs: [device.id], period: period).apps.contains { $0.name == name }
        }
        return .init(name: name, applicationID: nil, deviceIDs: Set(matches.map(\.id)))
    }
}

private struct ActivityAppButton: View {
    let name: String
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                ActivityArtworkRow(name: name, value: value)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .accessibilityHint("Opens app blocking controls")
    }
}

private struct ActivityAppBlockSheet: View {
    let app: ActivityAppSelection
    let store: FamilyStore
    var profileID: UUID? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var deviceID: String?
    @State private var customMinutes = "45"
    @State private var status: AppBlockStatus?
    @State private var checkingStatus = false
    @State private var saving = false
    @State private var message: String?

    private var devices: [Client] {
        let profiles = store.profiles.filter { profileID == nil || $0.id == profileID }
        var seen: Set<String> = []
        return profiles.flatMap { store.visibleLinkedDevices(for: $0) }
            .filter { app.deviceIDs.contains($0.id) && seen.insert($0.id).inserted }
    }

    private var selected: Client? {
        if devices.count == 1 { return devices.first }
        return devices.first { $0.id == deviceID }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ActivityArtworkRow(name: app.name)
                    if devices.count > 1 {
                        Picker("Device", selection: $deviceID) {
                            Text("Choose a device").tag(nil as String?)
                            ForEach(devices) { Text(store.displayName(for: $0)).tag(Optional($0.id)) }
                        }
                        .disabled(saving)
                    } else if let selected {
                        LabeledContent("Device", value: store.displayName(for: selected))
                    } else {
                        Text("No linked devices reported this app.").foregroundStyle(.secondary)
                    }
                }

                if let selected {
                    if checkingStatus || saving {
                        ProgressView(saving ? "Updating block…" : "Checking app block…")
                    }
                    if let status {
                        Section {
                            switch status {
                            case .manual:
                                Text("Blocked until you remove the block.")
                            case .scheduled(let schedule):
                                Text("Block scheduled through \(schedule.timeFilter.stopTime) on \(schedule.date) (gateway time).")
                            }
                            Button("Remove block", role: .destructive) {
                                update(selected, remove: true)
                            }
                            .disabled(saving || checkingStatus)
                        }
                    }
                    if let message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    Section {
                        Button("Block now", systemImage: "hand.raised") { update(selected) }
                    } footer: {
                        Text(store.demo ? "Demo only. Experiment with a simulated block."
                             : "Blocks this app’s network traffic on this device until you remove the rule here or in UniFi.")
                    }
                    .disabled(saving || checkingStatus)

                    Section("Quick timers") {
                        Button("15 minutes") { update(selected, minutes: 15) }
                        Button("30 minutes") { update(selected, minutes: 30) }
                        Button("1 hour") { update(selected, minutes: 60) }
                        Button("2 hours") { update(selected, minutes: 120) }
                    }
                    .disabled(saving || checkingStatus)

                    Section {
                        LabeledContent("Minutes") {
                            TextField("1–1439", text: $customMinutes)
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.numberPad)
                                .accessibilityLabel("Custom duration in minutes")
                        }
                        Button("Block for custom duration", systemImage: "timer") {
                            if let minutes = Int(customMinutes), (1..<1440).contains(minutes) {
                                update(selected, minutes: minutes)
                            } else {
                                message = "Enter a duration from 1 to 1439 minutes."
                            }
                        }
                    } header: {
                        Text("Custom time")
                    } footer: {
                        Text("Timed blocks expire automatically and must end today in the gateway’s time zone.")
                    }
                    .disabled(saving || checkingStatus)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .themedSurface()
            .navigationTitle("Block app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(saving)
                }
            }
            .task(id: selected?.id) { await loadStatus(for: selected) }
        }
        .interactiveDismissDisabled(saving)
    }

    private func liveTarget(for device: Client) throws -> (Connection, Client, AppBlockTarget) {
        guard let connection = store.connection,
              let applicationID = app.applicationID, applicationID > 0 else { throw AppBlockFailure.deviceUnavailable }
        let observed = store.currentClient(id: device.id) ?? device
        guard let mac = (observed.macAddress ?? device.macAddress)?.lowercased(),
              UniFi.validMAC(mac) else { throw AppBlockFailure.deviceUnavailable }
        let client = Client(id: observed.id, name: observed.name, macAddress: mac,
                            ipAddress: observed.ipAddress ?? device.ipAddress, type: observed.type ?? device.type)
        return (connection, client, .init(name: app.name, applicationID: applicationID, mac: mac))
    }

    private func loadStatus(for device: Client?) async {
        status = nil
        message = nil
        checkingStatus = false
        guard let device else { return }
        if store.demo {
            status = store.demoAppBlocks[device.id]?[app.name]
            return
        }
        checkingStatus = true
        defer { if !Task.isCancelled { checkingStatus = false } }
        do {
            let (connection, _, target) = try liveTarget(for: device)
            let result = try await UniFi(key: Keychain.read()).appBlockStatus(connection: connection, target: target)
            guard !Task.isCancelled, selected?.id == device.id else { return }
            status = result
        } catch {
            guard !Task.isCancelled, selected?.id == device.id else { return }
            message = error.localizedDescription
        }
    }

    private func update(_ device: Client, minutes: Int? = nil, remove: Bool = false) {
        guard !saving, selected?.id == device.id else { return }
        message = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                if store.demo {
                    let demoStatus: AppBlockStatus?
                    if remove {
                        demoStatus = nil
                    } else if let minutes {
                        demoStatus = .scheduled(try AppBlockSchedule(minutes: minutes, now: .now, timeZone: .current))
                    } else {
                        demoStatus = .manual
                    }
                    store.demoAppBlocks[device.id, default: [:]][app.name] = demoStatus
                    status = demoStatus
                } else {
                    let (connection, client, target) = try liveTarget(for: device)
                    let api = UniFi(key: try Keychain.read())
                    if remove {
                        try await api.removeAppBlock(connection: connection, target: target)
                        status = nil
                    } else {
                        status = try await api.setAppBlock(connection: connection, target: target, device: client, minutes: minutes)
                    }
                }
                if remove { message = store.demo ? "Demo block removed." : "App block removed in UniFi." }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

private struct ActivityArtworkRow: View {
    let name: String
    var value: String? = nil
    var isDomain = false
    @Environment(\.appTheme) private var theme

    var body: some View {
        Label {
            if let value {
                LabeledContent {
                    Text(value).monospacedDigit()
                } label: {
                    Text(name)
                }
            } else {
                Text(name)
            }
        } icon: {
            badge.accessibilityHidden(true)
        }
    }

    private var badge: some View {
        let brand = ActivityBrand.match(name, isDomain: isDomain)
        return RoundedRectangle(cornerRadius: 9)
            .fill(brand?.color ?? theme.accent.opacity(0.12))
            .frame(width: 34, height: 34)
            .overlay {
                if let brand {
                    Image("ActivityArtwork/\(brand.rawValue)")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 19, height: 19)
                        .foregroundStyle(brand.ink)
                } else {
                    Image(systemName: isDomain ? "globe" : "app")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
            }
    }
}

// Bundled brand artwork from Simple Icons 16.39.0 (https://simpleicons.org).
// Match locally so rendering a child's history never contacts any of the detected domains.
private enum ActivityBrand: String, CaseIterable {
    case discord, instagram, netflix, playstation, reddit, roblox, safari, signal, snapchat
    case spotify, steam, telegram, tiktok, twitch, whatsapp, wikipedia, youtube

    private var details: (aliases: [String], domains: [String], tint: UInt32) {
        switch self {
        case .discord: ([], ["discord.com", "discord.gg", "discordapp.com", "discordapp.net"], 0x5865F2)
        case .instagram: ([], ["instagram.com", "cdninstagram.com"], 0xC13584)
        case .netflix: ([], ["netflix.com", "nflxvideo.net", "nflximg.net", "nflxso.net", "nflxext.com"], 0xC81019)
        case .playstation: (["PlayStation Network", "PSN"], ["playstation.com", "playstation.net"], 0x0070D1)
        case .reddit: ([], ["reddit.com", "redd.it", "redditmedia.com", "redditstatic.com"], 0xBF360C)
        case .roblox: ([], ["roblox.com", "rbxcdn.com"], 0x232527)
        case .safari: (["Apple Safari"], [], 0x006CFF)
        case .signal: (["Signal Messenger"], ["signal.org", "signal.art"], 0x3B45FD)
        case .snapchat: (["Snap"], ["snapchat.com", "sc-cdn.net"], 0xFFFC00)
        case .spotify: ([], ["spotify.com", "scdn.co", "spotifycdn.com"], 0x1ED760)
        case .steam: (["Steam Store", "Steam Community"], ["steampowered.com", "steamcommunity.com", "steamstatic.com"], 0x1B2838)
        case .telegram: (["Telegram Messenger"], ["telegram.org", "t.me", "telegram.me"], 0x26A5E4)
        case .tiktok: ([], ["tiktok.com", "tiktokcdn.com", "tiktokv.com"], 0x161823)
        case .twitch: (["Twitch TV"], ["twitch.tv", "ttvnw.net", "jtvnw.net"], 0x772CE8)
        case .whatsapp: (["WhatsApp Business", "WhatsApp Messenger"], ["whatsapp.com", "whatsapp.net"], 0x25D366)
        case .wikipedia: ([], ["wikipedia.org", "wikimedia.org"], 0x32363B)
        case .youtube: (["YouTube Kids", "YouTube Music", "YouTube TV"], ["youtube.com", "youtu.be", "googlevideo.com", "ytimg.com", "youtube-nocookie.com"], 0xCC0000)
        }
    }

    private static let names = Dictionary(uniqueKeysWithValues: allCases.flatMap { brand in
        ([brand.rawValue] + brand.details.aliases).map { (appKey($0), brand) }
    })

    private static let domains = allCases.flatMap { brand in
        brand.details.domains.map { ($0, brand) }
    }

    var color: Color {
        let tint = details.tint
        return Color(red: Double((tint >> 16) & 255) / 255,
                     green: Double((tint >> 8) & 255) / 255,
                     blue: Double(tint & 255) / 255)
    }

    var ink: Color {
        switch self {
        case .snapchat, .spotify, .telegram, .whatsapp: .black
        default: .white
        }
    }

    static func match(_ value: String, isDomain: Bool) -> Self? {
        if !isDomain { return names[appKey(value)] }
        let host = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return domains.first { host == $0.0 || host.hasSuffix("." + $0.0) }?.1
    }

    private static func appKey(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

enum DemoUsage {
    struct Row: Identifiable {
        let name: String
        let count: Int64
        var id: String { name }
    }

    private static let sources: [(id: String, app: String, domain: String, seconds: Int, bytes: Int64, hits: Int64)] = [
        ("demo-1", "YouTube", "youtube.com", 6_900, 510_000_000, 16),
        ("demo-1", "Spotify", "spotify.com", 2_400, 64_000_000, 9),
        ("demo-2", "Safari", "wikipedia.org", 5_100, 51_000_000, 12),
        ("demo-2", "YouTube", "youtube.com", 1_200, 85_000_000, 4),
        ("demo-3", "Roblox", "roblox.com", 4_500, 235_000_000, 14)
    ]

    private static func factor(_ period: UsagePeriod) -> Int64 {
        switch period {
        case .day: 1
        case .week: 5
        case .month: 22
        }
    }

    static func summary(for id: String, period: UsagePeriod) -> (time: String, data: String) {
        let rows = sources.filter { $0.id == id }
        let multiplier = factor(period)
        let seconds = rows.reduce(0) { $0 + $1.seconds } * Int(multiplier)
        let bytes = rows.reduce(Int64(0)) { $0 + $1.bytes } * multiplier
        let time = seconds == 0 ? "0 min" : Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return (time, ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
    }

    static func activity(deviceIDs: Set<String>, period: UsagePeriod) -> (apps: [Row], domains: [Row]) {
        let selected = sources.filter { deviceIDs.contains($0.id) }
        var apps: [String: Int64] = [:]
        var domains: [String: Int64] = [:]
        for row in selected {
            apps[row.app, default: 0] += row.bytes
            domains[row.domain, default: 0] += row.hits
        }
        let multiplier = factor(period)
        func ranked(_ counts: [String: Int64]) -> [Row] {
            counts.map { Row(name: $0.key, count: $0.value * multiplier) }
                .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
        }
        return (ranked(apps), ranked(domains))
    }
}

enum FlowAppHistory {
    enum ImportError: LocalizedError {
        case tooLarge, malformed, noApplicationColumn, noApps

        var errorDescription: String? {
            switch self {
            case .tooLarge: "Export a smaller activity CSV (up to 10 MB)."
            case .malformed: "The file couldn’t be read as a UTF-8 CSV."
            case .noApplicationColumn: "The CSV needs an Application or App column."
            case .noApps: "The CSV contained no named applications."
            }
        }
    }

    static func read(from url: URL) throws -> [String] {
        let maxSize = 10 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxSize + 1) ?? Data()
        guard data.count <= maxSize else { throw ImportError.tooLarge }
        guard let content = String(data: data, encoding: .utf8) else { throw ImportError.malformed }
        return try apps(in: content)
    }

    static func apps(in csv: String) throws -> [String] {
        let rows = try parseCSV(csv)
        guard let header = rows.first else { throw ImportError.noApplicationColumn }
        let columnNames: Set<String> = ["application", "applications", "app", "application name", "app name"]
        let columns = header.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard let appColumn = columns.firstIndex(where: columnNames.contains) else {
            throw ImportError.noApplicationColumn
        }
        let actionColumn = columns.firstIndex { ["action", "verdict", "policy action"].contains($0) }
        let ignored: Set<String> = ["", "-", "—", "n/a", "unknown", "unidentified", "unclassified", "other"]
        let blocked: Set<String> = ["block", "blocked", "drop", "dropped", "deny", "denied", "reject", "rejected"]
        var names: [String: String] = [:]
        for row in rows.dropFirst() where row.indices.contains(appColumn) {
            if let actionColumn, row.indices.contains(actionColumn),
               blocked.contains(row[actionColumn].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                continue
            }
            let name = row[appColumn].trimmingCharacters(in: .whitespacesAndNewlines)
            if !ignored.contains(name.lowercased()) { names[name.lowercased()] = name }
        }
        guard !names.isEmpty else { throw ImportError.noApps }
        return names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func parseCSV(_ content: String) throws -> [[String]] {
        var input = (content.first == "\u{FEFF}" ? content.dropFirst() : content[...]).makeIterator()
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var next = input.next()
        while let character = next {
            next = input.next()
            if quoted {
                if character == "\"" {
                    if next == "\"" {
                        field.append(character)
                        next = input.next()
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(character)
                }
            } else if character == "\"" && field.isEmpty {
                quoted = true
            } else if character == "," || character.isNewline {
                row.append(field)
                field = ""
                if character.isNewline {
                    rows.append(row)
                    row = []
                }
            } else {
                field.append(character)
            }
        }
        guard !quoted else { throw ImportError.malformed }
        if !row.isEmpty || !field.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}
