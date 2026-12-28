# Changelog

All notable changes to TempGuard will be documented in this file.

## [1.0.0] - 2026-12-28

### Added
- Native macOS menu bar CPU temperature monitor using Apple Silicon IOHID sensors (`PMU tdie*`, `PMU2 tdie*`, SSD, battery) without root privileges, with Intel AppleSMC fallback.
- Configurable temperature ceiling (default **80°C**) with automatic hysteresis recovery.
- Three thermal protection modes: Smart Duty-Cycle Throttling (`SIGSTOP`/`SIGCONT`), Strict Pause, and Alert Only.
- Real-time 2-minute temperature chart, per-process CPU usage monitor (`libproc`), process whitelist, manual pause/resume, and one-click resume-all safety button.
- Async-signal-safe termination handlers (`SIGINT`/`SIGTERM`/`SIGHUP`) and crash-recovery state persistence so paused processes are always resumed safely.
- Optional LaunchAgent login-item toggle and standalone `build.sh` bundle packaging script.
