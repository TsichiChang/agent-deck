# 将 OpenClaw 与 Hermes 首期支持收敛于本机交互式 TUI 会话

我们在扩展 **Harness** 支持至通用 AI Agent 工具 OpenClaw 与 Hermes（`NousResearch/hermes-agent`）时，延续 [ADR-0002](0002-delegate-observation-to-agent-monitor-and-route-by-host.md) 的架构分工（通用观测 **Adapter** 与接入逻辑归属上游 `agent-monitor` 并同步至 `Vendor/agent-monitor/`，AgentDeck 负责 **Host** 路由、**Display Surface** 呈现与设置引导），同时将首期边界严格收敛为**仅观测并跳转用户主动在本机终端启动的交互式 TUI/CLI 会话**，显式排除两者的常驻 Gateway 后台会话（外部 IM 频道、WebChat、Cron 定时任务、Heartbeat 巡检）、远端 VPS/Docker Gateway、非交互一次性 CLI 调用以及审批/消息写动作。

## Considered Options

- **将 OpenClaw / Hermes 的常驻 Gateway（IM 频道、WebChat、Cron、Heartbeat）一并纳入看板观测**：放弃。Gateway 24×7 常驻且多会话并发，缺乏终端进程退场边界，需要额外引入活跃窗口退场与定时任务静默策略，且外部 IM 频道缺乏确定性本机直达入口，容易给 **Attention Queue** 与环境灯箱引入高噪音，偏离 AgentDeck 作为桌面交互调度台的定位。
- **为 OpenClaw 提供默认浏览器 Control UI 跳转或调用 `openclaw://agent` 深链**：放弃。`openclaw://agent` 必须携带 `message` 触发新执行而非纯界面跳转；浏览器打开本机 Control UI URL 无法复用已有标签页且与「排除 Gateway 会话」冲突；终端 TUI 直接复用现有 `tmux` / `cmux` / `WezTerm` / `kitty` 与编辑器公开 CLI 即可实现确定性跳转。
- **首期支持远端 Gateway 观测或接入审批/消息类写动作**：放弃。远端接入会突破当前单机 UDS 观测边界并引入跨机连接、隧道与远端凭据管理；审批代办（如 `exec.approval.resolve`）需要写权限并扩展写控制风险面，首期保持只读观测，审批与回复全部留在原终端完成（后续 [ADR-0011](0011-read-only-observation-and-host-routing-only.md) 进一步将产品边界永久收敛为纯只读观测与 **Host** 路由）。
- **OpenClaw 仅保留单一观测通道（仅 Gateway WS 放弃 `--local`/`chat`，或仅进程内 Plugin）**：放弃。OpenClaw 本机 TUI 存在两种官方启动形态：`openclaw tui --local`（别名 `openclaw chat`）内嵌运行且不经过 Gateway，无法被 Gateway WS 观测；而默认 `openclaw tui` 仅作为 `mode: "tui"` 客户端连向本机 Gateway，纯进程内 Plugin 无法按 `mode: "tui"` 过滤非 TUI 会话也拿不到 `exec.approval` 权威审批事件。因此采用职责分离双通道。
- **Hermes 通过改写 `config.yaml` Shell Hooks 或启发式猜测危险命令审批状态**：放弃。目录级托管 Python Plugin（`$HERMES_HOME/plugins/agent-monitor/`，纯标准库）无需触碰用户 `config.yaml` 且避免高频子进程开销；Hermes 上游插件体系目前未暴露危险命令审批弹窗的只读事件，按协议诚实声明 `approval_state` 观测盲区，不以耗时阈值或正则复刻伪造 `waiting_input`。
- **按运行形态拆分多个 Harness 标识（如 `hermes` / `hermes-gateway`）或批量写入 Hermes 多 Profile 目录**：放弃。保持 `openclaw` 与 `hermes` 两个简洁的 **Harness** 标识，在 `HostResolver` 中以实例级 `process.shared != true` 作为进程祖先推断的防御不变量；Hermes 接入遵循单个 `HERMES_HOME`（默认 `~/.hermes/`），不擅自改动 `~/.hermes/profiles/*`。

## Consequences

- **OpenClaw 双通道职责分离与显式启用**：
  - `openclaw tui --local` / `openclaw chat`：由托管只读 Plugin（最小化 JSON5 增量写入 `~/.openclaw/openclaw.json` 的 `plugins.load.paths`，带备份、冲突跳过与预览内容脱敏）进程内直报真实终端 PID（`shared: false`），在被 Gateway 进程加载时自动静默避免重复上报，并声明 `approval_state` 观测盲区；
  - 默认 `openclaw tui`：由 `agent-monitor` 本机 Gateway WS 只读订阅（显式 opt-in，启用态与客户端身份保存在 `~/.agent-monitor/`，`gateway.auth.token` 仅限内存握手绝不落盘或回传 UI；若关闭 `autoApproveLocal` 触发 `pairing required` 则在设置页提示执行 `openclaw devices approve`），严格按活跃 `mode: "tui"` 客户端过滤屏蔽非 TUI 会话，完整观测 `exec.approval` 审批态，并在能确定性匹配本机 `openclaw tui` 进程 PID 时绑定终端 **Host** 跳转；多开默认 `openclaw tui` 且无法确定性归属窗格时安全降级为只读，绝不跳错窗格。
- **Hermes 单目录只读插件**：仅安装/卸载 `$HERMES_HOME/plugins/agent-monitor/`，在 `hermes gateway`、定时任务及非交互单次调用（如 `hermes chat -q` 或非 TTY）下静默跳过；交互式 TUI/CLI 上报真实终端 PID 复用现有终端/编辑器 **Host** 跳转，`clarify` 提问确定性映射为 `waiting_input (user_question)`，危险命令审批诚实声明 `approval_state` 观测盲区。
- **多 Agent 拓扑与元数据兼容**：OpenClaw 的 `sessions_spawn` 与 Hermes 的 `delegate_task` 子代理均通过显式 `parent_instance_id` 聚合到发起它们的父 TUI **Session**；复用现有 v1 协议 `metadata.title` 与本机 `cwd` / `workspace_root`，不扩展协议字段或新增一级筛选栏。
