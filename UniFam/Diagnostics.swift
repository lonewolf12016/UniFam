import CloudKit
import Combine
import SwiftUI

@MainActor
final class DiagnosticsLog: ObservableObject {
    enum Operation: String, Codable {
        case backUp = "Back up to iCloud"
        case findBackup = "Find iCloud backup"
        case restore = "Restore setup"
        case saveKey = "Save iCloud Keychain copy"
        case removeKey = "Remove iCloud Keychain copy"
        case prepareInvitation = "Prepare household invitation"
        case saveInvitation = "Save household invitation"
        case openInvitation = "Open household invitation"
        case acceptInvitation = "Accept household invitation"
        case joinHousehold = "Join household"
        case pauseStatus = "Check UniFi pause status"
        case blockAll = "Block all linked devices"
        case unblockAll = "Unblock all linked devices"
    }

    struct Entry: Codable, Identifiable {
        let id: UUID
        let date: Date
        let operation: Operation
        let failure: String?

        var outcome: String { failure.map { "Failed · \($0)" } ?? "Succeeded" }
    }

    static let shared = DiagnosticsLog()
    private static let storageKey = "diagnosticsLog.v1"
    private let defaults: UserDefaults
    @Published private(set) var entries: [Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func track<Value>(_ operation: Operation, perform: @MainActor () async throws -> Value) async throws -> Value {
        do {
            let value = try await perform()
            record(operation)
            return value
        } catch {
            record(operation, error: error)
            throw error
        }
    }

    var shareText: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
        let lines = entries.map { entry in
            "\(entry.date.ISO8601Format()) · \(entry.operation.rawValue) · \(entry.outcome)"
        }
        return (["UniFam diagnostics · Build \(build)"] + lines).joined(separator: "\n")
    }

    func record(_ operation: Operation, error: Error? = nil) {
        let failure = error.map(Self.failureDetail(for:))
        entries.insert(Entry(id: UUID(), date: .now, operation: operation, failure: failure), at: 0)
        if entries.count > 50 { entries.removeLast(entries.count - 50) }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.storageKey) }
    }

    private static func failureDetail(for error: Error) -> String {
        // Keep server-provided text and associated values out of persisted and shared logs.
        if let cloudError = error as? CKError {
            let cause = CloudBackupFailure.cloudKitCause(in: [cloudError]) as? CKError ?? cloudError
            let code = "CloudKit error \(cause.code.rawValue)"
            if CloudBackupFailure.needsProductionSchema(cloudError) {
                return "\(code) · Production schema missing required type or field"
            }
            switch cause.code {
            case .batchRequestFailed, .partialFailure:
                return "\(code) · Batch failed without a specific CloudKit error"
            case .permissionFailure: return "\(code) · Permission denied"
            case .alreadyShared: return "\(code) · Record already shared"
            case .serverRecordChanged: return "\(code) · Server record changed"
            default: return code
            }
        }
        if let backupError = error as? CloudBackupFailure {
            return backupError.errorDescription ?? "Backup error"
        }
        if let sharingError = error as? FamilySharingFailure {
            return sharingError.errorDescription ?? "Household sharing error"
        }
        if let unifiError = error as? UniFi.Failure {
            switch unifiError {
            case .keychain(let status): return "Keychain status \(status)"
            case .missingKey: return "UniFi key unavailable"
            case .response(let status): return "UniFi HTTP status \(status)"
            }
        }
        if let pauseError = error as? PauseFailure { return pauseError.errorDescription ?? "Pause rule error" }
        if error is CancellationError { return "Cancelled" }
        return "Error code \((error as NSError).code)"
    }
}

struct DiagnosticsView: View {
    @ObservedObject private var log = DiagnosticsLog.shared

    var body: some View {
        Form {
            Section {
                if log.entries.isEmpty {
                    Text("No iCloud diagnostics yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(log.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.operation.rawValue)
                        Text(entry.outcome)
                        Text(entry.date.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("iCloud, family sharing and UniFi")
            } footer: {
                Text("UniFam keeps the latest 50 events on this device. The log includes timestamps and error codes.")
            }
        }
        .themedSurface()
        .navigationTitle("Diagnostics")
        .toolbar {
            if !log.entries.isEmpty {
                ShareLink(item: log.shareText) {
                    Label("Share diagnostics", systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}
