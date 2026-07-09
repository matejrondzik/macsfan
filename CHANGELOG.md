# Changelog

## 2.0.0 — 2026-07-09

First public release.

- Single-file app: GUI, SMC driver, privileged helper and installer all in `MacsFan.swift`
- Manual per-fan RPM control (Intel + Apple Silicon)
- **M3/M4 support** via the `Ftst` diagnostic unlock (thermalmonitord inhibition)
- Temperature automation rules with hysteresis (component + threshold → fan power)
- Dynamic SMC sensor discovery (all readable temperature sensors, grouped by component)
- Dashboard with status hero, fan gauges and temperature history sparklines
- Menu bar popover: fan sliders, warmest components, mode menu, automation switch
- Presets, safety failsafe, restore-to-auto on quit
- English & Slovak UI, °C/°F, launch at login
- Self-installer (`--install`), diagnostics (`--probe`), root helper CLI mode
