import CloudKit
import SwiftUI

@main
struct UniFamApp: App {
    @UIApplicationDelegateAdaptor(UniFamAppDelegate.self) private var appDelegate
    @State private var store = FamilyStore()
    @AppStorage(AppTheme.preferenceKey) private var theme = AppTheme.defaultPreference

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .environment(\.appTheme, theme)
                .tint(theme.accent)
                .preferredColorScheme(theme == .midnight ? .dark : nil)
        }
    }
}

struct Profile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var devices: [Client] = []
    var weekdays = AccessWindow(start: 420, end: 1230)
    var weekends = AccessWindow(start: 480, end: 1320)
    var demoPaused = false
    var dailyWindows: [[AccessWindow]]?
    var avatar: Avatar?
    var photo: Data?
    var restrictions: RestrictionSettings?
    var backgroundPreset: ProfileBackgroundPreset?
    var backgroundPhoto: Data?

    var schedule: [[AccessWindow]] {
        dailyWindows ?? (0..<7).map { [$0 < 5 ? weekdays : weekends] }
    }
}

struct AccessWindow: Codable, Equatable {
    var start: Int
    var end: Int
}

@MainActor @Observable
final class FamilyStore {
    var connection: Connection?
    var profiles: [Profile] = [] {
        didSet {
            guard !loadingProfiles, profiles != oldValue else { return }
            persistProfiles()
            scheduleHouseholdSync()
        }
    }
    private(set) var clients: [Client] = [] {
        didSet {
            clientsByID = Dictionary(clients.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    private var clientsByID: [String: Client] = [:]
    var clientsRefreshedAt: Date?
    var demo = false
    var demoAppBlocks: [String: [String: AppBlockStatus]] = [:]
    private let defaults = UserDefaults.standard
    private var deviceNames: [String: String] = [:]
    private var deviceArtworkIDs: [String: Int] = [:]
    private var networkAlias: String?
    private var deviceAppHistory: [String: [String]] = [:]
    private var trafficCache: (connection: Connection, samples: [String: [TrafficReading]])?
    private var householdCheckpoint: HouseholdSyncCheckpoint?
    private var loadingProfiles = false
    private var householdEditVersion = 0
    private var queuedHouseholdSync: Task<Void, Never>?
    private let pauseZones = PauseZoneCache()
    private(set) var householdSyncing = false
    private(set) var householdSyncMessage: String?
    private(set) var householdPollDelay = 4

    var householdMembership: HouseholdMembership? { householdCheckpoint?.membership }
    var managesHouseholdDevices: Bool { demo || householdMembership?.isOwner != false }

    private static var checkpointURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("UniFamHousehold.json")
    }

    init() {
        if let data = try? Data(contentsOf: Self.checkpointURL) {
            householdCheckpoint = try? JSONDecoder().decode(HouseholdSyncCheckpoint.self, from: data)
        }
        if let data = defaults.data(forKey: "connection") {
            connection = try? JSONDecoder().decode(Connection.self, from: data)
        }
        loadProfiles()
    }

    private var profileKey: String { profileKey(for: connection) }

    private func profileKey(for connection: Connection?) -> String {
        guard let connection else { return "profiles.local" }
        return "profiles.\(connection.consoleID).\(connection.site.id)"
    }

    private var deviceNamesKey: String { "deviceNames." + profileKey }
    private var deviceArtworkKey: String { "deviceArtwork." + profileKey }

    private var networkAliasKey: String { "networkAlias." + profileKey }

    var networkDisplayName: String? { networkAlias ?? connection?.site.name }

    func renameNetwork(to name: String) {
        guard connection != nil, !demo else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias: String? = trimmed.isEmpty ? nil : trimmed
        guard networkAlias != alias else { return }
        networkAlias = alias
        defaults.set(networkAlias, forKey: networkAliasKey)
        scheduleHouseholdSync()
    }

    func friendlyName(for device: Client) -> String? {
        deviceNames[device.id]
    }

    func currentClient(id: String) -> Client? { clientsByID[id] }

    func reportedName(for device: Client) -> String {
        currentClient(id: device.id)?.name ?? device.name
    }

    func displayName(for device: Client) -> String {
        friendlyName(for: device) ?? reportedName(for: device)
    }

    func artworkURL(for device: Client) -> URL? {
        guard !demo, let address = currentAddress(for: device), let id = deviceArtworkIDs[address], id > 0 else {
            return nil
        }
        return URL(string: "https://static.ui.com/fingerprint/0/\(id)_129x129.png")
    }

    func currentAddress(for device: Client) -> String? {
        (currentClient(id: device.id)?.macAddress ?? device.macAddress)?.lowercased()
    }

    func renameDevice(_ device: Client, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias: String? = trimmed.isEmpty ? nil : trimmed
        guard deviceNames[device.id] != alias else { return }
        deviceNames[device.id] = alias
        if !demo {
            defaults.set(deviceNames, forKey: deviceNamesKey)
            scheduleHouseholdSync()
        }
    }

    func knownApps(for deviceID: String) -> [String] {
        if demo { return DemoUsage.activity(deviceIDs: [deviceID], period: .month).apps.map(\.name) }
        return deviceAppHistory[deviceID] ?? []
    }

    func saveAppHistory(_ apps: [String], for deviceID: String) {
        guard connection != nil, !demo else { return }
        deviceAppHistory[deviceID] = apps
        defaults.set(deviceAppHistory, forKey: "deviceAppHistory." + profileKey)
    }

    func cachedClientTraffic(for connection: Connection) -> [String: [TrafficReading]] {
        guard let trafficCache, trafficCache.connection.matchesSite(connection) else { return [:] }
        return trafficCache.samples
    }

    func cacheClientTraffic(_ readings: [String: [TrafficReading]], for connection: Connection) {
        guard self.connection?.matchesSite(connection) == true, !demo else { return }
        let combined = cachedClientTraffic(for: connection).merging(readings) { _, updated in updated }
        trafficCache = (connection, combined)
    }

    private func loadProfiles() {
        loadingProfiles = true
        defer { loadingProfiles = false }
        deviceArtworkIDs = defaults.dictionary(forKey: deviceArtworkKey) as? [String: Int] ?? [:]
        deviceAppHistory = defaults.dictionary(forKey: "deviceAppHistory." + profileKey) as? [String: [String]] ?? [:]
        networkAlias = defaults.string(forKey: networkAliasKey)
        deviceNames = defaults.dictionary(forKey: deviceNamesKey) as? [String: String] ?? [:]
        let data = defaults.data(forKey: profileKey) ?? Data()
        profiles = (try? JSONDecoder().decode([Profile].self, from: data)) ?? []
    }

    private func persistProfiles() {
        guard !demo, let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: profileKey)
    }

    func makeBackup() throws -> HouseholdBackup {
        guard let connection, !demo else { throw PauseFailure.notConnected }
        return HouseholdBackup(
            version: 1, savedAt: .now, connection: connection, profiles: profiles,
            deviceNames: deviceNames, networkName: networkAlias
        )
    }

    func restoreBackup(_ backup: HouseholdBackup, key: String) async throws {
        guard householdMembership == nil else { throw FamilySharingFailure.activeHousehold }
        try validateRestore(backup)
        let devices = try await UniFi(key: key).clients(connection: backup.connection)
        guard householdMembership == nil else { throw FamilySharingFailure.activeHousehold }
        try validateRestore(backup)
        try applyHousehold(backup, key: key, devices: devices)
    }

    func inviteToHousehold() async throws -> CKShare {
        guard managesHouseholdDevices else { throw FamilySharingFailure.ownerRequired }
        guard !householdSyncing, pauseUpdates.isEmpty else { throw FamilySharingFailure.busy }
        let local = try makeBackup()
        let membership = HouseholdCloud.ownerMembership(for: local.connection)
        householdSyncing = true
        defer { householdSyncing = false }
        let existing: (CKRecord, HouseholdBackup)?
        do {
            existing = try await HouseholdCloud.fetch(membership)
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            existing = nil
        }
        guard connection?.matchesSite(local.connection) == true, !demo else {
            throw FamilySharingFailure.differentHousehold
        }
        if let (record, cloud) = existing {
            guard cloud.connection.matchesSite(local.connection) else { throw CloudBackupFailure.invalidBackup }
            if householdMembership == nil {
                try validateRestore(cloud)
                try applyHousehold(cloud)
                try saveCheckpoint(membership, baseline: cloud)
            }
            return try await HouseholdCloud.share(for: record, membership: membership)
        }
        let share = try await HouseholdCloud.create(local, membership: membership)
        try saveCheckpoint(membership, baseline: local)
        return share
    }

    func joinHousehold(_ membership: HouseholdMembership, key providedKey: String) async throws {
        guard !householdSyncing else { throw FamilySharingFailure.busy }
        guard householdMembership == nil || householdMembership == membership else {
            throw FamilySharingFailure.differentHousehold
        }
        if let checkpoint = householdCheckpoint, connection?.matchesSite(checkpoint.baseline.connection) == true,
           let key = try? Keychain.read(), providedKey.isEmpty || providedKey == key {
            await syncHousehold()
            return
        }
        householdSyncing = true
        defer { householdSyncing = false }
        let (_, backup) = try await HouseholdCloud.fetch(membership)
        try validateRestore(backup)
        let storedKey = connection?.matchesSite(backup.connection) == true ? try? Keychain.read() : nil
        let key = providedKey.isEmpty ? storedKey : providedKey
        guard let key, !key.isEmpty else { throw UniFi.Failure.missingKey }
        let devices = try await UniFi(key: key).clients(connection: backup.connection)
        try validateRestore(backup)
        try applyHousehold(backup, key: key, devices: devices)
        try saveCheckpoint(membership, baseline: backup)
    }

    func syncHousehold() async {
        guard let checkpoint = householdCheckpoint, let connection,
              checkpoint.baseline.connection.matchesSite(connection),
              !householdSyncing, !demo, pauseUpdates.isEmpty else { return }
        householdSyncing = true
        defer { householdSyncing = false }
        do {
            let (record, cloud) = try await HouseholdCloud.fetch(checkpoint.membership)
            guard canApplySync(checkpoint.membership, connection: connection) else { return }
            guard cloud.connection.matchesSite(connection) else { throw CloudBackupFailure.invalidBackup }
            let local = try makeBackup()
            let merged = HouseholdMerge.combine(base: checkpoint.baseline, local: local, cloud: cloud)
            if !HouseholdMerge.sameContent(merged.backup, cloud) {
                try await HouseholdCloud.save(merged.backup, record: record, membership: checkpoint.membership)
            }
            guard canApplySync(checkpoint.membership, connection: connection) else { return }
            let current = try makeBackup()
            let rebased = HouseholdMerge.combine(base: local, local: current, cloud: merged.backup)
            if !HouseholdMerge.sameContent(current, rebased.backup) {
                try applyHousehold(rebased.backup)
            }
            if !HouseholdMerge.sameContent(checkpoint.baseline, merged.backup) {
                try saveCheckpoint(checkpoint.membership, baseline: merged.backup)
            }
            if merged.conflict || rebased.conflict {
                householdSyncMessage = "Both phones changed the same setting. UniFam kept the iCloud version."
            } else {
                householdSyncMessage = nil
            }
            householdPollDelay = 4
        } catch let error as CKError where error.code == .serverRecordChanged {
            householdSyncMessage = "Another iPhone saved a change. UniFam will retry."
            householdPollDelay = 4
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            householdSyncMessage = checkpoint.membership.isOwner
                ? "Use Manage invitations to set up this household in iCloud."
                : "Ask the household owner to check or resend your invitation."
            householdPollDelay = min(householdPollDelay * 2, 32)
        } catch {
            if !Task.isCancelled {
                householdSyncMessage = FamilySharingFailure.message(for: error)
                householdPollDelay = min(householdPollDelay * 2, 32)
            }
        }
    }

    private func scheduleHouseholdSync() {
        guard let membership = householdMembership, connection != nil, !demo else { return }
        householdEditVersion += 1
        guard queuedHouseholdSync == nil else { return }
        queuedHouseholdSync = Task { [weak self] in
            guard let self else { return }
            defer { queuedHouseholdSync = nil }
            while !Task.isCancelled, householdMembership == membership, connection != nil, !demo {
                let version = householdEditVersion
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard householdMembership == membership, connection != nil, !demo else { return }
                guard version == householdEditVersion, !householdSyncing, pauseUpdates.isEmpty else { continue }
                await syncHousehold()
                if version == householdEditVersion { return }
            }
        }
    }

    private func canApplySync(_ membership: HouseholdMembership, connection: Connection) -> Bool {
        !Task.isCancelled && !demo && pauseUpdates.isEmpty && householdMembership == membership
            && self.connection?.matchesSite(connection) == true
    }

    private func saveCheckpoint(_ membership: HouseholdMembership, baseline: HouseholdBackup) throws {
        let checkpoint = HouseholdSyncCheckpoint(membership: membership, baseline: baseline)
        let url = Self.checkpointURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(checkpoint).write(to: url, options: [.atomic, .completeFileProtection])
        householdCheckpoint = checkpoint
    }

    private func applyHousehold(_ backup: HouseholdBackup, key: String? = nil, devices: [Client]? = nil) throws {
        let connectionData = try JSONEncoder().encode(backup.connection)
        let profilesData = try JSONEncoder().encode(backup.profiles)
        if let key { try Keychain.save(key) }
        connection = backup.connection
        defaults.set(connectionData, forKey: "connection")
        defaults.set(profilesData, forKey: profileKey)
        defaults.set(backup.deviceNames, forKey: deviceNamesKey)
        defaults.set(backup.networkName, forKey: networkAliasKey)
        if let devices {
            clients = devices
            clientsRefreshedAt = .now
        }
        loadProfiles()
    }

    private func validateRestore(_ backup: HouseholdBackup) throws {
        guard !demo, pauseUpdates.isEmpty else { throw CloudBackupFailure.changesInProgress }
        if let connection, !connection.matchesSite(backup.connection) {
            throw CloudBackupFailure.signedInElsewhere
        }
        let scopedKey = profileKey(for: backup.connection)
        if let data = defaults.data(forKey: scopedKey) {
            let local = try JSONDecoder().decode([Profile].self, from: data)
            guard Set(local.map(\.id)).isSubset(of: Set(backup.profiles.map(\.id))) else {
                throw CloudBackupFailure.localProfilesExist
            }
        }
    }

    func connect(_ connection: Connection, key: String) async throws {
        if let householdCheckpoint, !householdCheckpoint.baseline.connection.matchesSite(connection) {
            throw FamilySharingFailure.differentHousehold
        }
        let devices = try await UniFi(key: key).clients(connection: connection)
        try Keychain.save(key)
        self.connection = connection
        defaults.set(try JSONEncoder().encode(connection), forKey: "connection")
        demo = false
        clients = devices
        clientsRefreshedAt = .now
        loadProfiles()
    }

    var visibleClients: [Client] {
        guard !demo, let scope = connection?.networkScope else { return clients }
        return clients.filter(scope.includes)
    }

    func visibleLinkedDevices(for profile: Profile) -> [Client] {
        guard !demo, let scope = connection?.networkScope else { return profile.devices }
        return profile.devices.filter { linked in
            scope.includes(currentClient(id: linked.id) ?? linked)
        }
    }

    func loadNetworks(for site: Connection) async throws -> [SiteNetwork] {
        try await UniFi(key: Keychain.read()).networks(connection: site)
    }

    func saveNetworkScope(_ scope: NetworkScope?, for site: Connection) throws {
        guard managesHouseholdDevices else { throw FamilySharingFailure.ownerRequired }
        guard var updated = connection, updated.matchesSite(site), !demo else {
            throw PauseFailure.notConnected
        }
        guard pauseUpdates.isEmpty else { throw PauseFailure.updateInProgress }
        guard updated.networkScope != scope else { return }
        updated.networkScope = scope
        defaults.set(try JSONEncoder().encode(updated), forKey: "connection")
        connection = updated
        scheduleHouseholdSync()
    }

    func refresh() async throws {
        guard let connection, !demo else { return }
        let api = UniFi(key: try Keychain.read())
        let devices = try await api.clients(connection: connection)
        try Task.checkCancellation()
        guard self.connection?.matchesSite(connection) == true, !demo else { return }
        clients = devices
        clientsRefreshedAt = .now
        if connection.hardware == nil,
           let hardware = try? await api.consoleHardware(consoleID: connection.consoleID),
           var updated = self.connection, updated.matchesSite(connection), !demo, !Task.isCancelled {
            updated.hardware = hardware
            defaults.set(try JSONEncoder().encode(updated), forKey: "connection")
            self.connection = updated
        }
        await refreshDeviceArtwork(using: api, connection: connection)
    }

    private func refreshDeviceArtwork(using api: UniFi, connection: Connection) async {
        guard let site = try? await api.clientTrafficSiteReference(connection: connection),
              !Task.isCancelled, !demo, self.connection?.matchesSite(connection) == true else { return }
        let active = (try? await api.activeClientArtwork(connection: connection, siteReference: site)) ?? [:]
        guard !Task.isCancelled, !demo, self.connection?.matchesSite(connection) == true else { return }
        let visibleAddresses = Set(visibleClients.compactMap(\.macAddress).map { $0.lowercased() })
        let offlineAddresses = Set(profiles.flatMap { visibleLinkedDevices(for: $0) }
            .filter { currentClient(id: $0.id) == nil }
            .compactMap { currentAddress(for: $0) })
        var newArtwork = active.filter { visibleAddresses.contains($0.key) }
        for address in offlineAddresses where deviceArtworkIDs[address] == nil && newArtwork[address] == nil {
            guard !Task.isCancelled, !demo, self.connection?.matchesSite(connection) == true else { return }
            newArtwork[address] = try? await api.savedClientArtwork(connection: connection, siteReference: site,
                                                                  macAddress: address)
        }
        guard !Task.isCancelled, !demo, self.connection?.matchesSite(connection) == true else { return }
        newArtwork = newArtwork.filter { deviceArtworkIDs[$0.key] != $0.value }
        guard !newArtwork.isEmpty else { return }
        deviceArtworkIDs.merge(newArtwork) { _, latest in latest }
        defaults.set(deviceArtworkIDs, forKey: deviceArtworkKey)
    }

    private(set) var pauseUpdates: Set<UUID> = []

    private var pauseConfirmations: [String: [UUID: (enabled: Bool, date: Date)]] = [:]

    func lastConfirmedPause(for profileID: UUID) -> (enabled: Bool, date: Date)? {
        guard connection != nil, !demo else { return nil }
        return pauseConfirmations[profileKey]?[profileID]
    }

    func rememberPause(_ enabled: Bool, for profileID: UUID) {
        guard connection != nil, !demo else { return }
        pauseConfirmations[profileKey, default: [:]][profileID] = (enabled, .now)
    }

    func pauseIsEnabled(for profile: Profile, polling: Bool = false, prepareIfMissing: Bool = false) async throws -> Bool {
        guard let connection, !demo else { throw PauseFailure.notConnected }
        let enabled = try await UniFi(key: Keychain.read()).pauseRuleStatus(connection: connection,
            profileID: profile.id, polling: polling)
        if let enabled { return enabled }
        if prepareIfMissing, self.connection?.matchesSite(connection) == true {
            try Task.checkCancellation()
            return try await preparePause(for: profile)
        }
        return false
    }

    func preparePause(for profile: Profile) async throws -> Bool {
        if managesHouseholdDevices && !visibleLinkedDevices(for: profile).isEmpty {
            return try await setPause(false, for: profile, preparing: true)
        }
        return try await pauseIsEnabled(for: profile, prepareIfMissing: false)
    }

    func setPause(_ enabled: Bool, for profile: Profile, preparing: Bool = false) async throws -> Bool {
        guard let connection, !demo else { throw PauseFailure.notConnected }
        guard profiles.contains(where: { $0.id == profile.id }) else { throw FamilySharingFailure.ruleNotPrepared }
        guard pauseUpdates.insert(profile.id).inserted else { throw PauseFailure.updateInProgress }
        defer { pauseUpdates.remove(profile.id) }
        return try await UniFi(key: Keychain.read(), pauseZones: pauseZones).setPause(
            enabled, connection: connection, profileID: profile.id, profileName: profile.name,
            devices: devicesWithCurrentAddresses(visibleLinkedDevices(for: profile)),
            preparing: preparing, allowCreate: managesHouseholdDevices
        )
    }

    private func devicesWithCurrentAddresses(_ linkedDevices: [Client]) -> [Client] {
        linkedDevices.map { linked in
            clients.first { $0.id == linked.id && $0.macAddress != nil } ?? linked
        }
    }

    var profilesWithLinkedDevices: [Profile] { profiles.filter { !$0.devices.isEmpty } }

    var familyPauseTargets: [UUID: Set<String>] {
        Dictionary(uniqueKeysWithValues: profilesWithLinkedDevices.map { profile in
            let addresses = devicesWithCurrentAddresses(profile.devices).map { $0.macAddress?.lowercased() ?? "" }
            return (profile.id, Set(addresses))
        })
    }

    var demoFamilyPauseState: FamilyPauseState {
        let targets = profilesWithLinkedDevices
        guard targets.contains(where: \.demoPaused) else { return .unblocked }
        return targets.allSatisfy(\.demoPaused) ? .blocked : .mixed
    }

    func readFamilyPauseState(targets: [UUID: Set<String>]) async throws -> FamilyPauseState {
        guard let connection, !demo else { throw PauseFailure.notConnected }
        return try await UniFi(key: Keychain.read(), pauseZones: pauseZones)
            .familyPauseState(connection: connection, targets: targets)
    }

    func setFamilyPause(_ enabled: Bool) async throws -> (confirmed: Int, failures: [String]) {
        let targets = profilesWithLinkedDevices
        guard !targets.isEmpty else { return (0, []) }
        if demo {
            profiles = profiles.map { profile in
                var updated = profile
                if !updated.devices.isEmpty { updated.demoPaused = enabled }
                return updated
            }
            return (targets.count, [])
        }

        guard let connection else { throw PauseFailure.notConnected }
        guard pauseUpdates.isEmpty, !householdSyncing else { throw FamilySharingFailure.busy }
        let api = try UniFi(key: Keychain.read(), pauseZones: pauseZones)
        let membership = householdMembership
        let allowCreate = managesHouseholdDevices
        let targetIDs = Set(targets.map(\.id))
        pauseUpdates = targetIDs
        defer { pauseUpdates.subtract(targetIDs) }

        func connectionIsCurrent() -> Bool {
            !demo && self.connection?.matchesSite(connection) == true && householdMembership == membership
        }

        var confirmed = 0
        var failures: [String] = []
        for profile in targets {
            guard connectionIsCurrent() else { break }
            do {
                let paused = try await api.setPause(
                    enabled, connection: connection, profileID: profile.id, profileName: profile.name,
                    devices: devicesWithCurrentAddresses(profile.devices), allowCreate: allowCreate,
                    verifyDeviceTargets: enabled
                )
                if connectionIsCurrent() { rememberPause(paused, for: profile.id) }
                confirmed += 1
            } catch {
                DiagnosticsLog.shared.record(enabled ? .blockAll : .unblockAll, error: error)
                failures.append("\(profile.name) · \(error.localizedDescription)")
            }
        }
        if !connectionIsCurrent() {
            failures.append("The UniFi connection changed. Try again on the Family dashboard.")
        }
        return (confirmed, failures)
    }

    func deleteProfile(_ profile: Profile) async throws {
        guard managesHouseholdDevices else { throw FamilySharingFailure.ownerRequired }
        let scope = profileKey
        let wasDemo = demo
        if let connection, !wasDemo {
            guard pauseUpdates.insert(profile.id).inserted else { throw PauseFailure.updateInProgress }
            defer { pauseUpdates.remove(profile.id) }
            try await UniFi(key: Keychain.read()).deletePauseRule(connection: connection, profileID: profile.id)
        }
        guard profileKey == scope, demo == wasDemo else { return }
        pauseConfirmations[scope]?[profile.id] = nil
        profiles.removeAll { $0.id == profile.id }
    }

    func disconnect() throws {
        try Keychain.remove()
        pauseConfirmations = [:]
        trafficCache = nil
        connection = nil
        defaults.removeObject(forKey: "connection")
        clients = []
        clientsRefreshedAt = nil
        loadProfiles()
    }

    func startDemo() {
        demo = true
        deviceNames = [:]
        clients = [
            Client(id: "demo-1", name: "Maya’s iPhone", macAddress: nil, ipAddress: nil),
            Client(id: "demo-2", name: "School laptop", macAddress: nil, ipAddress: nil),
            Client(id: "demo-3", name: "Games console", macAddress: nil, ipAddress: nil)
        ]
        profiles = [
            Profile(name: "Maya", devices: Array(clients.prefix(2)), avatar: .fox, backgroundPreset: .rainbow),
            Profile(name: "Leo", devices: Array(clients.suffix(1)), demoPaused: true,
                    avatar: .robot, backgroundPreset: .arcade)
        ]
    }

    func endDemo() {
        demoAppBlocks = [:]
        demo = false
        clients = []
        clientsRefreshedAt = nil
        loadProfiles()
    }
}

private struct ShowsPhoneBackButton: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct RootView: View {
    private enum Page { case family, activity }
    @Bindable var store: FamilyStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("welcomeSetupStep") private var welcomeStep: WelcomeStep = .newInstall
    @State private var invitations = HouseholdInvitations.shared
    @State private var setup = false
    @State private var error: String?
    @State private var page = Page.family
    @State private var showsPhoneBack = false
    @State private var returnToFamily = 0

