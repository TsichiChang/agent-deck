# 彻底移除消息发送能力，收敛为纯只读状态观测与 Host 路由

我们决定将 AgentDeck 彻底定位为跨 **Harness** 的只读 **Session** 状态观测、**Display Surface** 投射与 **Host** 跳转路由工具，物理删除全部向 Agent 发送消息、预设快捷命令以及带初始提示词新建 **Session** 的写控制链路。所有消息输入、审批确认与会话创建交互一律交还给用户所在的前台 **Host** 完成。

## Considered Options

- **保留 T3 专属的写控制（`t3 thread send` / `t3 thread start`）、C1–C7 快捷命令与发送确认弹窗（原 ADR-0002 与 ADR-0006 方案）**：放弃。写能力仅对单一 **Host**（T3 Code）可用，却在控制台、菜单栏浮窗、全局快捷键、设置窗口（`⌘4 快捷命令`）、配置方案和偏好持久化中引入了大量草稿管理、防重复提交确认门禁、失败重试与多端同步复杂度；用户实际处理提问或审批时仍需回到原 **Host** 查看上下文，在 AgentDeck 内再造一层输入与发送流既割裂体验又增加误发风险。
- **仅隐藏 UI 入口，在底层保留 `CommandGate` / `HostActionPerforming` / `DeckCommand` 抽象**：放弃。明确不再承担写控制职责后，保留无调用方的接口与偏好字段只会留下死代码和持续维护成本；选择彻底物理删除全部写链路与词表概念。
- **保留右侧检查器「新建会话（`⌘N`）」Tab（仅留无提示词的「在 T3 中打开工作区」按钮）**：放弃。空工作区 **Anchor** 已覆盖通过公开 CLI（如 `t3 app`、`codex app` 或编辑器 CLI）直接拉起目标 **Host** 工作区的能力，检查器保持单一「当前 **Session** 详情 + 跳转打开」职责更清晰。
- **随写能力一并移除 T3 集成或 `⌘1–9` 侧边栏快切**：放弃。T3 适配器中的只读 `statev2.sqlite` 身份聚合/已读回执/待回答提问观测、官方 `t3code://` 深链与 `t3 app` 工作区跳转，以及可选的 `⌘1–9` 侧边栏快切均属于只读观测与导航路由，继续完整保留。

## Consequences

- **删除范围与词表收口**：物理移除 `CommandGate`、`ActionIntent`、`DeckCommand`、`HostActionPerforming`、`HostActionCoordinator`、`T3ActionClient`、`CommandConfirmationPanelController`、`QuickCommandDrawerView`、`HostActionDeckView` 与 `CommandsView`；同步从 [GLOSSARY.md](../../GLOSSARY.md) 移除 **Host Action** 与 **快捷命令**，并删除已过时的 `ADR-0006`（灯光编辑器继续保留在设置窗口中）。
- **界面与设置结构**：控制台移除底部快捷命令栏与右侧检查器「当前会话 / 新建会话」切换栏和输入框；菜单栏浮窗移除快捷命令抽屉与 `⌘K`/`Space` 入口；设置侧栏精简为 3 组 7 页（**常规与导航** `⌘1–⌘3`、**灯光** `⌘4–⌘5`、**系统** `⌘6–⌘7`）。
- **配置方案与旧偏好兼容**：`DeckProfile` 收窄为纯「配色与灯效」方案；读取旧版 `preferences.json` 时静默忽略残留的 `commands`、`hotkeyBindings.t3Commands` 与 `profiles[].commands` 字段，不触发配置损坏保护，下次保存时自然清理。
- **测试门禁收敛**：删除 L4 `DraftsAndSendUITests` 及写链路 L1–L3 测试（在迁移台账中显式标注 `removed`），L4 必过发布门禁（P0）收缩为 3 条核心交互流程（首次引导、速切键盘跳转与重试、修改设置并重启保留），并重新生成与人工审批受影响的 L3 视觉基准。
