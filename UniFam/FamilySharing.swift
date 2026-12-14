import CloudKit
import CryptoKit
import SwiftUI
import Synchronization
import UIKit

struct HouseholdMembership: Codable, Equatable {
    let zone: String
    let owner: String
    let isOwner: Bool

    var recordID: CKRecord.ID {
        CKRecord.ID(recordName: "household", zoneID: .init(zoneName: zone, ownerName: owner))
    }

    init(zoneID: CKRecordZone.ID, isOwner: Bool) {
        zone = zoneID.zoneName
        owner = zoneID.ownerName
        self.isOwner = isOwner
    }
}

struct HouseholdSyncCheckpoint: Codable {
    let membership: HouseholdMembership
    let baseline: HouseholdBackup
}

enum FamilySharingFailure: LocalizedError {
    case invalidInvite, differentHousehold, activeHousehold, ownerRequired, ruleNotPrepared, busy, missingShare

    var errorDescription: String? {
        switch self {
        case .invalidInvite: "This link doesn’t contain a UniFam household invitation."
        case .differentHousehold: "This iPhone is already syncing another UniFam household."
        case .activeHousehold: "Use Family sharing to sync this setup from iCloud."
        case .ownerRequired: "Ask the household owner to make this change."
        case .ruleNotPrepared: "Ask the household owner to open this profile and prepare its UniFi pause rule."
        case .busy: "Wait for the current household update to finish and try again."
        case .missingShare: "iCloud didn’t return the saved invitation. Try opening Family sharing again."
        }
    }

    static func message(for error: Error) -> String {
        if CloudBackupFailure.needsProductionSchema(error) {
            return CloudBackupFailure.message(for: error)
        }
        let cause = CloudBackupFailure.cloudKitCause(in: [error]) ?? error
        guard let cloudError = cause as? CKError else {
            return (cause as? FamilySharingFailure)?.errorDescription
                ?? (cause as? CloudBackupFailure)?.errorDescription
                ?? (cause as? UniFi.Failure)?.errorDescription
                ?? "UniFam couldn’t complete the household sharing request. See Settings → Diagnostics for details."
        }
        switch cloudError.code {
        case .notAuthenticated:
            return "Sign in to iCloud on this iPhone, then try again."
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited:
            return "UniFam couldn’t reach iCloud. Try again in a moment."
        case .quotaExceeded:
            return "Your iCloud storage is full. Free up space, then try again."
        case .serverRecordChanged, .alreadyShared:
            return "The iCloud share changed while UniFam was saving it. Open Family sharing and try again."
        default:
            return "iCloud couldn’t complete the household sharing request (CloudKit error \(cloudError.code.rawValue)). See Settings → Diagnostics for details."
        }
    }
}

@MainActor
enum HouseholdCloud {
    static let containerID = "iCloud.app.unifam.UniFam"
    static var container: CKContainer { CKContainer(identifier: containerID) }

    private static func database(_ membership: HouseholdMembership) -> CKDatabase {
        membership.isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
    }

    static func ownerMembership(for connection: Connection) -> HouseholdMembership {
        let seed = Data("\(connection.consoleID)/\(connection.site.id)".utf8)
        let hash = SHA256.hash(data: seed).map { String(format: "%02x", $0) }.joined()
        return HouseholdMembership(
            zoneID: .init(zoneName: "UniFam-\(hash)", ownerName: CKCurrentUserDefaultName),
            isOwner: true
        )
    }

    static func fetch(_ membership: HouseholdMembership) async throws -> (CKRecord, HouseholdBackup) {
        let record = try await database(membership).record(for: membership.recordID)
        return (record, try backup(from: record))
    }

