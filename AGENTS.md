# ThermalPulse

Jan's lightweight Apple Silicon thermal & fan menu bar app — built specifically to avoid disturbing Metal Direct scanout in fullscreen games on macOS 27.

- SwiftPM, macOS 27+, Apple silicon, SwiftUI `MenuBarExtra` in window style, plus Swift Charts. Matches ServerPulse's flat Liquid Glass style.
- Targets: `ThermalPulseShared` (XPC protocol & constants), `ThermalPulse` (menu bar app), and `ThermalPulseHelper` (root `SMAppService.daemon` XPC helper).
- Reads temperatures (`Tp*` CPU, `Tg*` GPU, `Tm*` SoC/memory, `TH*`/`TN*` SSD, `TB*` battery, `Ta*`/`TA*` airflow/ambient) and fans (`F0Ac`..`F*Mx`) directly from the kernel `AppleSMC` IOKit service via one persistent connection — zero `IOHIDEventSystemClient` and zero `WindowServer` IPC.
- While the popover is closed, polls only CPU/GPU die keys every 5 s and mutates **zero** `@Observable` properties unless the peak temperature crosses the 90 °C (orange) or 100 °C (red) threshold (with 2 °C hysteresis). This guarantees zero `NSStatusItem` / `MenuBarAgent` / `Invalid window` WindowServer churn during gameplay.
- While the popover is open, polls all sensors and fans every 2 s and displays a 1 h history chart.
- **Manual fan control (`ThermalPulseHelper`):**
  - Embedded at `Contents/MacOS/ThermalPulseHelper` with LaunchDaemon plist `Contents/Library/LaunchDaemons/cz.jandrly.ThermalPulse.helper.plist` (`MachServices` = `cz.jandrly.ThermalPulse.helper`, `BundleProgram` = `Contents/MacOS/ThermalPulseHelper`), registered via `SMAppService.daemon(plistName: "cz.jandrly.ThermalPulse.helper.plist")`.
  - Mutual XPC code-signing authentication via `NSXPCConnection.setCodeSigningRequirement` (verifying `cz.jandrly.ThermalPulse` / `cz.jandrly.ThermalPulse.helper`, Developer ID anchor, and matching Team ID; fail-closed if unsigned).
  - Writes directly to kernel `AppleSMC` over one persistent connection: optional `Ftst` (`1`/`0` if present; absent on M5 Max), `F<i>md` (`ui8 `: `0` = Auto, `1` = Manual), and `F<i>Tg` (`flt `: `0` RPM at 0%, else dynamic `F<i>Mn + (percent/100) * (F<i>Mx - F<i>Mn)`). Maintains a lightweight 2 s keepalive timer over the persistent SMC connection **only** while Manual mode is active so `thermalmonitord` cannot silently revert manual targets.
  - **Safety failsafes:** Helper XPC `invalidationHandler` and `SIGTERM`/`SIGINT` immediately call `setAuto()`; `ThermalPulse` termination (`willTerminateNotification` + Quit button) synchronously calls `setAuto()`; if CPU/GPU die peak hits `>= 100 °C` while Manual mode is `< 80%`, `Monitor` automatically restores `Auto` and shows a warning in the popover.
- `./scripts/build.sh` builds both binaries, Developer ID signs `ThermalPulseHelper` and `ThermalPulse.app` under hardened runtime, notarizes (`swgl-notary`), staples, validates, and installs to `/Applications/ThermalPulse.app`.
- `./scripts/dmg.sh` packages the app from the last `build.sh` run as a signed, notarized `build/ThermalPulse-<version>.dmg` for a GitHub release.
