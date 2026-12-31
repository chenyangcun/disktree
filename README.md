# DiskTree

基于 **Blood**（纯 Blood `pkg/ui` 原生 GUI + 轻量 C/ObjC macOS 系统层）开发的 macOS 磁盘空间可视化分析、趋势监控与多 Agent AI 智能清理工具。

> 架构灵感参考 [BlitzTree](https://github.com/diggerchen/blitztree) 与 Pearcleaner（仅借鉴设计思路与机制，全部代码使用 Blood / C / Objective-C 独立实现）。

## 核心特性

### 极速全盘扫描与增量刷新
- **Apple Silicon 原生高性能扫描**：基于 `open + getattrlistbulk` 与多线程工作窃取调度，在 Apple M5（10 核）上扫描整盘 `/`（约 378 万节点）耗时约 **11.3 秒**，达到纯 C 实现物理下限。
- **启动快照缓存 + 可见后台刷新**：冷启动优先秒开二进制快照（`snapshot-<hash>.bin`），同时自动在后台刷新并展示进度指示；切换 `Disk` / `Home` / `Folder…` 优先命中内存树或磁盘快照，零重复等待。
- **双机制局部增量更新**：
  - 删除节点即时 `O(depth)` 扣除体积；
  - `CoreServices` `FSEvents` 监听用户目录变更，按需局部重扫子目录（`replace_subtree_from`），替代频繁全盘扫描。

### 可视化与交互
- **Treemap / Sunburst 双视图**：支持钻取、返回上级、选中高亮、空闲空间显示、标题栏双击最大化。
- **全视图右键菜单**：左侧目录树、Treemap/Sunburst 磁贴、右侧清理/残留列表均支持右键操作（`打开 / 放大查看`、`在访达中显示`、`复制路径`、`加入/移出保护名单`、`移到废纸篓`）。

### 智能清理与安全护栏
- **可配置多 Agent AI 清理（ACP stdio / Codex app-server）**：内置支持 `OpenCode`、`AGY`、`Codex`，可在 `~/.config/disktree/config.toml` 或应用内 `Agents` 标签页配置切换。
- **扩展开发者缓存规则**：覆盖 `node_modules`、`.venv`/`venv`、`target`、`.next`、`.build`、前端/Python 缓存、`Xcode`（`DerivedData` / `Archives` / `DocumentationCache` / `DeviceSupport` / `CoreSimulator/Devices`）、编辑器缓存（`Code` / `Cursor` 缓存子目录，绝不触碰 `User/`）、包管理器仓库（`pnpm/store`、`go/pkg/mod`、`.pub-cache`、`.swiftpm`、`.cocoapods/repos`、`.cargo`、`.gradle`、`.bun`、`.m2/repository` 等）。
- **应用残留扫描（零额外磁盘 IO）**：直接基于内存 `Tree` 对比已安装 `.app` 识别无主残留，内置常见系统目录及开发者/AI CLI 工具（`codex`、`opencode`、`rea`、`go-build`、`java-analyzer` 等）过滤白名单。
- **保护名单（保留白名单）**：支持在任意目录右键「加入保护名单」，通过「可清理空间」顶部 `保护名单 (N)` 弹窗查看完整路径并随时移除；受保护目录及其子路径会从可清理列表、应用残留与 AI 计划中双重排除。
- **分级删除保护与 Undo 撤销历史**：
  - AI 清理严格遵守 `guard_path_reason` 安全边界（禁止系统目录、核心个人目录、git 仓库、用户保护名单）。
  - 手动移到废纸篓采用三层策略（常规目录直接移入 / 高级目录二次确认 / 系统根目录拒绝），并通过 `NSFileManager` 安全移动（无 shell 拼接）。
  - 废纸篓记录持久化保存最近 20 条，支持在 `Reports` 页一键 `还原`。

### 菜单栏常驻监控与存储报告
- **关闭窗口自动驻留菜单栏并隐藏 Dock 图标**：仅在菜单栏保留轻量状态图标与实时可用空间。
- **深色趋势弹窗（`NSPopover`）**：
  - `Day`（24 小时）/ `Week`（7 天）/ `Month`（30 天）真实时间窗口趋势图（可用空间倒置曲线，越满越高）；
  - 空间增长速率预测与可点击跳转的最近变化目录列表；
  - 快捷操作：`Open DiskTree` / `Scan Now` / `Quit`。
- **FSEvents 废纸篓 Sentinel**：监听 `~/.Trash`，检测到 `.app` 被移入废纸篓时自动检索残留并弹出提醒卡片。
- **应用内存储报告（`Reports`）**：提供日报 / 周报 / 月报汇总、净变化与 `Free`/`Used`/`Min Free` KPI、趋势条及撤销历史，滚动保留 **60 天（2 个月）**。

## 目录结构

```text
disktree/
├── workspace.blood          # Blood 工作区配置（members: engine, agent, app）
├── engine/                  # 扫描、树结构、快照、清理规则、残留检测、保护名单、Undo、历史与原生层
│   ├── native/
│   │   ├── macos_scan.c/h   # 高性能 getattrlistbulk 扫描、statfs、原子快照 IO、窗口缩放
│   │   ├── macos_tray.m     # NSStatusItem + NSPopover + CoreGraphics 趋势图 + Dock 切换
│   │   └── macos_watch.m    # FSEvents 实时监听 + ~/.Trash Sentinel + 安全移动
│   ├── cleanup.blood        # 缓存规则与分级安全策略
│   ├── history.blood        # 60 天历史采样与日报/周报/月报聚合
│   ├── orphans.blood        # 基于内存 Tree 的应用残留反向检测与 CLI 过滤
│   ├── protect.blood        # 持久化用户保护名单
│   ├── scan.blood           # 多线程扫描调度
│   ├── snapshot.blood       # 二进制启动快照缓存
│   ├── tree.blood           # 紧凑树与增量更新（删除扣除 / 子树替换）
│   └── undo.blood           # Undo History 持久化与安全还原
├── agent/                   # 多 Agent 配置、自动发现、ACP stdio 协议与清理 prompt/解析
├── app/                     # Blood pkg/ui 原生 GUI（main、workers、treemap、rings）
└── scripts/
    ├── gen_icon.py          # 应用图标生成
    └── package-macos.sh     # 编译、打包 DiskTree.app / .dmg / .zip（ad-hoc 签名）
```

## 本地运行与构建

环境要求：
- macOS（Apple Silicon 推荐）
- [Blood 工具链](https://blood-lang.org/)（当前使用 `v0.0.28`）
- Xcode Command Line Tools（Clang / AppKit / CoreGraphics / CoreServices）

```bash
# 类型与所有权检查
blood check

# 运行全部单元测试
blood test --show-output

# 打包 DiskTree.app、DMG 和 ZIP（输出至 build/）
./scripts/package-macos.sh
```

> 说明：`scripts/package-macos.sh` 默认生成 ad-hoc 未公证安装包，方便本地安装与分发测试。

## 配置文件与本地数据

| 路径 | 用途 |
| --- | --- |
| `~/.config/disktree/config.toml` | 默认 Agent、超时、最小清理阈值（默认 50 MB）与自定义 Agent 配置 |
| `~/Library/Application Support/disktree/snapshot-*.bin` | 按扫描根目录缓存的启动二进制快照 |
| `~/Library/Application Support/disktree/history.tsv` | 磁盘容量采样历史（自动保留 60 天） |
| `~/Library/Application Support/disktree/baseline-sizes.tsv` | 最近一次目录大小基线（用于计算变化排行） |
| `~/Library/Application Support/disktree/undo_history.tsv` | 废纸篓撤销历史（最多保留 20 条，启动自动清理失效项） |
| `~/Library/Application Support/disktree/protected_paths.txt` | 用户保护名单（排除清理建议、应用残留与 AI 计划） |

### 多 Agent 配置示例（`~/.config/disktree/config.toml`）

```toml
default_agent = "opencode"
timeout_secs = 120
min_cleanup_bytes = 50000000

[[agents]]
id = "opencode"
name = "OpenCode"
enabled = true
transport = "acp_stdio"
command = "opencode"
args = ["acp"]
mode = "plan"

[[agents]]
id = "agy"
name = "AGY"
enabled = true
transport = "acp_stdio"
command = "agy"
args = ["acp", "--stdio", "--sandbox"]
mode = "plan"
effort = "low"

[[agents]]
id = "codex"
name = "Codex"
enabled = true
transport = "codex_app_server"
command = "codex"
args = ["app-server"]
```
