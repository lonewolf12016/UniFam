<p align="center">
  <img src="UniFam/Assets.xcassets/AppIcon.appiconset/UniFam-Family.png" width="104" alt="UniFam logo">
</p>

<h1 align="center">UniFam</h1>

<p align="center"><strong>Family internet controls for your home UniFi network</strong><br>
An independent iPhone app built with Swift and SwiftUI · iOS 18+</p>

<p align="center"><a href="https://apps.apple.com/gb/app/unifam/id6840214832"><strong>Download UniFam on the App Store</strong></a></p>

Group a child’s phone, laptop and games console under one profile. At dinner, pause internet access for that profile in one tap. When you’re ready, resume access without having to find each device in UniFi.

<p align="center">
  <img src="docs/screenshots/welcome.png" width="30%" alt="Welcome screen with setup, iCloud restore and household invitation options">
  <img src="docs/screenshots/family.png" width="30%" alt="Family dashboard with two sample child profiles in Demo Mode">
  <img src="docs/screenshots/activity.png" width="30%" alt="Activity tab showing sample network usage">
</p>

<p align="center"><em>Welcome · Family · Activity</em><br>Captured in the iPhone simulator using sample data.</p>

## Try it without a network

Choose **Get Started → Try demo instead**, then **Continue → Open UniFam**. Explore the sample profiles and activity without a UniFi account or API key. Demo controls leave your network untouched. To connect later, choose **Settings → Exit demo**.

## What you can do

| In the app | What happens on your network |
| --- | --- |
| **Family → Child profile** | Link devices to a profile, then pause or resume their internet access together. UniFam manages a gateway policy for that profile. |
| **Block all / Unblock all** | Change access for all linked profiles. Unlinked devices stay outside these controls. If UniFi can’t confirm a change, check the affected profiles and **Settings → Diagnostics**. |
| **Activity** | See data totals, top apps and detected domains. Start with the family overview, then narrow it down to a child or device. Reporting depends on what UniFi can identify. |
| **Top apps → Block app** | Choose a device and block that app until you remove the rule or a timer expires. The gateway handles expiry even if you close UniFam. Timers must end the same day in the gateway’s time zone and can’t span a clock change. |

**Coverage matters.** A pause only affects traffic passing through your managed gateway. A phone can still use mobile data or another Wi-Fi network. Network usage can include background traffic, so it can’t tell you how long someone used a screen or provide a complete browsing history.

**Still in development.** Weekly schedules, content presets and daily app limits are saved as drafts. They don’t change gateway rules. Live enforcement and two-parent syncing still need end-to-end testing.

## Connect your home network

1. Sign in to [UniFi Site Manager](https://unifi.ui.com/) with your console owner account. Check that the console is online and Remote Management is enabled.
2. In Site Manager, open **Settings → API Keys → Create New API Key**. Keep the key private.
3. In UniFam, choose **Get Started → Connect UniFi**, enter the key and select your console, site and networks. This selection determines which devices appear.
4. On **Family**, tap **+** to create a profile. Link one test device first and check that pause and resume work before adding others.

## Sharing, backups and privacy

- **On your iPhone** — UniFam stores the UniFi API key in Keychain. Requests go to Ubiquiti through `api.ui.com`. Device artwork can load from `static.ui.com`.
- **Share with another parent** — Invite them through iCloud. Each parent uses a separate UniFi key. Both can pause access and edit settings. The owner manages profiles and device links. Household changes sync while the app is open and when it returns to the foreground.
- **Restore your setup** — A private iCloud backup can include the site, profiles, photos, schedules and restrictions. A new backup replaces the previous one. Saving the key in personal iCloud Keychain is optional. The shared household excludes the key.

When reporting an issue, use demo examples. Keep family details, network identifiers, live screenshots, raw diagnostics and credentials private.

## Explore the source

| Area | Start here |
| --- | --- |
| Setup and network selection | [WelcomeSetup.swift](UniFam/WelcomeSetup.swift) · [SetupView.swift](UniFam/SetupView.swift) |
| Profiles, devices and dashboard state | [UniFamApp.swift](UniFam/UniFamApp.swift) |
| UniFi requests, gateway rules and Keychain | [UniFi.swift](UniFam/UniFi.swift) |
| Usage reports, demo data and app blocking | [Activity.swift](UniFam/Activity.swift) |
| iCloud sharing and restore | [FamilySharing.swift](UniFam/FamilySharing.swift) · [CloudBackup.swift](UniFam/CloudBackup.swift) |
| Draft controls | [Schedule.swift](UniFam/Schedule.swift) · [Restrictions.swift](UniFam/Restrictions.swift) |

## Build from source

Open `UniFam.xcodeproj` in Xcode, select the **UniFam** scheme and an iPhone simulator, then run. To build from the command line on a Mac with Xcode installed, use

```sh
xcodebuild -project UniFam.xcodeproj -scheme UniFam \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

For a physical device, select your own signing team and bundle identifier. For iCloud testing, provision your own CloudKit container and update the entitlements and container references in CloudBackup.swift and FamilySharing.swift. Use a test network for live controls because they can interrupt connectivity.

UniFam is independent of Ubiquiti. Application icons in Activity include artwork from [Simple Icons](https://simpleicons.org/). Brand names and logos belong to their respective owners.
