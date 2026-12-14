import SwiftUI

enum WelcomeStep: String {
    case newInstall, welcome, connection, controls, routines, complete

    var artwork: String {
        switch self {
        case .connection: "SetupGateway"
        case .controls: "SetupControls"
        case .routines: "SetupRoutines"
        default: "SetupWelcome"
        }
    }

    var title: String {
        switch self {
        case .connection: "Let’s get connected"
        case .controls: "One profile per child"
        case .routines: "Make room for downtime"
        default: "Welcome to UniFam"
        }
    }

    var progress: Int? {
        switch self {
        case .connection: 0
        case .controls: 1
        case .routines: 2
        default: nil
        }
    }
}

struct WelcomeSetup: View {
    let store: FamilyStore
    @Binding var step: WelcomeStep
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var connecting = false
    @State private var choosingNetworks = false
    @State private var restoring = false
    @State private var joiningHousehold = false

    private var accent: Color { theme.accent }
    private var gradientTint: Color {
        colorScheme == .dark ? Color(red: 0.15, green: 0.22, blue: 0.43) : accent.opacity(0.12)
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 690 && !dynamicTypeSize.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if step.progress != nil { navigation }
                    if wide {
                        HStack(alignment: .center, spacing: 30) {
                            artwork
                                .frame(maxWidth: .infinity)
                            pageContent
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        artwork
                        pageContent
                    }
                }
                .frame(maxWidth: wide ? 1050 : 465)
                .padding(.horizontal, wide ? 32 : 22)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background {
            RadialGradient(colors: [gradientTint, theme.background],
                           center: .topLeading, startRadius: 10, endRadius: 720)
                .overlay { UniFamWatermark() }
                .ignoresSafeArea()
        }
        .sheet(isPresented: $connecting) {
            SetupView(store: store) { advance(to: .controls) }
        }
        .sheet(isPresented: $choosingNetworks) {
            if let site = store.connection {
                NavigationStack {
                    NetworkSelectionView(
                        initial: site.networkScope,
                        completionTitle: "Continue",
                        load: { try await store.loadNetworks(for: site) },
                        save: { try store.saveNetworkScope($0, for: site) },
                        onSaved: {
                            choosingNetworks = false
                            advance(to: .controls)
                        }
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { choosingNetworks = false }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $restoring) {
            NavigationStack {
                CloudBackupView(store: store, findOnAppear: true) { advance(to: .complete) }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { restoring = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $joiningHousehold) {
            NavigationStack {
                FamilySharingView(store: store) {
                    joiningHousehold = false
                    advance(to: .complete)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { joiningHousehold = false }
                    }
                }
            }
        }
    }

    private var artwork: some View {
        Image(step.artwork)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 30))
            .overlay {
                RoundedRectangle(cornerRadius: 30)
                    .strokeBorder(.white.opacity(0.16))
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }

    private var navigation: some View {
        HStack(spacing: 14) {
            Button {
                switch step {
                case .connection: advance(to: .welcome)
                case .controls: advance(to: .connection)
                default: advance(to: .controls)
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            if let progress = step.progress {
                HStack(spacing: 5) {
                    ForEach(0..<3) { index in
                        Capsule()
                            .fill(index <= progress ? accent : Color.primary.opacity(0.18))
                            .frame(width: 22, height: 5)
                    }
                }
                .accessibilityLabel("Step \(progress + 1) of 3")
            }
            Spacer()
        }
    }

    private var pageContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(step.title)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            switch step {
            case .connection:
                Text("Link your UniFi console so UniFam can find your devices and manage internet access.")
                    .foregroundStyle(accent)
                if store.connection == nil {
                    tip("1.circle.fill", "Open UniFi Site Manager", "Sign in with your console owner account. Check that your console is online and Remote Management is enabled.")
                    tip("2.circle.fill", "Create an API key", "Choose Settings → API Keys → Create New API Key. Copy it for the next screen.")
                    tip("3.circle.fill", "Choose your home site", "Paste the key, then select your console, site, and the networks whose devices UniFam should show.")
                    primary("Connect UniFi", symbol: "arrow.right") { connecting = true }
                    secondary("Try demo instead", symbol: "play.circle") {
                        store.startDemo()
                        advance(to: .controls)
                    }
                } else {
                    Label(store.networkDisplayName ?? "UniFi connected", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(accent)
                    primary("Choose device networks", symbol: "arrow.right") { choosingNetworks = true }
                }
            case .controls:
                Text("Give each child a profile with their own picture, background, and linked devices.")
                    .foregroundStyle(accent)
                tip("person.crop.circle", "Link their devices", "Choose their phone, tablet, console or computer from the devices UniFi can see.")
                tip("pause.circle", "Pause and resume", "Tap the profile card to control internet access for its linked devices on your home network.")
                primary("Continue", symbol: "arrow.right") { advance(to: .routines) }
            case .routines:
                Text("Plan the times, apps and content that suit your family.")
                    .foregroundStyle(accent)
                tip("calendar", "Plan internet hours", "Create daily access blocks and draft content and app restrictions.")
                tip("chart.bar", "See apps from activity", "Import a UniFi Traffic Flows CSV to see apps detected on a linked device.")
                primary("Open UniFam", symbol: "arrow.right") { advance(to: .complete) }
            default:
                Text("Manage your family’s devices, pause home internet, and plan time offline.")
                    .foregroundStyle(accent)
                primary("Get Started", symbol: "arrow.right") { advance(to: .connection) }
                secondary("Restore from iCloud", symbol: "icloud.and.arrow.down") { restoring = true }
                secondary("Join a household", symbol: "person.2") { joiningHousehold = true }
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.primary)
    }

    private func tip(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func primary(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                Image(systemName: symbol).accessibilityHidden(true)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 54)
            .background(accent, in: RoundedRectangle(cornerRadius: 17))
            .foregroundStyle(colorScheme == .dark ? Color(red: 0.05, green: 0.08, blue: 0.17) : .white)
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
    }

    private func secondary(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(accent)
        }
        .buttonStyle(.plain)
    }

    private func advance(to next: WelcomeStep) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { step = next }
    }
}
