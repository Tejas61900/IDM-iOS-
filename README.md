<p align="center">
  <img src="docs/screenshots/hero.png" alt="IDM iOS — 32-Thread 5G Download Manager for iOS" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/Tejas61900/IDM-iOS-/releases/latest">
    <img src="https://img.shields.io/badge/Release-v2.0.0-06B6D4?style=for-the-badge&logo=apple&logoColor=white" alt="Latest Release v2.0.0" />
  </a>
  <a href="https://github.com/Tejas61900/IDM-iOS-/actions/workflows/build-ipa.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/Tejas61900/IDM-iOS-/build-ipa.yml?branch=main&style=for-the-badge&label=CI%20Build" alt="CI Build Status" />
  </a>
  <img src="https://img.shields.io/badge/iOS-16.0%2B-111827?style=for-the-badge&logo=ios&logoColor=06B6D4" alt="iOS 16.0+" />
  <img src="https://img.shields.io/badge/Swift-5.9-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 5.9" />
  <img src="https://img.shields.io/badge/App%20IDs-1%20Only-10B981?style=for-the-badge" alt="1 App ID Only" />
</p>

<h3 align="center">
  High-speed, open-source 32-thread 5G download manager, ad-block browser &amp; HLS grabber for iOS.<br/>
  Zero tracking. Zero ads. Built transparently from source via GitHub Actions.
</h3>

<p align="center">
  <a href="https://github.com/Tejas61900/IDM-iOS-/releases/download/latest/IDM-iOS.ipa"><strong>⬇ Download Latest IPA (v2.0.0)</strong></a>
  &nbsp;&bull;&nbsp;
  <a href="https://github.com/Tejas61900/IDM-iOS-/releases/download/latest/source.json"><strong>📦 SideStore / AltStore Source Feed</strong></a>
  &nbsp;&bull;&nbsp;
  <a href="#-installation"><strong>🚀 Install Guide</strong></a>
  &nbsp;&bull;&nbsp;
  <a href="#-security--transparency"><strong>🔒 Security &amp; Trust</strong></a>
</p>

---

## 📱 Screenshots

<p align="center">
  <img src="docs/screenshots/downloads.png" alt="32-Thread 5G Downloads & Live Merging" width="31%" />
  &nbsp;
  <img src="docs/screenshots/files.png" alt="Smart Categorized Files & SHA-256 Verifier" width="31%" />
  &nbsp;
  <img src="docs/screenshots/settings.png" alt="5G Engine Settings & Queue Gates" width="31%" />
</p>

---

## ✨ Key Features

| Category | Capabilities |
| :--- | :--- |
| **🧲 Native BitTorrent & Magnet (v2.0)** | Pure-Swift BitTorrent engine (`BEP 3/7/9/10/15/23`) with `magnet:?` & `.torrent` ingestion, HTTP/HTTPS + UDP trackers, IPv4 & IPv6 compact peers, **File Selector**, **Sequential Download**, SHA-1 piece verification, `RLIMIT_NOFILE` raise, and POSIX streaming I/O (zero mmap Jetsam kills). |
| **⚡ 32-Thread 5G Engine** | Splits HTTP Range downloads into **8T / 16T / 24T / 32T** parallel streams with real-time per-thread progress bars, live speed, and ETA. |
| **🧲 Dynamic Chunk Stealing** | Automatically bisects slow tail chunks (`≥ 2 MB`) when fast threads finish so 5G downloads never stall at 99%. |
| **🧩 Atomic Resumable Merge** | Merges multi-GB files in-place using **~1× disk space** (instead of 2×) inside a hidden temp file—resumable if interrupted, never leaves half-written corrupt files in **Files**. |
| **🔄 Refresh Expired Links** | Detects HTTP `401 / 403 / 410` expired signed CDN links without deleting your saved chunks—paste a fresh link, verify size via `GET Range`, and resume right where you left off. |
| **🌐 Browser + Split HLS Muxer** | Multi-tab `WKWebView` with private tabs, bookmarks, ad/popup blocker, **cookie/session forwarding**, `.mp4`/`.m3u8` sniffer, **Split HLS (`#EXT-X-MEDIA`) Audio+Video** with lossless `AVAssetExportPresetPassthrough` `.mp4` muxing, and AES-128 decryption. |
| **📦 Streaming ZIP / ZIP64 Extractor** | Extracts multi-GB (>4 GB) ZIP64 archives right inside **Files** using Apple's native `Compression` framework (~1 MB constant RAM), with Zip Slip path-traversal protection, CRC-32 checks, and optional auto-delete. |
| **🌙 Overnight Queue Scheduler** | Native `BGProcessingTask` scheduler lets iOS wake IDM iOS while plugged in overnight to finish paused or queued downloads unattended. |
| **🛡️ Streaming SHA-256 / MD5** | Built-in `CryptoKit` checksum verifier that streams multi-GB files in 2 MB blocks (~2 MB RAM) with instant match/mismatch verification. |
| **🗂️ Smart Category Folders** | Automatically sorts finished files via instant zero-copy APFS moves into **Videos**, **Audio**, **Archives**, **Documents**, and **Other**, exposed directly in Apple's **Files** app (`On My iPhone → IDM iOS`). |
| **📋 Batch Queue & Controls** | Paste multi-line URL lists, cap download speed (token-bucket limiter), enforce **Wi-Fi-Only** or **Battery-Threshold** pause gates, and hand off 4K MKV/Atmos videos to **VLC / Infuse / Outplayer** in one tap. |
| **🔗 Zero-App-ID Safari Capture** | Trigger downloads straight from Safari or Apple Shortcuts via `idmios://add?url=<encoded-url>` without burning extra free Apple ID extension slots. |

