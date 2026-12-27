# ThermalPulse

A macOS menu bar app that reads Apple silicon temperatures and fan speeds directly from `AppleSMC`, with optional manual fan control.

## Why It Exists

Many hardware monitors poll through `IOHIDEventSystemClient` or constantly redraw the menu bar and popover, which can wake `WindowServer` and interrupt Metal direct scanout in fullscreen games.

ThermalPulse avoids that work when you are not looking at it:

- It reads temperatures and fan speeds directly from the kernel `AppleSMC` IOKit service over a single persistent connection, without using `IOHIDEventSystemClient` or talking to `WindowServer`.
- While the popover is closed, it checks only CPU and GPU die temperatures every 5 seconds and buffers history in memory without touching SwiftUI state.
- The menu bar icon does not redraw unless peak CPU/GPU die temperature crosses 90 °C (orange) or 100 °C (red), with 2 °C of hysteresis (it drops back from red below 98 °C and from orange below 88 °C).

## Features

- Menu bar only (no Dock icon), with a monochrome thermometer icon below 90 °C, orange at 90 °C+, and red at 100 °C+.
- Popover refreshed every 2 seconds while open (or on demand with `Cmd+R`), showing:
  - Chip name, peak die temperature, and macOS thermal pressure state (`Nominal`, `Fair`, `Serious`, `Critical`).
  - CPU (peak and average), GPU (peak and average), and SoC / RAM (peak) temperature gauges.
  - 1-hour CPU and GPU peak temperature chart with 90 °C and 100 °C reference lines (sampled every 15 seconds while closed and every 2 seconds while open).
  - Fan speeds (RPM and percent of max RPM), SSD / NAND, battery, and ambient temperatures.
- Optional manual fan control (`Auto` / `Manual` toggle and 0-100% slider) on Macs with fans.
- `Open at Login` toggle and `Quit` button (`Cmd+Q`) in the popover footer.
- No background disk writes or external settings files.

## Requirements

- macOS 27 or later
- Apple silicon Mac

The app looks up whichever temperature sensors your Mac exposes, but it has only been tested on an M5 Max, so some readings may be missing (shown as "–") on other models. On fanless Macs, the Fan Control section and fan rows are hidden automatically.

## Installation

