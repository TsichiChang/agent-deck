# Development, Debugging, and Release Guide

开发者与工程 Agent 的本地构建、测试、命令行诊断、依赖联调及发布说明。

## 模块分层架构（SwiftPM 4 Target）

`Package.swift` 将源码按严格单向依赖拆分为 4 个 Swift 6 Target（禁止添加 SPM `.process`/`.copy` 资源以兼容 `build.sh` `.app` 组装）：

- **`AgentDeckDomain`**（[`Sources/AgentDeckDomain/`](../Sources/AgentDeckDomain/)）：纯 `Foundation`（+ `CryptoKit`）领域层，零 `AppKit` / `SwiftUI` / `Made90Lighting` / `Carbon` / `SQLite3` 依赖。涵盖 `DomainPrimitives`、`DeckKeyCode`、`Models`、`MonitorModels`、`DeckHarness`、`HostModels`、`AttentionQueueNavigator`、`SessionStateEngine`、`CommandGate`、`Preferences`、`LightingConfig`、`AmbientActivity`、`HotkeyModels`、`DisplaySurface`。
- **`AgentDeckRuntime`**（[`Sources/AgentDeckRuntime/`](../Sources/AgentDeckRuntime/)）：依赖 `AgentDeckDomain` + `Made90Lighting`，零 `SwiftUI` / `AgentDeckUI` 依赖。负责内置 `agent-monitor` 守护与安装、宿主识别与路由（T3 / Codex Desktop / 终端 / 编辑器）、MADE90 `0xFF60` 灯效适配器与桥接、全局热键注册、权限与通知、自动更新、`StoreSlices`、`DashboardSurfaceModel` 及 `DeckStore`。
- **`AgentDeckUI`**（[`Sources/AgentDeckUI/`](../Sources/AgentDeckUI/)）：依赖 `AgentDeckDomain` + `AgentDeckRuntime`（零 `Made90Lighting` 直接依赖）。包含 SwiftUI/AppKit 控制台、菜单栏浮窗与顶部灯带、Quick Switcher、命令确认浮窗、灯光工作室及设置面板。
- **`AgentDeck`**（[`Sources/AgentDeck/`](../Sources/AgentDeck/)）：可执行入口与装配层（`AgentDeckMain.swift`、`AppRuntime.swift`），组合 `AgentDeckDomain`、`AgentDeckRuntime` 与 `AgentDeckUI`。

## 本地构建与运行

要求 macOS 14+、Swift 6 工具链（Xcode 或 Command Line Tools）以及本机 Node.js `>= 22.5`（`build.sh` 会校验仅链接 `/System/Library/` 与 `/usr/lib/` 的独立 `node` 二进制并内嵌签名至 `dist/AgentDeck.app/Contents/Resources/agent-monitor/runtime/bin/node`）。

```sh
# 构建并自动使用本机 Apple Development / Developer ID 证书签名
./build.sh
open dist/AgentDeck.app

# 覆盖构建版本与 build 号
./build.sh --version 0.2.1 --build 62

# 指定初始项目目录启动 GUI
open -a "$PWD/dist/AgentDeck.app" --args --project /path/to/workspace
```

### 更新应用图标

`build.sh` 直接打包 [AgentDeck.icns](../Resources/AgentDeck.icns)。用 Icon Composer 编辑 [AgentDeck.icon](../Resources/AgentDeck.icon) 或修改 [Mark.svg](../Resources/AgentDeck.icon/Assets/Mark.svg) 后，在仓库根目录用带有 Icon Composer 的 Xcode 重新导出图标。

```sh
mkdir -p dist/icon
xcrun actool --compile "$PWD/dist/icon" --platform macosx --target-device mac \
  --minimum-deployment-target 14.0 --standalone-icon-behavior all --app-icon AgentDeck \
  --output-partial-info-plist "$PWD/dist/icon/partial.plist" "$PWD/Resources/AgentDeck.icon" &&
  cp dist/icon/AgentDeck.icns Resources/AgentDeck.icns
```