    static func create(_ backup: HouseholdBackup, membership: HouseholdMembership) async throws -> CKShare {
        guard try await container.accountStatus() == .available else { throw CloudBackupFailure.noAccount }
        let database = database(membership)
        do {
            _ = try await database.recordZone(for: membership.recordID.zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            _ = try await database.save(CKRecordZone(zoneID: membership.recordID.zoneID))
        }
        let record = CKRecord(recordType: "HouseholdBackup", recordID: membership.recordID)
        let share = newShare(for: record)
        let url = try writeAsset(backup, to: record)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await saveShare(share, root: record, in: database)
    }

    static func share(for record: CKRecord, membership: HouseholdMembership) async throws -> CKShare {
        let database = database(membership)
        if let shareID = record.share?.recordID {
            guard let share = try await database.record(for: shareID) as? CKShare else {
                throw CloudBackupFailure.invalidBackup
            }
            return share
        }
        let share = newShare(for: record)
        return try await saveShare(share, root: record, in: database)
    }

    private static func saveShare(_ share: CKShare, root: CKRecord, in database: CKDatabase) async throws -> CKShare {
        try Task.checkCancellation()
        let shareID = share.recordID
        let rootID = root.recordID
        let operation = CKModifyRecordsOperation(recordsToSave: [share, root], recordIDsToDelete: nil)
        operation.isAtomic = true
        operation.savePolicy = .ifServerRecordUnchanged
        let results = Mutex<[CKRecord.ID: Result<CKRecord, Error>]>([:])

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.perRecordSaveBlock = { @Sendable id, result in
                    results.withLock { $0[id] = result }
                }
                operation.modifyRecordsResultBlock = { @Sendable result in
                    let (shareResult, rootResult) = results.withLock { ($0[shareID], $0[rootID]) }
                    // Either record can carry the real error while the other reports an atomic rollback.
                    var errors = [shareResult, rootResult].compactMap { record -> Error? in
                        guard case .failure(let error) = record else { return nil }
                        return error
                    }
                    if case .failure(let error) = result { errors.append(error) }
                    if let cause = CloudBackupFailure.cloudKitCause(in: errors) {
                        continuation.resume(throwing: cause)
                    } else if case .success(let record) = shareResult,
                              let savedShare = record as? CKShare, case .success = rootResult {
                        continuation.resume(returning: savedShare)
                    } else {
                        continuation.resume(throwing: FamilySharingFailure.missingShare)
                    }
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    static func save(_ backup: HouseholdBackup, record: CKRecord, membership: HouseholdMembership) async throws {
        let url = try writeAsset(backup, to: record)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await database(membership).modifyRecords(saving: [record], deleting: [])
        guard try result.saveResults[record.recordID]?.get() != nil else {
            throw CloudBackupFailure.invalidBackup
        }
    }

    static func accept(_ metadata: CKShare.Metadata) async throws -> HouseholdMembership {
        guard metadata.containerIdentifier == containerID,
              let rootID = metadata.hierarchicalRootRecordID, rootID.recordName == "household",
              rootID.zoneID.zoneName.hasPrefix("UniFam-"), metadata.participantRole != .owner else {
            throw FamilySharingFailure.invalidInvite
        }
        if metadata.participantStatus != .accepted { _ = try await container.accept(metadata) }
        return HouseholdMembership(zoneID: rootID.zoneID, isOwner: false)
    }

    private static func newShare(for record: CKRecord) -> CKShare {
        let share = CKShare(rootRecord: record)
        share.publicPermission = .none
        share[CKShare.SystemFieldKey.title] = "UniFam household" as CKRecordValue
        return share
    }

    private static func backup(from record: CKRecord) throws -> HouseholdBackup {
        guard let asset = record["configuration"] as? CKAsset, let url = asset.fileURL,
              let backup = try? JSONDecoder().decode(HouseholdBackup.self, from: Data(contentsOf: url)),
              backup.version == 1, Set(backup.profiles.map(\.id)).count == backup.profiles.count else {
            throw CloudBackupFailure.invalidBackup
        }
        return backup
    }

    private static func writeAsset(_ backup: HouseholdBackup, to record: CKRecord) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try JSONEncoder().encode(backup).write(to: url, options: [.atomic, .completeFileProtection])
        record["configuration"] = CKAsset(fileURL: url)
        return url
    }
}

enum HouseholdMerge {
    static func combine(base: HouseholdBackup, local: HouseholdBackup, cloud: HouseholdBackup)
        -> (backup: HouseholdBackup, conflict: Bool) {
        var conflict = false

        func choose<T: Equatable>(_ original: T, _ onPhone: T, _ onCloud: T) -> T {
            if onPhone == original { return onCloud }
            if onCloud == original { return onPhone }
            if onPhone != onCloud { conflict = true }
            return onCloud
        }

        func mergeProfile(_ original: Profile?, _ onPhone: Profile?, _ onCloud: Profile?) -> Profile? {
            if onPhone == original { return onCloud }
            if onCloud == original { return onPhone }
            if original != nil, onPhone == nil || onCloud == nil {
                conflict = true
                return nil
            }
            guard let original, let onPhone, var result = onCloud else {
                return choose(original, onPhone, onCloud)
            }
            result.name = choose(original.name, onPhone.name, result.name)
            result.devices = choose(original.devices, onPhone.devices, result.devices)
            result.weekdays = choose(original.weekdays, onPhone.weekdays, result.weekdays)
            result.weekends = choose(original.weekends, onPhone.weekends, result.weekends)
            result.dailyWindows = choose(original.dailyWindows, onPhone.dailyWindows, result.dailyWindows)
            result.avatar = choose(original.avatar, onPhone.avatar, result.avatar)
            result.photo = choose(original.photo, onPhone.photo, result.photo)
            result.restrictions = choose(original.restrictions, onPhone.restrictions, result.restrictions)
            result.backgroundPreset = choose(original.backgroundPreset, onPhone.backgroundPreset, result.backgroundPreset)
            result.backgroundPhoto = choose(original.backgroundPhoto, onPhone.backgroundPhoto, result.backgroundPhoto)
            return result
        }

        let originalProfiles = Dictionary(uniqueKeysWithValues: base.profiles.map { ($0.id, $0) })
        let phoneProfiles = Dictionary(uniqueKeysWithValues: local.profiles.map { ($0.id, $0) })
        let cloudProfiles = Dictionary(uniqueKeysWithValues: cloud.profiles.map { ($0.id, $0) })
        var seen: Set<UUID> = []
        let ids = (cloud.profiles + local.profiles + base.profiles).map(\.id).filter { seen.insert($0).inserted }
        let profiles = ids.compactMap { mergeProfile(originalProfiles[$0], phoneProfiles[$0], cloudProfiles[$0]) }
        var names: [String: String] = [:]
        for key in Set(base.deviceNames.keys).union(local.deviceNames.keys).union(cloud.deviceNames.keys) {
            names[key] = choose(base.deviceNames[key], local.deviceNames[key], cloud.deviceNames[key])
        }
        let result = HouseholdBackup(
            version: 1, savedAt: .now,
            connection: choose(base.connection, local.connection, cloud.connection),
            profiles: profiles, deviceNames: names,
            networkName: choose(base.networkName, local.networkName, cloud.networkName)
        )
        return (result, conflict)
    }

    static func sameContent(_ first: HouseholdBackup, _ second: HouseholdBackup) -> Bool {
        first.connection == second.connection && first.profiles == second.profiles
            && first.deviceNames == second.deviceNames && first.networkName == second.networkName
    }
}

@MainActor @Observable
final class HouseholdInvitations {
    struct Invitation: Identifiable {
        let id = UUID()
        let metadata: CKShare.Metadata
    }

    static let shared = HouseholdInvitations()
    var pending: Invitation?

    func receive(_ metadata: CKShare.Metadata) {
        pending = Invitation(metadata: metadata)
    }
}

final class UniFamAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = UniFamSceneDelegate.self
        return configuration
    }
}

