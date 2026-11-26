<p align="center"><img src="assets/afterfin-mark.png" width="112" alt="AfterFin logo"></p>
<h1 align="center">AfterFin</h1>
<p align="center">A native Jellyfin client for classic iOS · iOS 9 · ARMv7</p>

AfterFin is an independent MIT-licensed fork of [NineFin](https://github.com/LukeLeFox/NineFin) 0.7.5 by LukeLeFox. It keeps the native UIKit/AVPlayer architecture, no browser or server bridge. It is intended for older iPads and iPhones, including iPad 2. It is not an official Jellyfin client.

**Bring your Jellyfin library back to your classic iPad or iPhone.**

## Download

[Download AfterFin 1.1.0 (IPA)](https://github.com/GodsQuantum/AfterFin/releases/download/v1.1.0/AfterFin_1.1.0_iphoneos-arm.ipa) · [Releases](https://github.com/GodsQuantum/AfterFin/releases)

Install on a compatible jailbroken iOS 9 device with AppSync Unified and a trusted IPA installer. Connect using your Jellyfin server URL and your own account. Prefer HTTPS. AfterFin has its own bundle ID, Keychain service and background transfer identifier; it can coexist with NineFin. Existing NineFin credentials are not imported.

## 1.1.0 — profiles and playback

- Save and switch profiles on the same or different servers via the account button. Existing AfterFin sessions migrate automatically. Tokens, image cache keys and download ownership are isolated by server and user. No new stored passwords. Unknown-owner offline downloads are retained, not exposed to another profile.
- Four playback modes: Compatible H.264 (default), Automatic, Direct play, and Remux (direct stream). AVPlayer still chooses the actual device decoder; there is no explicit software-decoder engine.
- Server-generated playback URLs, audio/subtitle selection, HLS subtitle burn-in negotiation and errors when a strict direct mode cannot meet the selection.
- Modern HTTPS compatibility uses the platform trust first, then isolated hostname/chain validation with official GTS Root R4 and ISRG Root X1 anchors. Both API and AVAssetResourceLoader authentication callbacks are implemented. No system trust-store changes or unconditional certificate acceptance.

## 1.0.2 — visual identity

The icon is derived from the official Jellyfin purple-to-blue triangular silhouette, with a distinct play symbol and a full-bleed dark background. Native iOS supplies the corner mask; there is no inner app-icon frame. The executable and account handling are unchanged. Artwork source and attribution: [assets/ARTWORK.md](assets/ARTWORK.md).

## Features

- Native library, global search, favorites, Continue Watching and Next Up.
- Multiple servers, saved account sessions, offline movie/episode/season downloads, background download queue and progress synchronization inherited from NineFin.
- English, French, Simplified Chinese and Italian. System language detection and manual language selection on login and in the menu.
- Original teal/navy visual identity, centered tablet login, readable controls, improved detail title typography.
- Conservative H.264 720p, 8-bit, 30 fps, AAC stereo HLS output profile for legacy hardware. Default 4 Mbps; choose 0.8–8 Mbps.
- Select audio and subtitle tracks before playback. Server-selected subtitles (Automatic) by default, or explicitly select a track or Off. Selected subtitle track is tied to the correct media source, with explicit HLS burn-in requested for compatibility with older AVPlayer. Original local downloads are not guaranteed to support every subtitle format.
- Same-origin playback URL checks; no cross-origin authorization token attachment.

## Compatibility and validation

- iOS 9.0+, ARMv7; built using the Theos toolchain and iOS 9.2 SDK.
- Native IPA build, installation and executable integrity verified on an iPad 2 running iOS 9.3.5.
- 6 automated checks: localization coverage, IPA identity/architecture/signature/anchor hashes, playback source contract, profile isolation contract, TLS contract and read-only Jellyfin server discovery (12.4.0).
- 1.1.0 installed and launched on iPad 2; existing saved profile migration verified. Native compiled API transport returned HTTP 200 for the Jellyfin public-info endpoint; wrong-host TLS certificate rejected. The owner subsequently confirmed successful use of this release. Detailed playback-mode and two-account switching qualification still require device interaction.
- The owner’s playback feedback is positive, but the complete matrix of media formats, subtitle burn-in, downloads and visual UI checks is **not yet certified**. If playback is problematic, try 2.5 or 4 Mbps and choose the subtitle track in the details screen before playing. No promise of bug-free playback across all media or servers.

## Screenshots

No validated device capture of AfterFin 1.1.0 is currently available. Public captures must use a demonstration server and synthetic content. The inherited NineFin reference screenshots in [upstream documentation](https://github.com/LukeLeFox/NineFin/tree/v0.7.5/docs/screenshots) show the original app, not this fork.

## Build and test

Requires Linux, Python 3 and Theos with its ARMv7 clang/ldid toolchain and an iOS 9.2 SDK. The default native package contains no external runtime or private endpoint.

```sh
python3 scripts/build_ipa.py
python3 tests/test_package.py
```

Optional: set `JF_API_BASE` to a server you are authorized to query for a read-only public version check. The original Theos Makefile is retained. `scripts/brand.py` regenerates the icon and launch assets.

## Credits and license

Original NineFin implementation and MIT license: LukeLeFox. AfterFin code changes: GodsQuantum. [MIT license for code](LICENSE). The Jellyfin-derived logo and its raster derivatives are licensed [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/), with attribution and source in [assets/ARTWORK.md](assets/ARTWORK.md). Jellyfin is a trademark of its respective owners. This community project is not endorsed by Jellyfin or the NineFin upstream maintainer.
