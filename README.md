<div align="center">

<img src="docs/icon.png" width="128" alt="MacsFan icon">

# MacsFan

**Fan control & temperature monitoring for Macs — the entire app in a single Swift file.**

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue)](#requirements)
[![Apple Silicon & Intel](https://img.shields.io/badge/chips-Apple%20Silicon%20%7C%20Intel-orange)](#how-it-works)
[![Single file](https://img.shields.io/badge/source-1%20file-brightgreen)](MacsFan.swift)
[![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)](LICENSE)

<img src="docs/menubar.png" width="300" alt="MacsFan menu bar popover">

</div>

MacsFan lives in your menu bar and gives you full control over your Mac's fans: manual RPM, temperature-triggered automation rules, presets, and live monitoring of every temperature sensor your machine exposes — including **working manual fan control on M3/M4 Macs**, where most tools silently fail.

## Features

- 🌀 **Manual fan control** — per-fan RPM sliders, quick actions (Auto / Max / 50 % / 75 %)
- ⚡ **Temperature automation** — rules like *“CPU ≥ 85 °C → fans at 80 %”* per component, with hysteresis so fans don't flap; firmware control returns automatically after cooldown
- 🌡️ **Full sensor monitoring** — sensors are discovered dynamically from the SMC (hundreds on Apple Silicon: every CPU core, GPU, RAM, SSD, battery…), grouped by component with history sparklines
- 🔓 **M3/M4 support** — implements the `Ftst` diagnostic unlock so manual control works even where `thermalmonitord` normally rejects it ([research credit](https://github.com/agoodkind/macos-smc-fan))
- 💾 **Presets** — save and re-apply fan configurations with one click
- 🛟 **Safety first** — RPM always clamped to firmware limits, critical-temperature failsafe, fans restored to auto on quit
- 📍 **Menu bar app** — compact popover with everything you need; optional temperature/RPM readout next to the icon
- 🌍 **English & Slovak**, °C & °F
- 📄 **One source file** — the GUI app, the SMC driver, the privileged helper and the installer are all one `MacsFan.swift`. Read every line before you trust it with your hardware.

## Install

### One-liner (recommended)

```sh
curl -fsSL https://raw.githubusercontent.com/matejrondzik/macsfan/main/install.sh | bash
```

Compiles from source on your machine (~30 s) and installs `MacsFan.app` into `/Applications`.

### Manual

```sh
git clone https://github.com/matejrondzik/macsfan.git
cd macsfan
swiftc -O MacsFan.swift -o macsfan
./macsfan --install
open /Applications/MacsFan.app
```

### Prebuilt app

Download `MacsFan.app.zip` from [Releases](https://github.com/matejrondzik/macsfan/releases), unzip, and move to `/Applications`. Because the app is ad-hoc signed (not notarized), macOS will quarantine it — clear it with:

```sh
xattr -dr com.apple.quarantine /Applications/MacsFan.app
```

Building from source avoids this entirely.

## Requirements

- macOS 14 Sonoma or newer
- A physical Mac (SMC access — VMs won't work)
- To build: Xcode Command Line Tools (`xcode-select --install`)

## Usage

- **Menu bar popover** — sliders per fan, warmest components at a glance, a *Mode* menu (Auto / Max / your presets) and the automation master switch.
- **Main window** (*Open* in the popover):
  - **Overview** — status hero card, fan gauges, temperature cards with history sparklines, quick actions
  - **Fans** — big gauge, target slider, quick speed buttons, stats
  - **Temperatures** — every sensor grouped by component, collapsible categories
  - **Automation** — create rules (*component + threshold + fan power*), watch live progress toward each threshold

<div align="center">
<img src="docs/main-window.png" width="820" alt="MacsFan main window — Overview with status card, fans and temperature history">
</div>
- **Settings** (⌘,) — Dock icon, menu bar style, units, language, update interval, safety options, launch at login.

### Command line

The same binary doubles as a CLI:

```
macsfan                     launch the GUI
macsfan --install [dir]     install MacsFan.app (default: /Applications)
macsfan --uninstall         remove the installed app
macsfan --probe             print detected fans & temperature sensors
macsfan <fan> <rpm|auto>    privileged helper mode (run as root)
macsfan --help              show help
```

`--probe` is great for a quick health check:

```
$ macsfan --probe
SMC keys: 2294
Platform: Apple Silicon (per-fan F%dMd)
Ftst (diagnostic unlock): present, value=0
Fans (2):
  F0: actual=2323  min=2317  max=6800  target=2317  mode=0
  ...
```

## How it works

MacsFan talks to the **SMC** (System Management Controller) via IOKit:

- **Intel** — fan targets are directly writable (`FS!` + `F%dTg`), no password needed.
- **Apple Silicon (M1/M2)** — fan writes require root. MacsFan re-executes itself as a tiny root helper: first via passwordless `sudo -n`, then via the standard macOS administrator prompt (cached ~5 minutes). It sets `F%dMd = 1` (manual) and writes `F%dTg` (target RPM).
- **Apple Silicon (M3 and newer)** — `thermalmonitord` holds fans in *system mode* (mode 3) and the firmware rejects manual-mode writes (error `0x82`). When your Mac is cool it even stops the fans entirely — which is why most fan tools appear to “do nothing” on these machines. MacsFan writes the diagnostic key **`Ftst = 1`** to inhibit the daemon, retries the mode write until it lands (typically < 5 s), and releases `Ftst = 0` once every fan is back on auto. Credit for documenting this mechanism goes to [agoodkind/macos-smc-fan](https://github.com/agoodkind/macos-smc-fan).

> **Note:** while a fan is in manual mode (`Ftst = 1`), the system's own fan curve is suppressed. MacsFan's failsafe (returns fans to auto if the CPU crosses a critical temperature — configurable, default 100 °C) and the chip's hardware thermal protection remain active. Use at your own risk.

### Optional: no password prompts

```sh
echo "$(whoami) ALL=(root) NOPASSWD: /Applications/MacsFan.app/Contents/MacOS/MacsFan" | sudo tee /etc/sudoers.d/macsfan
```

> ⚠️ Understand the trade-off: any process running as your user could then drive fans as root through this binary. Remove with `sudo rm /etc/sudoers.d/macsfan`.

## FAQ

**My fans won't spin even at 90 °C — is something broken?**
No — that's Apple's stock thermal policy, especially on M3+ MacBooks: silence is prioritized and fans often stay off until the die gets very hot. Create an automation rule (e.g. *CPU ≥ 70 °C → 50 %*) and MacsFan will spin them up earlier.

**Why does it keep asking for my password?**
Fan writes need root on Apple Silicon. macOS caches the authorization for ~5 minutes. See [passwordless sudo](#optional-no-password-prompts) to remove prompts entirely.

**Does it work in a VM?**
No. There's no SMC to talk to.

**My Mac has no fans (MacBook Air).**
Temperature monitoring still works; fan controls stay hidden.

**Is it safe?**
RPM is always clamped to the firmware's min/max, the failsafe returns control to the firmware at critical temperatures, and quitting the app restores automatic mode. Still: this tool intentionally overrides the system's thermal policy — use it responsibly.

## Uninstall

```sh
macsfan --uninstall            # or delete /Applications/MacsFan.app
rm -rf ~/Library/Application\ Support/MacsFan
sudo rm -f /etc/sudoers.d/macsfan   # only if you created it
```

## Contributing

The whole project is one file — `MacsFan.swift` — organized in marked sections (SMC layer → models → controller → helper CLI → installer → views → app). Build with:

```sh
swiftc -O MacsFan.swift -o macsfan && ./macsfan
```

Issues and PRs welcome. If manual control doesn't work on your chip generation, please include the output of `macsfan --probe`.

## License

MIT © 2026 [byteminds s.r.o.](LICENSE)
