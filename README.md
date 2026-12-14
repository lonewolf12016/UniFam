# UniFam

UniFam is an independent iPhone app for families using a UniFi home network. A parent can group devices by child, pause internet access and see the traffic UniFi reports. The app is built with Swift and SwiftUI for iOS 18 and later.

**Try it without connecting a network.** Choose **Try demo instead** during setup. The sample profiles and devices let you explore the dashboard without a UniFi key.

## What happens when you tap a control?

| Action | What the app does |
| --- | --- |
| Pause or resume | Uses a UniFi policy for the devices linked to that profile. The dashboard checks the gateway for policy status. |
| Block all or unblock all | Applies the action across profiles. Check for any profiles that UniFi couldn't confirm. |
| Activity → Top apps → Block app | Targets a reported application on a selected device. Timed blocks use the gateway's time zone and must end the same day. |
| Edit schedules, category restrictions or daily limits | Saves drafts. These settings have no effect on network access in this version. |

Activity shows network usage and domains detected by UniFi. It cannot establish screen time or a complete browsing history. Reporting varies by network and device. Controls apply to traffic passing through the managed gateway. Live enforcement and two-parent sync still need end-to-end testing.

## Where data goes

- [Setup](UniFam/WelcomeSetup.swift) lets a parent select a console, site and networks. [UniFi.swift](UniFam/UniFi.swift) sends authenticated requests to Ubiquiti via `api.ui.com`. Device artwork can load from `static.ui.com`.
- [UniFamApp.swift](UniFam/UniFamApp.swift) manages local profiles, device links and pause state. [Activity.swift](UniFam/Activity.swift) handles usage reports and device details.
- The API key is stored in Keychain. Personal iCloud Keychain storage is optional. Each parent supplies their own key. The shared household configuration excludes the key.
- [Private backup](UniFam/CloudBackup.swift) and [household sharing](UniFam/FamilySharing.swift) use Apple's CloudKit. Sharing can include profile information, linked devices and settings.

Please keep API keys, network identifiers, family details, screenshots of live networks and raw diagnostics out of public issues.

## Build from source

Open `UniFam.xcodeproj` in Xcode, select the **UniFam** scheme and an iPhone simulator, then run. To build from the command line on a Mac with Xcode installed, use

```sh
xcodebuild -project UniFam.xcodeproj -scheme UniFam \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

For a physical device, select your own signing team and bundle identifier. For iCloud testing, provision your own CloudKit container and update the entitlements and container references in CloudBackup.swift and FamilySharing.swift. Use a test network for live controls because they can interrupt connectivity.

UniFam is independent of Ubiquiti. Application icons in Activity include artwork from [Simple Icons](https://simpleicons.org/). Brand names and logos belong to their respective owners.