## 验证与命令行诊断

```sh
# 运行全量分层测试（L1/L2/L3 + Node 测试；执行前先写入 .build/test-results/manifest.json）
./test.sh

# 按层或按场景单独运行
./test.sh --layer L1
./test.sh --layer L2
./test.sh --layer L3
./test.sh --layer node
./test.sh --scenario dashboard-status-summary

# 按 Git 变更选择相关测试（不自动启动 L4，仅列出建议命令；不确定时保守回退至完整 L1–L3 + Node；局部选测不产生完整通过证明）
./test.sh affected
./test.sh affected --base origin/main --dry-run

# L3 视觉基准：正常验证绝不覆写已提交基准；仅显式生成候选图供人工审阅，再经人工批准升级正式基准
./test.sh --layer L3 --filter VisualBaselineComponentTests
./test.sh --layer L3 --generate-visual-candidates
node scripts/testing/promote-visual-baselines.mjs --approved-by "<human-reviewer>" --note "Reviewed visual diff"

# 仅列出本提交的可执行用例清单（展开 Node 动态参数，不执行用例体）
./test.sh --list
./test.sh --list --json --manifest-out .build/test-results/manifest.json

# 与已提交基线比对增删改名，或比较两份清单文件
./test.sh --diff-baseline
./test.sh --diff docs/testing/test-inventory-baseline.json --json

# 单独运行内置监控守护进程、CLI 扫描、慢速读取与父进程退出测试
node --test Tests/AgentMonitorTests/*.test.mjs

# 用 160 个会话、64 个项目和 12 个 Anchor 回放 30 次更新，输出主线程耗时中位数
swift test -c release --filter ProjectionPerformanceTests

# 只读列出当前 macOS 可见的 HID 接口元数据（0 设备打开）
./dist/AgentDeck.app/Contents/MacOS/AgentDeck --list-hid

# 只读检查 MADE90 0xFF60 Raw HID 候选接口与匹配结果（0 设备打开）
./dist/AgentDeck.app/Contents/MacOS/AgentDeck --made90-doctor

# 独立验证顶部 201 颗氛围光幕四态动效、固件 CRC ACK 与退出释放（需连接实体键盘）
./dist/AgentDeck.app/Contents/MacOS/AgentDeck --made90-ambient-check --seconds 4
```

## 同步内置 `agent-monitor`

