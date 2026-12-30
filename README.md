# AgentDeck

面向 macOS 的本地多端 AI 编程会话状态面板与灯光提醒工具。开箱即用，支持在菜单栏、桌面面板和 MelGeek MADE90 键盘上实时查看多个 AI 会话的工作、审批、完成与异常状态。

## Write for Agent（让 AI 一键安装与接入）

> **Write for Agent**：直接复制下方 Prompt 发给你的本地 AI 助手（Claude Code、Codex、Cursor、Antigravity 等），即可自动下载校验最新 Release、安装 `/Applications/AgentDeck.app` 并安全接入本机已安装的 AI Agent。

````markdown
请帮我在这台 Mac 上安装并接入 AgentDeck（仓库：https://github.com/TsichiChang/agent-deck）。请严格按以下步骤执行，不要手工覆盖我原有的 Agent 配置文件：

1. **下载并校验最新 Release**
   - 检查本机系统（要求 macOS 14+）和芯片架构（`uname -m`）。
   - 请求 `https://api.github.com/repos/TsichiChang/agent-deck/releases/latest`，获取适配当前架构的 `.zip` 安装包和 `SHA256SUMS.txt`。
   - 下载到临时目录，用 `shasum -a 256` 核对压缩包哈希与 `SHA256SUMS.txt` 一致后再继续（不一致立即中止）。

2. **安装并启动 `/Applications/AgentDeck.app`**
   - 用 `ditto -x -k` 解压，校验内部 `AgentDeck.app` 的 `codesign --verify --deep --strict`。
   - 如果已有 AgentDeck 在运行，先用 `osascript -e 'tell application "AgentDeck" to quit'` 优雅退出，等待进程结束后再替换到 `/Applications/AgentDeck.app`。
   - 执行 `open -a /Applications/AgentDeck.app` 启动应用，等待约 2~3 秒，确认内置运行时已同步到：
     - `NODE="$HOME/Library/Application Support/AgentDeck/agent-monitor/runtime/bin/node"`
     - `HOST="$HOME/Library/Application Support/AgentDeck/agent-monitor/agentdeck-monitor-host.mjs"`

3. **使用官方 `setup-rpc` 检测并接入本机 AI Agent（带自动备份与冲突保护）**
   - 先只读检测本机已安装哪些 Agent（`claude`、`codex`、`agy`、`pi`、`dsh`、`dsh-desktop`、`openclaw`、`hermes`）：
     ```sh
     printf '%s\n' '{"action":"inspect"}' | "$NODE" "$HOST" setup-rpc
     ```
   - 对本机存在且尚未接入的工具，运行 `planSetup` 预览将要修改的文件（不要直接手改 `~/.claude/settings.json`、`~/.codex/hooks.json` 或 `~/.dsh/...`）：
     ```sh
     printf '%s\n' '{"action":"planSetup","harnesses":["<检测到的工具ID>"]}' | "$NODE" "$HOST" setup-rpc
     ```
   - 将检测结果、拟修改文件路径及是否存在冲突展示给我确认；待我确认后，再执行 `{"action":"applySetup","harnesses":[...]}` 完成只读 Hook/插件接入。

4. **检查硬件与运行状态（可选）**
   - 核对 `AgentDeck` 主进程与内置 `agentdeck-monitor-host.mjs` 守护进程正常运行。
   - 如检测到我连接了 MelGeek MADE90 键盘（有线 USB 或 2.4G 普通模式），可运行只读诊断 `/Applications/AgentDeck.app/Contents/MacOS/AgentDeck --made90-doctor` 检查识别状态。

5. **最后给我一份简短汇总**
   - 安装的版本号、已接入的 Agent 列表、自动备份目录路径；
   - 提醒我哪些客户端需要重启生效（例如 DSH Web 需重启 `dsh web` 且无需再带 `--patch`，DSH Desktop 需完全退出重开），以及如何在「设置 → 灯光 → Mac 顶部灯带」配置屏幕灯效，或为 MADE90 键盘开启灯效同步。
````

## 1. 下载与安装

