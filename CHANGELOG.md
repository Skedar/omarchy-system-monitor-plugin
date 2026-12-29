# Changelog

All notable changes to **Simple System Monitor** (`io.github.skedar.simple-system-monitor`) are documented in this file.

## [2.0.4] - 2026-12-29

### Fixed
- Removed `start_new_session=True` from `collect-stats.py`'s `run_cmd` so optional hardware probes (`lspci`, `nvidia-smi`, `ip`, `iw`) remain in `run-bounded.py`'s process group and are killed together with the collector on timeout, overflow, or cancellation.
- Added Linux `PR_SET_PDEATHSIG(SIGKILL)` (with post-`prctl` parent-PID verification) to both `run-bounded.py` and `collect-stats.py` so active probes terminate immediately even if their parent process dies unexpectedly.

## [2.0.3] - 2026-12-29

### Fixed
- Added `run-bounded.py` (standard-library-only producer-side supervisor) to enforce the `8192 B` stdout byte cap and `2500 ms` process-group deadline **before** any bytes reach Quickshell's `SplitParser`, preventing unbounded line buffering in shell memory even if a probe emits newline-free output.
- Masked `SIGINT`/`SIGTERM` around `Popen` and child reaping in `run-bounded.py` so cancelled runs cannot leak orphaned child process groups; on byte overflow, deadline expiry, or non-zero exit, `run-bounded.py` kills the entire child process group, emits zero bytes on stdout, and lets `BarWidget.qml` retain the last valid telemetry.

### Changed
- Replaced `collect-stats.sh` with a lightweight, standard-library-only `collect-stats.py` that reads `/proc`, `/sys`, and `os.statvfs("/")` directly without spawning ~20 shell subcommands per second, while still bounding optional external probes (`lspci`, `nvidia-smi`, `ip`, `iw`) with per-command timeouts and byte caps.

## [2.0.2] - 2026-12-29

### Fixed
- Forced `LC_ALL=C` in `collect-stats.sh` and `Process.environment` so decimal parsing in `awk` (`/proc/uptime` and `iw` Wi-Fi bitrate) never breaks under comma-decimal locales.
- Decoded `collectorPath` via `decodeURIComponent(...)` so plugin paths containing spaces or URL-encoded characters execute cleanly.
- Trimmed whitespace around sysfs numeric reads (`temp*_input`, `gpu_busy_percent`, `rc6_residency_ms`, `rx_bytes`, `tx_bytes`, `speed`) before validation.
- Unified forced collector termination (`terminateCollector`) so both stream overflow and process deadline timeout trigger `SIGTERM` + `500 ms` `SIGKILL` escalation consistently.
- Updated outdated network label comment in `collect-stats.sh`.

### Added
- Intel `xe` driver GPU idle residency fallback (`device/tile0/gt0/gtidle/idle_residency_ms`) alongside `i915` `rc6_residency_ms`.
- Live Omarchy translations (`i18n/en.json`, `i18n/pt-BR.json`, `i18n/pt.json`) via `Commons.Translations`.
- Locale-aware number formatting via `Commons.I18n.formatNumber`.

## [2.0.1] - 2026-12-29

### Fixed
- Replaced unbounded `StdioCollector` with incremental `SplitParser` stream capping (`512 B/line`, `64 lines`, `8192 B` total) that aborts immediately on overflow.
- Added a `2500 ms` collector deadline watchdog (`SIGTERM` + `500 ms` `SIGKILL` escalation) in `BarWidget.qml` and per-probe `timeout` wrappers (`df`, `lspci`, `nvidia-smi`, `ip`, `iw`) in `collect-stats.sh`.
- Validated complete telemetry frames (`exitCode === 0`, required `TS`/`CPU`/`MEM` records) before updating UI state so the last valid stats are retained after any collector failure.

## [2.0.0] - 2026-12-29

### Added
- Full Omarchy 4.5 / 4.6+ (Qt 6.12) compatibility (`Commons.Color.*`, `pragma ComponentBehavior: Bound`, `Text.PlainText`, `Style.duration(...)`, vertical bar support via `root.vertical` / `root.barSize` / `fittedContentWidth`).
- Universal Intel / AMD / NVIDIA multi-GPU detection with real model names (`lspci` / `nvidia-smi`), hybrid unified vs. split display (`GPU:` vs. `GPU-1:` / `GPU-2:`), accent highlighting for the active GPU, and zero wake-ups for suspended RTD3 dGPUs.
- Active-only multi-link network display (`ETH` / `WIFI`, or `ETH-1`/`ETH-2`, `WIFI-1`/`WIFI-2` when multiple links of the same type are active), real Wi-Fi link speed via `iw`, and sysfs byte counters with `/s` rates.
- Monotonic real-interval delta telemetry for CPU, Intel GPU, and network without blocking `sleep`, dedicated CPU temperature sensors, and rounded memory percentages.
- New unique marketplace plugin ID `io.github.skedar.simple-system-monitor`.
