# Hi Pinger

Lightweight, pure AppKit macOS menu bar utility for **Huawei B315s-22** (HiLink) routers.

Displays live download/upload speed right in the menu bar and gives quick access to LTE signal metrics (`RSRP`, `SINR`, `RSRQ`), 4G LTE band locking, and a built-in HTTP/ICMP host pinger — with minimal CPU, RAM, and router load.

## Features

- **Menu Bar Speed Monitor** — Live download/upload rates (`MB/s` or `Mbps`, `Both` / `↓ Only` / `↑ Only`) using `sysctl(NET_RT_IFLIST2)` with 64-bit counters and sleep/wake pausing.
- **Native Menu Bar Dropdown (`NSMenu`)** — Keeps the macOS menu bar visible while open (including in Full Screen and auto-hide modes) and releases UI views immediately when closed.
- **Router-Friendly Signal Polling** — **0 router requests** when closed; polls `/api/device/signal` every 5 seconds only while open (with cooldowns, `/api/net/net-mode` caching, session reuse, and offline/auth backoff to prevent login lockouts).
- **Signal Metrics** — Live `RSRP` (color-coded), `SINR`, and `RSRQ`.
- **4G LTE Band Lock** — Quick switching for `Auto 4G`, `Band 1`, `Band 3`, `Band 7`, `Band 8`, `Band 20`, `Band 38`, `B1 + B3`, and `3G / 4G`.
- **Host Pinger** — Toggleable `HTTP HEAD` or in-process `ICMP` ping (no `/sbin/ping` subprocess) with configurable target host and interval.
- **Pure AppKit, Minimal Footprint** — No SwiftUI, no Combine, no Xcode project required.

## Requirements

- macOS 11.0 (Big Sur) or later
- Apple Silicon (`arm64`) or Intel (`x86_64`) — universal binary
- Huawei B315s-22 (or compatible HiLink API router) reachable on your LAN

## Installation

1. Download the latest `Hi-Pinger-v1.0.0-macOS-universal.dmg` (or `.zip`) from [Releases](https://github.com/ishara-madu/HiPinger/releases).
2. Drag **Hi Pinger.app** into **Applications**.
3. Since the app is ad-hoc signed (not notarized with a paid Apple Developer ID), macOS Gatekeeper may block the first launch:
   - Right-click **Hi Pinger.app** → **Open** → **Open**, **or** run:
     ```bash
     xattr -cr "/Applications/Hi Pinger.app"
     ```
4. Click the speed indicator in the menu bar, click the **gear icon**, and enter your router IP, username, and admin password.

## Build from Source

Requires macOS Command Line Tools (`xcode-select --install`). No Xcode app needed.

```bash
# Local build and launch
./build.sh

# Build universal release artifacts (.dmg, .zip, SHA256SUMS.txt)
./release.sh 1.0.0
```

## Security Note

- Credentials are stored locally on your Mac in `UserDefaults` (`com.local.hipinger`) and sent only to your configured router URL.
- The app defaults to `192.168.8.1` / `admin` / `admin` until you configure your own credentials in Settings.
- All router requests use `http://` only if your router uses plain HTTP on your local network (configure `https://` in Settings if your router supports it).

## Disclaimer

This project is intended for personal management of your own router. Use responsibly and verify router settings before locking LTE bands.