    var body: some View {
        @Bindable var invitations = invitations
        Group {
            if welcomeStep == .complete || (welcomeStep == .newInstall && store.connection != nil) {
                mainTabs
            } else {
                WelcomeSetup(store: store, step: $welcomeStep)
            }
        }
        .sheet(item: $invitations.pending) { invite in
            NavigationStack {
                FamilySharingView(store: store, invitation: invite.metadata) {
                    welcomeStep = .complete
                    invitations.pending = nil
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { invitations.pending = nil }
                    }
                }
            }
        }
        .task(id: scenePhase == .active && store.connection != nil && !store.demo ? store.householdMembership : nil) {
            guard scenePhase == .active, store.householdMembership != nil, store.connection != nil, !store.demo else { return }
            while !Task.isCancelled {
                await store.syncHousehold()
                do { try await Task.sleep(for: .seconds(store.householdPollDelay)) } catch { break }
            }
        }
    }

    private var mainTabs: some View {
        TabView(selection: $page) {
            Tab("Family", systemImage: "person.2", value: Page.family) {
                FamilyView(store: store, refresh: refreshDevices, returnToFamily: returnToFamily,
                           isActive: page == .family) { setup = true }
            }
            Tab("Activity", systemImage: "chart.bar.xaxis", value: Page.activity) {
                ActivityView(store: store, isActive: page == .activity)
            }
        }
        .onPreferenceChange(ShowsPhoneBackButton.self) { showsPhoneBack = $0 }
        .overlay(alignment: .bottomLeading) {
            if page == .family && showsPhoneBack {
                phoneBackButton
                    .padding(.leading, 16)
            }
        }
        .sheet(isPresented: $setup) { SetupView(store: store) }
        .task(id: store.connection.map { [$0.consoleID, $0.site.id] + ($0.networkScope?.selectedIDs.sorted() ?? []) }) {
            await refreshDevices()
        }
        .alert("UniFi connection", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    @ViewBuilder
    private var phoneBackButton: some View {
        let button = Button {
            returnToFamily += 1
        } label: {
            Label("Back to Family", systemImage: "chevron.backward")
                .labelStyle(.iconOnly)
                .font(.headline)
                .foregroundStyle(.primary)
                .frame(width: 54, height: 54)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        if #available(iOS 26, *) {
            button
                .glassEffect(.regular.interactive(), in: .circle)
                .offset(y: 10)
        } else {
            button
                .background(.regularMaterial, in: Circle())
                .padding(.bottom, 54)
        }
    }

    private func refreshDevices() async {
        do { try await store.refresh() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

}

struct FamilyView: View {
    @Bindable var store: FamilyStore
    let refresh: @MainActor () async -> Void
    let returnToFamily: Int
    let isActive: Bool
    let connect: () -> Void
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.appTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    private enum Destination: Hashable {
        case profile(UUID)
        case restore
    }

    private struct FamilyPauseMonitor: Equatable {
        let consoleID: String
        let siteID: String
        let householdZone: String?
        let targets: [UUID: Set<String>]
        let retry: Int
    }

    @State private var selection: Destination?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var hasHinge = false
    @State private var adding = false
    @State private var createdProfileID: UUID?
    @State private var devicesToLink: Set<String> = []
    @State private var showingSettings = false
    @State private var name = ""
    @State private var familyPauseCommand: Bool?
    @State private var familyPauseSnapshot: (monitor: FamilyPauseMonitor, state: FamilyPauseState)?
    @State private var familyPauseStatusUnavailable = false
    @State private var familyPauseRetry = 0
    @State private var familyPauseError: (title: String, message: String)?

    @ViewBuilder var body: some View {
        if #available(iOS 27.1, *) {
            familyContent.onHingeChange { _, context in
                hasHinge = context.hinge != nil
            }
        } else {
            familyContent
        }
    }

    private var familyContent: some View {
        let monitor = familyPauseMonitor
        return GeometryReader { geometry in
            let frame = geometry.frame(in: .global)
            let insets = geometry.safeAreaInsets
            let viewport = CGRect(x: frame.minX - insets.leading, y: frame.minY - insets.top,
                                  width: frame.width + insets.leading + insets.trailing,
                                  height: frame.height + insets.top + insets.bottom)
            if let hinge = bookDivider(in: geometry) {
                familyBook(viewport: viewport, width: geometry.size.width, hinge: hinge)
            } else {
                familySplit(viewport: viewport)
            }
        }
        .onChange(of: selection) { _, destination in
            guard destination != nil else { return }
            // The Duo uses regular width in both book and fully open poses.
            if width == .regular {
                columnVisibility = .all
            } else {
                compactColumn = .detail
            }
        }
        .onChange(of: width) { _, newWidth in
            if newWidth == .regular {
                columnVisibility = .all
            } else {
                compactColumn = selection == nil ? .sidebar : .detail
            }
        }
        .onChange(of: compactColumn) { _, column in
            if width != .regular && column == .sidebar { selection = nil }
        }
        .onChange(of: returnToFamily) { showFamilyHome() }
        .onChange(of: store.profiles.map(\.id)) { _, ids in
            if case .profile(let id) = selection, !ids.contains(id) {
                selection = nil
                compactColumn = .sidebar
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsMenu(store: store) { EmptyView() }
        }
        .sheet(isPresented: $adding, onDismiss: openCreatedProfile) { addProfileSheet }
        .task(id: monitor) { await monitorFamilyPause(monitor) }
        .alert(familyPauseError?.title ?? "Internet pause", isPresented: Binding(
            get: { familyPauseError != nil }, set: { if !$0 { familyPauseError = nil } }
        ), presenting: familyPauseError) { _ in
            Button("OK", role: .cancel) {}
        } message: { result in
            Text(result.message)
        }
    }

    private func bookDivider(in geometry: GeometryProxy) -> CGRect? {
        guard #available(iOS 27.1, *), width == .regular else { return nil }
        return geometry.reservedRegions(kind: .division).map(\.frame).first { frame in
            frame.height > frame.width && frame.minX > 0 && frame.maxX < geometry.size.width
        }
    }

    private func familyBook(viewport: CGRect, width: CGFloat, hinge: CGRect) -> some View {
        HStack(spacing: hinge.width) {
            NavigationStack {
                familySidebar(viewport: viewport, bookMode: true)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .frame(width: hinge.minX)

            familyDetail(viewport: viewport)
                .frame(width: width - hinge.maxX)
        }
        .background { FamilyPaneBackground(viewport: viewport) }
    }

    private func familySplit(viewport: CGRect) -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            familySidebar(viewport: viewport)
                .containerBackground(for: .navigationSplitView) { FamilyBackground() }
                .navigationSplitViewColumnWidth(min: 200, ideal: 248, max: 300)
        } detail: {
            familyDetail(viewport: viewport)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func familySidebar(viewport: CGRect, bookMode: Bool = false) -> some View {
        List(selection: $selection) { familyRows(bookMode: bookMode) }
            .modifier(FamilyListHeader(showSettings: width != .regular) {
                showingSettings = true
            })
            .background { FamilyPaneBackground(viewport: viewport) }
            .containerBackground(.clear, for: .navigation)
            .refreshable { await refresh() }
    }

    private func familyDetail(viewport: CGRect) -> some View {
        NavigationStack {
            Group {
                switch selection {
                case .profile(let id):
                    profileDetail(id)
                case .restore:
                    CloudBackupView(store: store)
                case nil:
                    familyOverview
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .background { FamilyPaneBackground(viewport: viewport) }
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                if showsDetailSettings {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                    }
                }
            }
        }
        .id(selection)
    }

    private var showsDetailSettings: Bool {
        guard width == .regular else { return false }
        return !isProfileSelected
    }

    private var isProfileSelected: Bool {
        if case .profile = selection { return true }
        return false
    }

    private func showFamilyHome() {
        selection = nil
        compactColumn = .sidebar
        if width == .regular { columnVisibility = .all }
    }

    private var networkStatus: (title: String, symbol: String) {
        if store.demo { return ("Demo mode", "sparkles") }
        if store.connection != nil { return ("UniFi linked", "wifi") }
        return ("No console linked", "wifi.slash")
    }

    private var familyOverview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                FamilyHero(status: networkStatus.title, symbol: networkStatus.symbol,
                           connection: store.demo ? nil : store.connection)
                Text(store.profiles.isEmpty ? "Add your first child profile" : "Choose a child")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if store.profiles.isEmpty {
                    Text("Link their devices to keep internet controls in one place.")
                        .foregroundStyle(.secondary)
                    Button("Add child", systemImage: "plus", action: beginAdding)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!store.managesHouseholdDevices)
                } else {
                    Text("Open a profile to see its linked devices and manage internet access.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(26)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private func familyRows(bookMode: Bool) -> some View {
        if width != .regular || isProfileSelected {
            Section {
                FamilyHero(status: networkStatus.title, symbol: networkStatus.symbol,
                           connection: store.demo ? nil : store.connection,
                           compact: width == .regular, showsArtwork: width != .regular || bookMode)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
            }
        }
        Section {
            if store.demo && width == .regular {
                Label("Demo mode", systemImage: "sparkles").foregroundStyle(theme.accent)
            } else if !store.demo && store.connection == nil {
                Button("Connect UniFi", systemImage: "wifi", action: connect)
                    .fontWeight(.semibold)
                if bookMode {
                    Button("Restore from iCloud", systemImage: "icloud.and.arrow.down") { selection = .restore }
                } else {
                    NavigationLink(value: Destination.restore) {
                        Label("Restore from iCloud", systemImage: "icloud.and.arrow.down")
                    }
                }
                Button("Try demo", systemImage: "play.circle") { store.startDemo() }
            }
        }
        if (store.demo || store.connection != nil), !store.profilesWithLinkedDevices.isEmpty {
            Section {
                familyPauseControl
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        Section {
            if store.profiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No child profiles yet").font(.headline)
                    Text("Add a child to start linking their devices.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else {
                profileGrid
                    .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        } header: {
            HStack {
                Text("Child profiles")
                    .font(.subheadline.weight(.semibold))
                    .textCase(nil)
                Spacer()
                Button("Add child", systemImage: "plus", action: beginAdding)
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 44, height: 44)
                    .background(theme.accent.opacity(0.13), in: Circle())
                    .disabled(!store.managesHouseholdDevices)
            }
        }
    }

    private var familyPauseMonitor: FamilyPauseMonitor? {
        guard isActive, scenePhase == .active, selection == nil || width == .regular,
              !store.demo, let connection = store.connection,
              familyPauseCommand == nil, store.pauseUpdates.isEmpty else { return nil }
        let targets = store.familyPauseTargets
        guard !targets.isEmpty else { return nil }
        return FamilyPauseMonitor(consoleID: connection.consoleID, siteID: connection.site.id,
                                  householdZone: store.householdMembership?.zone, targets: targets,
                                  retry: familyPauseRetry)
    }

    private var familyPauseState: FamilyPauseState? {
        if store.demo { return store.demoFamilyPauseState }
        guard let familyPauseSnapshot, familyPauseSnapshot.monitor == familyPauseMonitor else { return nil }
        return familyPauseSnapshot.state
    }

    private var familyPauseControl: some View {
        let state = familyPauseState
        let shouldBlock = state != .blocked
        return VStack(spacing: 8) {
            Button {
                if state != nil {
                    changeFamilyPause(to: shouldBlock)
                } else {
                    familyPauseStatusUnavailable = false
                    familyPauseRetry += 1
                }
            } label: {
                Group {
                    if let familyPauseCommand {
                        ProgressView(familyPauseCommand ? "Blocking internet…" : "Unblocking internet…")
                    } else if state != nil {
                        Label(shouldBlock ? "Block all" : "Unblock all",
                              systemImage: shouldBlock ? "pause.fill" : "play.fill")
                    } else if familyPauseStatusUnavailable {
                        Label("Check UniFi status", systemImage: "arrow.clockwise")
                    } else {
                        ProgressView("Checking UniFi…")
                    }
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(familyPauseCommand != nil || !store.pauseUpdates.isEmpty
                      || (state == nil && !familyPauseStatusUnavailable))

            if state == .mixed {
                Button("Unblock all", systemImage: "play.fill") { changeFamilyPause(to: false) }
                    .buttonStyle(.bordered)
                    .disabled(familyPauseCommand != nil || !store.pauseUpdates.isEmpty)
            }

            VStack(spacing: 4) {
                Text("Only affects internet access for devices linked to child profiles.")
                if familyPauseStatusUnavailable && state == nil {
                    Text("UniFi status is unavailable. Try again.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func monitorFamilyPause(_ monitor: FamilyPauseMonitor?) async {
        guard monitor == familyPauseMonitor else { return }
        if familyPauseSnapshot?.monitor != monitor { familyPauseSnapshot = nil }
        familyPauseStatusUnavailable = false
        guard let monitor else { return }
        while !Task.isCancelled {
            do {
                let state = try await store.readFamilyPauseState(targets: monitor.targets)
                try Task.checkCancellation()
                guard monitor == familyPauseMonitor else { return }
                familyPauseSnapshot = (monitor, state)
                familyPauseStatusUnavailable = false
            } catch {
                guard !Task.isCancelled, monitor == familyPauseMonitor else { return }
                familyPauseSnapshot = nil
                if !familyPauseStatusUnavailable {
                    DiagnosticsLog.shared.record(.pauseStatus, error: error)
                }
                familyPauseStatusUnavailable = true
            }
            do {
                try await Task.sleep(for: .seconds(familyPauseStatusUnavailable ? 30 : 15))
            } catch { return }
        }
    }

    private func changeFamilyPause(to enabled: Bool) {
        guard familyPauseCommand == nil else { return }
        let monitor = familyPauseMonitor
        familyPauseSnapshot = nil
        familyPauseStatusUnavailable = false
        familyPauseCommand = enabled
        Task { await applyFamilyPause(enabled, monitor: monitor) }
    }

    private func applyFamilyPause(_ enabled: Bool, monitor: FamilyPauseMonitor?) async {
        var confirmedState: FamilyPauseState?
        defer {
            familyPauseCommand = nil
            if let monitor, let confirmedState, monitor == familyPauseMonitor {
                familyPauseSnapshot = (monitor, confirmedState)
            }
        }
        let failureTitle = enabled ? "Block all incomplete" : "Unblock all incomplete"
        do {
            let result = try await store.setFamilyPause(enabled)
            if result.failures.isEmpty {
                if result.confirmed == monitor?.targets.count {
                    confirmedState = enabled ? .blocked : .unblocked
                }
                return
            }
            let profiles = result.confirmed == 1 ? "1 child profile" : "\(result.confirmed) child profiles"
            let summary = enabled ? "Pause confirmed for \(profiles)." : "Unblock confirmed for \(profiles)."
            familyPauseError = (failureTitle, ([summary] + result.failures).joined(separator: "\n\n"))
        } catch {
            familyPauseError = (failureTitle, error.localizedDescription)
        }
    }

    private var profileGrid: some View {
        let connectedIDs = Set(store.visibleClients.map(\.id))
        let minimumWidth: CGFloat = dynamicTypeSize.isAccessibilitySize ? 175 : (width == .regular ? 86 : 130)
        return ProfileTileLayout(minimumWidth: minimumWidth) {
            ForEach(store.profiles) { profile in
                let selected = selection == .profile(profile.id)
                let status = deviceStatus(for: profile, connectedIDs: connectedIDs)
                Button {
                    selection = .profile(profile.id)
                } label: {
                    profileTile(profile, status: status, selected: selected)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(profile.name)
                .accessibilityValue(store.demo && profile.demoPaused ? "\(status.title), internet paused in demo" : status.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .id(minimumWidth)
        .animation(nil, value: minimumWidth)
    }

    private func deviceStatus(for profile: Profile, connectedIDs: Set<String>) -> (title: String, color: Color) {
        let devices = store.visibleLinkedDevices(for: profile)
        if devices.isEmpty { return ("No devices", .secondary) }
        if devices.contains(where: { connectedIDs.contains($0.id) }) { return ("Online", .green) }
        if store.clientsRefreshedAt != nil || store.demo { return ("Offline", .secondary) }
        return ("Not checked", .secondary)
    }

    private func profileTile(_ profile: Profile, status: (title: String, color: Color), selected: Bool) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background {
                ProfileBackdrop(preset: profile.backgroundPreset, photo: profile.backgroundPhoto)
            }
            .overlay {
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        VStack(spacing: 5) {
                            ProfileAvatar(profile: profile, size: min(96, geometry.size.width * 0.52))
                                .background(.regularMaterial, in: Circle())
                            Text(profile.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .padding(.horizontal, 7)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .padding(.horizontal, 5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        HStack(spacing: 5) {
                            Circle()
                                .fill(status.color)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text(status.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                        .background(.thickMaterial)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if store.demo && profile.demoPaused {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(4)
                        .background(.regularMaterial, in: Circle())
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(theme.accent.opacity(selected ? 0.85 : 0.22), lineWidth: selected ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder
    private func profileDetail(_ id: UUID) -> some View {
        if let profile = store.profiles.first(where: { $0.id == id }) {
            ProfileView(profile: Binding(
                get: { store.profiles.first(where: { $0.id == id }) ?? profile },
                set: { updated in
                    guard let index = store.profiles.firstIndex(where: { $0.id == id }) else { return }
                    store.profiles[index] = updated
                }
            ), store: store, wideLayout: width == .regular,
                usesToolbarBack: hasHinge || width == .regular, backToFamily: showFamilyHome)
        } else {
            ContentUnavailableView("Profile unavailable", systemImage: "person.crop.circle.badge.questionmark")
        }
    }

    private var availableDevices: [Client] {
        let assignedIDs = Set(store.profiles.flatMap { $0.devices.map(\.id) })
        return store.visibleClients.filter { !assignedIDs.contains($0.id) }
    }

    private var addProfileSheet: some View {
        NavigationStack {
            Form {
                Section("Profile") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                }
                if store.connection != nil && !store.demo {
                    Section {
                        if availableDevices.isEmpty {
                            Text("No unassigned connected devices").foregroundStyle(.secondary)
                        }
                        ForEach(availableDevices) { device in
                            Toggle(isOn: Binding(
                                get: { devicesToLink.contains(device.id) },
                                set: { linked in
                                    if linked { devicesToLink.insert(device.id) }
                                    else { devicesToLink.remove(device.id) }
                                }
                            )) {
                                Label {
                                    Text(store.displayName(for: device))
                                } icon: {
                                    DeviceArtworkIcon(device: device, store: store)
                                }
                            }
                        }
                    } header: {
                        Text("Link devices")
                    } footer: {
                        Text("UniFam prepares a pause rule when you create the profile with linked devices. You can also link devices later.")
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Add child")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { adding = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: createProfile)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func beginAdding() {
        guard store.managesHouseholdDevices else { return }
        name = ""
        devicesToLink = []
        adding = true
    }

    private func createProfile() {
        guard store.managesHouseholdDevices else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let linked = availableDevices.filter { devicesToLink.contains($0.id) }
        let profile = Profile(name: trimmed, devices: linked)
        store.profiles.append(profile)
        createdProfileID = profile.id
        adding = false
    }

    private func openCreatedProfile() {
        guard let id = createdProfileID else { return }
        createdProfileID = nil
        selection = .profile(id)
    }
}


private struct NetworkNameButton: View {
    let name: String
    let store: FamilyStore
    @State private var renaming = false
    @State private var draftName = ""

    var body: some View {
        Button {
            draftName = name
            renaming = true
        } label: {
            HStack {
                Label(name, systemImage: "wifi")
                Spacer()
                Image(systemName: "pencil")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Edit the network name shown in UniFam")
        .alert("Rename network", isPresented: $renaming) {
            TextField("Network name", text: $draftName)
                .textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) {}
            Button("Save") { store.renameNetwork(to: draftName) }
        } message: {
            Text("This name is used in UniFam. Clear the field to use the name from UniFi.")
        }
    }
}

private struct FamilyHero: View {
    let status: String
    let symbol: String
    let connection: Connection?
    var compact = false
    var showsArtwork = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var samples: [TrafficReading] = []
    @State private var unavailable = false
    @State private var waitingForRateLimit = false
    @State private var samplesSite: String?

    private let retryInterval: Duration = .seconds(45)
    private let downloadColor = Color(red: 0.62, green: 0.83, blue: 1)
    private let uploadColor = Color(red: 0.88, green: 0.71, blue: 1)

    private var siteID: String? { connection.map { "\($0.consoleID)/\($0.site.id)" } }
    private var pollingID: String? { scenePhase == .active ? siteID : nil }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Home Internet").font(compact ? .subheadline.weight(.semibold) : .headline)
                if samplesSite == siteID, let latest = samples.last {
                    TrafficHistoryView(samples: samples, downloadColor: downloadColor, uploadColor: uploadColor, compact: compact)
                    if unavailable || scenePhase != .active {
                        Text("Last reading \(latest.sampledAt, format: .relative(presentation: .named))")
                            .font(.caption2)
                            .foregroundStyle(downloadColor)
                    }
                } else {
                    Label(connection != nil
                          ? (waitingForRateLimit ? "Waiting to retry…" :
                                unavailable ? "Live usage unavailable" : "Checking gateway traffic…")
                          : status, systemImage: connection != nil ? "waveform.path" : symbol)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(downloadColor)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsArtwork && !dynamicTypeSize.isAccessibilitySize {
                Color.clear
                    .frame(width: compact ? 65 : (connection == nil ? 118 : 89),
                           height: compact ? 76 : (connection == nil ? 92 : 108))
                    .overlay {
                        Image("SetupWelcome").resizable().scaledToFill()
                    }
                    .clipped()
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(red: 0.14, green: 0.20, blue: 0.40),
                                    Color(red: 0.07, green: 0.10, blue: 0.21)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.16))
                .allowsHitTesting(false)
        }
        .task(id: pollingID) { await monitorTraffic() }
    }

    private func monitorTraffic() async {
        guard let pollingID, let connection else { return }
        if samplesSite != pollingID {
            samples = []
            unavailable = false
            waitingForRateLimit = false
            samplesSite = pollingID
        }
        guard let key = try? Keychain.read() else {
            unavailable = true
            return
        }
        let api = UniFi(key: key)
        var gatewayID: UUID?
        while !Task.isCancelled {
            var retryDelay = retryInterval
            let reading: TrafficReading?
            do {
                if gatewayID == nil { gatewayID = try await api.gatewayDeviceID(connection: connection) }
                if let gatewayID {
                    reading = try await api.gatewayTraffic(connection: connection, deviceID: gatewayID)
                } else {
                    reading = nil
                }
                waitingForRateLimit = false
            } catch UniFi.Failure.response(429) {
                if !Task.isCancelled { waitingForRateLimit = true }
                retryDelay = .seconds(8)
                reading = nil
            } catch {
                gatewayID = nil
                reading = nil
            }
            guard !Task.isCancelled, self.pollingID == pollingID else { break }
            if let reading {
                unavailable = false
                samples = reading.appending(to: samples)
            } else {
                unavailable = true
            }
            do {
                try await Task.sleep(for: unavailable ? retryDelay : .seconds(8))
            } catch { break }
        }
    }
}

private struct ProfileTileLayout: Layout {
    let minimumWidth: CGFloat
    private let maximumWidth: CGFloat = 220
    private let spacing: CGFloat = 12

    private func metrics(width: CGFloat, count: Int) -> (columns: Int, side: CGFloat) {
        let columns = max(1, min(count, Int((width + spacing) / (minimumWidth + spacing))))
        let gapWidth = CGFloat(columns - 1) * spacing
        return (columns, min(maximumWidth, max(0, (width - gapWidth) / CGFloat(columns))))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? maximumWidth
        guard !subviews.isEmpty else { return CGSize(width: width, height: 0) }
        let tiles = metrics(width: width, count: subviews.count)
        let rows = (subviews.count + tiles.columns - 1) / tiles.columns
        return CGSize(width: width, height: CGFloat(rows) * tiles.side + CGFloat(rows - 1) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Use the current container width even when the list is moving between Duo displays.
        let tiles = metrics(width: bounds.width, count: subviews.count)
        let stride = tiles.side + spacing
        let square = ProposedViewSize(width: tiles.side, height: tiles.side)
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + CGFloat(index % tiles.columns) * stride,
                                      y: bounds.minY + CGFloat(index / tiles.columns) * stride),
                          anchor: .topLeading, proposal: square)
        }
    }
}

private struct FamilyPaneBackground: View {
    let viewport: CGRect

    var body: some View {
        GeometryReader { pane in
            let frame = pane.frame(in: .global)
            // Native sidebar material can obscure the container background. Draw the same viewport
            // in each pane, offset by its window position, to keep the pattern continuous.
            FamilyBackground()
                .frame(width: viewport.width, height: viewport.height)
                .offset(x: viewport.minX - frame.minX, y: viewport.minY - frame.minY)
        }
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct FamilyBackground: View {
    @Environment(\.appTheme) private var theme

    var body: some View {
        LinearGradient(colors: [theme.accent.opacity(0.17), .clear],
                       startPoint: .topLeading, endPoint: .bottom)
            .background(theme.background)
            .overlay { UniFamWatermark() }
    }
}

private struct FamilyListHeader: ViewModifier {
    let showSettings: Bool
    let openSettings: () -> Void

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .navigationTitle("Family")
            .toolbar {
                if showSettings {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Settings", systemImage: "gearshape", action: openSettings)
                    }
                }
            }
    }
}

private struct SettingsMenu<ProfileOptions: View>: View {
    let store: FamilyStore
    @ViewBuilder let profileOptions: () -> ProfileOptions
    @AppStorage("welcomeSetupStep") private var welcomeStep: WelcomeStep = .newInstall
    @AppStorage(AppTheme.preferenceKey) private var theme = AppTheme.defaultPreference
    @Environment(\.dismiss) private var dismiss
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                profileOptions()
                Section {
                    Button("Welcome & setup", systemImage: "sparkles", action: returnToWelcome)
                }
                Section("Appearance") {
                    NavigationLink {
                        ThemeSettingsView(theme: $theme)
                    } label: {
                        Label(theme.title, systemImage: theme.symbol)
                    }
                    .accessibilityLabel("Theme, \(theme.title)")
                }
                if !store.demo {
                    Section("Backup and restore") {
                        NavigationLink {
                            FamilySharingView(store: store)
                        } label: {
                            Label("Family sharing", systemImage: "person.2")
                        }
                        NavigationLink {
                            CloudBackupView(store: store)
                        } label: {
                            Label("iCloud backup", systemImage: "icloud")
                        }
                    }
                }
                Section("Home network") {
                    if store.demo {
                        Button("Exit demo", action: returnToWelcome)
                    } else if let networkName = store.networkDisplayName {
                        if let hardware = store.connection?.hardware {
                            ConsoleArtworkCard(hardware: hardware)
                        }
                        NetworkNameButton(name: networkName, store: store)
                        if let site = store.connection {
                            NavigationLink {
                                NetworkSelectionView(
                                    initial: site.networkScope,
                                    completionTitle: "Save",
                                    load: { try await store.loadNetworks(for: site) },
                                    save: { try store.saveNetworkScope($0, for: site) }
                                )
                            } label: {
                                LabeledContent("Device networks", value: site.networkScope.map {
                                    "\($0.selectedIDs.count) selected"
                                } ?? "All networks")
                            }
                            .disabled(!store.managesHouseholdDevices)
                        }
                        Button("Refresh connected devices") {
                            Task {
                                do { try await store.refresh() }
                                catch { self.error = error.localizedDescription }
                            }
                        }
                        Button("Disconnect UniFi", role: .destructive) {
                            do {
                                try store.disconnect()
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    } else {
                        Button("Connect UniFi") { connecting = true }
                        Button("Try demo") {
                            store.startDemo()
                            dismiss()
                        }
                    }
                }
                Section("Support") {
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Label("Diagnostics", systemImage: "list.bullet.rectangle")
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $connecting) { SetupView(store: store) }
            .alert("UniFi connection", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func returnToWelcome() {
        dismiss()
        welcomeStep = .welcome
        if store.demo { store.endDemo() }
    }
}

struct ProfileView: View {
    @Binding var profile: Profile
    let store: FamilyStore
    let wideLayout: Bool
    let usesToolbarBack: Bool
    let backToFamily: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingSettings = false
    @State private var confirmingDeletion = false
    @State private var deletingProfile = false
    @State private var deletionError: String?
    @State private var pauseStatusIssue: String?
    @State private var checkingPause = false
    @State private var pauseCommand: Bool?
    @State private var pauseCommandVersion = 0
    @State private var pauseStatusPollDelay = 8
    @State private var pauseError: String?
    @State private var choosingDevices = false
    @State private var choosingDevicesFromSettings = false
    @State private var renaming = false
    @State private var draftName = ""
    @State private var editingAvatar = false
    @State private var editingBackground = false
    @State private var presentedDevice: Client?
    @State private var profileOnScreen = false

    var body: some View {
        Form {
            Section {
                profileCard
                    .padding(.horizontal, 5)
                    .padding(.bottom, 11)
            } footer: {
                Text(store.demo ? "Demo mode" : pauseStatus)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            Section {
                NavigationLink {
                    ProfileHistoryView(profileID: profile.id, store: store)
                } label: {
                    Label("Activity history", systemImage: "chart.bar.xaxis")
                }
            }
            Section("Controls") {
                NavigationLink {
                    WeeklyScheduleView(days: Binding(
                        get: { profile.schedule }, set: { profile.dailyWindows = $0 }
                    ))
                } label: {
                    Label("Internet schedule", systemImage: "calendar")
                }
                NavigationLink {
                    RestrictionsView(settings: Binding(
                        get: { profile.restrictions ?? RestrictionSettings() },
                        set: { profile.restrictions = $0 }
                    ), deviceIDs: Set(visibleLinkedDevices.map(\.id)), store: store)
                } label: {
                    Label("Content and apps", systemImage: "shield")
                }
            }
            Section {
                ForEach(visibleLinkedDevices) { device in
                    Button {
                        presentedDevice = device
                    } label: {
                        Label {
                            Text(store.displayName(for: device))
                        } icon: {
                            DeviceArtworkIcon(device: device, store: store)
                        }
                    }
                }
                if visibleLinkedDevices.isEmpty {
                    Text("No linked devices").foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Linked devices")
                    Spacer()
                    Button("Add linked devices", systemImage: "plus") { choosingDevices = true }
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .disabled(!canEditLinkedDevices)
                }
            } footer: {
                if !store.demo && livePaused == true {
                    Text("Resume internet before editing linked devices.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!wideLayout)
        .preference(key: ShowsPhoneBackButton.self, value: !usesToolbarBack && profileOnScreen)
        .onAppear { profileOnScreen = true }
        .onDisappear { profileOnScreen = false }
        .toolbar {
            if #available(iOS 27, *), usesToolbarBack {
                ToolbarItem(placement: .topBarPinnedTrailing) { profileSettingsButton }
            } else {
                ToolbarItem(placement: .topBarTrailing) { profileSettingsButton }
            }
            if usesToolbarBack {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Back to Family", systemImage: "chevron.backward", action: backToFamily)
                }
            }
        }
        .task(id: pauseMonitorID) {
            guard pauseMonitorID != nil else { return }
            await refreshPauseState()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(pauseStatusPollDelay)) } catch { return }
                await refreshPauseState(showProgress: false)
            }
        }
        .alert("Internet pause", isPresented: Binding(
            get: { pauseError != nil }, set: { if !$0 { pauseError = nil } }
        )) {
            Button("OK", role: .cancel) { pauseError = nil }
        } message: {
            Text(pauseError ?? "")
        }
        .sheet(isPresented: $showingSettings) { profileSettings }
        .sheet(isPresented: $choosingDevices, onDismiss: refreshPauseSetup) {
            devicePicker(isPresented: $choosingDevices)
        }
        .sheet(item: $presentedDevice) { device in
            DeviceDetailView(device: device, store: store)
        }
    }

    private var profileSettingsButton: some View {
        Button("Settings", systemImage: "gearshape") { showingSettings = true }
    }

    private var visibleLinkedDevices: [Client] { store.visibleLinkedDevices(for: profile) }

    private var pauseMonitorID: [String]? {
        guard scenePhase == .active, !store.demo, let connection = store.connection else { return nil }
        return [connection.consoleID, connection.site.id, profile.id.uuidString, store.householdMembership?.zone ?? ""]
            + (connection.networkScope?.selectedIDs.sorted() ?? [])
    }

    private var canEditLinkedDevices: Bool {
        store.managesHouseholdDevices && (store.demo || (livePaused != true && !store.pauseUpdates.contains(profile.id)))
    }

    private var livePaused: Bool? { store.lastConfirmedPause(for: profile.id)?.enabled }

    private var isPaused: Bool { store.demo ? profile.demoPaused : livePaused == true }

    private var pauseIcon: String {
        if !store.demo && livePaused == nil { return "arrow.clockwise" }
        return isPaused ? "play.fill" : "pause.fill"
    }

    private var pauseTitle: String {
        if let pauseCommand { return pauseCommand ? "Pausing internet…" : "Resuming internet…" }
        if checkingPause || store.pauseUpdates.contains(profile.id) { return "Checking UniFi…" }
        if !store.demo && livePaused != true && visibleLinkedDevices.isEmpty { return "Link a device to pause" }
        if !store.demo && livePaused == nil { return "Check pause status" }
        return isPaused ? "Resume internet" : "Pause internet"
    }

    private var pauseStatus: String {
        if store.demo { return profile.demoPaused ? "Paused in demo" : "Active in demo" }
        if pauseCommand != nil { return "Waiting for UniFi to confirm…" }
        if checkingPause || store.pauseUpdates.contains(profile.id) { return "Checking the pause rule on UniFi…" }
        if let pauseStatusIssue {
            if let livePaused {
                return "Last confirmed: \(livePaused ? "paused" : "active"). \(pauseStatusIssue)"
            }
            return pauseStatusIssue
        }
        if isPaused { return "Internet pause enabled on UniFi. Local traffic can still appear." }
        if visibleLinkedDevices.isEmpty { return "Add a linked device to set up internet pause." }
        if livePaused == nil { return "Check the current pause status on UniFi." }
        return "Ready to pause"
    }

    private func refreshPauseState(preparing: Bool = false, showProgress: Bool = true) async {
        guard let monitor = pauseMonitorID, !checkingPause, !store.pauseUpdates.contains(profile.id) else { return }
        let version = pauseCommandVersion
        let lastConfirmation = store.lastConfirmedPause(for: profile.id)?.date
        if showProgress { checkingPause = true }
        defer { if showProgress { checkingPause = false } }
        do {
            let status = try await (preparing ? store.preparePause(for: profile)
                : store.pauseIsEnabled(for: profile, polling: !showProgress, prepareIfMissing: showProgress))
            try Task.checkCancellation()
            guard monitor == pauseMonitorID, version == pauseCommandVersion,
                  !store.pauseUpdates.contains(profile.id),
                  lastConfirmation == store.lastConfirmedPause(for: profile.id)?.date else { return }
            store.rememberPause(status, for: profile.id)
            pauseStatusIssue = nil
            pauseStatusPollDelay = store.householdMembership == nil ? 30 : 15
        } catch {
            guard !Task.isCancelled, monitor == pauseMonitorID, version == pauseCommandVersion,
                  !store.pauseUpdates.contains(profile.id),
                  lastConfirmation == store.lastConfirmedPause(for: profile.id)?.date else { return }
            reportPauseStatusIssue(error)
        }
    }

    private func reportPauseStatusIssue(_ error: Error) {
        let message: String
        if case UniFi.Failure.response(429) = error {
            message = "UniFi is rate limiting status checks. Retrying automatically."
            pauseStatusPollDelay = 30
        } else {
            message = error.localizedDescription
            pauseStatusPollDelay = 30
        }
        if pauseStatusIssue != message { DiagnosticsLog.shared.record(.pauseStatus, error: error) }
        pauseStatusIssue = message
    }

    private func refreshPauseSetup() {
        guard !store.demo else { return }
        Task { await refreshPauseState(preparing: true) }
    }

    private func toggleLivePause() async {
        guard !checkingPause, !store.pauseUpdates.contains(profile.id) else { return }
        if visibleLinkedDevices.isEmpty && livePaused != true {
            guard store.managesHouseholdDevices else {
                pauseError = FamilySharingFailure.ownerRequired.localizedDescription
                return
            }
            choosingDevices = true
            return
        }
        guard let monitor = pauseMonitorID else { return }
        let lastConfirmed = store.lastConfirmedPause(for: profile.id)
        if lastConfirmed == nil || pauseStatusIssue != nil || lastConfirmed.map({ Date.now.timeIntervalSince($0.date) > 15 }) == true {
            await refreshPauseState()
            guard monitor == pauseMonitorID, pauseStatusIssue == nil,
                  let known = lastConfirmed, livePaused == known.enabled else { return }
        }
        guard let livePaused else { return }
        let enabled = !livePaused
        pauseCommandVersion += 1
        pauseCommand = enabled
        defer { pauseCommand = nil }
        do {
            let confirmed = try await store.setPause(enabled, for: profile)
            guard monitor == pauseMonitorID else { return }
            store.rememberPause(confirmed, for: profile.id)
            pauseStatusIssue = nil
        } catch {
            guard monitor == pauseMonitorID else { return }
            reportPauseStatusIssue(error)
            pauseError = error.localizedDescription
        }
    }

    private func performPauseAction() {
        if store.demo {
            profile.demoPaused.toggle()
        } else {
            Task { await toggleLivePause() }
        }
    }

    private var profileCard: some View {
        Button(action: performPauseAction) {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    ProfileAvatar(profile: profile, size: 88)
                        .background(.regularMaterial, in: Circle())
                    Text(profile.name)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                }
                .frame(maxWidth: .infinity, minHeight: 146)
                .padding(.vertical, 12)
                .background {
                    ProfileBackdrop(preset: profile.backgroundPreset, photo: profile.backgroundPhoto)
                }

                if !visibleLinkedDevices.isEmpty {
                    ProfileTrafficView(devices: visibleLinkedDevices, store: store)
                        .id(profile.id)
                }

                Label(pauseTitle, systemImage: pauseIcon)
                    .font(.headline)
                    .foregroundStyle(.white.opacity(store.demo ? 1 : 0.8))
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color(red: 0.12, green: 0.15, blue: 0.22))
            }
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(ProfilePauseButtonStyle())
        .disabled(checkingPause || store.pauseUpdates.contains(profile.id))
        .accessibilityValue(pauseStatus)
    }

    private var profileSettings: some View {
        SettingsMenu(store: store) {
            Section("Profile settings") {
                Button {
                    draftName = profile.name
                    renaming = true
                } label: {
                    LabeledContent("Name", value: profile.name)
                }
                Button { editingAvatar = true } label: {
                    HStack {
                        ProfileAvatar(profile: profile, size: 36)
                        Text("Change profile picture")
                    }
                }
                Button("Change background", systemImage: "photo.on.rectangle.angled") {
                    editingBackground = true
                }
                Button("Manage linked devices", systemImage: "network") { choosingDevicesFromSettings = true }
                    .disabled(!canEditLinkedDevices)
                if !store.demo && livePaused == true {
                    Text("Resume internet before editing linked devices.").foregroundStyle(.secondary)
                }
            }
            Section {
                Button("Delete profile", systemImage: "trash", role: .destructive) {
                    confirmingDeletion = true
                }
                .disabled(!store.managesHouseholdDevices || store.pauseUpdates.contains(profile.id))
                if deletingProfile { ProgressView("Deleting profile…") }
            }
        }
        .disabled(deletingProfile)
        .interactiveDismissDisabled(deletingProfile)
        .confirmationDialog("Delete \(profile.name)’s profile?", isPresented: $confirmingDeletion, titleVisibility: .visible) {
            Button("Delete profile", role: .destructive) {
                deletingProfile = true
                let target = profile
                Task {
                    defer { deletingProfile = false }
                    do {
                        try await store.deleteProfile(target)
                        showingSettings = false
                    } catch {
                        deletionError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("This removes the child’s profile, schedule, and restrictions in UniFam. UniFam will also remove this profile’s pause rule from UniFi.")
        }
        .alert("Couldn’t delete profile", isPresented: Binding(
            get: { deletionError != nil }, set: { if !$0 { deletionError = nil } }
        )) {
            Button("OK", role: .cancel) { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
        .alert("Rename profile", isPresented: $renaming) {
            TextField("Name", text: $draftName).textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                profile.name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                refreshPauseSetup()
            }
            .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .sheet(isPresented: $editingAvatar) { AvatarPicker(profile: $profile) }
        .sheet(isPresented: $editingBackground) { ProfileBackgroundPicker(profile: $profile) }
        .sheet(isPresented: $choosingDevicesFromSettings, onDismiss: refreshPauseSetup) {
            devicePicker(isPresented: $choosingDevicesFromSettings)
        }
    }

    private func devicePicker(isPresented: Binding<Bool>) -> some View {
        NavigationStack {
            List {
                let linkedIDs = Set(profile.devices.map(\.id))
                let assignedIDs = Set(store.profiles.filter { $0.id != profile.id }.flatMap { $0.devices.map(\.id) })
                let rows = visibleLinkedDevices + store.visibleClients.filter { !linkedIDs.contains($0.id) }
                if rows.isEmpty {
                    ContentUnavailableView("No connected devices", systemImage: "wifi.slash",
                                           description: Text("Check Device networks or refresh connected devices in Settings."))
                }
                ForEach(rows) { device in
                    let linked = linkedIDs.contains(device.id)
                    let assigned = assignedIDs.contains(device.id)
                    Button {
                        if linked { profile.devices.removeAll { $0.id == device.id } }
                        else { profile.devices.append(device) }
                    } label: {
                        HStack {
                            DeviceArtworkIcon(device: device, store: store)
                            VStack(alignment: .leading) {
                                Text(store.displayName(for: device))
                                if let address = device.macAddress ?? device.ipAddress {
                                    Text(address).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if linked { Image(systemName: "checkmark.circle.fill") }
                            else if assigned { Text("Assigned").foregroundStyle(.secondary) }
                        }
                    }
                    .disabled((assigned && !linked) || !canEditLinkedDevices)
                    .accessibilityAddTraits(linked ? .isSelected : [])
                }
            }
            .themedSurface()
            .navigationTitle("Manage devices")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { isPresented.wrappedValue = false }
                }
            }
        }
    }
}

private struct ProfilePauseButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        return configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(.white.opacity(pressed ? 0.22 : 0.55), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .brightness(pressed ? -0.1 : 0)
            .background {
                RoundedRectangle(cornerRadius: 24)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.22))
                    .offset(y: pressed ? 1 : 3)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.56 : 0.19),
                            radius: pressed ? 2 : 7, y: pressed ? 1 : 5)
                    .allowsHitTesting(false)
            }
            .scaleEffect(pressed && !reduceMotion ? 0.95 : 1)
            .offset(y: pressed && !reduceMotion ? 5 : 0)
            .animation(
                reduceMotion ? nil : (pressed ? .easeOut(duration: 0.12) : .spring(duration: 0.36, bounce: 0.32)),
                value: pressed
            )
    }
}
