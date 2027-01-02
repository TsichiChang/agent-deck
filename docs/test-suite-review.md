# 分层迁移前审查现有测试

本次在 AgentDeck 本地提交 `f3528651771c` 上找到四组可精简的检查。建议先合并重复断言，再提取共用的准备步骤。尚未发现有充分依据整条删除的用例。

## 核对审查范围

- Swift 的 51 个测试文件中有 589 个测试方法，源码中的类名和方法名与 `swift test list --skip-build` 输出逐项一致。
- Node 的 5 个测试文件中有 30 处用例声明。[DSH 双端](../Tests/AgentMonitorTests/monitor.test.mjs#L60)和[两种监控启动模式](../Tests/AgentMonitorTests/monitor.test.mjs#L124)各自展开成两条，共 32 个用例。
- 比对工具忽略注释和格式，比较测试体中的代码，保留字面量和循环参数。未发现代码完全相同的整条用例。下表对相似片段进一步核对了输入、操作和断言。其余用例仍需在迁移时检查业务含义。
- 本轮抽跑 10 个 Swift 和 10 个 Node 用例，全部通过。尚未改动测试，未执行全量回归。

以下行号对应这次审查的提交。远端 `main` 在 `5e0cc397b177` 已增加会话身份和多屏灯带等测试。按该提交的源码统计，有 691 个 Swift 测试方法和 33 个 Node 用例，尚未在该提交上运行。迁移时应在实际起点重新生成清单，避免把这两次统计的差异误判为删减或漏测。

## 核对测试报告能否识别跳过和中断

在仓库外用临时样例分别构造通过、主动跳过、断言失败和执行中断。以下为本机 SwiftPM 6.4.4 和 Node 22.22.2 的观察结果。

| 采集方式 | 样例结果 |
| --- | --- |
| `swift test --xunit-output` 默认串行执行 | 控制台列出三条 XCTest 结果，本次没有生成对应的 XCTest XML。另一个 Swift Testing 报告显示零条。 |
| 增加 `--parallel --num-workers 1` | XML 列出三条用例并标记失败，但通过和 `XCTSkip` 都没有状态标记。只执行通过和跳过两项时，命令返回成功。 |
| `XCTestObservation` 记录开始和结束事件 | 能按用例识别通过、跳过和失败。主动中断的样例只有开始事件，测试命令以非零状态退出。 |
| Node 内置 JUnit 报告 | 两个参数化用例分别列出，主动跳过和断言失败各有独立标记。 |

用例清单、执行事件和进程退出状态需要一起核对。例如，[当前脚本](../test.sh#L2)会在 Swift 测试失败时提前退出。此时 Node 用例应标为未执行。启动后缺少结束事件的用例应标为中断。两者都不能计入通过数。

## 用一个控制台场景核对拆分前后的行为

[原测试](../Tests/AgentDeckTests/DashboardConsistencyAndLayoutTests.swift#L114)准备了四条会话，分别处于未读异常、等待回复、待验收和工作中。等待回复的会话有两个待处理请求。拆分时可以共用这组输入，各层独立创建状态。

| 层级 | 要保留的检查 |
| --- | --- |
| L1 | 单条会话显示「等待回复 2」。顶栏标签和提示文案与各自状态一致。 |
| L2 | 将四条会话的快照交给 `DeckStore`，确认两项审批仍属于同一条 Codex 会话。[顶栏](../Sources/AgentDeckUI/DeckView.swift#L322)显示异常、等待回复、工作中各 1 条，待处理队列和浮窗分组各有 3 条。 |
| L3 | 依次点击等待回复、工作中和异常按钮，确认选中对应会话。预览异常后未读异常数仍为 1。 |

可用这三处不同的预期结果检查迁移是否完整。若顶栏误把两个请求算成两条会话，L2 应失败。若点击定位时提前清掉未读异常，L3 应失败。

## 合并四组重复检查

| 范围 | 可以精简的部分 | 需要保留的验证 |
| --- | --- | --- |
| 关闭 T3 后搜索设置 | [设置导航](../Tests/AgentDeckTests/SettingsConsolidationAndFocusTests.swift#L198)和[综合交互](../Tests/AgentDeckTests/InteractiveFunctionalTests.swift#L3073)都重复了[快捷键测试末尾](../Tests/AgentDeckTests/CodeReviewFixesTests.swift#L1265)的搜索规则。将三处规则集中到设置搜索单测。 | 关闭时隐藏自动发现和侧边栏快捷键，保留 T3 接入入口。开启时能搜到自动发现。窗口导航和快捷键录制仍各自验证。 |
| 控制台状态文案和计数 | [第 178–201 行](../Tests/AgentDeckTests/DashboardConsistencyAndLayoutTests.swift#L178)已精确比较标签、等待回复数 1、待处理总数 3 和文案。可去掉第 180、191–195、201 行能由这些结果直接推出的检查。 | 保留工具提示、浮窗分组和[点击状态按钮](../Tests/AgentDeckTests/DashboardConsistencyAndLayoutTests.swift#L234)后的选中项及未读状态。 |
| 菜单栏浮窗行高 | [只有时间的行](../Tests/AgentDeckTests/PopoverSessionRowLayoutTests.swift#L83)既是高度基准又进入比较循环。可以省去与自身的高度比较。 | 三行都应检查多余的分隔符，另外两行仍要与基准比高度。 |
| kitty 窗口聚焦失败 | [窗格跳转用例](../Tests/AgentDeckTests/HostJumpResultTests.swift#L166)中的 kitty 失败分支与[应用激活用例](../Tests/AgentDeckTests/HostJumpResultTests.swift#L513)重叠。将该分支集中在后者。 | 保留应用激活成功和失败两种结果，前者继续检查三个终端的正常跳转和 cmux 只打开工作区的情况。 |

## 保留相似代码背后的不同场景

| 相似之处 | 两处分别防止的问题 | 迁移建议 |
| --- | --- | --- |
| 都检查 24 小时到期 | [持久化记录](../Tests/AgentDeckTests/SessionReadStateTests.swift#L485)在截止前 1 毫秒有效，到点失效。[运行中的提醒](../Tests/AgentDeckTests/SessionReminderTests.swift#L624)在没有新快照时也要消失，实时会话仍保留。 | 保留两条，分别覆盖记录读取和定时清理。 |
| 同样顺序重放三次快照 | [已验收的旧结果](../Tests/AgentDeckTests/SubagentAggregationTests.swift#L378)和[旧异常](../Tests/AgentDeckTests/SubagentAggregationTests.swift#L428)都不能覆盖当前实例。前者使用临时 T3 数据库，后者使用预设宿主映射。 | 复用重放和断言代码，保留两个独立输入。 |
| 连续查询同一个进程两次 | [缓存测试](../Tests/AgentDeckTests/Wave3HostAdaptersTests.swift#L572)用第二次查询证明能缓存已有进程和查无结果两种情况。删去第二次调用后，即使完全禁用缓存也可能通过。 | 保留两次查询和底层调用次数检查。 |
| 同一行多次测量高度 | [已读、聚焦、展开快捷命令](../Tests/AgentDeckTests/PopoverSessionRowLayoutTests.swift#L198)后，布局都有可能改变。 | 保留每个操作后的测量。 |
| Node 监控启动和空快照检查相似 | [慢速扫描](../Tests/AgentMonitorTests/monitor.test.mjs#L149)验证同步结束前就能显示已确认的会话。[空闲计时器](../Tests/AgentMonitorTests/setup-rpc-contract.test.mjs#L144)验证空闲时停用、收到事件后启用、退出时清理。 | 可共用临时目录和进程清理逻辑，单独保留两组计时和输出断言。 |

迁移时为每个删减项记录剩余测试的位置。涉及历史缺陷时，检查保留的用例能否在缺陷重现时失败。遇到只在不同层表述相似的用例，分别检查各层能发现的故障。
