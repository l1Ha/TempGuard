# Changelog

All notable changes to TempGuard will be documented in this file.

## [1.1.0] - 2026-12-29

### Fixed
- **Apple Silicon real CPU core temperature accuracy**: Switch primary thermal sensor source to 80-byte-aligned AppleSMC (`Tp*` P-cores, `Te*` E-cores, `TCMb`/`TCMz` CPU die composite/peak, `Tg*` GPU cores), fixing the 20–28°C under-reporting on Apple M3 when only reading IOHID `PMU tdie*` (power-management die) sensors.
- **Multi-process parallel workload throttling**: Raise concurrent managed throttle target cap from 3 to 32 user processes (lowering eligibility threshold to 10% CPU and sampling top 48 processes) so parallel Python/scientific compute pools cannot bypass the 80°C thermal ceiling.

### Changed
- Cache discovered AppleSMC thermal keys once at startup for `< 0.5 ms` per-second polling overhead while merging SSD and Battery sensors from IOHID.
- Add interactive IDE/agent UI processes (`Antigravity`, `language_server`) to built-in protection exclusions so active desktop sessions remain responsive during heavy cooling.

## [1.0.0] - 2026-12-28

### Added
- Native macOS menu bar CPU temperature monitor using Apple Silicon IOHID sensors (`PMU tdie*`, `PMU2 tdie*`, SSD, battery) without root privileges, with Intel AppleSMC fallback.
- Configurable temperature ceiling (default **80°C**) with automatic hysteresis recovery.
- Three thermal protection modes: Smart Duty-Cycle Throttling (`SIGSTOP`/`SIGCONT`), Strict Pause, and Alert Only.
- Real-time 2-minute temperature chart, per-process CPU usage monitor (`libproc`), process whitelist, manual pause/resume, and one-click resume-all safety button.
- Async-signal-safe termination handlers (`SIGINT`/`SIGTERM`/`SIGHUP`) and crash-recovery state persistence so paused processes are always resumed safely.
- Optional LaunchAgent login-item toggle and standalone `build.sh` bundle packaging script.
