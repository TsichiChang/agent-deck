# 仅展示顶层与分支会话，将子代理状态汇总至所属会话

AgentDeck 的所有 **Display Surface**（控制台、菜单栏浮窗、速切浮窗、**Mac 顶部灯带**与 MADE90 灯效）、**Attention Queue**、**Anchor** 与通知计数均严格以**顶层交互任务、显式分支会话或多智能体协作组**作为唯一的 **Session** 呈现单元。任何**子代理**（无论由底层 **Harness** 原生派生，还是由 **Host** 跨线程 / 跨 **Harness** 委派）均**不得作为独立会话显示**，其活跃运行态与待处理信号必须汇总至所属 **Session**。

本决策延续 [ADR-0002](0002-delegate-observation-to-agent-monitor-and-route-by-host.md)、[ADR-0004](0004-replace-six-slot-paging-with-attention-queue-anchors-and-layered-surfaces.md) 与 [ADR-0008](0008-preserve-confirmed-results-after-observation-loss.md) 的分层边界：内置 `Vendor/agent-monitor/` 保持 **Host** 中立并与上游零差异（不读取 T3 SQLite，同时在上游 Codex 适配器中为 `thread_source = 'subagent'` 补齐兜底角色标记）；由 **Host** 维护的跨线程 / 跨 **Harness** 归属、规范身份收口、孤儿过滤与多实例收敛统一在 AgentDeck 的宿主关联与 `SessionStateEngine` 投影层落实。

## Considered Options

- **将未在 `agent-monitor` 归并的子代理作为独立会话展示，并附加「子代理」/「分支子代理」副标题**：放弃。T3 `delegate_task` 启动的是独立底层 provider 实例（Codex 中无 `thread_spawn_edges` 父边且 `agent_role` 为空，Antigravity 中 `parent_conversation_id` 为空），且 Codex 在父进程卸载（如 `thread_unload_delay_secs=0`）或轮换底层 `nativeId` 时会使原生子代理脱离父节点。单独列出不仅会让同一任务裂出多张同名卡片、各自触发完成提醒并污染已读状态，还会在退出后残留长达 15 分钟，违背 **Session** 的顶层单元定义。
- **在 `Vendor/agent-monitor/` 观测核心内直接读取 T3 `statev2.sqlite` 补全父子边**：放弃。违反 [ADR-0002](0002-delegate-observation-to-agent-monitor-and-route-by-host.md) 对 `agent-monitor` 保持 **Host** 中立的架构边界。
- **直接丢弃所有未在 `agent-monitor` 归并的子代理，不做跨 Harness 状态汇总**：放弃。父会话处于空闲、等待或被底层进程卸载期间，委派的**子代理**可能仍在执行、等待审批或发起提问；直接丢弃会导致漏报阻塞、过早触发「待验收」提醒或误以为任务已停止。
- **在 AgentDeck 侧继续沿用底层 `nativeId` 作为 T3 会话的 `session.id`，仅在父会话卸载代理时临时切为 `t3:<threadId>`**：放弃。单个 T3 线程在一天内可能多次轮换底层 `nativeId` 或反复卸载，沿用易变的底层 ID 会导致钉住的 **Anchor** 掉线、收藏丢失、卡片闪烁以及重复通知。

## Consequences

- **Session 边界与双边子代理识别**：
  - 凡由 **Host** 血缘标记为子代理的观测项（如 T3 `$.lineage.relationshipToParent == "subagent"`，含 `delegate_task`、原生派生与 `/swarm` 子成员，以及父线程缺失/成环/已归档的子代理），或由 `agent-monitor` 提升为顶层的孤儿原生子代理（无协作组 `group_id` 且根实例带有 `parent_instance_id` 或角色 `role` ∈ `{"subagent", "worker", "child"}`），均**不得**作为独立 **Session** 展示，界面彻底移除独立「子代理 / 分支子代理」标签。
  - 上游 `agent-monitor` 的 Codex 适配器对 `thread_source == "subagent"` 但缺少显式 `parent_thread_id` 与 `agent_role` 的条目补充兜底 `role: "subagent"`，并按零差异规范镜像至 `Vendor/agent-monitor/`，确保关闭 T3 集成或 SQLite 短暂滞后时孤儿子代理依然被拦截。
  - 显式**分支会话**（如 T3 `relationshipToParent == "fork"`、DSH 分支、Codex `forked_from`）与多智能体协作组（存在 `group_id`，如 Claude Agent Teams）保持为独立顶层 **Session**；**分支会话**保留「分支 · 来自 …」来源提示，其下属**子代理**仅归并到该分支自身，不串回原会话。