---

## 🚀 Installation

### Option 1: SideStore / AltStore Auto-Updating Source (Recommended)
Add this official feed URL in **SideStore** or **AltStore** (*Sources → `+`*) to get 1-tap updates whenever a new version ships:

```text
https://github.com/Tejas61900/IDM-iOS-/releases/download/latest/source.json
```

### Option 2: Direct `.ipa` Sideload
1. Download the latest unsigned **[IDM-iOS.ipa](https://github.com/Tejas61900/IDM-iOS-/releases/download/latest/IDM-iOS.ipa)** from GitHub Releases.
2. Open it in **SideStore**, **AltStore**, **Sideloadly**, or **LiveContainer** (uses only **1 App ID** and **0 extensions**, so it works cleanly on free Apple IDs and inside LiveContainer).

### Bonus: Safari Share Sheet via Apple Shortcuts (0 Extra App IDs)
Create a 2-action Apple Shortcut named **Send to IDM iOS** (enable *Show in Share Sheet* for URLs):
1. **URL Encode** `Shortcut Input`
2. **Open URLs** → `idmios://add?url=[URL Encoded Text]`

---

## 🔒 Security & Transparency

- **100% Open-Source Swift:** Every line of code is inspectable right here in `Sources/`—zero obfuscated binaries, zero closed-source SDKs, and zero third-party ad or analytics frameworks.
- **Zero Telemetry:** IDM iOS makes **no** background requests to developer servers. Network traffic goes strictly to the URLs you download or browse.
- **Reproducible CI Builds:** Every `.ipa` published under GitHub Releases is compiled directly from `main` by GitHub's hosted `macos-latest` runners (see [`.github/workflows/build-ipa.yml`](.github/workflows/build-ipa.yml)), verified with automated XCTest simulator runs and `unzip -t` archive checks before publishing.
- **SideStore / Free Apple ID Safe:** Uses **1 App ID** and **0 App Group extensions**, keeping your 10-App-ID weekly budget free.

---

## 🗺️ Roadmap

- **v2.0.0 (Current):** Native Pure-Swift BitTorrent & Magnet engine (`BEP 3/7/9/10/15/23`), `magnet:` URL scheme & `.torrent` document import, HTTP/HTTPS + UDP trackers, IPv4/IPv6 peers, File Selector, Sequential Download, POSIX streaming disk I/O (still **1 App ID**, **0 extensions**, **< 2 MB IPA**).
- **v1.4.0:** Split HLS Audio+Video (`#EXT-X-MEDIA`) + lossless fMP4 `.mp4` muxing, streaming ZIP / ZIP64 archive extractor (~1 MB RAM, Zip Slip & CRC-32 verified), and overnight `BGProcessingTask` queue scheduler.
- **v1.3.0:** Dynamic Chunk Stealing, Refresh Expired Signed URLs, Token-Bucket Speed Limiter, Streaming SHA-256/MD5 Verifier, Smart Category Folders, Batch URL Queue, Wi-Fi/Battery Gates, `idmios://` URL Scheme, External Player Handoff.

---

## 🛠️ Building From Source

```bash
brew install xcodegen
git clone https://github.com/Tejas61900/IDM-iOS-.git
cd IDM-iOS-
xcodegen generate
open IDMiOS.xcodeproj
```

<p align="center">
  <sub>Built with Swift 5.9 &amp; SwiftUI for iOS 16+ &bull; Maintained by the IDM iOS Team</sub>
</p>