[`agent-monitor`](https://github.com/TsichiChang/agent-monitor) 是独立仓库。AgentDeck 直接跟踪 [`Vendor/agent-monitor/`](../Vendor/agent-monitor/) 下的源码副本，构建时随应用打包；两个仓库的提交与推送互相独立。

- 内置监控基于上游 [`3df06e9`](https://github.com/TsichiChang/agent-monitor/commit/3df06e970eecd981a85c44679e4353ae334a83a5)（`src/`、`bin/`、`schemas/` 与上游零差异）。
- 修改通用监控逻辑时，先在独立仓库运行 `npm test` 与 `npm run conformance`，镜像同步到 `Vendor/agent-monitor/` 后仅保留 AgentDeck 专属的 `agentdeck-*.mjs` 宿主入口，再在 AgentDeck 运行 `./test.sh`。

### 核对 T3 / Codex / Antigravity 状态

- AgentDeck 通过原生会话编号关联 T3 线程，工作状态以内置监控为准；子代理状态严格按 [ADR-0007](adr/0007-aggregate-subagents-into-owning-top-level-sessions.md) 汇总到所属主会话或分支会话，绝不独立展示。
- Codex 可能先取得写锁再将线程写入索引；部分线程尚未落盘索引时，监控会先显示已读到的会话并继续重试。
- Codex 在执行中失联时，AgentDeck 只为能定位本轮的根实例核对一次结果。沿用 `CODEX_HOME`（默认 `~/.codex`），只读检查 `state_5.sqlite` 的 `threads.history_mode = 'paginated'`，再核对 [`thread_history_1.sqlite` 的 `thread_turns`](https://github.com/openai/codex/blob/main/codex-rs/state/thread_history_migrations/0001_thread_history.sql)。不读取对话、错误详情或 JSONL，不唤醒会话。
- 当前监控快照没有原生轮次编号。只接受 Codex 磁盘扫描中可精确匹配最新一轮的整秒开始时间，并要求上次仍在执行的观测已跨过开始那一秒，结束时间晚于该次观测。旧版 `legacy`、同秒多轮、时间不全、投影滞后或读取失败时保留「状态未知」。用 `swift test --filter CodexTurnRecoveryTests` 在临时库上验证。
- T3 使用独立的 Antigravity 配置目录。[`Vendor/agent-monitor/agentdeck-t3-agy.mjs`](../Vendor/agent-monitor/agentdeck-t3-agy.mjs) 检查同一 Antigravity 进程是否同时打开索引与会话数据库，再读取原生状态；普通 `agy` 客户端仍按各自活跃列表扫描。
- 详见 [`docs/agent-runtime-integration.md`](agent-runtime-integration.md) 与 [`docs/dsh-integration-research.md`](dsh-integration-research.md)。

### 核对宿主访问、归档和新轮次

按 [ADR-0008](adr/0008-preserve-confirmed-results-after-observation-loss.md)，实时列表和独立提醒共用宿主变更检查。即使用户已验收或已读，仍在列表中的会话也要核对宿主是否开始了新一轮。确认换轮后清除旧结果，保留原有的验收和已读记录。完成后的访问只验收匹配的待验收结果。未读异常仍需手动处理、成功打开原会话，或确认原会话已归档、已删除或开始新一轮。

- T3 先核对执行编号和完成时间，跳转期间执行编号变化时保留提醒。按原环境和可见线程核对 `archived_at`、`deleted_at`。新一轮需要不同的 `run_id`、更大的 `ordinal` 和实际开始时间。旧库缺少这些字段时，排队、取消排队或切换底层工具都不能单独撤掉提醒。
- Codex App 沿用桌面端的访问时间和同一本地身份的未读变化。支持分页历史时，用原生线程及唯一匹配的完成时间核对 `thread_turns`，再匹配[持久回执](https://github.com/openai/codex/blob/main/codex-rs/state/migrations/0061_thread_read_state.sql)或后续执行。同一秒内观察到两轮完成时，宿主索引可能只写入了第一轮。此时不能仅凭完成时间匹配回执，已使用的回执也不能再次验收其他轮次。仅在线程和之前见过的回执从同一数据库一起消失时确认硬删除。重启后没有回执基准、旧库缺表、索引重建或库文件被替换时，缺项都不能证明删除。
- 暂时读不到宿主数据时保留提醒，仍从结果发生时起算 24 小时。用 `swift test --filter 'SessionReadStateTests/testIndependent|CodexTurnRecoveryTests/testRecoveredIndependent'` 在临时数据库中验证。

## 联调本地 `Made90Lighting`

默认构建使用 `Package.resolved` 锁定的远端版本。当 [`swift-melgeek-made90`](https://github.com/TsichiChang/swift-melgeek-made90) 位于同级目录时，可用 SwiftPM 编辑模式临时联调：

```sh
swift test --package-path ../swift-melgeek-made90
swift package resolve
swift package edit swift-melgeek-made90 --path "$(cd ../swift-melgeek-made90 && pwd)"
./test.sh
./build.sh
swift package unedit swift-melgeek-made90
```

编辑模式会在 `Packages/` 下创建指向本地仓库的链接，并可能暂时改动锁文件；结束联调后务必运行 `unedit` 并用 `git diff -- Package.resolved` 复核。

MADE90 硬件协议与研究文档见：
- [`docs/made90-raw-lighting.md`](made90-raw-lighting.md)
- [`docs/made90-hardware-setup.md`](made90-hardware-setup.md)
- [`docs/made90-codex-offline-validation.md`](made90-codex-offline-validation.md)

## 发布新版与自动更新链路

发布遵循**在已通过检查的提交上单次构建签名并打包、使用与包内一致版本的 Node 完成正式包检查与本机真实验收、复核绑定与 SHA-256 后直接上传已验收原包**的顺序。构建时通过 `./build.sh --version ... --build ...` 注入版本号和构建号，不在测试后额外修改或提交 `Info.plist`，确保发布标签与候选包指向同一已测提交：

```sh
# 本地一键正式发布（完整 L1-L3 -> 核心 P0 L4 -> 单次构建签名打包 -> 同版本 Node 正式包检查 -> 本机真实多 Agent 验收 -> 复核任务/提交/版本/构建号/ZIP SHA-256 -> push main -> 打 tag 推送 -> 上传原包发布）
./scripts/release.sh v0.2.1 --install

# 不推送标签、不创建公开发行版的完整正式发布演练（拒绝 --skip-tests 与 GitHub 人工跳过，输出结构化判定报告）
./scripts/release.sh v0.2.1 --drill --verdict-out .build/test-results/local-release-verdict.json

# 仅本地试构建、签名校验、打包 .zip 与 SHA256SUMS.txt（不提交、不推送、不发布；--skip-tests 仅限 --dry-run）
./scripts/release.sh v0.2.1 --dry-run --skip-tests

# 隔离验收待发布签名 ZIP（校验来源/SHA-256、签名、版本、资源、内置 Node 一致性、零测试入口及独立 --profile 启停）
node scripts/testing/verify-release-package.mjs \
  --zip dist/release/v0.2.1/AgentDeck-v0.2.1-macos-arm64.zip \
  --sha256-file dist/release/v0.2.1/SHA256SUMS.txt \
  --commit "$(git rev-parse HEAD)" \
  --source local-dry-run \
  --expected-version 0.2.1 \
  --expected-build 233 \
  --report-out .build/test-results/release-verify.json

# 本机真实验收流程（零成本隔离自检；真实模型调用必须显式传入 --allow-real-models 与预算上限）
node scripts/testing/run-real-acceptance.mjs \
  --zip dist/release/v0.2.1/AgentDeck-v0.2.1-macos-arm64.zip \
  --sha256-file dist/release/v0.2.1/SHA256SUMS.txt \
  --commit "$(git rev-parse HEAD)" \
  --source local-dry-run \
  --expected-version 0.2.1 \
  --expected-build 233 \
  --safe-self-check \
  --report-out .build/test-results/real-acceptance.json \
  --html-out .build/test-results/real-acceptance.html
```

也可在 GitHub Actions 手动触发 [`.github/workflows/release.yml`](../.github/workflows/release.yml)（`workflow_dispatch`，正式发布仅允许从 `main` 触发，支持 `dry_run` 非发布演练）：工作流先运行完整 L1–L3 / Node 门禁与核心 P0 L4 交互测试，再在构建时注入版本号与构建号（不再在测试后向 `main` 提交或推送 `Info.plist`，发布标签严格指向通过测试的原提交），打包并校验签名 ZIP 后挂起等待本机通过 `node scripts/testing/claim-release-acceptance.mjs` 领取验收并回传与该 ZIP SHA-256 绑定的真实 Agent 验收报告；未完成真实验收或环境受阻时不会自动放行，仅在独立的 `release-acceptance-skip-approval` GitHub Environment 中经人工显式审批后才可记录「人工跳过」并继续发布（已确认功能缺陷仍永久阻止该包发布）。

应用内自动更新由 [`Sources/AgentDeckRuntime/AppUpdater.swift`](../Sources/AgentDeckRuntime/AppUpdater.swift) 负责，覆盖 ETag 条件检查、GitHub 官方域名白名单、流式 SHA-256 校验、`ditto` 解压 + `CFBundleIdentifier` / 版本号 / `codesign --verify --deep --strict` 验证及退出后原子替换回滚。
