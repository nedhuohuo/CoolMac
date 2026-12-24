[English](README.md) | 简体中文

# CoolMac

专为 Apple Silicon Mac 打造的轻量化原生菜单栏温控与发热排障工具。

基于 Swift 6、SwiftUI、AppKit 与最小权限 `SMAppService` XPC 后台服务构建：零网络访问、无 Electron 依赖；浮窗折叠时自动释放 SwiftUI 托管视图，尽量压低后台常驻 CPU 与内存占用。

## 核心功能

### 1. 三档主面板温控模式
在 360pt 菜单栏浮窗内一键切换：

| 模式 | 默认曲线（温度 → 目标转速） | 说明 |
| --- | --- | --- |
| **日常静音** | `45°C → 15%` · `60°C → 40%` · `75°C → 75%` · `85°C → 100%` | 静音优先的分段线性温控曲线 |
| **均衡散热**（默认） | `40°C → 20%` · `55°C → 50%` · `68°C → 80%` · `78°C → 100%` | 兼顾日常散热与噪音表现 |
| **极速散热** | 恒定 `100%` 满速 | 立即满速散热；切回曲线模式时从 100% 平滑降速 |

**电池联动**  日常静音和均衡散热会同时读取电池温度，取主曲线与电池曲线中较高的转速。电池转速下限按 `35°C → 0%`、`38°C → 50%`、`40°C → 75%`、`43°C → 100%` 线性插值。0% 表示不额外提速。电池降温或读数缺失时按原有限幅平滑降速。未配备电池的机型仍按主曲线控速。以上为 CoolMac 的调速参数，不代表 Apple 的电池安全阈值。

**防抽风平滑算法：**
- **3 秒滑动平均温度窗**（`smoothingWindowSec = 3.0`），过滤瞬时尖峰抖动。
- **3°C 降速迟滞带**（`hysteresisDeltaC = 3.0`）：升温即时跟随，降温需低于锁存温度 3°C 后再回落。
- **8% / 周期（2s）平滑降速限幅**：避免风扇转速与噪音频繁剧烈波动。

### 2. 设置页后台曲线配置
- **独立曲线微调**：分别自定义「日常静音」与「均衡散热」曲线（支持 2–5 个节点、`30°C–94°C`、相邻节点间距 `≥ 3°C`、转速非递减、`≥ 90°C` 节点强制最低 `80%` 转速，`≥ 95°C` 为不可编辑硬安全保护区）。
- **触发传感器切换**：默认使用 PMU `tdie*` 汇总的 **SoC 综合峰值（`soc_peak`）**，也可切换为任意检测到的 IOHID 温度传感器。
- **便捷恢复与交还**：支持按档位一键**重置曲线**、**恢复默认配置**，并提供**暂停风扇接管（交还系统自动）**开关，无需卸载后台服务即可临时交由 macOS 接管。
- **开机自动启动**：基于 `SMAppService.mainApp`（默认关闭）。

### 3. 菜单栏显示样式
支持 3 种展示样式，并配合 3 级温度状态语义色（正常 / 偏高 / 告警）：
- **图标 + 温度**（默认）
- **仅图标**
- **图标 + 温度 + 转速**

### 4. 发热排障与进程监控
- **硬件状态概览**：实时查看 SoC 核心温度、各风扇转速（RPM）、整机 CPU 占用、内存压力与 Swap 占用。
- **持续发热元凶 Top 5**：基于 60 秒滑动平均 CPU 排序，过滤瞬时峰值。支持温和退出（`NSRunningApplication.terminate` / `SIGTERM`），5 秒未退出可触发带二次确认的强制结束（`forceTerminate` / `SIGKILL`），执行前实时核验 PID 与启动时间以防 PID 复用误杀。
- **系统保护与热节流提示**：受保护系统进程（`kernel_task`、`WindowServer`、`launchd`）不可终止；当系统热状态 `≥ serious` 且系统态 CPU `≥ 25%` 时，展示 `kernel_task` 热节流排查提示。
- **满载高温告警与白名单**：当风扇转速 `≥ 90%` 且温度持续高于阈值（默认 `85°C`，支持 `70–92°C` 按 `1°C` 步进调节）达到设定时长（默认 `120 秒`，支持 `30–300 秒` 按 `30 秒` 步进调节）时触发告警，同一主因进程 10 分钟内冷却防打扰。加入白名单的进程仍保留在 Top 5 中供观察，但不再触发告警。

### 5. 多重安全保护机制
- **95°C 持续 5 秒硬安全保护**：无论自定义曲线选用哪个传感器，底层始终监测 SoC 核心温度；若连续 `≥ 95°C` 达到 `5 秒`，强制所有模式切至 `100%` 满速，直到核心温度降至 `< 85°C` 才解除。
- **传感器连续 3 次异常降级**：自动丢弃超范围（`< 5°C` 或 `> 125°C`）或非法读数；连续 `3` 次异常自动降级交还 macOS 系统温控，恢复 `1` 次有效采样即重新接管。
- **第三方 SMC 控速冲突检测**：自动检测正在运行的 **Macs Fan Control** 与 **TG Pro**，提示一键切回系统自动或忽略。
- **未授权只读模式**：未启用后台 Helper 授权（或无风扇机型）时，自动进入只读监控态，主面板温控锁定并完全交由 macOS 控制。
- **休眠 / 退出 / 崩溃自动交还系统 SMC**：系统休眠前或退出应用时同步归还系统自动温控（写 `F{i}Md = 0`，如解锁过 `Ftst` 则同步复位 `Ftst = 0`）；特权 Helper 内置 **10 秒单调时钟心跳看门狗**（主 App 每 `2 秒` 上报心跳），即使主 App 异常崩溃或被强杀，也会在 10 秒内自动交还 macOS 温控。

