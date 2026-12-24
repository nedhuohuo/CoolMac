English | [简体中文](README_CN.md)

# CoolMac

A lightweight, native macOS menu bar app for Apple Silicon fan control, real-time thermal monitoring, and sustained-heat process troubleshooting.

Built with Swift 6, SwiftUI, AppKit, and a minimal-privilege `SMAppService` XPC helper. Zero network access, no Electron, and releases its SwiftUI popover view when collapsed to keep background CPU and memory overhead low.

## Features

### 1. Three-Mode Fan Control
Switch directly from the 360pt menu bar popover:

| Mode | Default Curve (Temp → Fan %) | Behavior |
| --- | --- | --- |
| **Silent (`日常静音`)** | `45°C → 15%` · `60°C → 40%` · `75°C → 75%` · `85°C → 100%` | Quiet-first piecewise linear curve |
| **Balanced (`均衡散热`)** *(Default)* | `40°C → 20%` · `55°C → 50%` · `68°C → 80%` · `78°C → 100%` | Daily thermal/noise balance |
| **Full Speed (`极速散热`)** | Constant `100%` | Immediate full fan speed; smoothly ramps down when switching back to a curve mode |

**Battery-aware cooling**  Silent and Balanced use the higher of the selected sensor’s fan target and a battery temperature floor. The floor rises linearly through `35°C → 0%`, `38°C → 50%`, `40°C → 75%`, and `43°C → 100%`. A zero floor leaves the main curve unchanged. Cooling or missing battery readings respect the existing ramp-down limit. Macs without batteries keep using the main curve alone. These points are CoolMac tuning defaults and do not define Apple battery safety limits.

**Thermal smoothing & anti-hunting:**
- **3 s sliding-window average** (`smoothingWindowSec = 3.0`) to ignore momentary sensor spikes.
- **3°C ramp-down hysteresis** (`hysteresisDeltaC = 3.0`): ramps up immediately as temperature rises, waits for a 3°C drop below the latched temperature before stepping down.
- **8% / 2 s cycle max ramp-down rate** to avoid abrupt fan acoustic swings.

### 2. Custom Fan Curves & Settings
- **Independent curve editing** for **Silent** and **Balanced** modes (2–5 points, `30°C–94°C`, adjacent spacing `≥ 3°C`, non-decreasing fan speed, `≥ 90°C` clamped to `≥ 80%`, `≥ 95°C` reserved as non-editable safety zone).
- **Selectable trigger sensor**: defaults to **SoC Peak (`soc_peak`)** across PMU `tdie*` sensors, or pick any detected IOHID temperature sensor.
- **One-click Reset Curve** per mode, **Restore Default Config**, and a **Pause Fan Takeover (System Auto)** toggle to hand fan control back to macOS without uninstalling the helper.
- **Launch at Login** via `SMAppService.mainApp` (off by default).

### 3. Menu Bar Styles
Three display styles paired with three semantic temperature status colors (normal / elevated / critical):
- **Icon + Temp** *(Default)*
- **Icon Only**
- **Icon + Temp + RPM**

### 4. Thermal Diagnostics & Process Monitoring
- **Hardware Overview**: real-time SoC core temperature, per-fan RPM, total CPU load, memory pressure, and swap usage.
- **Top 5 Sustained Heat Sources**: ranks processes by 60-second sliding average CPU usage (filtering transient spikes). Supports gentle quit (`SIGTERM` / `NSRunningApplication.terminate`) with a 5 s timeout fallback to Force Quit (`SIGKILL` / `forceTerminate`, behind an in-popover confirmation), verified by live PID + process start time to prevent PID-reuse mistakes.
- **Thermal Throttling Advisory**: protects system processes (`kernel_task`, `WindowServer`, `launchd`) from termination and surfaces a `kernel_task` throttling advisory when macOS thermal state is `serious` or higher with system CPU `≥ 25%`.
- **Sustained High-Temp Alerts & Whitelist**: alerts when fans run `≥ 90%` and temperature stays above threshold (default `85°C`, configurable `70–92°C` in `1°C` steps) for the configured duration (default `120 s`, configurable `30–300 s` in `30 s` steps), with a 10-minute per-process cooldown. Whitelisted processes remain visible in Top 5 without triggering alerts.

### 5. Safety Mechanisms
- **95°C Hard Thermal Override**: always monitors SoC core temperature regardless of custom sensor choice. If core temperature stays `≥ 95°C` for `5 s`, forces `100%` fan speed across all modes until it drops below `85°C`.
- **Sensor Failure Degradation**: discards invalid readings (`< 5°C`, `> 125°C`, or NaN). After `3` consecutive failures, automatically restores macOS system fan control and resumes upon `1` valid reading.
- **Third-Party SMC Conflict Detection**: detects running **Macs Fan Control** or **TG Pro** and prompts you to hand control back to macOS or dismiss.
- **Unauthorized Read-Only Mode**: without helper authorization (or on fanless Macs), CoolMac runs in read-only monitoring mode while macOS retains full fan control.
- **Sleep / Quit / Crash Auto-Restore**: synchronously hands fans back to macOS (`F{i}Md = 0`, resetting `Ftst = 0` if unlocked) before system sleep or app exit. The privileged helper also runs a **10 s monotonic-clock heartbeat watchdog** (app heartbeats every `2 s`) so even a force-quit or crash automatically restores macOS automatic fan control within 10 seconds.