1. 前往 [GitHub Releases](https://github.com/TsichiChang/agent-deck/releases/latest) 下载最新的 `AgentDeck-v*-macos-arm64.zip`（要求 macOS 14+）。
2. 解压后将 `AgentDeck.app` 拖入 **「应用程序」（`/Applications`）** 目录并打开。
   - 应用内已自包含运行环境，无需额外安装 Node.js 或硬件驱动。
3. **自动更新**：AgentDeck 默认会定期检查 GitHub Releases 新版本并在有更新时提醒；也可随时在菜单栏右键点击 **「检查更新…」**，或打开 **「设置 → 通用与更新 → 软件更新」** 一键下载校验并自动替换重启。

## 2. 接入 AI Agent

打开 AgentDeck，进入 **「设置 → 接入 Agent」**，点击对应工具旁的 **「接入」** 即可。接入前支持预览改动并自动备份原配置文件，随时可以一键移除。

- **Claude Code / Codex / Antigravity / Pi**：点击「接入」写入只读 Hook 或扩展后即生效，可准确捕获每轮等待输入、完成与异常状态。
- **DeepSeek Harness（Web / Desktop）**：Web 与 Desktop 分开管理。
  - **DSH Web**：接入后重启一次服务，后续直接运行 `dsh web` 即可自动加载（无需手动加 `--patch`）。
  - **DSH Desktop**：接入后完全退出并重新打开桌面端生效。
- **OpenClaw（本机交互式 TUI）**：聚焦本机终端主动启动的交互式会话（默认 `openclaw tui` 与 `openclaw tui --local` / `chat`），自动过滤 IM 频道、WebChat、Cron 与 Heartbeat 后台会话。接入后可观测权威 `exec.approval` 审批态并在确定性匹配终端进程时一键跳回原窗格（若本机 Gateway 关闭了自动放行，界面会实时提示运行 `openclaw devices approve` 完成一次性配对）。
- **Hermes（本机交互式 CLI/TUI）**：目录级纯 Python 标准库只读插件（仅管理 `$HERMES_HOME/plugins/agent-monitor/`，不修改 `config.yaml`），自动跳过常驻 Gateway、Cron 与一次性非交互调用；支持 `clarify` 提问提醒、子代理聚合与终端跳回。
- **T3 Code**：自动探测本机 T3 安装，无需手动配置。支持直接跳回对应会话或分支线程；在 T3 中查看已完成的会话后，AgentDeck 会自动消除「待验收」提醒。

> **权限说明**：AgentDeck 不需要「输入监控」权限。仅当你启用系统通知或使用全局快捷键切换 T3 侧边栏（`⌘1–9`）时，才会在「设置 → 权限与安全」按需引导开启对应权限。

### 继续接入和处理会话

- 跳过欢迎页后，可以从「快速开始」继续接入或完成 OpenClaw 配对。关闭清单后，如果还没有会话，控制台会保留待接入工具的入口。
- 「跳转下一条」轮流打开能跳回原应用的会话。「仅查看」在控制台定位会话并保留未读。打开失败时，速切里按回车或在控制台点击「重试」即可再试。
- 输入的指令按会话分别保留。新建会话时，每个工作区有独立草稿。退出 AgentDeck 后草稿会清空。

### 打开设置并切换页面

完成首次引导后，主窗口始终显示控制台。点击顶部的状态计数可定位会话，放大镜可搜索会话。点击齿轮或按 `⌘,` 打开设置，控制台保留当前会话、筛选和草稿。第一次打开显示「通用与更新」，之后回到上次访问的页面。

| 分组 | 第一页 | 第二页 |
| --- | --- | --- |
| 常规与接入 | `⌘1` 通用与更新 | `⌘2` 接入 Agent |
| 工作区与命令 | `⌘3` 工作区与快捷键 | `⌘4` 快捷命令 |
| 灯光 | `⌘5` Mac 顶部灯带 | `⌘6` MADE90 键盘 |
| 系统 | `⌘7` 配置方案 | `⌘8` 权限与安全 |

这些切页键只在设置窗口内生效，切页会结束快捷键录制。T3 侧边栏会话的快捷键仍在「工作区与快捷键」单独配置。

在设置窗口按 `⌘F` 搜索「快捷命令」「多屏」「光幕」或「97 键」，点击结果或按回车即可定位并高亮对应控件。控制台和菜单栏的配置入口会在同一个设置窗口中直接打开目标页面，清除旧搜索。

### 编辑和发送快捷命令

- 在控制台的快捷命令区点击「编辑」，或打开「设置 → 工作区与命令 → 快捷命令」（设置窗口内按 `⌘4`）。未接入 T3 时也可以修改 C1–C7 的名称和正文。
- 点击卡片上的「录制」或当前按键，即可录制或更换快捷键。录制时按 Delete 解除绑定，按 Esc 取消。点击命令名称、正文或搜索框开始编辑时，录制会自动结束。也可以在设置里搜索「命令录制」。
- 录制命令快捷键会保留总开关的原有状态。开启「接入 Agent → T3 集成」和「工作区与快捷键 → 启用全局快捷键」后，卡片会显示按键是否生效。若有冲突，请按卡片提示解除占用或换键。
- 修改会自动保存。「恢复默认」会还原全部七条命令的名称和正文。要把当前内容写入已保存的方案，请在「配置方案」中更新对应方案。
- 在控制台点击命令时，目标是当前选中的 T3 会话。在菜单栏浮窗里点击某个会话下的命令，目标就是该会话。
- 使用全局快捷键时，优先选择控制台当前选中的会话。若它无法接收命令，依次在待处理队列、会话列表中查找第一个可接收命令的 T3 会话。仅在菜单栏展开另一条会话不会改变快捷键的目标。
- 发送前请在确认框核对目标会话和正文。确认后只发送一次，取消不会发送。

### 调整会话卡片底部的颜色

打开「设置 → 通用与更新 → 外观」，展开「会话状态颜色」。也可以在设置里按 ⌘F 搜索「状态颜色」，选中结果后直接改色。无需连接键盘。

会话卡片底部色条和 MADE90 状态按键共用配色。开启「与 MADE90 灯带同步」后，修改「工作中」等颜色也会更新键盘顶部灯带的对应规则。关闭后恢复已保存的独立配色，没设置过的状态使用默认色。「状态未知」始终独立，Mac 顶部灯带的配色不受影响。

## 3. 接入 MADE90 与修改灯光

### 连接 MADE90 键盘

1. 使用 **有线 USB** 或 **2.4G 无线接收器** 连接 MelGeek MADE90，键盘保持日常 **普通模式** 即可（蓝牙模式不支持原始 HID 灯控；与 HIVE 及日常打字无冲突）。
2. 打开 **「设置 → 灯光 → MADE90 键盘」**（设置窗口内按 `⌘6`），开启 **「同步到键盘」**。也可以从菜单栏浮窗选择「灯效 → MADE90 键盘设置…」。只有控制台底部显示「键盘灯未就绪」或「键盘灯已连接」时，才能点击该状态进入设置。
3. 要恢复原厂灯效，请同时关闭「同步到键盘」和「用按键显示状态」，或退出 AgentDeck。

### 自定义灯效、优先级与单键状态灯

- 在「设置 → 灯光 → MADE90 键盘」切换「默认」「静谧专注」或「极简纯色」预设，调整各状态的颜色、亮度与动效。未连接键盘也可以保存设置并在窗口内试灯。
- 在「状态优先级」中拖动规则或点击上下箭头调整顺序。键盘和 Mac 顶部灯带的优先级分别设置。
- **97 键单键状态灯**：
  1. 在 **「设置 → 灯光 → MADE90 键盘」** 开启 **「用按键显示状态」**，并设置其余按键的静默底色。
  2. 在 **「设置 → 工作区与快捷键」** 为「下一条待处理」录制快捷键，或为常用工作区/会话添加快捷入口并绑定快捷键，对应按键即会随状态变色。
  3. 如果你在 MelGeek HIVE 中把按键改成了 `F13–F20`，在绑定处手动指定对应物理指示键即可。更多细节见 [`docs/made90-hardware-setup.md`](docs/made90-hardware-setup.md)。

### 配置 Mac 顶部灯带

打开 **「设置 → 灯光 → Mac 顶部灯带」**（设置窗口内按 `⌘5`），无需外接键盘。控制台关闭时，也可以从菜单栏浮窗的「灯效」菜单直接开关灯带、应用预设，或点「Mac 顶部灯带设置…」进入同一页。

1. 开启灯带，选择「所有屏幕」或「指定屏幕」。使用多台显示器时，只有显示菜单栏的屏幕能亮灯。菜单栏图标可在「设置 → 通用与更新」单独开关和选择样式。
2. 选择预设、整体亮度和颜色过渡，再按状态设置颜色和动效。拖动规则或点击上下箭头调整优先级。多个会话同时活跃时，灯带显示已启用规则中优先级最高的活跃状态。
3. 点击某条规则的播放按钮，在窗口顶部试灯 3 秒。开启 macOS「减少动态效果」后，预览只显示静态颜色。即使灯带关闭也能预览，屏幕上的实际灯带和会话状态都不会改变。

macOS 14 和 15 上的灯光较淡，方便阅读菜单文字。开启「降低透明度」后，系统会隐藏灯带并保留设置。可改用菜单栏图标的「图标与光点」样式。

## 许可证

MIT License，详见 [LICENSE](LICENSE)。
