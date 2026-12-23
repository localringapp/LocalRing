# Contributing to Local Ring

Contributions, bug reports, and pull requests are welcome.

## Privacy rule (important)

Never include personal health data, SQLite databases (`*.db`), ring authentication keys (`*.key`), Bluetooth device addresses/serial numbers, diagnostic logs, Apple signing keys (`*.p8`), or screenshots showing real health metrics in issues or pull requests. Use the built-in **Explore a sample day** mode or synthetic test data instead.

## Local development

1. Run the core package test suite before opening a PR:
   ```bash
   swift test --package-path OuraKit
   ```
2. Keep `ios/Config.local.xcconfig` untracked — never commit your Apple Team ID or personal bundle identifier.
3. Keep `Health.swift` strictly read-only (empty `toShare` set).

## Licensing

By submitting a contribution to Local Ring, you agree that your contribution is licensed under the project's license (**GNU AGPL-3.0-or-later**).

You also allow the maintainer to distribute builds that include it through Apple's TestFlight and App Store, whose terms add restrictions that the AGPL alone doesn't permit.
