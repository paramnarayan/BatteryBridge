# BatteryBridge

BatteryBridge is a native SwiftUI app that displays your paired iPhone's battery level and charging status in the Mac menu bar. Both apps communicate securely over the local network and support one paired iPhone per Mac.

## Features

- Battery percentage, charging status, and last update time.
- Secure device pairing, encrypted communication, and automatic reconnection.
- Manual synchronization, foreground updates, and best-effort iOS background refresh.
- Native Shortcuts integration for more precise battery readings and automated updates.
- Configurable low battery, charge target, and stale-reading notifications.
- Optional launch at login on macOS.

## Installation and pairing

**Requirements** — Xcode 27.3 or compatible later version, macOS 27.0 or later, iOS 26.6 or later, and both devices on the same local network.

1. Clone the project and open `BatteryBridgeMac.xcodeproj` in Xcode. For the current V1 release candidate, use the `release/v1-preparation` branch.
2. Select the **BatteryBridgeMac** scheme, choose My Mac, and run the app. Grant local network and notification permissions when requested.
3. Select the **BatteryBridgeIOS** scheme and your connected iPhone. Choose your Apple development team in Signing & Capabilities and enable Developer Mode if required. Build, run, and allow local network access.
4. Open BatteryBridge in the Mac menu bar, select **Pair iPhone**, and copy the pairing code.
5. On iPhone, select **Pair with Mac**, paste the complete code, and tap **Sync Now**. Confirm that the Mac displays the reading and the iPhone shows a successful sync.

Free Apple Personal Team provisioning expires after seven days. Rebuild and reinstall the iPhone app through Xcode when its provisioning profile expires.

If upgrading from a build with a different iOS bundle identifier, revoke the old Mac pairing and pair the new iPhone installation.

## Battery updates and accuracy

The foreground iPhone app listens for battery changes and polls approximately every 15 seconds. iOS controls the precision of its public battery API, so BatteryBridge can display a different percentage from the system status bar. Background refresh is opportunistic, especially when the iPhone is locked.

The dashboard labels its reading as an **iOS estimate** or **Shortcuts reading**. A recent Shortcuts measurement is used for up to one minute while the iOS estimate remains unchanged. The Mac displays the last accepted reading and indicates when it becomes stale.

## Shortcuts automation

1. Create a shortcut in Apple's **Shortcuts** app.
2. Add **Get Battery Level**, or **Get Battery Status** with **Battery Level** selected.
3. Add BatteryBridge's **Sync Battery to Mac** action and set its optional **Battery Percentage** input to the Battery Level variable from the previous action.
4. Run the shortcut to verify synchronization.
5. Optionally create a personal automation for **Charger**, **Battery Level**, **Wi-Fi**, or opening BatteryBridge. Set it to run the shortcut immediately when supported.

The native action uses the paired encrypted connection. Existing HTTP-based Shortcuts from earlier versions should be replaced with this action.

## Mac settings

Open BatteryBridge in the menu bar and choose **Settings** to configure:

| Setting | Default |
| --- | --- |
| Low battery alert | 20% |
| Charge target alert | 100% |
| Live connection freshness | 2 minutes |
| Background freshness | 15 minutes |
| Launch at login | Off |

To remove device access, choose **Revoke iPhone access** on the Mac and **Forget Mac** on the iPhone.

## Troubleshooting

- **Mac discovery or connection fails:** check local network permissions, ensure both devices are on the same network, and confirm BatteryBridge is running on the Mac.
- **Pairing fails:** paste the full code or revoke the old pairing and generate a new one.
- **Incorrect or stale readings:** run the native Shortcuts action with the Battery Level input, and check the last update time.
- **Missing alerts:** check BatteryBridge settings and macOS notification permissions.
- **Signing problems:** choose your Apple development team and let Xcode manage provisioning.

## Development and releases

The project uses SwiftUI, Network.framework, Bonjour, CryptoKit, Keychain, and App Intents. It includes the `BatteryBridgeMac` and `BatteryBridgeIOS` build schemes and XCTest suites. GitHub Actions builds both applications, runs tests, and packages the Mac release candidate.

```bash
bash scripts/package-mac.sh
```

This creates `dist/BatteryBridgeMac.zip` and its SHA-256 checksum for local testing.

BatteryBridge keeps pairing credentials in Keychain and stores preferences and battery snapshots locally. Keep pairing codes private.

See [CHANGELOG.md](CHANGELOG.md) for version history and [RELEASE.md](RELEASE.md) for the V1 release checklist.