## 系统要求

- **操作系统**：macOS 14.0 (Sonoma) 及以上
- **芯片架构**：Apple Silicon（`arm64`）
  - 配备物理风扇的机型支持完整风扇控速；无风扇机型（如 MacBook Air）自动运行于只读温控与进程监控模式。
- **源码构建环境**：Xcode 16+ / Swift 6.0+ 工具链

## 安装与使用

### 从 Release 下载安装
1. 前往 [Releases](https://github.com/nedhuohuo/CoolMac/releases) 页面下载 `CoolMac-<version>-arm64.zip` 与 `SHA256SUMS.txt`。
2. 校验压缩包哈希（可选）：
   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```
3. 解压后将 `CoolMac.app` 移入 `/Applications` 目录。
4. 启动 `CoolMac.app`。
   > 若未公证版本被 macOS Gatekeeper 拦截，请在校验 SHA-256 后右键 `CoolMac.app` → **打开**，或在终端执行 `xattr -dr com.apple.quarantine /Applications/CoolMac.app`。

### 权限与后台 Helper 授权说明
写入 AppleSMC 风扇控制键需要启用内置的特权后台服务 `com.coolmac.helper`（位于 `CoolMac.app/Contents/Library/HelperTools/`，通过 `SMAppService.daemon` 注册）：
1. 点击菜单栏中的 CoolMac 图标，点击**启用风扇控制**（或在**设置 → 后台温控服务 (Helper)** 中开启）。
2. 按引导前往 **系统设置 → 通用 → 登录项与扩展** 允许 **CoolMac** 后台项运行。
3. 未授权时仍可完整使用温度、负载与发热进程监控；随时可在 **设置 → 卸载后台控速服务** 中一键卸载。

### 从源码构建

1. 克隆仓库并运行核心算法与状态机单元测试（纯 Swift Package，无需 Xcode 签名）：
   ```sh
   git clone https://github.com/nedhuohuo/CoolMac.git
   cd CoolMac/Packages/CoolMacCore
   swift test
   ```
2. 在 Xcode 中打开 `CoolMac.xcodeproj`，将 `CoolMac` 与 `CoolMacHelper` 两个 Target 的签名团队改为你自己的 Apple Development Team，并同步更新 `Packages/CoolMacCore/Sources/CoolMacCore/IPC/CoolMacHelperProtocol.swift` 中的 `HelperConstants.teamIdentifier`（Helper 会据此校验 XPC 调用方代码签名）。
3. 编译 Release 版本：
   ```sh
   xcodebuild -project CoolMac.xcodeproj -scheme CoolMac -configuration Release build
   ```

## 项目目录结构

```text
CoolMac/
├── CoolMac/                         # macOS 菜单栏主应用（SwiftUI + AppKit）
│   ├── App/                         # 应用入口、AppDelegate、StatusBarController
│   ├── Hardware/                    # IOHID 温度读取、只读 SMC、CPU/内存/进程采样、冲突检测
│   ├── Services/                    # XPC HelperClient、原子配置存储、系统通知、休眠监听、进程终止
│   ├── State/                       # CoolMacStore（@MainActor @Observable 2s 采样协调器）
│   └── Views/                       # 360pt 浮窗、温控卡片、曲线编辑器、发热榜、白名单、设置页
├── CoolMacHelper/                   # 特权 root LaunchDaemon（最小权限 XPC + SMCWriter + 10s 看门狗）
├── Packages/CoolMacCore/            # 纯 Swift 6 核心包（数据模型、温控引擎、曲线校验、进程追踪、告警协调 + 单元测试）
├── Resources/                       # 内嵌 SMAppService LaunchDaemon 配置（com.coolmac.helper.plist）
└── CoolMac.xcodeproj/               # Xcode 工程与共享 Scheme
```

## 安全声明与免责说明

- **纯本地运行与最小权限**：CoolMac 不发起任何网络请求，全部本地配置保存于 `~/Library/Application Support/CoolMac/config.json`。`CoolMacHelper` 严禁暴露任意 SMC 键裸写接口，仅放行匹配签名与 Team ID 的主 App XPC 连接，且只接受经 `0–100%` 范围钳制的风扇目标转速与自动温控归还指令。
- **底层接口与硬件提示**：温度采集依赖 macOS IOKit `IOHIDEventSystemClient`，风扇控速依赖写入 `AppleSMC` 键（`F{i}Md`、`F{i}Tg`，以及部分 Apple Silicon 机型所需的 `Ftst`）。未来 macOS 系统更新或新硬件架构可能导致底层接口行为变化。
- **免责声明**：调整风扇转速直接影响设备散热与硬件安全，请自行评估使用风险，并避免同时运行多个 SMC 风扇控速软件。

## 开源协议

本项目基于 [MIT](LICENSE) 协议开源。
