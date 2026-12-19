# How Winnel compares

This comparison summarizes documented, publicly verifiable differences between Winnel and other macOS clipboard tools. Features listed for other apps reflect their public documentation rather than runtime benchmarks by Made Ordinary.

| Capability | Winnel | Maccy | EcoPaste | CopyQ | Paste / PastePal | macOS 26+ Spotlight |
|---|---|---|---|---|---|---|
| **License & price** | MIT · Free | MIT · Free (paid MAS) | Apache · Free | GPL · Free | Proprietary · Paid | Built-in |
| **Native Swift / AppKit** | Yes | Yes | No (Tauri/React) | No (C++/Qt) | Yes | Yes |
| **Always-on at-rest encryption** | Yes (AES-GCM, fail-closed) | No (plain SQLite) | Backups only | Opt-in password | Platform/iCloud | OS local |
| **Zero telemetry & opt-in capture** | Yes | Local only | Local only | Local only | Varies | Opt-in |
| **Ordered Saved Stacks & Combine** | Yes | No | Basic groups | Tabs / scripts | Pinboards | No |
| **Explicit sequential Paste Queue** | Yes (never intercepts `⌘V`) | No | No | Scripted | Paste Stack (some paid apps) | No |
| **15 local text transforms & Snippets** | Yes (no keylogging) | No | No | Scripts | Limited | No |
| **Signed & notarized direct DMG** | Yes + EdDSA Sparkle | Yes + Homebrew | Yes | Unsigned (cask disabled) | Yes | Built-in |
| **Direct Paste on Return** | Planned (`v0.3.0`, Copy-only today) | Yes | Yes | Yes | Yes | No |
| **On-device image OCR** | Planned (`v0.4.0`) | Yes | Yes | Plugin | Yes | No |
| **Cross-device cloud sync** | Out of scope (local-first) | No | No | No | Yes (iCloud) | Universal Clipboard |
| **Platform target** | Apple Silicon · macOS 14+ *(tested on macOS 27; 14–26 verification open)* | macOS 14+ | Cross-platform | Cross-platform | macOS / iOS | macOS 26+ |

## Where Winnel fits best

- You want **always-on encrypted local storage** with fail-closed recovery and inspectable MIT source.
- You collect multi-item research, links, notes, and `#tags` into **ordered stacks** you can combine, export, or paste sequentially without modifying how `⌘V` works, alongside reusable explicit-copy local **snippets**.
- You want a **native Swift** visual card-and-list interface with zero subscriptions, accounts, telemetry, or WebView overhead.

## Honest current caveats

- **Copy-only today:** Direct paste into other apps stays off until verified app profiles ship in `v0.3.0`; pressing Return copies to the clipboard and you press `⌘V`.
- **Single-Mac local storage:** Winnel does not sync clipboard history to the cloud.
- **Verification scope:** See [docs/verification.md](verification.md) for what has and has not been observed natively on macOS 14–27.
