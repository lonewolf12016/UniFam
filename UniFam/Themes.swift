import CoreImage
import SwiftUI

enum AppTheme: String, CaseIterable, Identifiable {
    case system, network, arcade, forest, sunset, midnight

    static let preferenceKey = "preferredAppTheme"
    static var defaultPreference: Self {
        guard let saved = UserDefaults.standard.string(forKey: "appearanceTheme"),
              let legacy = Self(rawValue: saved), legacy != .network else { return .system }
        return legacy
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "Follow device"
        case .network: "Network Blue"
        case .arcade: "Arcade"
        case .forest: "Forest"
        case .sunset: "Sunset"
        case .midnight: "Midnight"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .network: "wifi"
        case .arcade: "gamecontroller.fill"
        case .forest: "leaf.fill"
        case .sunset: "sun.horizon.fill"
        case .midnight: "moon.stars.fill"
        }
    }

    var accent: Color {
        switch self {
        case .system: adaptive(light: Self.networkLightAccent, dark: Self.midnightDarkAccent)
        case .network: adaptive(light: Self.networkLightAccent, dark: 0x61AEFF)
        case .arcade: adaptive(light: 0x732BC1, dark: 0xC595FF)
        case .forest: adaptive(light: 0x256745, dark: 0x82DA9E)
        case .sunset: adaptive(light: 0xA7432D, dark: 0xFFAC90)
        case .midnight: adaptive(light: 0x00737F, dark: Self.midnightDarkAccent)
        }
    }

    var background: Color {
        switch self {
        case .system: adaptive(light: Self.networkLightBackground, dark: Self.midnightDarkBackground)
        case .network: adaptive(light: Self.networkLightBackground, dark: 0x101722)
        case .arcade: adaptive(light: 0xF5EFFC, dark: 0x21162D)
        case .forest: adaptive(light: 0xEDF6EE, dark: 0x131F18)
        case .sunset: adaptive(light: 0xFFF1EB, dark: 0x281B17)
        case .midnight: adaptive(light: 0xEDF6F8, dark: Self.midnightDarkBackground)
        }
    }

    private static let networkLightAccent: UInt32 = 0x0067D9
    private static let networkLightBackground: UInt32 = 0xEEF4FC
    private static let midnightDarkAccent: UInt32 = 0x68DDE9
    private static let midnightDarkBackground: UInt32 = 0x101923

    private func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let color = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((color >> 16) & 255) / 255,
                green: CGFloat((color >> 8) & 255) / 255,
                blue: CGFloat(color & 255) / 255,
                alpha: 1
            )
        })
    }
}

extension EnvironmentValues {
    @Entry var appTheme: AppTheme = .system
}

struct ThemeSettingsView: View {
    @Binding var theme: AppTheme

    var body: some View {
        List {
            ForEach(AppTheme.allCases) { option in
                Button { theme = option } label: {
                    HStack(spacing: 14) {
                        Image(systemName: option.symbol)
                            .foregroundStyle(option.accent)
                            .frame(width: 44, height: 44)
                            .background(option.background, in: RoundedRectangle(cornerRadius: 12))
                        Text(option.title)
                            .foregroundStyle(.primary)
                        Spacer()
                        if theme == option {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(option.accent)
                        }
                    }
                }
                .accessibilityAddTraits(theme == option ? .isSelected : [])
            }
        }
        .themedSurface()
        .navigationTitle("Theme")
    }
}

private struct ThemedSurface: ViewModifier {
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                theme.background
                    .overlay { UniFamWatermark() }
                    .ignoresSafeArea()
            }
    }
}

struct UniFamWatermark: View {
    @Environment(\.colorScheme) private var colorScheme

    private static let mark: Image? = {
        guard let source = UIImage(named: "FamilyWatermark")?.cgImage else { return nil }
        let scale = 128 / CGFloat(source.width)
        let icon = CIImage(cgImage: source).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // The icon uses a saturated blue field and nearly white figures. Use its red channel as an alpha mask.
        let mask = icon.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 2.2, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: -0.18)
        ])
        guard let image = CIContext().createCGImage(mask, from: icon.extent) else { return nil }
        return Image(uiImage: UIImage(cgImage: image)).renderingMode(.template)
    }()

    var body: some View {
        Canvas { context, size in
            guard let mark = Self.mark else { return }
            var logo = context.resolve(mark)
            logo.shading = .color(colorScheme == .dark
                ? Color(red: 0.35, green: 0.65, blue: 1).opacity(0.09)
                : Color(red: 0.04, green: 0.40, blue: 0.86).opacity(0.055))

            let columnSpacing: CGFloat = 108
            let rowSpacing: CGFloat = 92
            let tileSize: CGFloat = 53
            // The half-diagonal keeps the rotated pattern covered into every corner.
            let radius = hypot(size.width, size.height) / 2 + tileSize
            let columns = Int(ceil(radius / columnSpacing))
            let rows = Int(ceil(radius / rowSpacing))
            var diagonal = context
            diagonal.translateBy(x: size.width / 2, y: size.height / 2)
            diagonal.rotate(by: .degrees(-28))
            for row in -rows...rows {
                for column in -columns...columns {
                    let x = CGFloat(column) * columnSpacing - tileSize / 2
                    let y = CGFloat(row) * rowSpacing - tileSize / 2
                    diagonal.draw(logo, in: CGRect(x: x, y: y, width: tileSize, height: tileSize))
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension View {
    func themedSurface() -> some View { modifier(ThemedSurface()) }
}
