# SystemGuard

> Windows 系统健康守护 Agent — 自生存、自愈、自约束的后台维护系统

## 概述

SystemGuard 是一个基于 PowerShell 5.1 的 Windows 系统守护进程，通过 AI（OpenAI 兼容接口）+ 7 层监控 + Agentic Loop 实现主动系统维护：

- **实时监控** Event Log Error/Critical + Warning 事件
- **7 层巡检** 进程健康 / 性能阈值 / 磁盘 / 服务链 / 事件关联 / 网络连通性
- **AI 诊断** Agentic Loop 多轮 function-calling（DeepSeek / MiniMax / 任何 OpenAI 兼容模型）
- **安全修复** 白名单正则过滤 + 黑名单阻断 + 分号注入防御
- **自愈闭环** 修复前/后快照对比 → 无效修复触发二轮诊断
- **生存能力** 看门狗进程 + 心跳 + 熔断器 + L0-L4 降级 + 离线规则库

## 架构

```
┌──────────────────────────────────────────────────────────┐
│  Watchdog 进程 (watchdog.ps1)                            │
│  - 60s 心跳超时检测 → 强杀 + 重启主进程                  │
└──────────────┬───────────────────────────────────────────┘
               │心跳
┌──────────────▼───────────────────────────────────────────┐
│  SystemGuard 主 Agent (SystemGuard.ps1)                  │
│  - High 优先级 + 工作集自管理                            │
│                                                          │
│  ┌──────────────────────────────────────────────────┐    │
│  │  7-Layer Monitor (heartbeat 每 15s 触发)         │    │
│  │  1.进程健康  2.应用日志Warning  3.性能阈值        │    │
│  │  4.磁盘&IOPS  5.服务依赖链  6.事件关联  7.网络    │    │
│  └──────────────────────────────────────────────────┘    │
│                                                          │
│  ┌──────────────────────────────────────────────────┐    │
│  │  Agentic Loop Engine (function-calling)          │    │
│  │  Detect → AI → Tools(10个) → Observe → Re-plan   │    │
│  │  → Confirm → Execute → Verify(前/后快照对比)     │    │
│  └──────────────────────────────────────────────────┘    │
│                                                          │
│  ┌──────────────────────────────────────────────────┐    │
│  │  Fail-safe Layer (FailSafe.ps1)                  │    │
│  │  - Circuit Breaker (5次失败 → 5分钟熔断)          │    │
│  │  - Graceful Degradation L0-L4                    │    │
│  │  - Offline Rule Library (7条离线规则)             │    │
│  │  - Network Self-Heal (DNS/TCP/HTTP 分层自愈)     │    │
│  │  - Emergency Memory Release (L4 紧急内存释放)    │    │
│  └──────────────────────────────────────────────────┘    │
│                                                          │
│  ┌──────────────────────────────────────────────────┐    │
│  │  ToolSafety Layer (ToolSafety.ps1)               │    │
│  │  - Rate limit (10 calls/session per tool)        │    │
│  │  - Output size limit (10000 chars)               │    │
│  │  - Execution timeout (30s via Start-Job)         │    │
│  └──────────────────────────────────────────────────┘    │
└──────────────────────────────────────────────────────────┘

┌──────────────────────────────────────────────────────────┐
│  托盘菜单 (NotifyIcon)                                   │
│  ├ 一键诊断  ├ 输入任务  ├ 模型设置                       │
│  ├ 查看日志(TUI搜索/过滤)  ├ 暂停/恢复  └ 退出           │
└──────────────────────────────────────────────────────────┘
```

## 安装

```powershell
# 以管理员身份运行
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Tools\SystemGuard\Install.ps1
```

安装脚本会：
1. 创建 `C:\ProgramData\SystemGuard\` 数据目录（Logs/State）
2. 注册两个计划任务：
   - `SystemGuard` — 启动时运行主 Agent
   - `SystemGuard-Watchdog` — 启动时 + 每 5 分钟运行看门狗

## 配置

### 首次运行

如果 API Key 未配置且在交互式会话中启动，会自动弹出首次运行引导向导（TUI）。

### 手动配置

右键托盘图标 → **模型设置**，或直接编辑 `C:\ProgramData\SystemGuard\config.json`：

```json
{
    "ApiEndpoint": "https://api.deepseek.com/v1",
    "ApiKey": "",
    "Model": "deepseek-v4-pro",
    "AutoFixEnabled": true,
    "DryRun": false,
    "AllowedRisks": ["LOW"],
    "CooldownSeconds": 600,
    "FixTimeoutSec": 120,
    "MaxCallsPerHour": 20,
    "LogRetentionDays": 30
}
```

API Key 也可通过环境变量 `MiniMax_API_KEY` 设置（优先级高于 config.json）。

## 文件结构

```
C:\Tools\SystemGuard\
├── SystemGuard.ps1          # 主 Agent（消息泵 + AI + 安全过滤 + 托盘）
├── watchdog.ps1             # 看门狗进程
├── FailSafe.ps1             # 熔断 + 降级 + 离线规则 + 网络自愈 + 自限制
├── emergency-actions.ps1    # 紧急内存释放 + 工作集裁剪
├── ToolSafety.ps1           # 工具调用安全隔离
├── tools.ps1                # 10 个诊断工具（function-calling）
├── Install.ps1              # 安装脚本
├── Start-Hidden.bat         # 隐藏启动
├── config.example.json      # 配置示例
├── monitors\
│   ├── process-health.ps1   # 挂起窗口 + CPU/内存异常 + 关键进程
│   ├── perf-threshold.ps1   # CPU/内存/磁盘/句柄/页面文件/SMART
│   ├── service-chain.ps1    # Automatic 服务 + 关键服务状态
│   ├── event-correlator.ps1 # 60s 滑动窗口 3 条关联规则
│   └── network-monitor.ps1  # DNS + 网关 ping + TCP 回环 + 网卡
└── tests\
    ├── Test-PureFunctions.ps1  # 56 个单元测试
    ├── tui-settings.ps1        # 模型设置 TUI
    ├── tui-task.ps1            # 任务输入 TUI
    ├── log-viewer.ps1          # 日志查看 TUI（搜索/过滤）
    └── tui-labels.json         # TUI 标签

