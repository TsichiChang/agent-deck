# AgentDeck

跨 **Harness** 的本机 Agent 会话状态投射与宿主调度台，负责将观测到的 **Session** 状态同步至各类 **Display Surface**，并通过 **Attention Queue**、**Anchor** 与宿主捷径将触发路由回对应的 **Host**。

## Language

### Observation & Routing

**Harness**:
被观测与调度的 AI Agent 工具或运行形态，其会话生命周期、推理执行与权限确认由原工具自身维护。
_Avoid_: backend, provider, agent CLI, engine

**Host**:
承载某个 **Session** 并供人类直接查看、输入与审批的前台交互容器（如聚合工作台、终端模拟器或原生桌面客户端），与底层 **Harness** 正交。
_Avoid_: runtime, client, shell, container, wrapper

**Session**:
代表一次独立交互任务、显式**分支会话**或多智能体协作组的顶层 Agent 会话单元，运行于特定 **Harness** 并栖身于某个 **Host**，是呈现状态与执行跳转的核心对象。
_Avoid_: thread, conversation, process, run

**分支会话**:
从既有 **Session** 显式分叉出的独立 **Session**，保留来源线索并各自拥有独立的**执行轮次**、验收记录与下属**子代理**归属。
_Avoid_: fork, 子会话, 副本

**子代理**:
由某个 **Session** 派生或委派执行子任务的从属执行体，绝不独立呈现，其活跃状态与待处理信号汇总至所属 **Session**。
_Avoid_: subagent, worker, delegated-task, 子线程

**执行轮次**:
一个 **Session** 内的一次任务执行，从开始执行到正常完成、异常结束或被中断。每一轮的结果和验收记录相互独立。
_Avoid_: 会话、进程、监控刷新次数

**失去监控**:
AgentDeck 无法继续确认某个 **Session** 的实时运行情况。该会话最近一轮的执行结果可能已经明确。
_Avoid_: 任务失败、会话已关闭

**状态未知**:
一个 **Session** 已经**失去监控**，且最近一个**执行轮次**的结果无法确认。
_Avoid_: 空闲、异常、已取消

**Host Action**:
由特定 **Host** 对外开放的可选会话控制动作（如新建 **Session** 或投递预设消息）；不支持外部控制的 **Host** 仅提供状态展示与界面跳转。
_Avoid_: write command, macro, mutation, CLI command

**快捷命令**:
带有名称和正文、可重复使用的预设消息，可按需绑定快捷键。向指定 **Session** 发送这条消息属于 **Host Action**。
_Avoid_: 快捷键、终端命令、发送动作

### Navigation & Presentation

**待验收**:
**Session** 的最近一轮已正常完成，用户尚未查看或确认这次结果。
_Avoid_: 等待输入、等待审批

**已取消**:
用户已主动中止本轮执行，且 AgentDeck 已收到明确的取消或中断记录。这一轮无需验收。
_Avoid_: 已完成、状态未知

**Attention Queue**:
按人工介入紧迫度自动汇聚待处理 **Session**（等待输入、未查看异常或待验收完成）的有序队列，供用户通过自定义绑定的单一触发键依次跳转消纳。
_Avoid_: notification list, alert stack, backlog, unread tab

**Anchor**:
由用户主动定义并固定指向特定工作区（或钉住特定 **Session**）的空间捷径，键位关系恒定、不随会话启停或翻页而漂移。
_Avoid_: dynamic slot, paged slot, tab index, channel

**Display Surface**:
接收状态快照并呈现视觉反馈的物理硬件（如键盘环境灯箱、按键矩阵、外接状态屏）或桌面浮窗界面，各自按物理形态展示宏观最高优态势或会话明细。
_Avoid_: output device, renderer, LED driver, monitor

**Mac 顶部灯带**:
在 Mac 屏幕顶部用颜色和动效提示 **Session** 状态的 **Display Surface**，不依赖菜单栏。除**屏幕试灯**期间外，各目标屏幕同步显示已启用灯效的活跃状态中优先级最高的一项。
_Avoid_: 顶部光带, 菜单栏背景灯

**跟随主屏幕**:
**Mac 顶部灯带**的默认显示模式，始终以 macOS 当前指定的主显示器为目标。
_Avoid_: 跟随焦点、跟随鼠标

**所有屏幕**:
**Mac 顶部灯带**的一种显示模式，目标包括当前及后续接入的所有显示器。
_Avoid_: 全选当前屏幕

**指定屏幕**:
**Mac 顶部灯带**的一种显示模式，目标是用户选定的一台或多台显示器。选定的显示器全部断开时，主屏幕临时接替，原选择保留。
_Avoid_: 固定单屏

**屏幕试灯**:
用户在**Mac 顶部灯带**的目标屏幕上临时播放灯效，以核对展示位置和效果。试灯期间，测试灯效优先于所有 **Session** 状态灯效。
_Avoid_: 窗口预览
