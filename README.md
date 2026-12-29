# TempGuard for macOS

轻量级原生 macOS 菜单栏 CPU 温度监控与自动防超温保护工具（默认上限 **80°C**），原生支持 Apple Silicon（M1/M2/M3/M4）与 Intel Mac，免 `sudo` 直接读取 **AppleSMC 真实 CPU/GPU 核心传感器**（`Tp*`/`Te*`/`TCMb`/`TCMz`/`Tg*`）并合并 IOHID 的 SSD/电池传感器。

## 核心功能

1. **实时真实核心测温**：启动时枚举并缓存全部 AppleSMC 真实 CPU P-Core/E-Core 与 GPU 传感器（避免仅读 `PMU tdie` 导致的 20–28°C 偏低误差），菜单栏实时显示峰值/平均温度与颜色预警，内置 2 分钟趋势图。
2. **防超 80°C 自动温控保护（三种模式，支持最多 32 个并行进程）**：
   - **智能限流（推荐）**：接近上限（如 78°C）时自动对高 CPU 占用的当前用户进程执行比例脉冲限流（`SIGSTOP`/`SIGCONT` 占空比控制）；达到 80°C 时强力限流降温；温度回落至安全阈值（默认 75°C）后自动完全恢复，**不杀进程、不丢数据**。
   - **超温暂停**：达到上限时立即暂停最高负载用户进程，降至安全温度后自动恢复。
   - **仅提醒告警**：仅发出菜单栏变红预警、提示音和系统通知，不干预任何进程。
3. **多重防卡死安全机制**：
   - 仅操作当前用户进程（`uid == getuid()`），内置系统关键进程保护名单（`WindowServer`、`Finder`、`Dock`、`Terminal`、`coreaudiod` 等永不限流）。
   - 支持按进程名加入 **白名单**、手动暂停/恢复及 **一键恢复全部进程**。
   - 注册异步信号安全处理函数（`SIGINT`/`SIGTERM`/`SIGHUP`）及异常重启状态恢复文件（`~/Library/Application Support/TempGuard/paused_state.json`），确保退出或异常中断时所有受控进程自动恢复。
4. **全传感器视图与开机自启**：可查看 CPU/GPU/SSD/电池传感器及 macOS 系统热状态，支持一键配置 LaunchAgent 开机自启。

## 编译与运行

```bash
chmod +x build.sh
./build.sh
open build/TempGuard.app
```

如需长期使用，可将 `build/TempGuard.app` 拖入 `/Applications` 文件夹。