C:\ProgramData\SystemGuard\
├── config.json              # 用户配置
├── state.json               # 冷却状态持久化
├── offline-rules.json       # 离线规则库（7 条）
├── Logs\                    # 每日日志（保留 30 天）
└── state\heartbeat.json     # 心跳文件
```

## 安全模型

### 白名单（AllowedPatterns）

AI 提议的修复脚本必须**逐条**匹配白名单正则才会执行。包括：
- 服务管理（Restart/Stop/Start-Service）
- 存储维护（Repair-Volume, Optimize-Volume, DISM, sfc）
- 网络重置（ipconfig /flushdns, netsh winsock reset, Restart-NetAdapter）
- 进程优先级调整（PriorityClass = Normal/BelowNormal/AboveNormal/High）
- 内存回收（[GC]::Collect()）
- 磁盘清理（cleanmgr, Compact /CompactOS）
- DNS 缓存清理（Clear-DnsClientCache）

### 黑名单（BlockedPatterns）

无论是否在白名单中，以下模式**立即阻断**：
- 文件系统破坏（Format-, Clear-Disk, diskpart, bcdedit）
- 系统关机（Stop-Computer, Restart-Computer, shutdown）
- 注册表删除（reg delete HKLM, Remove-ItemProperty HKLM:\SYSTEM）
- 权限提升攻击（Invoke-Expression, WebClient, BITS, Invoke-WebRequest http）
- Defender 篡改（Set-MpPreference, Remove-MpPreference）
- WMI/CIM 进程创建（Invoke-WmiMethod Win32_Process Create）

### 多语句注入防御

脚本按换行符**和分号**分割，每条语句独立检查。`Compact.exe /CompactOS; Remove-Item C:\Windows` 会被拆分两条，第二条触发阻断。

### 修复验证闭环（P4.1）

每次修复执行后：
1. 捕获前/后系统快照（内存、磁盘、服务、句柄）
2. 对比判断是否改善（内存 +10MB / 磁盘 +0.5% / 服务恢复 / 句柄 -1000）
3. 无改善 → 触发二轮 AI 重新诊断（提示前次方案无效）
4. 二轮仍无效 → 升级通知用户

## 降级阶梯

| 阶梯 | 触发条件 | Agent 行为 |
|---|---|---|
| L0 正常 | 一切正常 | 全功能运行 |
| L1 AI 降级 | 熔断 OPEN（5 次连续失败） | 仅记录事件，不调 AI |
| L2 网络降级 | 网络检测失败 | 使用离线规则库 + NetworkSelfHeal |
| L3 资源降级 | 自身内存 > 200MB 或 CPU 持续高 | 降低采样频率，Trim-SelfWorkingSet |
| L4 紧急 | 系统可用内存 < 200MB | EmergencyMemoryRelease + 停止 AI |

## 日志查看

右键托盘 → **查看日志** 启动 TUI 日志查看器，支持：
- `[S]` 关键词搜索（大小写不敏感）
- `[F]` 按级别过滤（INFO/WARN/ERROR/AI/FIX/DEBUG）
- `[D]` 切换日期
- 方向键 / PageUp / PageDown 滚动
- `[Q]` 退出

日志颜色：ERROR=红 / WARN=黄 / AI=青 / FIX=绿 / DEBUG=暗灰 / INFO=白

## 开发阶段

| 阶段 | 内容 | 状态 |
|---|---|---|
| P0 | 自举与生存能力（看门狗 + 心跳 + 熔断 + 降级 + 离线规则） | 完成 |
| P1 | AI 客户端扩展（Agentic Loop + function-calling + 10 工具） | 完成 |
| P2 | 7 层监控扩展（进程/性能/磁盘/服务/关联/网络） | 完成 |
| P3 | 极端场景生存（紧急内存释放 + 网络自愈 + 自限制） | 完成 |
| P4 | 安全升级 + 自验证（修复闭环 + 白名单扩展 + ToolSafety） | 完成 |
| P5 | 体验打磨 + 文档（Action Center + TUI 日志 + 首次运行 + README） | 完成 |

## 测试

```powershell
# 单元测试（56 个纯函数测试）
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Tools\SystemGuard\tests\Test-PureFunctions.ps1

# 解析检查（9 个 .ps1 文件）
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\ClaudeSystemAgent\verify-parse.ps1

# 白名单安全测试（20 个用例）
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\ClaudeSystemAgent\test-p4-whitelist.ps1
```

## 系统要求

- Windows 10 19045+ / Windows 11
- PowerShell 5.1（系统自带，无需安装 PS7）
- 管理员权限（计划任务 + Event Log + 系统服务操作）
- AI API Key（DeepSeek / MiniMax / 任何 OpenAI 兼容端点）