- **稳定规范身份与存量兼容**：
  - 归属同一可见 T3 线程的所有观测项（包括主线程轮换底层 `nativeId` 产生的多个实例及其下属**子代理**）收敛为唯一 1 条 **Session**，其规范 `session.id` 统一为 `t3:<threadId>`（`nativeSessionId` 仍保留当前主实例底层 ID）。
  - 为兼容存量 `preferences.json`（钉住的 **Anchor**、收藏）与本地已读/结果记录，采用运行时双键回落匹配（先查 `session.id`，未命中再回落匹配 `nativeSessionId` 与当前归并进该 **Session** 的实例 ID），不强制覆写旧文件；新写入统一落 `t3:<threadId>`。关闭 T3 集成时自然退回原生监控 ID。
- **状态汇总、异步提问、界面与跳转规则**：
  - 单个 **Session** 内部与 `agent-monitor` 保持一致的局部优先级：`waiting_input`（存活**子代理**阻塞）> `working`（存活**子代理**执行中）> `error`（存活**子代理**异常，或晚于父会话最近完成轮次的未消化异常）。
  - 存活**子代理**在 T3 中产生的未解决异步提问（`user_input`）跨 **Harness** 汇总至所属 **Session** 的 `pendingHostQuestions`；**子代理**退出或提问解决后立即撤下。
  - **子代理**的 `finished`、`idle`、`stale` 或 `ended` 状态**绝不**覆写父会话状态、**绝不**将健康父会话拉入 `stale`、**绝不**加入持久保留集合，也**绝不**触发独立完成提醒。
  - 卡片保持简洁，不新增独立子代理计数角标，仅在阻塞或异常时借现有摘要展示；点击卡片或通过 **Attention Queue** 跳转时始终打开所属父线程（`t3code://threads/<env>/<parentThreadId>`），不直接跳入临时子代理。
- **父会话暂不在快照时的临时代理**：
  - 若某可见 **Host** 线程当下无直接观测实例，但存在存活且处于 `waiting_input` / `working` / `error`（或持有未解决 T3 异步提问）的所属**子代理**，则以所属父线程名义（规范 ID `t3:<threadId>`、父线程标题/分支来源/深链与归属工作区路径，不加入持久保留集合）临时呈现唯一 1 条 **Session**；**Harness** 归属优先沿用 T3 SQLite 中父线程自身的 `driver`，查不到时才回退至活跃子代理的 **Harness**。
  - 待全部活跃**子代理**进入 `finished` / `idle` / `stale` / `ended`（且无未解决提问）后立即退场，不残留也不产生独立完成提醒；无可见归属线程或父线程已归档/删除的孤儿子代理直接过滤。
- **与 ADR-0008 的协同**：
  - 同一**执行轮次**的完成通知最多发送一次：若父会话本轮完成尚未通知且被**子代理**活跃状态覆盖，待子代理结束露出该轮**待验收**时补发一次；若该轮此前已发过通知，子代理再次出现并结束露出同一轮时不再重复发送。
  - 若父会话在**失去监控**后按 [ADR-0008](0008-preserve-confirmed-results-after-observation-loss.md) 保留了最近一轮已确认结果，**子代理**活跃期间优先呈现子代理的实时活跃/阻塞状态，子代理结束后恢复展示父会话原本那一轮的已确认结果，**子代理**自身的 `finished` 绝不覆盖父会话的轮次结果或验收状态。
