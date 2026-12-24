## Hi Pinger v1.0.0

First public release of **Hi Pinger** — a lightweight, pure AppKit macOS menu bar app for Huawei B315s-22 (HiLink) routers.

### Highlights
- **Pure AppKit Minimal UI** — Zero SwiftUI/Combine dependencies, fast launch, compact `288 pt` dark native menu, and full view/session release when closed.
- **Native `NSMenu` Behavior** — Keeps the macOS menu bar visible while open (including Full Screen and auto-hide modes) with a separate floating Settings window for full keyboard/password input.
- **Low Router Load** — Zero background requests while closed; polls `/api/device/signal` every 5s only when open, caches `/api/net/net-mode` (30s TTL), reuses sessions, and backs off on offline (`15s → 30s`) or auth/lockout errors (`60s`).
- **Low System Resource Usage** — Uses `sysctl(NET_RT_IFLIST2)` 64-bit counters on a background `DispatchSourceTimer`, pauses automatically during display/system sleep, resizes bundled logo assets, and runs `ICMP` ping in-process without spawning `/sbin/ping`.
- **4G LTE Band Lock & Signal Metrics** — Quick switching across `Auto 4G`, `Band 1`, `Band 3`, `Band 7`, `Band 8`, `Band 20`, `Band 38`, `B1 + B3`, and `3G / 4G`, plus live `RSRP`, `SINR`, and `RSRQ`.
- **Universal Binary** — Native support for both Apple Silicon (`arm64`) and Intel (`x86_64`) on macOS 11.0+.

### Security Fix
- Removed hardcoded router password fallback; defaults to standard `admin` until configured in Settings.

### Downloads
- `Hi-Pinger-v1.0.0-macOS-universal.dmg`
- `Hi-Pinger-v1.0.0-macOS-universal.zip`
- `SHA256SUMS.txt`

> **First Launch Note:** This build is ad-hoc signed (not notarized). If macOS Gatekeeper blocks it, right-click **Hi Pinger.app** → **Open**, or run `xattr -cr "/Applications/Hi Pinger.app"`.
