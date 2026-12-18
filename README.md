<div align="center">

<img src="Assets/Slipstream-icon.png" alt="Slipstream App Icon" width="128" height="128" />

# Slipstream

### Smart Dock Auto-Hide & Smooth Desktop Switching for macOS

A lightweight, native macOS menu-bar utility that gets the Dock out of your way without resizing your windows, and makes switching between Spaces feel effortless and responsive — with **System Integrity Protection (SIP) fully enabled**.

<p>
  <a href="https://github.com/haija/Slipstream/releases/latest">
    <img src="https://img.shields.io/badge/Download-Latest%20DMG-FF6B1A?style=for-the-badge&logo=apple&logoColor=white" alt="Download Latest DMG" />
  </a>
  <a href="https://haija.github.io/Slipstream/">
    <img src="https://img.shields.io/badge/Website-Product%20Page-1E222B?style=for-the-badge&logo=safari&logoColor=FF8C42" alt="Product Page" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-MIT%20%2F%20MPL--2.0%20%2F%20Apache--2.0-1E222B?style=for-the-badge" alt="License" />
  </a>
</p>

<p>
  <strong>Apple Silicon</strong> &nbsp;·&nbsp; <strong>macOS 27</strong> &nbsp;·&nbsp; <strong>SIP Enabled</strong> &nbsp;·&nbsp; <strong>100% Local &amp; Open Source</strong>
</p>

<br />

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="Assets/hero.jpg" />
  <img src="Assets/slipstream-demo.gif" alt="Animated showcase demonstrating Slipstream smart Dock auto-hide on small-window overlap and maximized windows, smooth Spaces switching, and instant click readiness compared to native macOS" width="100%" />
</picture>

<p><sub>Animated product showcase · <a href="https://haija.github.io/Slipstream/#showcase">Watch the 60 fps HD video with audio on the Product Page</a></sub></p>

</div>

---

## Why Slipstream?

macOS gives you two Dock extremes — always visible (eating vertical space on every window) or always hidden (constantly making you hunt for it) — and pairs them with a slow, springy desktop-switching animation that locks out clicks until the bounce settles.

**Slipstream fixes both together, natively:**

- **Zero-Resize Smart Dock Auto-Hide** — Keeps your native macOS Dock visible when you have space, and smoothly hides it as soon as a focused window overlaps it (with a brief 120 ms stability check to prevent flicker) — without ever shrinking or shifting maximized windows.
- **Smooth, Tunable Desktop Switching** — Replaces macOS's sluggish `Control + Left / Right` bounce with a smooth, native-derived continuous slide whose duration you control — from **Instant** up to **600 ms**, or **Native Pace (No Bounce)**.
- **Coordinated Transitions** — Coordinates early Dock hiding and a 650 ms reveal hold across chained desktop switches so rapid switches avoid repeated Dock hide/show oscillation.
- **Faster Trackpad Release *(Experimental)*** — Keeps native 1:1 finger tracking while you swipe, then settles cleanly after release without macOS's lingering rubber-band tail.
- **Safe & Respectful** — No SIP changes, no kernel extensions, no privileged helpers, no network calls, and automatic restoration of your original Dock auto-hide preference when you stop or quit Slipstream.

---

## Smart Dock Auto-Hide (Zero Window Resizing)

<p align="center">
  <img src="Assets/feature-dock.jpg" alt="Smart Dock Auto-Hide comparison: visible with small windows, cleanly tucked away for full-height maximized windows" width="100%" />
</p>

Most Dock auto-hide utilities toggle macOS's Dock state in a way that causes maximized windows to jump and shrink every time the Dock appears. Slipstream uses a tested native overlay reservation approach so full-height windows keep every vertical pixel.

