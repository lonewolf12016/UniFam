import SwiftUI

struct SetupView: View {
    let store: FamilyStore
    var onConnected: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var consoles: [Console] = []
    @State private var console: Console?
    @State private var hardware: ConsoleHardware?
    @State private var sites: [Site] = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Site Manager API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(busy)
                        .onChange(of: key) {
                            consoles = []
                            console = nil
                            hardware = nil
                            sites = []
                            error = nil
                        }
                    Button("Find consoles") {
                        run {
                            console = nil
                            hardware = nil
                            sites = []
                            consoles = try await UniFi(key: trimmedKey).consoles()
                        }
                    }.disabled(busy || trimmedKey.isEmpty)
                    Link("Open UniFi Site Manager", destination: URL(string: "https://unifi.ui.com")!)
                } header: {
                    Text("Site Manager API key")
                } footer: {
                    Text("In Site Manager, sign in as the console owner and go to Settings → API Keys → Create New API Key. Paste it here, then tap Find consoles. UniFam saves the key in this device’s Keychain after connecting.")
                }
                if !consoles.isEmpty {
                    Section("Consoles") {
                        ForEach(consoles) { item in
                            Button(item.label, systemImage: "server.rack") {
                                run {
                                    console = item
                                    hardware = nil
                                    sites = []
                                    let api = UniFi(key: trimmedKey)
                                    async let detected = try? api.consoleHardware(consoleID: item.id)
                                    sites = try await api.sites(consoleID: item.id)
                                    hardware = await detected
                                    if sites.isEmpty { error = "No Network sites were found on this console." }
                                }
                            }.disabled(busy)
                        }
                    }
                }
                if let hardware {
                    Section("Selected console") {
                        ConsoleArtworkCard(hardware: hardware)
                    }
                }
                if let console, !sites.isEmpty {
                    Section("Sites on \(console.label)") {
                        ForEach(sites) { site in
                            NavigationLink {
                                networkSelection(console: console, site: site)
                            } label: {
                                Label(site.name, systemImage: "house")
                            }
                            .disabled(busy)
                        }
                    }
                }
                if busy { ProgressView("Contacting UniFi…") }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .themedSurface()
            .navigationTitle("Connect UniFi")
            .interactiveDismissDisabled(busy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
            }
        }
    }

    private func networkSelection(console: Console, site: Site) -> some View {
        let connection = Connection(consoleID: console.id, site: site, hardware: hardware)
        let credential = trimmedKey
        return NetworkSelectionView(
            initial: nil, completionTitle: "Connect",
            load: { try await UniFi(key: credential).networks(connection: connection) },
            save: { scope in
                var selectedConnection = connection
                selectedConnection.networkScope = scope
                try await store.connect(selectedConnection, key: credential)
            },
            onSaved: {
                dismiss()
                onConnected?()
            }
        )
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await action()
                if consoles.isEmpty { error = "No consoles were found for this API key." }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}


struct ConsoleArtworkCard: View {
    let hardware: ConsoleHardware

    var body: some View {
        VStack(spacing: 8) {
            if let url = hardware.artwork?.url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                    } else {
                        Image(systemName: "server.rack").font(.largeTitle).foregroundStyle(.tint)
                    }
                }
                .frame(maxWidth: 300)
                .frame(height: 94)
                .accessibilityHidden(true)
            }
            Text(hardware.model)
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

struct NetworkSelectionView: View {
    let initial: NetworkScope?
    let completionTitle: String
    let load: () async throws -> [SiteNetwork]
    let save: (NetworkScope?) async throws -> Void
    var onSaved: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var networks: [SiteNetwork] = []
    @State private var selected: Set<String> = []
    @State private var loaded = false
    @State private var busy = false
    @State private var loadAttempt = 0
    @State private var error: String?

    var body: some View {
        Form {
            if loaded {
                Section {
                    if networks.isEmpty {
                        Text("UniFi returned no networks.").foregroundStyle(.secondary)
                    }
                    ForEach(networks) { network in
                        Toggle(isOn: Binding(
                            get: { selected.contains(network.id) },
                            set: { enabled in
                                if enabled { selected.insert(network.id) }
                                else { selected.remove(network.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(network.name)
                                Text(network.canIdentifyDevices
                                     ? "VLAN \(network.vlanId)"
                                     : "VLAN \(network.vlanId) · Subnet unavailable")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!network.canIdentifyDevices)
                    }
                } header: {
                    Text("UniFi networks")
                } footer: {
                    Text("Select the networks whose devices UniFam should show. Devices UniFam can’t match to a selected subnet are hidden. An active pause stays in effect until resumed.")
                }
                Section {
                    Button("Use all networks") { saveSelection(nil) }
                }
            } else if !busy {
                Button("Look up networks", systemImage: "arrow.clockwise") { loadAttempt += 1 }
            }
            if busy { ProgressView(loaded ? "Saving network selection…" : "Finding networks…") }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .disabled(busy)
        .themedSurface()
        .navigationTitle("Choose networks")
        .interactiveDismissDisabled(busy)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(completionTitle) {
                    saveSelection(NetworkScope(selectedIDs: selected, networks: networks))
                }
                .disabled(!loaded || selected.isEmpty || busy)
            }
        }
        .task(id: loadAttempt) {
            busy = true
            error = nil
            defer { busy = false }
            do {
                let result = try await load()
                try Task.checkCancellation()
                networks = result
                selected = (initial?.selectedIDs ?? []).intersection(
                    Set(result.filter(\.canIdentifyDevices).map(\.id))
                )
                loaded = true
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func saveSelection(_ scope: NetworkScope?) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await save(scope)
                if let onSaved { onSaved() }
                else { dismiss() }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
