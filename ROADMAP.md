# ThermalPulse Roadmap

Planned / optional features to reach full TG Pro parity while strictly preserving ThermalPulse's core invariants:

- **Zero `WindowServer` / `MenuBarAgent` wakeups while closed:** never mutate `@Observable` popover state or redraw the menu bar icon on background polls unless the thermal alert band actually changes.
- **Zero `IOHIDEventSystemClient` churn:** read sensors directly through AppleSMC.
- **Safety first:** keep the automatic 100°C thermal failsafe and auto-restore-to-Auto on quit/crash.

## Backlog

### 1. Custom Auto-Boost Fan Curves
- User-defined temperature-to-fan-percentage curves (e.g., ramp fans smoothly from 40% at 70°C to 100% at 90°C based on CPU/GPU die peak) with hysteresis and rate limiting so RPMs don't hunt.
- Named presets (e.g., `Auto (macOS)`, `Gaming`, `Silent`, `Max`) selectable from the popover or a quick preset switcher.
- Optional app-triggered profiles (e.g., switch to `Gaming` curve automatically when a fullscreen Metal game launches, reverting to `Auto` on exit) without polling `WindowServer`.

### 2. S.M.A.R.T. Drive Health & NVMe Telemetry
- On-demand (popover-only or infrequent background) NVMe S.M.A.R.T. health summary via IOKit (`IOBlockStorageDevice` / NVMe SMART): percentage used, media/integrity errors, power-on hours, and composite temperature.

### 3. Thermal Alerts & Logging
- Optional macOS notification when sustained CPU/GPU die temp crosses a configurable threshold (with cooldown/hysteresis so it never spams during fullscreen play; suppressed or deferred when Game Mode is active if desired).
- Optional CSV session logging (toggleable on demand) for thermal/fan profiling without continuous background disk writes.

### 4. Per-Fan Controls & Diagnostics
- Independent Left / Right fan sliders (optional toggle alongside linked slider) and quick hardware fan health check (detect stalled fan: target > 0% while actual RPM = 0).
