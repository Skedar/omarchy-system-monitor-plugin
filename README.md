# Simple System Monitor for Omarchy - SSM 

A simple and lightweight system-monitor widget for Omarchy.

Hover the bar icon for live telemetry. Click the icon or the balloon to open `btop`.

## Screenshots

<p align="center">
  <img src="preview.png" alt="System Monitor widget" width="600">
  <img src="img/2.png" alt="System Monitor telemetry balloon" width="420">
  <img src="img/3.png" alt="System Monitor telemetry balloon" width="420">
  <img src="img/1.png" alt="System Monitor widget" width="600">
</p>

## Install

```sh
omarchy plugin add https://github.com/Skedar/omarchy-system-monitor-plugin.git --enable
omarchy-restart-shell
```

## Update

```sh
omarchy plugin update io.github.skedar.simple-system-monitor
omarchy-restart-shell
```

## Remove

```sh
omarchy plugin remove io.github.skedar.simple-system-monitor
```

## What it does

- Hover the bar icon to show the monitor balloon.
- Updates CPU, memory, root-disk (`/`), active network links, and GPU telemetry every second while the balloon is visible using real delta intervals (no blocking sleep).
- Shows CPU usage and dedicated CPU package/core temperature (`coretemp`, `k10temp`, `zenpower`, `x86_pkg_temp`), memory usage (rounded `MemTotal - MemAvailable`), and root-disk usage.
- Detects Intel, AMD, and NVIDIA GPUs with real system model names (`lspci` / `nvidia-smi`), without waking suspended discrete GPUs:
  - Single GPU: displays that GPU with its real name and usage bar.
  - Hybrid / multi-GPU with one GPU active: shows a unified bar for the active GPU and highlights its name in the Omarchy theme accent color (`GPU 1 | GPU 2`).
  - Hybrid / multi-GPU with multiple GPUs active simultaneously: automatically splits into separate stacked rows (`GPU-1:` on top, `GPU-2:` below) and collapses back when one becomes idle.
- Shows only connected, active network links (`ETH` / `WIFI`, or `ETH-1`, `ETH-2` / `WIFI-1`, `WIFI-2` when multiple links of the same type are active simultaneously), hiding disconnected links.
- Displays live rounded transfer rates (`▼` download, `▲` upload) and a link-utilization activity bar during sustained downloads (>= 512 KiB/s), using real link speeds from sysfs (Ethernet) and `iw` (Wi-Fi).
- Left-click the icon or balloon to open `btop` in Omarchy's floating, centered terminal window.
- Right-click anywhere in the balloon to close it immediately.
- Works on horizontal and vertical Omarchy bars, follows the active Omarchy theme automatically, and adapts labels and number formatting to the active Omarchy language (`en`, `pt-BR`, `pt`).

## Compatibility and Deps

- Omarchy 4.5 / 4.6+ (Qt 6.12).
- Linux systems with standard `/proc`, `/sys`, `iproute2`, and `python3` (standard library only, used by `run-bounded.py` and `collect-stats.py` for low-overhead telemetry and producer-side stdout byte/deadline limits).
- Optional: `pciutils` (`lspci`) for full GPU model names, `iw` for Wi-Fi link speed, `nvidia-smi` for NVIDIA utilization/temperature, and `btop` for left-click launch.
- No root access, external service, or second Quickshell instance is required.

## Support

If this plugin is useful to you, support its development:

- [Buy Me a Coffee — Skedar](https://buymeacoffee.com/Skedar)
- [Skedar's GitHub Pages](https://skedar.github.io/) 