## System Requirements

- **OS**: macOS 14.0 (Sonoma) or later
- **Architecture**: Apple Silicon (`arm64`)
  - Macs with active fans support full fan control; fanless models (e.g. MacBook Air) run in monitoring-only mode.
- **Build from source**: Xcode 16+ with Swift 6.0+ toolchain

## Installation

### Download from Releases
1. Download `CoolMac-<version>-arm64.zip` and `SHA256SUMS.txt` from the [Releases](https://github.com/nedhuohuo/CoolMac/releases) page.
2. Verify the archive checksum (optional):
   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```
3. Unzip and move `CoolMac.app` to `/Applications`.
4. Launch `CoolMac.app`.
   > If macOS Gatekeeper blocks an unnotarized build, right-click `CoolMac.app` → **Open**, or run `xattr -dr com.apple.quarantine /Applications/CoolMac.app` after verifying the checksum.

### Enabling Privileged Fan Control (Helper Authorization)
Writing AppleSMC fan keys requires a local privileged LaunchDaemon (`com.coolmac.helper`, embedded inside `CoolMac.app/Contents/Library/HelperTools/`):
1. Click the CoolMac menu bar icon and choose **Enable Fan Control (`启用风扇控制`)** (or open **Settings → Background Fan Service**).
2. Approve **CoolMac** in **System Settings → General → Login Items & Extensions** when prompted.
3. Without approval, CoolMac stays fully usable in read-only monitoring mode. You can also uninstall the helper anytime from **Settings → Uninstall Background Fan Service**.

### Build from Source

1. Clone the repository and run core unit tests (pure Swift package, no Xcode signing required):
   ```sh
   git clone https://github.com/nedhuohuo/CoolMac.git
   cd CoolMac/Packages/CoolMacCore
   swift test
   ```
2. Configure your signing team in Xcode (`CoolMac.xcodeproj`) for both `CoolMac` and `CoolMacHelper`, and update `HelperConstants.teamIdentifier` in `Packages/CoolMacCore/Sources/CoolMacCore/IPC/CoolMacHelperProtocol.swift` to match your Apple Development Team ID (used by the helper to verify XPC caller code signing).
3. Build the Release app:
   ```sh
   xcodebuild -project CoolMac.xcodeproj -scheme CoolMac -configuration Release build
   ```

## Project Structure

```text
CoolMac/
├── CoolMac/                         # macOS menu bar app (SwiftUI + AppKit)
│   ├── App/                         # App entry, AppDelegate, StatusBarController
│   ├── Hardware/                    # IOHID temp reader, read-only SMC, CPU/memory/process samplers, conflict detector
│   ├── Services/                    # XPC HelperClient, atomic ConfigStore, notifications, sleep/wake observer, process terminator
│   ├── State/                       # CoolMacStore (@MainActor @Observable 2s coordinator)
│   └── Views/                       # 360pt popover, fan mode card, curve editor, top processes, whitelist, settings
├── CoolMacHelper/                   # Privileged root LaunchDaemon (minimal-privilege XPC + SMCWriter + 10s watchdog)
├── Packages/CoolMacCore/            # Pure Swift 6 core package (models, FanControlEngine, FanCurveValidator, ProcessTracker, AlertCoordinator + unit tests)
├── Resources/                       # Embedded SMAppService LaunchDaemon plist (com.coolmac.helper.plist)
└── CoolMac.xcodeproj/               # Xcode project & shared scheme
```

## Security & Disclaimer

- **Local-only & minimal privilege**: CoolMac performs zero network requests. All settings are stored locally at `~/Library/Application Support/CoolMac/config.json`. `CoolMacHelper` rejects arbitrary SMC key writes, enforces code-signing checks on incoming XPC connections, and only accepts clamped `0–100%` target percentages plus auto-control restoration.
- **Private API & hardware notice**: Temperature sensing uses macOS IOKit `IOHIDEventSystemClient` and fan control writes `AppleSMC` keys (`F{i}Md`, `F{i}Tg`, and `Ftst` when required on newer Apple Silicon Macs). Future macOS updates or hardware revisions may change SMC behavior.
- **Disclaimer**: Modifying fan behavior interacts directly with system thermal hardware. Use at your own risk; avoid running multiple SMC fan controllers simultaneously.

## License

Released under the [MIT](LICENSE) License.
