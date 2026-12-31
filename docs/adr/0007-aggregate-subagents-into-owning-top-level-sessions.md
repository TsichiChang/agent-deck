# 仅展示顶层与分支会话，将子代理状态汇总至所属会话

AgentDeck 的所有 **Display Surface**（控制台、菜单栏浮窗、速切浮窗、**Mac 顶部灯带**与 MADE90 灯效）、**Attention Queue**、**Anchor** 与通知计数均严格以**顶层交互会话或显式分支会话（fork）**为唯一呈现单元。任何子代理（无论由底层 **Harness** 原生派生，还是由 **Host** 跨线程 / 跨 **Harness** 委派的 `delegate_task`）均**不得作为独立会话显示**，其运行态与待处理信号必须汇总到所属的顶层或分支 **Session**。

本决策延续 [ADR-0002](0002-delegate-observation-to-agent-monitor-and-route-by-host.md) 与 [ADR-0004](0004-replace-six-slot-paging-with-attention-queue-anchors-and-layered-surfaces.md) 的分层边界：内置 `Vendor/agent-monitor/` 保持跨 **Harness** 中立（继续在单 **Harness** 内做原生父子拓扑聚合，不读取 T3 SQLite）；由 **Host** 维护的跨线程 / 跨 **Harness** 子代理归属、孤儿子代理收敛与同线程去重统一在 AgentDeck 的宿主关联与 `SessionStateEngine` 投影层落实。

## Considered Options

- **将未在 `agent-monitor` 归并的子代理作为独立会话展示，并附加「子代理」/「分支子代理」副标题**：放弃。T3 的 `delegate_task` 会启动独立的底层 provider 线程（Codex 中无 `thread_spawn_edges` 父边，Antigravity 中 `parent_conversation_id` 为空），且 Codex 等运行时在父线程卸载（如 `thread_unload_delay_secs=0`）或切换底层 `nativeId` 时会使原生子代理脱离父节点。将其单独列出不仅会让同一任务裂出多张同名卡片、各自触发「已完成」提醒并污染已读状态，还会因落入持久宿主保留列表而在退出后继续残留长达 15 分钟，违背 **Session** 的顶层单元定义。
- **在 `Vendor/agent-monitor/` 观测核心内直接读取 T3 `statev2.sqlite` 补全父子边**：放弃。违反 [ADR-0002](0002-delegate-observation-to-agent-monitor-and-route-by-host.md) 对 `agent-monitor` 保持 **Host** 中立以及 `Vendor/agent-monitor/src/` 与上游零差异的约束。
- **直接忽略所有未能由 `agent-monitor` 归并的子代理，不将其状态汇总至所属会话**：放弃。当父线程处于空闲/等待或已被底层进程卸载、而委派的子代理仍在执行（`working`）或卡在审批/提问（`waiting_input`）时，直接丢弃会导致漏报阻塞、过早发出「已完成」提醒或误以为任务已停止。

## Consequences

- **子代理识别与独立展示禁令**：
  - 凡由 **Host** 血缘标记为子代理的观测项（如 T3 `$.lineage.relationshipToParent == "subagent"`，含 `delegate_task`、原生子线程，以及父线程缺失/成环/已归档的子代理），或由 `agent-monitor` 提升为顶层的孤儿原生子代理（无协作组 `group_id` 且根实例带有 `parent_instance_id` 或子代理角色 `role` ∈ `{"subagent", "worker", "child"}`），均**不得**作为独立 **Session** 展示，界面也不再呈现「子代理」或「分支子代理」标签。
  - 显式分支会话（`fork`）与多智能体协作组（存在 `group_id`，如 Claude Agent Teams）仍作为独立顶层 **Session** 展示；分支会话保留「分支 · 来自 …」来源提示，其下属子代理仅归并到该分支自身，不串回原会话。
- **按可见 Host 线程聚合（同一所属线程最多呈现 1 条 Session）**：
  - 归属同一可见 **Host** 线程（例如同一 `t3ThreadId`）的所有观测聚合项——包括主线程自身切换底层 `nativeId` 产生的多个实例及其下属子代理——在 `SessionStateEngine` 中收敛为唯一 1 条顶层 **Session**。
  - 仅将子代理的活跃/未消化信号汇总给所属主会话或分支会话：优先级为 `waiting_input`（合并存活子代理的 `pending_blockers` 与 `attention_instances`）> `working`（存活子代理执行中）> `error`（存活子代理异常，或结束时间晚于父会话最近完成轮次的未消化异常）。
  - 子代理的 `finished`、`idle`、`stale` 或 `ended` 状态**绝不**覆写父会话状态、**绝不**将健康父会话拉入 `stale`、**绝不**触发独立「已完成」未读提醒；子代理**绝不**加入 `persistentHostSessionIDs` 持久保留集合。
- **父会话暂不在快照时的退化规则**：
  - 若某可见 **Host** 线程当下无直接观测实例，但存在 `alive` 且处于 `waiting_input` / `working` / `error` 的所属子代理，则以该所属 **Host** 线程本身的名义（使用归属线程规范 ID 如 `t3:<threadId>`、归属线程标题/分支来源/深链与归属工作区路径，不带「子代理」标签、不加入持久保留集合）临时呈现唯一 1 条 **Session**；待全部活跃子代理进入 `finished` / `idle` / `stale` / `ended` 后立即退场，不残留也不产生独立完成提醒。
  - 无可见 **Host** 归属线程的孤儿原生子代理（以及父线程缺失、成环或已归档的 T3 子代理）在投影阶段直接过滤，不进入任何 **Display Surface**、**Attention Queue** 或已读记录。
