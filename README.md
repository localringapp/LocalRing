# OpenRing

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Platform: iOS 18+](https://img.shields.io/badge/iOS-18%2B-lightgrey.svg)](ios/project.yml)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub_Sponsors-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/nickwells01)
[![Ko-fi](https://img.shields.io/badge/Ko--fi-Buy_me_a_beer-ff5e5b?logo=kofi&logoColor=white)](https://ko-fi.com/openring)

An independent, local-first iPhone app and Lock Screen widget for **Oura Ring 4** — built in Swift & SwiftUI.

OpenRing talks directly to your ring over Bluetooth Low Energy, stores your history in an on-device SQLite database excluded from backups, and never uses an account, server, analytics SDK, or ad network.

> **Independent project & wellness disclaimer:** OpenRing is an independent open-source project and is **not affiliated with, endorsed by, or sponsored by Oura Health Oy**. Oura and Oura Ring are trademarks of Oura Health Oy. Measurements and scores are personal wellness estimates only — do not use them to diagnose, treat, or make medical decisions.

---

## Features

- **Direct Bluetooth Low Energy sync** with Oura Ring 4 (`CoreBluetooth` + `AccessorySetupKit` for background reconnects).
- **100% on-device storage** — SQLite database protected with `CompleteUntilFirstUserAuthentication` and excluded from iCloud/iTunes backups; 16-byte ring auth key stored in the iOS Keychain (`ThisDeviceOnly`).
- **Day Dial & Trends** — sleep, resting heart rate, HRV, skin temperature deviation, readiness score, steps, calories, and optional bike ride detection.
- **On-demand spot readings** — live heart rate, HRV, and spot blood oxygen.
- **Read-only Apple Health integration** — compare your ring against Apple Watch / iPhone totals, view a one-time 7-day **Activity by app** breakdown, and run per-wearer step/calorie calibration automatically on-device. OpenRing never writes to Apple Health.
- **Lock Screen & Home Screen widgets** (`WidgetKit`) powered by an on-device App Group snapshot.
- **Offline two-phone key transfer** — encrypted QR handoff protected by Face ID / Touch ID / passcode so you can move to a new iPhone without resetting your ring.
- **Explore without pairing** — built-in fictional sample day and read-only Activity by app mode work with no ring or permissions.
- **Confirmed local erase** — wipe local history, profile, Health copies, widget snapshot, and Keychain keys from the iPhone.

---

## Important before pairing a ring

- OpenRing installs its own 16-byte authentication key onto a **spare, unassigned, or freshly factory-reset Oura Ring 4** (blinking blue on its charger).
- **Do not reset your everyday ring** unless you understand that a factory reset erases unsynced readings on the ring and disconnects it from the official Oura app.
- To try the interface first without touching your ring, tap **Explore a sample day** or **Activity by app** on the welcome screen.

---

## Build & install on your iPhone

### Requirements

- A Mac with **Xcode 16+** (iOS 18 SDK or newer)
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`)
- An iPhone running **iOS 18 or later**
- An Apple Developer account (a **free Apple ID** can build and run on your own iPhone for 7 days at a time, though **paid Apple Developer** accounts are required for App Group widgets, HealthKit background delivery, and 1-year signing)

### Steps

1. **Clone the repository**
   ```bash
   git clone https://github.com/nickwells01/OpenRing.git
   cd OpenRing
   ```

2. **Create your local signing config**
   ```bash
   cp ios/Config.local.xcconfig.example ios/Config.local.xcconfig
   ```
   Edit `ios/Config.local.xcconfig` and fill in your Apple Team ID and a unique reverse-DNS bundle ID:
   ```text
   DEVELOPMENT_TEAM = YOUR_TEAM_ID
   APP_BUNDLE_ID = com.yourname.openring
   APP_GROUP_ID = group.com.yourname.openring
   ```
   *(If you use a free Apple ID without App Groups or HealthKit background delivery, you can also remove the widget target or toggle capabilities in Xcode's **Signing & Capabilities** tab.)*

3. **Generate the Xcode project & run**
   ```bash
   cd ios
   xcodegen generate
   open OpenRing.xcodeproj
   ```
   Select your iPhone as the run destination in Xcode and press **Run (`⌘R`)**.

### Run unit tests

```bash
swift test --package-path OuraKit
```

---

## Project structure

- `OuraKit/` — Swift package shared by the app and widget: BLE wire protocol, history sync, event decoders, SQLite store, sleep/readiness/activity calculators, per-wearer calibration, encrypted phone transfer, and unit tests.
- `ios/App/` — SwiftUI iPhone app (Today, Trends, Ring, Onboarding, AccessorySetupKit pairing, read-only HealthKit bridge, motion/ride detection, local erase).
- `ios/Shared/` — Day Dial, visual theme, and widget views shared between app and widget.
- `ios/Widget/` — Lock Screen & Home Screen `WidgetKit` extension.
- `ios/UITests/` — Clean-install XCUITest suite.
- `tools/make_icon.py` — Script that generates the app icon (`Pillow` + `numpy`).

---

## Support / buy me a beer

OpenRing is free and open source — no subscriptions, no ads, and no tracking. If it's useful to you and you'd like to buy me a beer to support maintenance:

- **GitHub Sponsors:** [github.com/sponsors/nickwells01](https://github.com/sponsors/nickwells01)
- **Ko-fi:** [ko-fi.com/openring](https://ko-fi.com/openring)
<!-- Uncomment and add your handle once created:
- **Buy Me a Coffee:** [buymeacoffee.com/YOUR_BMC_HANDLE](https://buymeacoffee.com/YOUR_BMC_HANDLE)
-->

---

## License & credits

OpenRing is licensed under the **GNU Affero General Public License v3.0 or later** ([`LICENSE`](LICENSE)).

Protocol documentation and references build on open-source community research:
- **[open_oura](https://github.com/Th0rgal/open_oura)** by Thomas Marchand — MIT License (full notice in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) and bundled in the app's About screen).
- **[Gadgetbridge](https://codeberg.org/Freeyourgadget/Gadgetbridge)** (Oura Ring 4 support, PR #6086) by the Gadgetbridge contributors — AGPL-3.0-or-later.

See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for complete license texts and attributions.
