# BatteryBridge V1 personal release validation

Use this checklist before creating tag `v1.0.0`. A build or simulator result does not establish physical-device behavior. Keep V1 in release-candidate status until the checks below pass.

## Automated verification

- [x] Mac unit tests: 11 passed, including encrypted loopback, Keychain round-trip, timestamp validation and snapshot restoration.
- [x] iPhone unit and UI tests on an iOS 27.3 simulator (four unit tests and one UI test).
- [x] Mac menu and settings UI test on a local Mac with UI automation access (ad-hoc-signed runner, macOS 27.3).
- [ ] GitHub Actions workflow succeeds on the eventual release commit.
- [x] Mac Release configuration builds, ad-hoc signature verifies, and ZIP/checksum are generated and validated.

## Physical Mac and iPhone

- [x] Development-signed iOS build installed and launched on iPhone 14, iOS 26.6.2. The ad-hoc-signed Mac candidate launched on macOS 27.3.
- [ ] Verify the paired setup from README on both physical devices.
- [ ] Pair once and receive the first reading; verify the displayed device name, percentage, charging state and update source.
- [ ] Use Sync Now. The iPhone shows a confirmed synchronization time.
- [ ] Install the native Shortcuts action in charging and battery-level automations; test on an unlocked device and while locked when iOS permits.
- [ ] Verify local network permission denial and recovery.
- [ ] Disconnect and reconnect Wi-Fi, restart both apps and restart both devices. Verify automatic reconnection.
- [ ] Sleep and wake the Mac, lock the iPhone, and enable Low Power Mode. Verify last-known reading and freshness behavior, followed by recovery when the devices reconnect.
- [ ] Exercise low battery and charge target alerts. Duplicate readings do not generate repeat alerts. Change thresholds and verify preferences persist across relaunch.
- [ ] Enable launch at login, log out/in, and verify the menu item appears. Disable the setting and repeat.
- [ ] Revoke the device while connected; the old credential must fail, and a new pairing must work.
- [ ] Upgrade a previously paired build and verify credential/snapshot behavior. The corrected iOS bundle identifier requires pairing the new installation.
- [ ] Complete a 24-hour real usage soak with charging/discharging and network changes. Record any lost updates, reconnect failures, false alerts or crashes.

Record the OS versions, build commit, test date and outcomes here or in an issue. Do not mark physical checks passed based solely on simulator results.

## Publish personal release

1. Confirm the checklist has passed and the working tree contains only intended release changes.
2. Merge the reviewed release-preparation branch, then run CI on the final commit.
3. Run `bash scripts/package-mac.sh` on the release commit and verify the checksum. Use your intended Mac signing configuration for an installable build; the generated CI package is a local candidate, not a notarized distribution.
4. Create tag `v1.0.0` on that commit. Draft a GitHub Release with the changelog, Mac ZIP/checksum, and links to the source installation instructions. Publish after the release assets and instructions have been checked.
5. Retain the source tag and prior working release for rollback. Credentials are private and never included in artifacts.