1. Download the latest DMG from [GitHub Releases](https://github.com/jdrly/ThermalPulse/releases/latest).
2. Open the DMG and drag `ThermalPulse.app` into `Applications`.
3. Open `ThermalPulse` from `Applications`.

The release app and DMG are signed with a Developer ID certificate and notarized by Apple. ThermalPulse has no Dock icon; once launched, look for the thermometer icon in the menu bar.

## Fan Control

> Warning: Manual fan control is at your own risk. Setting fans to 0% or low speeds under heavy load can cause high temperatures or thermal throttling. Manual fan control has only been tried on an Apple M5 Max; other Apple silicon models may expose different SMC keys or behave differently.

Reading temperatures and fan speeds requires no elevated privileges and works immediately after opening the app. Writing fan targets to `AppleSMC` requires root privileges, which is handled by an optional background helper.

### Enabling fan control

1. Click the ThermalPulse icon in the menu bar.
2. In the **Fan Control** section, click **Enable**.
3. If macOS asks for approval, click **Login Items** in the popover (or open **System Settings > General > Login Items & Extensions**) and turn on ThermalPulse under **Allow in the Background**.
4. Reopen the popover; the **Auto / Manual** control appears once macOS enables the helper.

**What the helper does:** Enabling fan control registers an embedded root LaunchDaemon (`cz.jandrly.ThermalPulse.helper`, located at `ThermalPulse.app/Contents/MacOS/ThermalPulseHelper`) via `SMAppService`. It listens on an XPC Mach service with three operations (`setManual`, `setAuto`, `getStatus`) and writes fan mode and target RPM directly to `AppleSMC` over one persistent IOKit connection.

**How the app and helper verify each other:** Both sides use `NSXPCConnection.setCodeSigningRequirement` over XPC.

- The helper reads its own code-signing Team ID at startup and accepts connections only from a process signed with Apple's Developer ID Application certificate chain, bundle identifier `cz.jandrly.ThermalPulse`, and the same Team ID. If the helper has no valid Team ID (such as in an unsigned build), it fails closed and rejects all connections.
- The signed app similarly verifies that the helper it connects to has bundle identifier `cz.jandrly.ThermalPulse.helper`, a Developer ID Application signature, and the same Team ID.

### How manual mode works

- Use the **Auto / Manual** control to switch between macOS automatic fan control and manual targets.
- One shared slider (0% to 100%, defaulting to 50%) sets the target for all fans together. While dragging, updates are throttled to at most once every 100 ms.
- **0%** targets **0 RPM** (fans off).
- **1% to 100%** maps linearly between each fan's hardware minimum (`F<i>Mn`) and maximum (`F<i>Mx`) RPM:

  ```text
  targetRPM = minRPM + (percent / 100) * (maxRPM - minRPM)
  ```

  The RPM preview next to **Target Speed** is computed from the first fan's min/max range, while the helper computes each fan's actual target from that fan's own min/max keys.
- **Why the fan rows show a different percentage:** In the sensor list below the slider, each fan row displays its current speed as a percentage of maximum RPM starting from zero (`(currentRPM / maxRPM) * 100`, defined in `FanReading.percent` in `Sources/ThermalPulse/SMC.swift`). Because fans have a non-zero minimum RPM, a slider value between 1% and 99% will usually produce a higher percentage in the fan row (for example, 1% on the slider targets just above `minRPM`, which may display as around 20% of `maxRPM`).
- While Manual mode is active, the helper runs a lightweight keepalive check every 2 seconds over its persistent `AppleSMC` connection and re-applies the manual mode or target RPM if macOS resets the mode or shifts the target by more than 5 RPM. This timer is stopped in `Auto` mode. If the hardware exposes an `Ftst` key, the helper sets it to `1` in Manual mode and `0` in Auto mode (this key is absent on M5 Max).

### Safety fallbacks

The following fallbacks are implemented in the code, but they have **not** been tested end to end yet:

- **100 °C thermal fallback:** If Manual mode is active below 80% and CPU or GPU die peak temperature reaches 100 °C or higher (checked every 2 seconds while open and every 5 seconds while closed), the app is designed to switch fans back to `Auto` and show a warning in the popover (or the next time the popover opens). The app also blocks switching from `Auto` to `Manual` if the latest die peak is already at or above 100 °C and the slider is below 80%.
- **App quit:** Quitting via the popover Quit button (`Cmd+Q`) or normal app termination synchronously asks the helper to restore `Auto` (with a 1.5-second timeout) before exiting.
- **App crash or disconnect:** If the app's XPC connection drops and no client remains connected, the helper's `invalidationHandler` calls `setAuto()`.
- **Helper shutdown:** On `SIGTERM` or `SIGINT`, the helper calls `setAuto()` before exiting.

## Uninstalling

1. Open the ThermalPulse popover, switch Fan Control back to **Auto** if it is in Manual mode, and turn off **Open at Login** if enabled.
2. Quit ThermalPulse (power button in the popover or `Cmd+Q`).
3. If you enabled fan control, turn off ThermalPulse under **System Settings > General > Login Items & Extensions** (**Allow in the Background**).
4. Move `/Applications/ThermalPulse.app` to the Trash.

The helper binary and LaunchDaemon plist live inside `ThermalPulse.app`, and ThermalPulse creates no separate preference or data files.

## Building from Source

Building requires macOS 27+, an Apple silicon Mac, and Xcode (for Swift 6 and `xcrun actool` to compile `Resources/AppIcon.icon`).

Run the build script from the repository root:

```zsh
./scripts/build.sh
```

**Signing and fan control:** A `Developer ID Application` certificate is required for manual fan control. If `scripts/build.sh` does not find one in your keychain, it falls back to ad-hoc signing (`-`) and sets `NOTARIZE=0`. Temperature and fan monitoring still work in an ad-hoc build, but `ThermalPulseHelper` rejects all XPC clients when it lacks a valid Developer ID Team ID.

Environment variables supported by `scripts/build.sh`:

| Variable | Default | Description |
| --- | --- | --- |
| `SIGN_IDENTITY` | First valid `Developer ID Application` cert in keychain (else `-`) | Code-signing identity passed to `codesign` for both `ThermalPulseHelper` and `ThermalPulse.app`. |
| `NOTARY_PROFILE` | Script default | Keychain profile name passed to `xcrun notarytool submit --keychain-profile` (created with `xcrun notarytool store-credentials`). Set this to your own profile when notarizing. |
| `NOTARIZE` | `1` (forced to `0` if ad-hoc signed) | Set to `1` to zip, notarize, staple, and validate `build/ThermalPulse.app`, or `0` to skip notarization. |
| `INSTALL` | `1` | Set to `1` to stop any running `ThermalPulse`, copy `build/ThermalPulse.app` to `/Applications/ThermalPulse.app`, and launch it, or `0` to leave the bundle in `build/`. |

Examples:

```zsh
# Local Developer ID build without notarization, installed to /Applications
NOTARIZE=0 ./scripts/build.sh

# Build into build/ThermalPulse.app only (no notarization, no install)
NOTARIZE=0 INSTALL=0 ./scripts/build.sh

# Signed and notarized build using your own notarytool keychain profile
NOTARY_PROFILE=my-notary-profile ./scripts/build.sh
```

To package a signed and notarized `build/ThermalPulse.app` into a signed, notarized DMG in `build/`, run `./scripts/dmg.sh` (it also accepts `SIGN_IDENTITY` and `NOTARY_PROFILE`).

## Project Layout

```text
Package.swift                       SwiftPM manifest (macOS 27+, Swift 6)
Sources/
  ThermalPulseShared/
    HelperProtocol.swift            XPC protocol and shared bundle/service identifiers
  ThermalPulse/
    ThermalPulseApp.swift           MenuBarExtra UI, gauges, chart, fan controls
    Monitor.swift                   Polling loop, history buffer, thermal band, failsafe logic
    SMC.swift                       Direct read-only AppleSMC IOKit reader
    FanControlClient.swift          Privileged XPC client with helper code-signing verification
  ThermalPulseHelper/
    main.swift                      Root XPC LaunchDaemon, client verification, signal handlers
    SMCFanController.swift          Direct AppleSMC fan writer and manual-mode keepalive
Resources/
  Info.plist                        App bundle metadata (LSUIElement = true)
  LaunchDaemons/
    cz.jandrly.ThermalPulse.helper.plist  SMAppService LaunchDaemon definition
  AppIcon.icon/                     Layered app icon compiled with actool
scripts/
  build.sh                          Build, sign, optionally notarize, and install script
  dmg.sh                            Signed and notarized DMG packaging script
```

## Roadmap

Planned and optional future work is tracked in [ROADMAP.md](ROADMAP.md).