- **Visible when clear, gone when overlapping** — Automatically reveals the native bottom Dock when the active window leaves room, and hides it when a window reaches the Dock zone.
- **Smart popup & dialog handling** — Recognizes browser account popups and small transient bubbles without mistakenly revealing the Dock over a maximized browser.
- **Sleep, wake, display & fullscreen safe** — Pauses cleanly across sleep/lock, monitor changes, and native fullscreen Spaces, and uses a lightweight guardian process to restore your original Dock preference if the app ever exits unexpectedly.

---

## Smooth Desktop Switching

<p align="center">
  <img src="Assets/feature-spaces.jpg" alt="Smooth horizontal Spaces switching across macOS desktops via keyboard shortcuts and trackpad" width="100%" />
</p>

Instead of jarring teleportation or waiting for macOS's sluggish deceleration tail, Slipstream drives native-derived motion with predictable, immediate click readiness:

- **Continuous multi-hop retargeting** — Tap `⌃←` or `⌃→` rapidly to glide smoothly across multiple desktops in one fluid sweep (also works cleanly with mouse buttons mapped to `Control + Left/Right`).
- **8 Clickable Speed Presets** — Choose **Custom duration** (`Instant`, `100 ms`, `200 ms`, `300 ms`, `400 ms`, `450 ms`, `500 ms`, `600 ms`), **Native pace (no bounce)**, or **macOS original**.
- **Independent Controls** — Use Dock Auto-Hide, Smooth Keyboard Switching, and Faster Trackpad Release independently — enable only what you want.

---

## Installation

### Option 1: Install via Homebrew Cask *(Fastest)*

```sh
brew install --cask haija/tap/slipstream
```

### Option 2: Download the Release DMG

