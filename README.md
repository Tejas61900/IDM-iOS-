# IDM iOS

A clean-room, multi-threaded download manager & media sniffer browser for iOS inspired by 1DM.

## Features
- **Multi-Threaded HTTP Range Engine:** Splits downloads into up to 16 parallel connections with pause/resume, auto-retry, live speed/ETA, and per-thread progress bars.
- **Built-in Browser + Media Sniffer:** `WKWebView` with ad/popup blocking and automatic detection of `.mp4`, `.m3u8` (HLS), audio, and archive links via a floating download badge.
- **Parallel HLS (`.m3u8`) Downloader:** Parses master/media playlists, downloads segments concurrently (with AES-128 decryption support), and merges them locally.
- **Files App Integration:** Saves completed downloads to `On My iPhone → IDM iOS` with QuickLook preview and Share Sheet export.
- **Wake-Lock Mode:** Optional screen-awake toggle during active downloads so iOS doesn't suspend large transfers.

## Sideloading the `.ipa`
1. Download `IDM-iOS-ipa` from the **Actions** tab of this repository and unzip to get `IDM-iOS.ipa`.
2. Install using **SideStore**, **AltStore**, or **Sideloadly**.