final class UniFamSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let metadata = options.cloudKitShareMetadata { HouseholdInvitations.shared.receive(metadata) }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        HouseholdInvitations.shared.receive(metadata)
    }
}

struct FamilySharingView: View {
    let store: FamilyStore
    var invitation: CKShare.Metadata?
    var onJoined: (() -> Void)?

    @State private var inviteLink = ""
    @State private var preview: HouseholdBackup?
    @State private var membership: HouseholdMembership?
    @State private var key = ""
    @State private var busy = false
    @State private var sharing: SharingSheet?
    @State private var message: String?

    private struct SharingSheet: Identifiable {
        let id = UUID()
        let share: CKShare
    }

    var body: some View {
        Form {
            if invitation == nil && store.managesHouseholdDevices && store.connection != nil && !store.demo {
                Section {
                    Button(store.householdMembership == nil ? "Invite a parent" : "Manage invitations",
                           systemImage: "person.badge.plus") {
                        run {
                            let share = try await DiagnosticsLog.shared.track(.prepareInvitation) {
                                try await store.inviteToHousehold()
                            }
                            sharing = SharingSheet(share: share)
                        }
                    }
                } footer: {
                    Text("Invite a parent privately through iCloud to share child profiles, linked devices, schedules and restrictions.")
                }
            }

            if let membership, let preview {
                Section {
                    LabeledContent("Household", value: preview.networkName ?? preview.connection.site.name)
                    LabeledContent("Child profiles", value: preview.profiles.count.formatted())
                    let canReuseKey = store.connection?.matchesSite(preview.connection) == true && (try? Keychain.read()) != nil
                    SecureField(canReuseKey ? "Use a different UniFi API key (optional)" : "Your UniFi Site Manager API key",
                                text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Join household") {
                        run {
                            do {
                                try await DiagnosticsLog.shared.track(.joinHousehold) {
                                    try await store.joinHousehold(membership, key: trimmedKey)
                                }
                            } catch UniFi.Failure.response(401) {
                                message = "UniFi rejected this key. Copy the full key from Site Manager and try again."
                                return
                            } catch UniFi.Failure.response(403) {
                                message = "This key can’t access the shared console. Ask the UniFi console owner for a separate Site Manager key for this phone."
                                return
                            }
                            key = ""
                            self.membership = nil
                            self.preview = nil
                            onJoined?()
                        }
                    }
                    .disabled(!canReuseKey && trimmedKey.isEmpty)
                } footer: {
                    Text("Both parents use the same child profiles and pause rules.")
                }
            } else if let invitation {
                Section {
                    Button("Accept invitation", systemImage: "person.2") {
                        run {
                            try await DiagnosticsLog.shared.track(.acceptInvitation) {
                                try await load(invitation)
                            }
                        }
                    }
                } footer: {
                    Text("Accept the iCloud invitation, then connect using a UniFi Site Manager key with access to the shared console.")
                }
            } else if store.householdMembership == nil {
                Section {
                    TextField("Paste iCloud invitation link", text: $inviteLink)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Open invitation") {
                        run {
                            try await DiagnosticsLog.shared.track(.openInvitation) {
                                let value = inviteLink.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard let url = URL(string: value), url.scheme == "https",
                                      let host = url.host?.lowercased(),
                                      host == "icloud.com" || host.hasSuffix(".icloud.com") else {
                                    throw FamilySharingFailure.invalidInvite
                                }
                                try await load(HouseholdCloud.container.shareMetadata(for: url))
                            }
                        }
                    }
                    .disabled(inviteLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Join a household")
                } footer: {
                    Text("Have the iCloud invitation and a UniFi Site Manager key for this phone ready.")
                }
            }

            if preview != nil || store.householdMembership == nil {
                keyInstructions
            }

            if store.householdMembership != nil {
                Section {
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                        run { await store.syncHousehold() }
                    }
                    .disabled(store.householdSyncing || store.connection == nil || store.demo)
                    if let status = store.householdSyncMessage { Text(status).foregroundStyle(.secondary) }
                } footer: {
                    Text("Household edits sync automatically while UniFam is open and when you return to the app. Both parents can edit settings and pause internet. The household owner adds or removes profiles and changes linked devices.")
                }
            }
            if busy { ProgressView("Contacting iCloud…") }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .themedSurface()
        .navigationTitle("Family sharing")
        .disabled(busy)
        .sheet(item: $sharing) { item in
            HouseholdSharingSheet(share: item.share) { message = $0 }
        }
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var keyInstructions: some View {
        Section {
            Link(destination: URL(string: "https://unifi.ui.com/")!) {
                Label("Open UniFi Site Manager", systemImage: "arrow.up.right.square")
            }
            Text("Ask the person who owns the UniFi console to sign in and go to Settings → API Keys → Create New API Key.")
            Text("Name the key for the second parent’s phone and copy it when UniFi shows it. After accepting the invite, paste the key into UniFam.")
        } header: {
            Text("Get a UniFi API key")
        } footer: {
            Text("The iCloud invite shares UniFam settings. The API key gives this phone access to the console and is stored in its Keychain.")
        }
    }

    private func load(_ invitation: CKShare.Metadata) async throws {
        let membership = try await HouseholdCloud.accept(invitation)
        let (_, backup) = try await HouseholdCloud.fetch(membership)
        preview = backup
        self.membership = membership
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { message = FamilySharingFailure.message(for: error) }
        }
    }
}

private struct HouseholdSharingSheet: UIViewControllerRepresentable {
    let share: CKShare
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> UICloudSharingController {
        let controller = UICloudSharingController(share: share, container: HouseholdCloud.container)
        controller.availablePermissions = [.allowPrivate, .allowReadWrite]
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onError: onError) }

    final class Coordinator: NSObject, UICloudSharingControllerDelegate {
        let onError: (String) -> Void

        init(onError: @escaping (String) -> Void) {
            self.onError = onError
        }

        func itemTitle(for csc: UICloudSharingController) -> String? { "UniFam household" }

        func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) {
            DiagnosticsLog.shared.record(.saveInvitation)
        }

        func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) {
            DiagnosticsLog.shared.record(.saveInvitation, error: error)
            onError(FamilySharingFailure.message(for: error))
        }
    }
}
