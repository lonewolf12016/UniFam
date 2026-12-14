import SwiftUI
import UniformTypeIdentifiers

struct AppRulePicker: View {
    @Binding var rules: [AppRule]
    let deviceIDs: Set<String>
    let store: FamilyStore
    @Environment(\.dismiss) private var dismiss
    @State private var catalogue: [DetectedApplication] = []
    @State private var query = ""
    @State private var loadError: String?
    @State private var loading = false
    @State private var retry = 0
    @State private var selectedDeviceID: String?
    @State private var showingImporter = false
    @State private var importError: String?

    private var devices: [Client] {
        var seen = Set<String>()
        return store.profiles.flatMap(\.devices).filter {
            deviceIDs.contains($0.id) && seen.insert($0.id).inserted
        }
    }

    private var selectedDevice: Client? {
        devices.first { $0.id == selectedDeviceID } ?? devices.first
    }

    var body: some View {
        NavigationStack {
            List {
                knownAppsSection
                if store.demo {
                    EmptyView()
                } else if store.connection == nil {
                    ContentUnavailableView("Connect UniFi to browse apps", systemImage: "wifi",
                        description: Text("Connect your console in Settings, then return to this profile."))
                } else if loading {
                    ProgressView("Loading UniFi apps…")
                } else if let loadError {
                    Text(loadError).foregroundStyle(.secondary)
                    Button("Try again", systemImage: "arrow.clockwise") { retry += 1 }
                } else {
                    Section {
                        let matches = catalogue.filter { matchesSearch($0.name) }
                        if matches.isEmpty {
                            Text(query.isEmpty ? "UniFi returned no apps." : "No matching apps.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(matches) { app in
                            appRow(name: app.name, id: app.id)
                        }
                    } header: {
                        Text("Recognised by UniFi")
                    } footer: {
                        Text("Browse all services recognised by UniFi.")
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Choose app")
            .searchable(text: $query, prompt: "Search apps")
            .toolbar { Button("Cancel") { dismiss() } }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.commaSeparatedText]) { result in
                guard let device = selectedDevice else { return }
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let names = try FlowAppHistory.read(from: url)
                    store.saveAppHistory(names, for: device.id)
                } catch {
                    importError = error.localizedDescription
                }
            }
            .alert("Couldn’t import activity", isPresented: Binding(
                get: { importError != nil }, set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
            .task(id: retry) { await loadCatalogue() }
        }
    }

    private var knownAppsSection: some View {
        Section {
            if let device = selectedDevice {
                if devices.count > 1 {
                    Picker("Device", selection: Binding(
                        get: { device.id }, set: { selectedDeviceID = $0 }
                    )) {
                        ForEach(devices) { item in
                            Text(store.displayName(for: item)).tag(item.id)
                        }
                    }
                } else {
                    Text(store.displayName(for: device)).foregroundStyle(.secondary)
                }
                let apps = store.knownApps(for: device.id)
                let matches = apps.filter(matchesSearch)
                if apps.isEmpty {
                    Text("No app history for this device yet.").foregroundStyle(.secondary)
                } else if matches.isEmpty {
                    Text("No matching apps in this device’s history.").foregroundStyle(.secondary)
                }
                ForEach(matches, id: \.self) { name in
                    let candidates = catalogue.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    appRow(name: name, id: candidates.count == 1 ? candidates.first?.id : nil)
                }
                if !store.demo, store.connection != nil {
                    Button("Import activity CSV", systemImage: "square.and.arrow.down") {
                        showingImporter = true
                    }
                }
            } else {
                Text("Link a device to show its known apps.").foregroundStyle(.secondary)
            }
        } header: {
            Text(store.demo ? "Known apps · Demo" : "Known apps on this device")
        } footer: {
            if !store.demo, store.connection != nil, selectedDevice != nil {
                Text("In UniFi Network → Insights → Flows, filter to this device and export a CSV with an Application column. Each import replaces this device’s previous history.")
            }
        }
    }

    private func matchesSearch(_ name: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || name.localizedStandardContains(term)
    }

    private func appRow(name: String, id: Int?) -> some View {
        let exact = rules.contains {
            if let id { return $0.applicationID == id }
            return $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
        let legacy = id == nil ? nil : rules.firstIndex {
            $0.applicationID == nil && $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
        return Button {
            if let legacy {
                rules[legacy].applicationID = id
                rules[legacy].name = name
            } else {
                rules.append(AppRule(name: name, applicationID: id))
            }
            dismiss()
        } label: {
            HStack {
                Label(name, systemImage: "app")
                Spacer()
                if exact {
                    Text("Added").foregroundStyle(.secondary)
                } else if legacy != nil {
                    Text("Link existing rule").foregroundStyle(.secondary)
                }
            }
        }
        .disabled(exact)
    }

    private func loadCatalogue() async {
        guard !store.demo, let connection = store.connection else { return }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let apps = try await UniFi(key: Keychain.read()).applications(consoleID: connection.consoleID)
            try Task.checkCancellation()
            var seen: Set<Int> = []
            catalogue = apps.filter { seen.insert($0.id).inserted }.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }
}
