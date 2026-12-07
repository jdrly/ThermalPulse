# ThermalPulse

Jan's lightweight Apple Silicon thermal & fan menu bar app — built specifically to avoid disturbing Metal Direct scanout in fullscreen games on macOS 27.

- SwiftPM, macOS 27+, Apple silicon, SwiftUI `MenuBarExtra` in window style, plus Swift Charts. Matches ServerPulse's flat Liquid Glass style.
- Reads temperatures (`Tp*` CPU, `Tg*` GPU, `Tm*` SoC/memory, `TH*`/`TN*` SSD, `TB*` battery, `Ta*`/`TA*` airflow/ambient) and fans (`F0Ac`..`F*Mx`) directly from the kernel `AppleSMC` IOKit service via one persistent connection — zero `IOHIDEventSystemClient` and zero `WindowServer` IPC.
- While the popover is closed, polls only CPU/GPU die keys every 5 s and mutates **zero** `@Observable` properties unless the peak temperature crosses the 90 °C (orange) or 100 °C (red) threshold (with 2 °C hysteresis). This guarantees zero `NSStatusItem` / `MenuBarAgent` / `Invalid window` WindowServer churn during gameplay.
- While the popover is open, polls all sensors and fans every 2 s and displays a 1 h history chart.
- `./scripts/build.sh` builds, Developer ID signs, notarizes (`swgl-notary`), staples, and installs to `/Applications/ThermalPulse.app`.
