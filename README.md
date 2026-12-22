# BatteryBridge

BatteryBridge shows your paired iPhone battery level in the Mac menu bar. It uses the local network, a private paired connection, and Apple's battery and background task APIs. There is no cloud service.

## Personal installation

Requirements: Xcode 27.3 (or a compatible later Xcode), macOS 27.0 or later, and iOS 26.6 or later. Both devices need access to the same local network.

1. Clone this repository and open `BatteryBridgeMac.xcodeproj` in Xcode.
2. Select the `BatteryBridgeMac` scheme, choose My Mac, and run the app. Allow local network access when requested.
3. Select `BatteryBridgeIOS`, connect and select your own iPhone, and choose your Apple development team in Signing & Capabilities. Enable Developer Mode on the device if Xcode asks for it. Run the app and grant local network permission.
4. On the Mac, open the battery menu and select **Pair iPhone**, then **Copy pairing code**. In the iPhone app, select **Pair with Mac** and paste the complete code.
5. Select **Sync Now** on the iPhone. The Mac should display the phone name, reading, and last update source. A confirmed sync appears on iPhone when the Mac authenticates the reading.

This is a personal GitHub release project. The source is installed on iPhone using your own Xcode signing setup. Free Personal Team provisioning expires periodically (currently seven days). Replace expired builds by running them from Xcode again. The downloadable Mac ZIP is an ad-hoc-signed release candidate for local testing. Build and sign the Mac app from Xcode for routine personal installation.

If upgrading from an earlier iOS build, the corrected iOS bundle identifier may install a separate app. Revoke the old pairing in the Mac app, then pair the new iPhone app before deleting the previous app.

## Shortcuts

1. Open the iPhone app at least once, confirm pairing, and verify a foreground sync.
2. Open Shortcuts, choose Automation, and create a personal automation such as **Charger**, **Battery Level**, or **Wi-Fi**.
3. Add Apple's **Get Battery Level** action, then **Sync Battery to Mac**. Set its optional **Battery Percentage** input to the Battery Level result. Choose **Run Immediately** when the automation supports it. The app uses the Shortcuts measurement for up to one minute while the UIKit battery estimate remains unchanged. Otherwise it displays the UIKit estimate, whose precision is controlled by iOS.
4. Run the automation once while both devices are reachable. The action returns a confirmed percentage or an error.

The action uses the same paired encrypted connection as the application. Remove old **Get Contents of URL** HTTP actions from prior releases. The HTTP listener and its token have been retired.

Background refresh and automations depend on iOS scheduling and permissions. Locked-device delivery is opportunistic. The Mac retains the last confirmed reading and shows when it becomes stale.

## Mac preferences

Open the menu bar item, then **Settings**. Set low battery and charge-target alerts, adjust freshness thresholds, and optionally enable launch at login. Threshold notifications occur on crossings, including when the battery moves across the threshold between readings.

To remove access, choose **Revoke iPhone access** on Mac and **Forget Mac** on iPhone. A new pairing code is required for a new pairing.

## Troubleshooting

- No Mac found: verify both devices are on the same network, local network permissions are enabled, and BatteryBridge is running on Mac. Guest Wi-Fi may block peer-to-peer traffic.
- Pairing fails: confirm the whole pairing code was pasted. If the iPhone was reinstalled, revoke the old pairing and generate a new code.
- Old battery reading: open BatteryBridge or run the native Shortcut. Mac sleep and iOS suspension can delay updates.
- No alerts: check macOS System Settings → Notifications, and the BatteryBridge settings.
- Launch at login: if macOS requests approval, open Login Items settings and enable BatteryBridge.
- Xcode signing failure: select your own development team and compatible device, then let Xcode manage provisioning.

## Development and releases

The two shared schemes are `BatteryBridgeMac` and `BatteryBridgeIOS`. Run the tests with Xcode or use the GitHub Actions workflow. The workflow builds both targets, runs Mac unit tests and iPhone simulator tests, and uploads test results and the Mac release candidate.

Create a local Mac candidate with `bash scripts/package-mac.sh`. The ZIP and SHA-256 checksum appear under `dist/`. For final release validation follow [RELEASE.md](RELEASE.md).

BatteryBridge stores the pairing credential in the platform Keychain and keeps the last accepted battery snapshot and preferences locally. Pairing codes grant access and should be kept private.
