import SwiftUI

enum AgePreset: String, CaseIterable, Codable, Identifiable {
    case custom = "Custom", under7 = "Under 7", school = "Ages 7–12", teen = "Ages 13–17"
    var id: Self { self }

    var suggested: Set<ContentCategory> {
        switch self {
        case .custom: []
        case .under7: Set(ContentCategory.allCases)
        case .school: [.adult, .gambling, .violence, .social]
        case .teen: [.adult, .gambling]
        }
    }
}

enum ContentCategory: String, CaseIterable, Codable, Identifiable {
    case adult = "Adult content", gambling = "Gambling", violence = "Violence"
    case social = "Social media", chat = "Chat and messaging"
    var id: Self { self }
}

struct AppRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var blocked = true
    var minutes = 60
    var applicationID: Int?
}

struct RestrictionSettings: Codable, Equatable {
    var preset = AgePreset.custom
    var categories: Set<ContentCategory> = []
    var apps: [AppRule] = []
}

struct RestrictionsView: View {
    @Binding var settings: RestrictionSettings
    let deviceIDs: Set<String>
    let store: FamilyStore
    @State private var choosingApp = false

    var body: some View {
        Form {
            Section {
                Picker("Age preset", selection: Binding(
                    get: { settings.preset },
                    set: { preset in
                        settings.preset = preset
                        if preset != .custom { settings.categories = preset.suggested }
                    }
                )) {
                    ForEach(AgePreset.allCases) { Text($0.rawValue).tag($0) }
                }
                ForEach(ContentCategory.allCases) { category in
                    Toggle(category.rawValue, isOn: Binding(
                        get: { settings.categories.contains(category) },
                        set: { enabled in
                            settings.preset = .custom
                            if enabled { settings.categories.insert(category) }
                            else { settings.categories.remove(category) }
                        }
                    ))
                }
            } header: { Text("Content categories") } footer: {
                Text("Selecting an age preset replaces the category choices. You can customise any preset.")
            }
            Section {
                ForEach($settings.apps) { $rule in
                    NavigationLink {
                        Form {
                            Toggle("Block app", isOn: $rule.blocked)
                            if !rule.blocked {
                                Stepper("\(rule.minutes) minutes per day", value: $rule.minutes, in: 5...1440, step: 5)
                            }
                        }
                        .themedSurface()
                        .navigationTitle(rule.name)
                    } label: {
                        LabeledContent(rule.name, value: rule.blocked ? "Blocked in draft" : "\(rule.minutes) min/day")
                    }
                }
                .onDelete { settings.apps.remove(atOffsets: $0) }
                Button("Choose app", systemImage: "plus") { choosingApp = true }
            } header: { Text("App rules") } footer: {
                Text("Category blocks, app blocks, and per-app limits are saved as drafts. This build does not apply them to UniFi.")
            }
        }
        .themedSurface()
        .navigationTitle("Content and apps")
        .sheet(isPresented: $choosingApp) {
            AppRulePicker(rules: $settings.apps, deviceIDs: deviceIDs, store: store)
        }
    }
}
