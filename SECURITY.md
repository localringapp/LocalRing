# Security & Privacy

Local Ring is designed to operate completely offline on your iPhone:

- **Ring authentication keys** are stored in the iOS Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never synced to iCloud Keychain or included in device backups).
- **Local history** is stored in SQLite with `completeUntilFirstUserAuthentication` file protection and `isExcludedFromBackup = true`.
- **Two-phone transfers** use an ephemeral encrypted QR exchange verified with Face ID, Touch ID, or device passcode.
- **No servers or telemetry** — the app has no backend, analytics SDK, or crash uploader.

## Reporting a vulnerability

If you discover a security or privacy issue (for example, key handling, local erasure, or transfer cryptography), please open a GitHub Security Advisory on the repository rather than posting exploit details publicly. Never attach real ring keys or personal health databases to a report.
