import CloudKit
import SwiftUI

struct HouseholdBackup: Codable {
    let version: Int
    let savedAt: Date
    let connection: Connection
    let profiles: [Profile]
    let deviceNames: [String: String]
    let networkName: String?
}

enum CloudBackupFailure: LocalizedError {
    case noAccount, noBackup, invalidBackup, signedInElsewhere, localProfilesExist, changesInProgress

    var errorDescription: String? {
        switch self {
        case .noAccount: "Sign in to iCloud on this iPhone to use backup and restore."
        case .noBackup: "There’s no UniFam backup in this iCloud account."
        case .invalidBackup: "This UniFam backup couldn’t be read. Check that UniFam is up to date."
        case .signedInElsewhere: "Disconnect the current UniFi site before restoring a different one."
        case .localProfilesExist: "This iPhone already has profiles missing from the backup. Restore on a fresh installation to keep those profiles intact."
        case .changesInProgress: "Wait for the current UniFi change to finish, then try again."
        }
    }

    static func message(for error: Error) -> String {
        if needsProductionSchema(error) {
            return "UniFam’s iCloud setup hasn’t been deployed to production yet. The app developer needs to deploy it in CloudKit Console before you can try again."
        }
        return error.localizedDescription
    }

    static func needsProductionSchema(_ error: Error) -> Bool {
        guard let cloudError = error as? CKError else { return false }
        if cloudError.code == .partialFailure, let failures = cloudError.partialErrorsByItemID {
            return failures.values.contains(where: needsProductionSchema)
        }
        let message = cloudError.localizedDescription
        return message.localizedCaseInsensitiveContains("production schema")
            && (message.localizedCaseInsensitiveContains("cannot create new type")
                || message.localizedCaseInsensitiveContains("cannot create new field"))
    }

    static func cloudKitCause(in errors: [Error]) -> Error? {
        func itemErrors(in error: Error) -> [Error] {
            guard let cloudError = error as? CKError, cloudError.code == .partialFailure,
                  let children = cloudError.partialErrorsByItemID, !children.isEmpty else { return [error] }
            return children.values.flatMap { itemErrors(in: $0) }
        }
        let causes = errors.flatMap { itemErrors(in: $0) }
        return causes.first(where: needsProductionSchema) ?? causes.first { error in
            guard let code = (error as? CKError)?.code else { return true }
            return code != .batchRequestFailed && code != .partialFailure
        } ?? causes.first
    }
}

@MainActor
private enum CloudBackup {
    private static var container: CKContainer { CKContainer(identifier: "iCloud.app.unifam.UniFam") }
    private static let recordID = CKRecord.ID(recordName: "household-backup-v1")

    static func upload(_ backup: HouseholdBackup) async throws {
        let database = try await privateDatabase()
        let record: CKRecord
        do {
            record = try await database.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: "HouseholdBackup", recordID: recordID)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(backup).write(to: url, options: [.atomic, .completeFileProtection])
        record["configuration"] = CKAsset(fileURL: url)
        _ = try await database.save(record)
    }

    static func download() async throws -> HouseholdBackup {
        let database = try await privateDatabase()
        let record: CKRecord
        do {
            record = try await database.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            throw CloudBackupFailure.noBackup
        }
        guard let asset = record["configuration"] as? CKAsset, let url = asset.fileURL,
              let backup = try? JSONDecoder().decode(HouseholdBackup.self, from: Data(contentsOf: url)),
              backup.version == 1,
              Set(backup.profiles.map(\.id)).count == backup.profiles.count
        else { throw CloudBackupFailure.invalidBackup }
        return backup
    }

    private static func privateDatabase() async throws -> CKDatabase {
        let container = container
        guard try await container.accountStatus() == .available else { throw CloudBackupFailure.noAccount }
        return container.privateCloudDatabase
    }
}

struct CloudBackupView: View {
    let store: FamilyStore
    var findOnAppear = false
    var onRestored: (() -> Void)?
    @State private var downloaded: HouseholdBackup?
    @State private var key = ""
    @State private var includeKey = false
    @State private var hasSyncedKey = false
    @State private var busy = false
    @State private var confirmingBackup = false
    @State private var confirmingRestore = false
    @State private var message: String?

