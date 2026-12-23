# Local Ring

[![Tests](https://github.com/nickwells01/LocalRing/actions/workflows/ci.yml/badge.svg)](https://github.com/nickwells01/LocalRing/actions/workflows/ci.yml)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Platform: iOS 18+](https://img.shields.io/badge/iOS-18%2B-lightgrey.svg)](ios/project.yml)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub_Sponsors-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/nickwells01)
[![Ko-fi](https://img.shields.io/badge/Ko--fi-Buy_me_a_beer-ff5e5b?logo=kofi&logoColor=white)](https://ko-fi.com/localring)

An independent iPhone app and Lock Screen widget for **Oura Ring 4** that keeps your data on your phone. It talks to the ring directly over Bluetooth, with no account, server, analytics or ads. Built in Swift and SwiftUI.

**More than raw readings.** Local Ring works out sleep and readiness scores on your phone, and shows your ring next to your Apple Watch and iPhone totals. Sleep is split into asleep and awake only. Deep and REM aren't shown because our estimates weren't believable.

<p align="center">
  <img src="docs/screenshots/demo.gif" width="45%" alt="A walk through the sample day and Activity by app, using fictional readings" />
</p>

<p align="center">
  <img src="docs/screenshots/welcome.png" width="32%" alt="Welcome screen with a preview of the day dial" />
  <img src="docs/screenshots/sample-day.png" width="32%" alt="The day dial showing a fictional sample day" />
  <img src="docs/screenshots/activity-by-app.png" width="32%" alt="Activity by app, comparing made-up sources" />
</p>

<p align="center"><sub>iPhone Duo simulator. All readings shown are fictional.</sub></p>

> **Independent project & wellness disclaimer:** Local Ring is an independent open-source project and is **not affiliated with, endorsed by, or sponsored by Oura Health Oy**. Oura and Oura Ring are trademarks of Oura Health Oy. Measurements and scores are personal wellness estimates only — do not use them to diagnose, treat, or make medical decisions.

---

## Features

- **Direct Bluetooth Low Energy sync** with Oura Ring 4 (`CoreBluetooth` + `AccessorySetupKit` for background reconnects).
- **100% on-device storage** — SQLite database protected with `CompleteUntilFirstUserAuthentication` and excluded from iCloud/iTunes backups; 16-byte ring auth key stored in the iOS Keychain (`ThisDeviceOnly`).
- **Day Dial & Trends** — sleep, resting heart rate, HRV, skin temperature deviation, readiness score, steps, calories, and optional bike ride detection.
- **On-demand spot readings** — live heart rate, HRV, and spot blood oxygen.
- **Read-only Apple Health integration** — compare your ring against Apple Watch / iPhone totals, view a one-time 7-day **Activity by app** breakdown, and run per-wearer step/calorie calibration automatically on-device. Local Ring never writes to Apple Health.
- **Lock Screen & Home Screen widgets** (`WidgetKit`) powered by an on-device App Group snapshot.
- **Offline two-phone key transfer** — encrypted QR handoff protected by Face ID / Touch ID / passcode so you can move to a new iPhone without resetting your ring.
- **Explore without pairing** — built-in fictional sample day and read-only Activity by app mode work with no ring or permissions.
- **Confirmed local erase** — wipe local history, profile, Health copies, widget snapshot, and Keychain keys from the iPhone.

---

## Try it on TestFlight

**[Join the beta](https://testflight.apple.com/join/yFVuZ8ek)** on an iPhone with iOS 18 or later. It has room for 100 testers.

You can look around without a ring. To pair one, use a spare or one you have already factory reset, and read the next section first. TestFlight builds share crash reports, basic usage and your feedback with the developer ([details](SECURITY.md)).

---

## Important before pairing a ring

- Local Ring installs its own 16-byte authentication key onto a **spare, unassigned, or freshly factory-reset Oura Ring 4** (blinking blue on its charger).
- **Do not reset your everyday ring** unless you understand that a factory reset erases unsynced readings on the ring and disconnects it from the official Oura app.
- To try the interface first without touching your ring, tap **Explore a sample day** or **Activity by app** on the welcome screen.

---

## Build & install on your iPhone

### Requirements

- A Mac with **Xcode 27.1 or later** (the iPhone Duo layouts need the iOS 27.1 SDK)
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`)
- An iPhone running **iOS 18 or later**
- An Apple developer account for signing. It has been tested with a paid membership only. Apps signed with a free Apple ID stop opening after 7 days and have to be reinstalled, and some capabilities may be unavailable.

### Steps

1. **Clone the repository**
   ```bash
   git clone https://github.com/nickwells01/LocalRing.git
   cd LocalRing
   ```

2. **Create your local signing config**
   ```bash
   cp ios/Config.local.xcconfig.example ios/Config.local.xcconfig
   ```
   Edit `ios/Config.local.xcconfig` and fill in your Apple Team ID and a unique reverse-DNS bundle ID:
   ```text
   DEVELOPMENT_TEAM = YOUR_TEAM_ID
   APP_BUNDLE_ID = com.yourname.localring
   APP_GROUP_ID = group.com.yourname.localring
   ```


3. **Generate the Xcode project & run**
   ```bash
   cd ios
   xcodegen generate
   open LocalRing.xcodeproj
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

Local Ring is free and open source — no subscriptions, no ads, and no tracking. If it's useful to you and you'd like to buy me a beer to support maintenance:

- **GitHub Sponsors:** [github.com/sponsors/nickwells01](https://github.com/sponsors/nickwells01)
- **Ko-fi:** [ko-fi.com/localring](https://ko-fi.com/localring)

---

## License & credits

Local Ring is licensed under the **GNU Affero General Public License v3.0 or later** ([`LICENSE`](LICENSE)).

Protocol documentation and references build on open-source community research:
- **[open_oura](https://github.com/Th0rgal/open_oura)** by Thomas Marchand — MIT License (full notice in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) and bundled in the app's About screen).

Versions up to 1.0 also drew on [Gadgetbridge](https://codeberg.org/Freeyourgadget/Gadgetbridge)'s Oura Ring 4 support (PR #6086, AGPL-3.0-or-later). That code has since been replaced. Thank you to its contributors.

See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for complete license texts and attributions.
