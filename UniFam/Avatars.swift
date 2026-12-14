import ImageIO
import PhotosUI
import SwiftUI

enum Avatar: String, Codable, CaseIterable, Identifiable {
    case fox = "🦊", panda = "🐼", frog = "🐸", unicorn = "🦄"
    case octopus = "🐙", koala = "🐨", robot = "🤖", astronaut = "🧑‍🚀"

    var id: Self { self }
    var label: String {
        switch self {
        case .fox: "Fox"
        case .panda: "Panda"
        case .frog: "Frog"
        case .unicorn: "Unicorn"
        case .octopus: "Octopus"
        case .koala: "Koala"
        case .robot: "Robot"
        case .astronaut: "Astronaut"
        }
    }
}

struct ProfileAvatar: View {
    @Environment(\.appTheme) private var theme
    let profile: Profile
    let size: CGFloat

    var body: some View {
        Group {
            if let data = profile.photo, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let avatar = profile.avatar {
                Text(avatar.rawValue).font(.system(size: size * 0.55))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.42))
                    .foregroundStyle(theme.accent)
            }
        }
        .frame(width: size, height: size)
        .background(theme.accent.opacity(0.12))
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct AvatarPicker: View {
    @Environment(\.appTheme) private var theme
    @Binding var profile: Profile
    @Environment(\.dismiss) private var dismiss
    @State private var photoItem: PhotosPickerItem?
    @State private var photoError = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ProfileAvatar(profile: profile, size: 88)
                        .frame(maxWidth: .infinity)
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo")
                    }
                    if profile.photo != nil || profile.avatar != nil {
                        Button("Reset picture", role: .destructive) {
                            photoItem = nil
                            profile.photo = nil
                            profile.avatar = nil
                        }
                    }
                }
                Section("Avatars") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 56))], spacing: 12) {
                        ForEach(Avatar.allCases) { avatar in
                            Button {
                                photoItem = nil
                                profile.avatar = avatar
                                profile.photo = nil
                            } label: {
                                Text(avatar.rawValue)
                                    .font(.largeTitle)
                                    .frame(minWidth: 50, minHeight: 50)
                                    .background(profile.avatar == avatar && profile.photo == nil
                                                ? theme.accent.opacity(0.18) : .clear, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(avatar.label)
                            .accessibilityAddTraits(profile.avatar == avatar && profile.photo == nil ? .isSelected : [])
                        }
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Profile picture")
            .toolbar { Button("Done") { dismiss() } }
            .task(id: photoItem) {
                guard let item = photoItem else { return }
                do {
                    let jpeg = try await ProfilePhoto.load(item, maxPixels: 384)
                    guard !Task.isCancelled, photoItem == item else { return }
                    profile.photo = jpeg
                } catch {
                    if !Task.isCancelled { photoError = true }
                }
            }
            .alert("Couldn’t load this photo", isPresented: $photoError) {
                Button("OK") { photoItem = nil }
            }
        }
    }
}

private enum ProfilePhoto {
    private enum ImportError: Error { case invalidImage }

    static func load(_ item: PhotosPickerItem, maxPixels: Int) async throws -> Data {
        guard let data = try await item.loadTransferable(type: Data.self),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels
              ] as CFDictionary),
              let jpeg = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.82)
        else { throw ImportError.invalidImage }
        return jpeg
    }
}

enum ProfileBackgroundPreset: String, CaseIterable, Codable, Identifiable {
    case space = "Space Adventure"
    case ocean = "Under the Sea"
    case jungle = "Jungle Safari"
    case rainbow = "Rainbow Skies"
    case dinos = "Dino Valley"
    case arcade = "Game On"

    var id: Self { self }

    var symbols: (String, String) {
        switch self {
        case .space: ("moon.stars.fill", "sparkles")
        case .ocean: ("fish.fill", "water.waves")
        case .jungle: ("leaf.fill", "tree.fill")
        case .rainbow: ("rainbow", "cloud.fill")
        case .dinos: ("pawprint.fill", "mountain.2.fill")
        case .arcade: ("gamecontroller.fill", "bolt.fill")
        }
    }

    var colors: [Color] {
        switch self {
        case .space: [Color(red: 0.11, green: 0.10, blue: 0.36), .indigo]
        case .ocean: [.teal, .blue]
        case .jungle: [.mint, Color(red: 0.10, green: 0.44, blue: 0.30)]
        case .rainbow: [.pink, .orange, .purple]
        case .dinos: [.orange, .brown]
        case .arcade: [.purple, .indigo, .blue]
        }
    }
}

struct ProfileBackdrop: View {
    @Environment(\.appTheme) private var theme
    let preset: ProfileBackgroundPreset?
    let photo: Data?

    var body: some View {
        GeometryReader { geometry in
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            } else if let preset {
                LinearGradient(colors: preset.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(alignment: .bottomLeading) {
                        Image(systemName: preset.symbols.0)
                            .font(.system(size: min(geometry.size.width, geometry.size.height) * 0.53))
                            .rotationEffect(.degrees(-14))
                            .padding(12)
                    }
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: preset.symbols.1)
                            .font(.system(size: min(geometry.size.width, geometry.size.height) * 0.37))
                            .rotationEffect(.degrees(12))
                            .padding(14)
                    }
                    .foregroundStyle(.white.opacity(0.38))
            } else {
                LinearGradient(colors: [theme.accent.opacity(0.22), theme.background],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .accessibilityHidden(true)
    }
}

struct ProfileBackgroundPicker: View {
    @Binding var profile: Profile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @State private var photoItem: PhotosPickerItem?
    @State private var photoError = false
    @State private var importing = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ProfileBackdrop(preset: profile.backgroundPreset, photo: profile.backgroundPhoto)
                        .frame(height: 110)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo")
                    }
                    if importing { ProgressView("Loading photo…") }
                    if profile.backgroundPreset != nil || profile.backgroundPhoto != nil {
                        Button("Use app theme background") { selectPreset(nil) }
                    }
                }
                Section("Presets") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 128))], spacing: 16) {
                        ForEach(ProfileBackgroundPreset.allCases) { preset in
                            let selected = profile.backgroundPreset == preset && profile.backgroundPhoto == nil
                            Button { selectPreset(preset) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ProfileBackdrop(preset: preset, photo: nil)
                                        .frame(height: 74)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                        .overlay(alignment: .topTrailing) {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundStyle(.white)
                                                    .padding(8)
                                                    .accessibilityHidden(true)
                                            }
                                        }
                                    Text(preset.rawValue).font(.subheadline)
                                        .foregroundStyle(selected ? theme.accent : .primary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
            }
            .themedSurface()
            .navigationTitle("Profile background")
            .toolbar { Button("Done") { dismiss() }.disabled(importing) }
            .task(id: photoItem) {
                guard let item = photoItem else { return }
                importing = true
                defer { if photoItem == item { importing = false } }
                do {
                    let jpeg = try await ProfilePhoto.load(item, maxPixels: 1024)
                    guard !Task.isCancelled, photoItem == item else { return }
                    profile.backgroundPhoto = jpeg
                    profile.backgroundPreset = nil
                } catch {
                    if !Task.isCancelled { photoError = true }
                }
            }
            .alert("Couldn’t load this photo", isPresented: $photoError) {
                Button("OK") { photoItem = nil }
            }
        }
    }

    private func selectPreset(_ preset: ProfileBackgroundPreset?) {
        photoItem = nil
        importing = false
        profile.backgroundPreset = preset
        profile.backgroundPhoto = nil
    }
}