    var body: some View {
        Form {
            if let connection = store.connection {
                Section {
                    Toggle("Save UniFi key in iCloud Keychain", isOn: $includeKey)
                    Button("Back up to iCloud", systemImage: "icloud.and.arrow.up") { confirmingBackup = true }
                    if hasSyncedKey {
                        Button("Remove iCloud Keychain copy", role: .destructive) {
                            run {
                                try await DiagnosticsLog.shared.track(.removeKey) {
                                    try Keychain.removeSyncedKey(for: connection)
                                }
                                hasSyncedKey = false
                                includeKey = false
                                message = "Removed the iCloud Keychain copy."
                            }
                        }
                    }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Back up the current UniFi site, profiles, photos, schedules and restrictions. A new backup replaces the previous iCloud backup. Saving the API key is optional and uses your personal iCloud Keychain.")
                }
            }
            Section("Restore") {
                Button("Find iCloud backup", systemImage: "icloud.and.arrow.down") {
                    findBackup()
                }
                if let downloaded {
                    LabeledContent("UniFi site", value: downloaded.networkName ?? downloaded.connection.site.name)
                    LabeledContent("Profiles", value: downloaded.profiles.count.formatted())
                    LabeledContent("Saved", value: downloaded.savedAt.formatted(date: .abbreviated, time: .shortened))
                    SecureField(
                        storedKey(for: downloaded.connection) == nil
                            ? "UniFi Site Manager API key" : "Use a different API key (optional)",
                        text: $key
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    Button("Restore setup") { confirmingRestore = true }
                        .disabled(storedKey(for: downloaded.connection) == nil && trimmedKey.isEmpty)
                }
            }
            if busy { ProgressView("Contacting iCloud or UniFi…") }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .themedSurface()
        .navigationTitle("iCloud backup")
        .disabled(busy || store.demo)
        .task {
            if findOnAppear && downloaded == nil { findBackup() }
        }
        .onAppear {
            if let connection = store.connection {
                hasSyncedKey = (try? Keychain.readSyncedKey(for: connection)) != nil
                includeKey = hasSyncedKey
            }
        }
        .confirmationDialog("Replace the iCloud backup?", isPresented: $confirmingBackup, titleVisibility: .visible) {
            Button("Back up") {
                run {
                    let shouldSyncKey = includeKey
                    let savedCredential = shouldSyncKey ? Result { try Keychain.read() } : nil
                    let backup = try await DiagnosticsLog.shared.track(.backUp) {
                        let backup = try store.makeBackup()
                        try await CloudBackup.upload(backup)
                        return backup
                    }
                    if let savedCredential {
                        do {
                            try await DiagnosticsLog.shared.track(.saveKey) {
                                try Keychain.saveSyncedKey(savedCredential.get(), for: backup.connection)
                            }
                            hasSyncedKey = true
                        } catch {
                            message = "Backup saved. The UniFi key couldn’t be synced: \(error.localizedDescription)"
                            return
                        }
                    } else if hasSyncedKey {
                        do {
                            try await DiagnosticsLog.shared.track(.removeKey) {
                                try Keychain.removeSyncedKey(for: backup.connection)
                            }
                            hasSyncedKey = false
                        } catch {
                            message = "Backup saved. The iCloud Keychain copy couldn’t be removed: \(error.localizedDescription)"
                            return
                        }
                    }
                    message = "Backup saved to iCloud."
                }
            }
        }
        .confirmationDialog("Restore this UniFam setup?", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("Restore setup") {
                guard let downloaded else { return }
                let credential = trimmedKey.isEmpty ? (storedKey(for: downloaded.connection) ?? "") : trimmedKey
                run {
                    try await DiagnosticsLog.shared.track(.restore) {
                        try await store.restoreBackup(downloaded, key: credential)
                    }
                    key = ""
                    self.downloaded = nil
                    message = "Setup restored."
                    onRestored?()
                }
            }
        } message: {
            Text("The backup restores settings for this site. UniFam reads the current pause state from UniFi when you open a profile.")
        }
    }

    private func findBackup() {
        run {
            downloaded = try await DiagnosticsLog.shared.track(.findBackup) {
                try await CloudBackup.download()
            }
            key = ""
        }
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func storedKey(for connection: Connection) -> String? {
        if store.connection?.matchesSite(connection) == true, let key = try? Keychain.read() { return key }
        return try? Keychain.readSyncedKey(for: connection)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { message = CloudBackupFailure.message(for: error) }
        }
    }
}
