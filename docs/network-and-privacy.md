# Network and privacy

Core capture, storage, search, stacks, combine, export and clipboard actions have no network client. No accounts, analytics, crash-upload SDKs, remote previews or model downloads are used. Rich text is not rendered through HTML. File references do not grant the app permission to read their contents.

## Updates (Sparkle)

Updates use [Sparkle](https://sparkle-project.org) 2.10.1 (MIT). They are off by default. "Check Now…" in Settings › General or "Check for Updates…" in the menu bar is consent for one check; turning on "Check for updates automatically" lets Sparkle check on its schedule (about once a day). Winnel's encrypted setting is authoritative over Sparkle's own stored preference, and turning checks off takes effect immediately. Fixture and diagnostic modes never create the updater.

- **Feed:** `https://github.com/madeordinary/winnel/releases/latest/download/appcast.xml`. GitHub answers with a redirect to its release-asset host (currently `release-assets.githubusercontent.com`); the update archive is downloaded the same way from `https://github.com/madeordinary/winnel/releases/download/…`.
- **Data sent:** standard HTTPS connection metadata, including your IP address, and Sparkle's user agent naming Winnel's and Sparkle's versions. System profiling is off (`SUEnableSystemProfiling` false). No clipboard contents, paths, stack names, searches, account or installation identifier is sent.
- **Authentication:** the feed must carry an EdDSA signature (`SURequireSignedFeed`), each update archive is verified against Winnel's EdDSA public key before extraction (`SUVerifyUpdateBeforeExtraction`), and macOS verifies the Developer ID signature and notarization of the new app. The private key is held by the release operator and never stored in this repository.
- **Install:** nothing is downloaded automatically (`SUAllowsAutomaticUpdates` false). Sparkle shows what is available and downloads and installs only after you confirm; its bundled installer helper runs only for that confirmed install and then exits.

The operating system clipboard is observable by other local applications. App writes request current-host-only contents, but this does not retract other apps' observations. Capturing never alters someone else's clipboard to suppress Universal Clipboard. Copies that the system marks as arriving from another device through Universal Clipboard are skipped rather than recorded. Exclusions, source attribution and marker handling are best effort; pause is the clear option to stop collection. Polling can miss rapid copies.

App storage is encrypted at rest, including metadata. This does not protect against every program running as the user, a compromised/unlocked Mac, OS snapshots/backups or user-created exports. Clearing app data does not clear clipboard/exports/original files. A separate clear clipboard action rechecks the approved change counter; macOS exposes no atomic compare-and-clear API. No forensic erasure claim is made.

OS-controlled crash dumps are outside the app's erasure guarantee; Winnel never forwards them. Operational diagnostics contain codes/counts, not captured content. The synthetic test suite (`scripts/test-offline.sh`) runs under a macOS process sandbox denying network access; see [verification summary](verification.md#automated-tests). This establishes the exercised paths, not every OS path or a packet-level audit. Observation of optional update traffic remains a public-release gate.