1. Download **`Slipstream-1.0.0-arm64.dmg`** (and optionally its `.sha256` checksum) from the [**Latest Release**](https://github.com/haija/Slipstream/releases/latest).
2. *(Optional)* Verify the download integrity:
   ```sh
   shasum -a 256 -c Slipstream-1.0.0-arm64.dmg.sha256
   ```
3. Open the `.dmg` and drag **Slipstream** into your **Applications** folder.
4. **First launch (macOS Gatekeeper note):** Slipstream is a free, community open-source release that is ad-hoc signed and not notarized. On first launch, macOS will say it cannot verify the developer. To allow it once:
   - Follow Apple's [Open Anyway](https://support.apple.com/en-us/102445) flow in **System Settings → Privacy & Security** (recommended), or
   - Clear only the quarantine attribute recursively in Terminal:
     ```sh
     xattr -dr com.apple.quarantine /Applications/Slipstream.app
     ```

> **Upgrading note:** Because public builds are ad-hoc signed, macOS ties the Accessibility grant to the exact binary. After replacing `/Applications/Slipstream.app` with a newer release, toggle **Slipstream** off and back on under **System Settings → Privacy & Security → Accessibility**.

### Option 3: Build From Source

Requires **Apple Silicon**, **macOS 27**, and **Xcode Command Line Tools** (`xcode-select --install`).

```sh
git clone https://github.com/haija/Slipstream.git
cd Slipstream
zsh Scripts/build.sh
```

The built app bundle is output to `.build/Slipstream.app` (verified with `codesign` and non-interactive `--self-test`). To build a release DMG locally:

```sh
zsh Scripts/package-dmg.sh
```

---

## How to Use

1. **Launch Slipstream** — Look for the subtle Dock icon in your **macOS menu bar** (Slipstream runs purely in the menu bar with no Dock icon of its own).
2. **Grant Accessibility Permission** — When prompted, open **System Settings → Privacy & Security → Accessibility** and toggle **Slipstream** on.
   - *Why?* Slipstream uses Accessibility to read the focused window's frame for Dock overlap checks and filters desktop-switching and Mission Control shortcut key codes (`Control + Arrows`, `Escape`, `Return`). It never records typed text, window titles, clipboard contents, or files.
3. **Enable Your Features** from the menu bar:
   - **Dock Auto-Hide** — Toggles smart overlap-based Dock hiding on/off.
   - **Smooth Keyboard Switching** — Enables smooth `Control + Left/Right` Space transitions.
   - **Faster Trackpad Release (Experimental)** — Trims the rubber-band settling tail on 3/4-finger horizontal Space swipes while keeping 1:1 finger tracking.
   - **Desktop Switching Settings…** — Opens the speed slider (`Instant` to `600 ms`) and animation mode picker.

---

## How Slipstream Compares to Native macOS

| Capability | Slipstream | Native macOS |
| --- | --- | --- |
| Smart Dock auto-hide on overlap (intellihide) | **Yes — hides on overlap, reveals when clear** | Always shown or always hidden |
| Preserves full-height maximized windows | **Yes — overlay reservation, zero window resizing** | Only when Dock is always hidden |
| Tunable smooth Spaces slide (`Instant`–`600 ms`) | **Yes — 8 presets + Native pace (no bounce)** | Fixed slow bounce or Reduce Motion fade |
| Coordinated Dock + Spaces transitions | **Yes — early-hide handoff + 650 ms reveal hold** | No Dock/Spaces coordination |
| System Integrity Protection (SIP) | **Fully enabled** | Fully enabled |
| Open Source & Privacy | **Free, MIT / MPL-2.0 / Apache-2.0, zero network calls** | Built-in |

---

## Requirements & Current Scope

| Requirement | Details |
| --- | --- |
| **macOS** | macOS 27 (Apple Silicon) |
| **Dock Position** | Bottom Dock |
| **Permissions** | Accessibility (no SIP disable, no root privileges, no login item auto-install) |
| **Privacy** | 100% local. Zero telemetry, zero analytics, zero network access. |

> **Note on Private macOS APIs:** Because macOS does not expose public APIs for zero-resize Dock overlay control or custom Space transition timing, Slipstream uses private system APIs while keeping SIP enabled. Desktop switching runs startup capability checks and falls back safely to native macOS switching if unavailable; Dock overlay control targets macOS 27 (Apple Silicon, bottom Dock) and future macOS major versions will require compatibility updates.

---

## Privacy & Verification

- No analytics, telemetry, crash uploaders, or update-check pings — Slipstream makes zero network requests.
- Slipstream filters desktop-switching and Mission Control shortcut key codes (`Control + Arrows`, `Escape`, `Return`) and gesture events — it never records typed text, window titles, or clipboard contents.
- Diagnostic logs stay local in `~/Library/Logs/Slipstream/session.log` (mode `0600`) and record frontmost app bundle identifiers, window frames/roles, process/display/Space identifiers, shortcut/gesture metadata (direction, overview key code, timing, progress/velocity), OS version, and transition timing so you can troubleshoot edge cases locally.
- Verify any local build with:
  ```sh
  codesign --verify --strict .build/Slipstream.app
  .build/Slipstream.app/Contents/MacOS/Slipstream --self-test
  ```

---

## Open-Source Licenses & Credits

- Original Slipstream code (`Sources/Slipstream/`): [**MIT License**](LICENSE).
- Space switching gesture engine (`Sources/Vendor/SpaceRabbit/`): adapted from [**Space Rabbit**](https://github.com/Tahul/space-rabbit) under [**MPL-2.0**](Sources/Vendor/SpaceRabbit/LICENSE.md).
- Horizontal gesture ownership & protocol concepts: informed by [**FasterSwiper**](https://github.com/mgbowen/FasterSwiper) under [**Apache-2.0**](Sources/Vendor/FasterSwiper/LICENSE).
- Native motion curve research: informed by [**SpaceSwitchSpeed**](https://github.com/bisak/SpaceSwitchSpeed/blob/main/docs/REVERSE-ENGINEERING.md).

Full provenance and notices are in [THIRD_PARTY.md](THIRD_PARTY.md) and bundled inside `Slipstream.app/Contents/Resources/OpenSource/`.
