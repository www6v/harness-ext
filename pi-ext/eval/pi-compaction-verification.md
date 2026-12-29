# Pi 上下文压缩策略：验证机制与 Evals 可行性

> 分析对象：`@earendil-works/pi-coding-agent` v1.12.0（`pi/packages/coding-agent/`）的上下文压缩（context compaction）实现，及其与 `@earendil-works/pi-evals`（`pi/packages/evals/`）的关系。
> 本文回答一个问题：**如果改了 Pi 的 context 压缩策略，系统中用什么机制验证"改成功了"？evals 能不能评估？**
> 姊妹文档：[Pi Evals 功能与实现机制](./pi-evals-analysis.md)（本文第 4、6 章依赖其对 harness 的分析）。

---

## 目录

- [1. 一句话结论](#1-一句话结论)
- [2. 压缩策略由什么决定](#2-压缩策略由什么决定)
  - [2.1 三层决策](#21-三层决策)
  - [2.2 配置面](#22-配置面)
  - [2.3 触发路径](#23-触发路径)
- [3. 四层验证机制](#3-四层验证机制)
  - [3.1 第 1 层：纯函数单测](#31-第-1-层纯函数单测)
  - [3.2 第 2 层：会话级集成测试（faux provider）](#32-第-2-层会话级集成测试faux-provider)
  - [3.3 第 3 层：运行时可观测面](#33-第-3-层运行时可观测面)
  - [3.4 第 4 层：文档一致性](#34-第-4-层文档一致性)
  - [3.5 四层机制的取舍](#35-四层机制的取舍)
- [4. Evals 能评估吗](#4-evals-能评估吗)
  - [4.1 现状：零覆盖](#41-现状零覆盖)
  - [4.2 harness 提供的构件](#42-harness-提供的构件)
  - [4.3 层次 1：结构断言型 host eval](#43-层次-1结构断言型-host-eval)
  - [4.4 层次 2：策略 A/B 对照](#44-层次-2策略-ab-对照)
  - [4.5 层次 3：端到端行为评估（贵）](#45-层次-3端到端行为评估贵)
- [5. 已知限制与坑](#5-已知限制与坑)
- [6. 落地路线](#6-落地路线)
- [7. 源码索引](#7-源码索引)

---

## 1. 一句话结论

**Pi 内部有四层现成的验证机制，其中前三层（纯函数单测 / faux provider 集成测试 / 运行时可观测面）已经足够闭环验证一次压缩策略改动；`packages/evals` 目前对压缩是零覆盖，但它的 harness 恰好具备写这类 eval 所需的全部构件 —— 可以写，且不需要 Docker。**

关键取舍：

| 手段 | 覆盖什么 | 成本 | 确定性 | 建议 |
|---|---|---|---|---|
| 纯函数单测 | 切点算法、阈值判定、设置回退 | 毫秒级 | 完全确定 | **必做**，改策略后第一个跑 |
| faux provider 集成测试 | 切点 → 摘要 → 落盘 → context 重建全链路 | 秒级，无 API 费用 | 完全确定 | **必做**，覆盖单测够不到的编排 |
| 运行时可观测面 | 真实会话上的实际切点、实际用量 | 一次真会话 | 摘要不确定，其余确定 | **必做**，唯一能证明"线上生效"的一层 |
| `packages/evals` eval | 跨变体的策略对照 + 行为影响 | 分钟级，真模型 | 部分确定 | 值得写，但排在前三层之后 |
| `documentation-audit.eval.ts` | 文档与实现是否还一致 | 已有 | 模型判定 | 改策略后**必须**同步改文档 |

一句话概括分工：**前 3 层验证"机制按新策略运行"，eval 验证"新策略是否更好"。前者是回归防护，后者才是效果评估。**

---

## 2. 压缩策略由什么决定

要谈"验证修改是否成功"，得先说清"策略"具体由哪些决策点组成 —— 因为每个决策点都有对应的观测面。

### 2.1 三层决策

```mermaid
flowchart TD
    A[一次压缩请求] --> B{触发路径}
    B -->|manual| C[AgentSession.compact]
    B -->|threshold| D[_checkCompaction 阈值判定]
    B -->|overflow| E[_checkCompaction 溢出恢复]

    C --> F[prepareCompaction]
    D --> F
    E --> F

    F --> G[投影与切点<br/>findProjectedCutPoint]
    G --> H[待摘要消息集<br/>messagesToSummarize]
    G --> I[保留窗口<br/>firstKeptEntryId]
    G --> J[是否 split turn<br/>isSplitTurn]

    H --> K{摘要来源}
    K -->|默认| L[LLM 摘要<br/>SUMMARIZATION_PROMPT]
    K -->|扩展接管| M[session_before_compact<br/>返回 compaction]

    L --> N[落盘 CompactionEntry]
    M --> N
    N --> O[context 重建<br/>buildContextEntries]
```

三个决策点与观测面一一对应：

| 决策点 | 实现位置 | 观测面 |
|---|---|---|
| **何时触发** | `shouldCompact`（`compaction.ts:267`）、`_checkCompaction`（`agent-session.ts:3226`） | `reason` 字段（manual / threshold / overflow）、`compaction_start` 事件 |
| **切在哪** | `prepareCompaction`（`compaction.ts:861`）、`findProjectedCutPoint`（`compaction.ts:791`） | `firstKeptEntryId`、`isSplitTurn`、`messagesToSummarize` 长度 |
| **摘要成什么样** | `SUMMARIZATION_PROMPT`（`compaction.ts:509`）、`UPDATE_SUMMARIZATION_PROMPT`（`:579`）、`TURN_PREFIX_SUMMARIZATION_PROMPT`（`:931`） | `summary` 文本（**不确定**）、`usage`、上下文重建后的实际内容 |

> 第三项是唯一天然不确定的一环 —— 摘要由一次普通 LLM completion 生成（不是 provider 的专用 API）。**这决定了后面所有"验证"都必须绕开摘要文本本身去断言。**

### 2.2 配置面

压缩策略有两条修改路径：**改代码**或**改配置**。配置路径的键定义在 `packages/coding-agent/src/core/settings-schema.ts:13-27`（`CompactionModelOverrideSchema` / `CompactionSettingsSchema`），挂载点 `settings-schema.ts:278`：

| 键 | 默认值 | 含义 | 位置 |
|---|---|---|---|
| `compaction.enabled` | `true` | 自动压缩总开关 | `settings-defaults.ts:10` |
| `compaction.reserveTokens` | `16384` | 上下文窗口下方的保留量；`contextTokens > contextWindow - reserveTokens` 即触发 | `settings-defaults.ts:11` |
| `compaction.keepRecentTokens` | `20000` | 切点后保留（不摘要）的近期 token 预算 | `settings-defaults.ts:12` |
| `compaction.modelOverrides` | `{}` | 按 `provider/modelId` 精确匹配的逐模型覆盖 | `settings-schema.ts` |

默认值同时硬编码在 `DEFAULT_COMPACTION_SETTINGS`（`compaction.ts:126`）。

**三级回退**（`settings-manager.ts:872-901`，`getCompactionSettings` 在 `:909`）：

```
model override  →  普通设置  →  内置默认
```

`reserveTokens` 与 `keepRecentTokens` **各自独立回退**；`enabled` 是全局的，没有模型级覆盖。`modelOverrides` 的键是精确、区分大小写的 `provider/modelId`（model id 里可以含斜杠）。

两个设置文件：
- 全局：`~/.pi/agent/settings.json`
- 项目：`<project>/.pi/settings.json`（`CONFIG_DIR_NAME = ".pi"`，`config.ts:606`），**需要项目被信任**（`projectTrusted`，`settings-manager.ts:337`）

> **验证配置改动的最快方法**：`settingsManager.getCompactionSettings(model)` 是唯一真源（`settings-manager.ts:909`），直接断言它的返回值即可，不必去测文件解析。

### 2.3 触发路径

三条路径的差异，直接决定"该怎么验证"：

| 路径 | 入口 | 是否受 `compaction.enabled` 控制 | 备注 |
|---|---|---|---|
| **manual** | `AgentSession.compact()`（`agent-session.ts:3043`）、`/compact`（`core/slash-commands.ts:40`）、RPC `{"type":"compact"}`（`rpc-mode.ts:551`）、扩展 `ctx.compact()`（`types.ts:393`） | **否** | 手动路径不检查 `enabled`；`enabled` 只在 `_checkCompaction`（`:3228`）里被检查 |
| **threshold** | `_checkCompaction` 阈值分支（`agent-session.ts:3356`）、`_compactBeforeNextAssistantResponse`（`:892`）、`_prepareRun` 预检（`:2095`） | 是 | 触发条件 `shouldCompact(contextTokens, contextWindow, settings)` |
| **overflow** | `_checkCompaction` 溢出恢复（`agent-session.ts:3278`） | 是 | provider 报上下文超限后重试一次（`_overflowRecoveryAttempted`） |

值得注意的细节：`_checkCompaction` 内部有一段保护 —— 若最近一次 compaction 之后还没有新的 assistant usage，则不因旧 usage 触发再次压缩（`agent-session.ts:3340-3352`）。这避免了"压完立刻又压"的抖动。

```mermaid
sequenceDiagram
    participant U as 用户 / 脚本
    participant AS as AgentSession
    participant SM as SessionManager
    participant EX as ExtensionRunner
    participant LLM as Provider

    U->>AS: compact() 或阈值触发
    AS->>AS: getCompactionSettings(model)
    AS->>SM: getBranch()
    AS->>AS: prepareCompaction(entries, settings)
    AS->>AS: 切点计算 与 阈值校验
    alt 有 session_before_compact 处理器
        AS->>EX: emit session_before_compact
        EX-->>AS: 取消 或 接管压缩内容
    end
    alt 扩展未接管
        AS->>LLM: 摘要 completion
        LLM-->>AS: summary + usage
    end
    AS->>SM: appendCompaction 写入 compaction entry
    SM-->>AS: CompactionEntry
    AS->>EX: emit session_compact
    AS->>U: CompactionResult
```

---

## 3. 四层验证机制

### 3.1 第 1 层：纯函数单测

压缩的核心决策都是纯函数，可以对固定 fixture 直接断言，**不需要起 agent、不需要网络**。

| 函数 | 位置 | 断言什么 |
|---|---|---|
| `shouldCompact(contextTokens, contextWindow, settings)` | `compaction.ts:267` | `contextTokens > contextWindow - reserveTokens` |
| `prepareCompaction(pathEntries, settings)` | `compaction.ts:861` | `firstKeptEntryId`、`messagesToSummarize`、`turnPrefixMessages`、`isSplitTurn`、`tokensBefore`、`previousSummary`、`fileOps`、`settings` |
| `findCutPoint(entries, start, end, keepRecentTokens)` | `compaction.ts:448` | 切点索引、`turnStartIndex`、`isSplitTurn` |
| `findProjectedCutPoint` | `compaction.ts:791` | 投影后的切点（实际走的是这条） |
| `estimateTokens` / `calculateContextTokens` | `compaction.ts:298` / `:140` | token 估算（chars/4 启发式） |
| `getCompactionSettings(model)` | `settings-manager.ts:909` | 三级回退结果 |
| `getCompactionEnabled` / `getCompactionReserveTokens` / `getCompactionKeepRecentTokens` | `settings-manager.ts:859` / `:900` / `:904` | 各字段独立回退 |

`prepareCompaction` 的返回类型 `CompactionPreparation` 定义在 `compaction.ts:761`。注意几个"返回 undefined"的守卫：

- 路径最后一条已经是 compaction entry → 不能再压（`compaction.ts:865`）；
- `messagesToSummarize` 与 `turnPrefixMessages` 都为空 → 没有可压的东西（`compaction.ts:903`）。

**现成测试**：`packages/coding-agent/test/compaction.test.ts`（672 行，纯函数）、`packages/coding-agent/test/settings-manager-compaction.test.ts`（192 行，设置回退）。

按 AGENTS.md 的要求，**不要跑 `npm test`**，只跑指定文件：

```bash
node "$(git rev-parse --show-toplevel)/node_modules/vitest/dist/cli.js" --run test/compaction.test.ts
```

改压缩策略时，这一层通常最先要动 —— 如果策略改动落在切点算法或阈值判定上，纯函数断言能以毫秒级给出确定的通过/失败信号。

### 3.2 第 2 层：会话级集成测试（faux provider）

第 1 层测不到的是**编排**：切点算完之后，摘要怎么生成、怎么落盘、context 怎么重建、`enabled: false` 时到底走不走上压缩。这层要起真的 `AgentSession`。

`packages/ai/src/compat.ts:167` 的 `registerFauxProvider` 提供了假 provider —— 响应可编程、零 API 费用、完全确定。`packages/coding-agent/test/suite/harness.ts` 封装了它（`harness.setResponses([...])`、`harness.faux.state.callCount`）。

压缩相关测试共 **12 个文件**（`test/` 下 11 个 + `test/suite/` 下 1 个）：

| 文件 | 覆盖 |
|---|---|
| `test/compaction.test.ts` | 纯函数 |
| `test/agent-session-compaction.test.ts` | 会话级压缩 |
| `test/suite/agent-session-compaction.test.ts` | 同上，套件版（用 faux provider） |
| `test/compaction-extensions.test.ts` | 扩展钩子（416 行） |
| `test/compaction-extensions-example.test.ts` | `examples/extensions/custom-compaction.ts` 的行为 |
| `test/compaction-nested-calls.test.ts` | 压缩过程中的嵌套工具调用 |
| `test/compaction-serialization.test.ts` | 落盘与反序列化 |
| `test/compaction-summary-reasoning.test.ts` | 摘要与 reasoning 的关系（320 行） |
| `test/agent-session-auto-compaction-queue.test.ts` | 自动压缩的排队 |
| `test/interactive-mode-compaction.test.ts` | TUI 侧渲染（370 行） |
| `test/trigger-compact-extension.test.ts` | `examples/extensions/trigger-compact.ts` 的阈值触发 |
| `test/settings-manager-compaction.test.ts` | 设置解析与回退（192 行） |

外加 `test/suite/regressions/` 下 **12 个**压缩专项回归：

```
3688-tree-cancel-compacting            7253-manual-compact-during-response
5217-compaction-reason                 8328-zero-usage-auto-compaction
6647-compaction-retries-transient-    8989-fork-compaction-label-boundary
      stream-drop                      9178-tree-during-compaction
6768-copilot-compaction-base-url       9340-9777-auto-compaction-cancellation
7048-compaction-truncated-summary      pre-prompt-compaction-no-continue
7150-rpc-prompt-during-compaction
```

这一层的价值：改压缩策略最常见的"漏网"bug 恰恰在编排上 —— 比如切点算对了但 `fromHook` 没置位、压缩后 context 重建丢了 fileOps、`enabled: false` 时仍然压了。

### 3.3 第 3 层：运行时可观测面

这是**唯一能证明"线上真的按新策略跑了"的一层**。前两层测的是代码路径，这一层测的是实际发生的事。

#### 3.3.1 落盘产物

压缩的结果是一条新的 session entry，类型 `"compaction"`：

```ts
// packages/coding-agent/src/core/session-manager.ts:91
export interface CompactionEntry<T = unknown> extends SessionEntryBase {
    type: "compaction";
    summary: string;
    firstKeptEntryId: string;   // 保留窗口的起点
    tokensBefore: number;        // 压缩前的上下文 token
    details?: T;                 // 扩展自定义数据
    usage?: Usage;               // 生成摘要那次 LLM 调用的用量
    fromHook?: boolean;          // true = 扩展接管，false/undefined = Pi 生成
    systemMessage?: SystemMessage;
}
```

由 `appendCompaction`（`session-manager.ts:1304`）写入 session 文件。**改策略后直接 diff session jsonl 里的 compaction 条目，就是最硬的证据。**

辅助读取：`getLatestCompactionEntry(entries)`（`session-manager.ts:372`）、`getEntries()`（`:1570`，public）。

#### 3.3.2 扩展钩子

三个事件（`packages/coding-agent/src/core/extensions/types.ts:839-875`）：

| 事件 | 时机 | 携带 | 可否干预 |
|---|---|---|---|
| `session_before_compact` | 压缩前 | `preparation`（完整 `CompactionPreparation`）、`branchEntries`、`customInstructions`、`reason`、`willRetry`、`signal` | **可取消**（`{cancel: true}`）或**接管**（`{compaction: {...}}`，类型见 `types.ts:1569`） |
| `session_compact` | 压缩成功后 | `compactionEntry`、`fromExtension`、`reason`、`willRetry` | 只读 |
| `session_compact_failed` | 压缩失败或中止 | `reason`、`errorMessage`、`aborted`、`willRetry`、`fromExtension` | 只读 |

`reason` 三值 `manual | threshold | overflow` 让你能区分是哪条路径触发的 —— 验证"阈值路径是否按新的 reserveTokens 触发"时必看。

`session_before_compact` 的接管能力是整个验证体系的关键杠杆：**接管后摘要完全确定，测试不再受 LLM 波动影响。** 官方范例 `packages/coding-agent/examples/extensions/custom-compaction.ts` 演示了接管并换用更便宜的模型做摘要。

#### 3.3.3 事件总线与统计

- 事件：`compaction_start`（`agent-session.ts:224`）、`compaction_end`（`:229`），都带 `reason`。
- 统计：`session.getSessionStats()`（`agent-session.ts:4457`）会把 compaction 条目的 usage 计入 token 与 cost（`:4466`）。
- 上下文用量：`session.getContextUsage()`（`:4511`）。

> ⚠️ **时序坑**：`getContextUsage()` 在压缩刚完成、还没有新的 assistant usage 之前返回 `null`（`agent-session.ts:4511` 起的实现）。**不要在这个时点断言用量**，会 flaky。

#### 3.3.4 TUI 与 RPC 表面

| 表面 | 内容 | 位置 |
|---|---|---|
| 历史提示 | `[earlier messages compacted]` | `modes/interactive/components/compacted-history-notice.ts:14` |
| 成本提示 | `Compaction: N tokens billed (~$X)` | `modes/interactive/interactive-mode.ts:4476`（需 `notices.compactionCosts` 开启，默认关） |
| 树视图标签 | `[compaction: Xk tokens]` | `modes/interactive/components/tree-selector.ts:833` |
| 次数提示 | `Session compacted N times` | `modes/interactive/interactive-mode.ts:4553` |
| 状态栏 | `Compacting context` | `modes/interactive/program-status-reporter.ts:111`；`components/status-indicator.ts:90` |
| RPC | `{"type":"compact"}` → `CompactionResult { summary, firstKeptEntryId, tokensBefore, estimatedTokensAfter, usage, details }` | `modes/rpc/rpc-mode.ts:551` |
| RPC | `{"type":"set_auto_compaction"}` | `modes/rpc/rpc-mode.ts:556` |

TUI 这层是**人工验证**的抓手：改完策略跑一次真会话，看 `[compaction: Xk tokens]` 的数字和 `[earlier messages compacted]` 是否符合预期，比读日志直观。

### 3.4 第 4 层：文档一致性

`packages/coding-agent/docs/compaction.md`（463 行）写死了阈值公式、切点算法、prompt 结构、设置键表；`packages/coding-agent/docs/settings.md` 有压缩键表。

**改策略必须同步改文档**，否则文档就成了误导。而这一层已经有现成的 eval 在守着：

`packages/evals/evals/documentation-audit.eval.ts` 逐页（43 页，`globSync("**/*.md", { cwd: docsRoot })`，`docsRoot` 在 `:33`）让模型把文档页和实现对拍，判 `match / mismatch / inconclusive`，并要求 `read` 工具确实读过该文档页和至少一个 `src/` 下的实现文件。

**这是现成的、与压缩直接相关的 eval 抓手** —— 改了压缩策略却不改 `compaction.md`，`npm run eval:audit` 会报 mismatch。

### 3.5 四层机制的取舍

```mermaid
flowchart LR
    S[改了压缩策略] --> L1{第 1 层<br/>纯函数单测}
    L1 -->|通过| L2{第 2 层<br/>faux 集成测试}
    L1 -->|失败| F1[定位：切点/阈值算法]
    L2 -->|通过| L3{第 3 层<br/>真会话观测}
    L2 -->|失败| F2[定位：编排/落盘/重建]
    L3 -->|通过| L4{第 4 层<br/>文档一致性}
    L3 -->|失败| F3[定位：实际生效路径]
    L4 -->|通过| DONE[回归防护闭环]
    L4 -->|mismatch| F4[同步 docs/compaction.md]
```

| 层 | 定位什么类型的 bug | 反馈速度 | 是否需要真模型 |
|---|---|---|---|
| 1 纯函数 | 算法错、阈值错、回退错 | 毫秒 | 否 |
| 2 faux 集成 | 编排错、落盘错、context 重建错 | 秒 | 否 |
| 3 运行时观测 | 策略没按预期生效、路径选错 | 分钟 | 是 |
| 4 文档一致性 | 文档与实现脱节 | 分钟 | 是（模型判定） |

**前 3 层是回归防护**（改完必须全绿）；**第 4 层是防误导**；**"新策略是否更好"属于 eval 的活，见第 4 章。**

---

## 4. Evals 能评估吗

### 4.1 现状：零覆盖

已确认：`packages/evals/evals/` 下 9 个 `*.eval.ts` 中**没有任何一个涉及压缩**。全包 grep `compact` 只命中无关的 `presentation` 字符串。

| eval 类别 | 文件 | 与压缩的关系 |
|---|---|---|
| host 类 | `smoke.eval.ts`、`codemode-tools.eval.ts` | 无 |
| docs 类 | `*.docs.eval.ts`（5 个） | 无（但共用 harness） |
| audit 类 | `documentation-audit.eval.ts` | **间接相关** —— 覆盖 `docs/compaction.md` 与实现的一致性（第 3.4 节） |

### 4.2 harness 提供的构件

`packages/evals` 的 host harness 恰好提供了写压缩 eval 所需的全部能力：

| 需要的能力 | harness 里已有 | 位置 |
|---|---|---|
| 拿到活的 `AgentSession` | `output({ response, session, systemPrompt, agentDir })` | `src/harness.ts:64`、调用点 `:417` |
| 读压缩落盘结果 | `session.sessionManager.getEntries()` → 过滤 `type === "compaction"` | `getEntries()` public（`session-manager.ts:1570`） |
| 读压缩的 token / 成本 | `session.getSessionStats()` | `agent-session.ts:4457` |
| 运行中改策略 | `session.settingsManager.applyOverrides({...})` | public（`settings-manager.ts:545`） |
| 手动触发压缩 | `session.compact()` | public（`agent-session.ts:3043`） |
| 接管压缩、让摘要确定 | harness 支持 `extensions: InlineExtension[]`，inline extension 可挂 `session_before_compact` 并返回 `{ compaction: {...} }` | `src/harness.ts:57`、`types.ts:1569` |
| 一轮内跑多次对话 | `PiCodingAgentInput` 支持 `[{type:"prompt"}, ...]` | `src/harness.ts:43` |
| 落在 host project（无 Docker） | `vitest.evals.config.ts` 的 host 匹配 `evals/**/*.eval.ts`，排除 `*.docs.eval.ts` 与 audit 文件 | `vitest.evals.config.ts` |

> `createPiDocumentationEvalHarness` **强制要求容器沙箱**（`src/harness.ts:528`：`PI_EVAL_CONTAINER !== "1"` 或无 sandbox identity 就抛错），且默认工具受限。压缩 eval 应使用 `createPiCodingAgentHarness`（host），不需要 Docker。

### 4.3 层次 1：结构断言型 host eval

新建 `packages/evals/evals/compaction-policy.eval.ts`，落在 host project。核心手法：**用 inline extension 接管摘要**，让压缩结果完全确定、不花额外模型调用。

```ts
// packages/evals/evals/compaction-policy.eval.ts（骨架）
import { expect } from "vitest";
import { describeEval } from "vitest-evals";
import { createPiCodingAgentHarness } from "../src/harness.ts";

const harness = createPiCodingAgentHarness({
    extensions: [
        {
            name: "capture-compaction",
            factory: (pi) => {
                pi.on("session_before_compact", (event) => {
                    // 接管摘要：不调 LLM，结果确定
                    return {
                        compaction: {
                            summary: "FIXED-SUMMARY",
                            firstKeptEntryId: event.preparation.firstKeptEntryId,
                            tokensBefore: event.preparation.tokensBefore,
                        },
                    };
                });
            },
        },
    ],
    output: ({ session }) => {
        const compactions = session.sessionManager
            .getEntries()
            .filter((entry) => entry.type === "compaction");
        return { compactions, stats: session.getSessionStats() };
    },
});

describeEval("Compaction cut point", { harness }, (it) => {
    it("keeps the configured recent window", async ({ run }) => {
        const result = await run([
            { type: "prompt", content: "第一轮提问……" },
            { type: "prompt", content: "第二轮提问……" },
        ]);
        // 断言：compaction 条目数、firstKeptEntryId 落在预期条目、
        //       fromHook === true（接管生效）、usage 增量、tokensBefore
        expect(result.output.compactions.length).toBeGreaterThan(0);
    });
});
```

**断言对象是策略本身，不是摘要文本**：

| 想知道 | 断言什么 |
|---|---|
| 切点是否按新的 `keepRecentTokens` 落位 | `firstKeptEntryId` 指向的 entry 位置 |
| 保留窗口多大 | `preparation.messagesToSummarize.length`（接管前在钩子里捕获） |
| 是否 split turn | `preparation.isSplitTurn`、`turnPrefixMessages.length` |
| 扩展接管是否生效 | `CompactionEntry.fromHook === true` |
| 压缩前上下文多大 | `CompactionEntry.tokensBefore` |
| 压缩花了多少 | `getSessionStats()` 的 usage 增量 |

**触发路径的选择**：

- 想便宜且确定 → `session.settingsManager.applyOverrides({ compaction: { keepRecentTokens: 1 } })` + `await session.compact()`。注意手动路径**不检查 `compaction.enabled`**（只有 `_checkCompaction` 检查，`agent-session.ts:3228`）；
- 想验阈值路径 → 必须真把上下文撑到 `contextWindow - reserveTokens`，成本高；
- 想验溢出路径 → 需要 provider 主动报超限，成本更高。

### 4.4 层次 2：策略 A/B 对照

`evals/codemode-tools.eval.ts:176` 已经给了范式：单文件内循环 `VARIANTS`，每个变体一个 harness + 一个 `describeEval`，各自独立打分。比"保留 2k / 20k / 全量"三种策略各自对后续任务正确性的影响，照抄这个结构即可。

> ⚠️ **硬限制**：`packages/evals` 的配对/lift 机制是给"有/无文档"写死的 ——
> - `src/plan.ts:1` `DOCUMENTATION_VARIANTS = ["without_docs", "with_docs"]`
> - `src/report.ts:192-193` `CONTROL = "without_docs"` / `TREATMENT = "with_docs"`
> - `src/harness.ts:489-494` `resolveDocumentationVariant` 只认这两个值
>
> 压缩策略 A/B 想复用那套 lift 报告，需要把 variant 维度从"文档"泛化成通用维度；否则只能像 codemode-tools 那样在文件内自己算差值。

### 4.5 层次 3：端到端行为评估（贵）

真正的问题不是"压缩有没有发生"，而是"压缩之后 agent 还能不能把活干完"。这才是 evals 的主战场：造一个长会话，跨过阈值触发压缩，然后看后续任务完成度。

代价明确：长上下文 × 真模型 × 多变体 × 多次重复。**建议先做层次 1，把层次 3 当作独立的、周期性跑的实验**，而不是每次改策略都跑。

---

## 5. 已知限制与坑

1. **摘要文本不可直接断言** —— 由 LLM 生成，非确定。要么用 `session_before_compact` 接管成固定串（推荐），要么只断言结构。
2. **`getContextUsage()` 在压缩刚完成时返回 `null`** —— 压缩后、尚无新的 assistant usage 之前不要断言用量（`agent-session.ts:4511`）。
3. **`compaction.enabled: false` 会让自动压缩彻底不发生** —— `_checkCompaction` 直接 `return false`（`agent-session.ts:3228`）。eval 里要用 `applyOverrides` 打开；手动 `compact()` 不受此开关约束。
4. **手动路径与自动路径的 `enabled` 语义不同** —— 验证"关了自动压缩就一定不压"时，要分别测两条路径。
5. **`keepRecentTokens` 调小 + 手动压缩是最省钱的触发方式**，但那时测的是手动路径；测阈值路径必须造真长上下文。
6. **`packages/evals` 不在 CI 里** —— `.github/workflows/` 下**没有任何 workflow 跑 eval**。eval 是手动信号而非门禁，别指望它拦住回归。前 3 层验证才是真正的门禁（CI 跑各包 `test/`）。
7. **`createPiDocumentationEvalHarness` 需要容器沙箱**（`src/harness.ts:528`）且工具受限；host harness 无沙箱要求但也不隔离环境。
8. **eval 产物可能含 prompt、响应、生成的代码和工具输出** —— 压缩 eval 会把整段会话写进 artifact，注意脱敏。
9. **`modelOverrides` 的键是精确匹配** —— `provider/modelId` 严格区分大小写，model id 内可含斜杠。改覆盖规则时别只测一个 model。
10. **手动压缩失败的两条消息** —— 末条已是 compaction → "Already compacted"；无可压内容 → "Nothing to compact (session too small)"（`agent-session.ts:3060-3067`）。测试要区分这两种"预期失败"。

---

## 6. 落地路线

```mermaid
flowchart TD
    A[改了压缩策略] --> B[1. 更新纯函数单测<br/>test/compaction.test.ts]
    B --> C[2. 跑 faux provider 集成测试<br/>12 个 compaction 相关文件]
    C --> D[3. 跑相关回归<br/>suite/regressions 12 个]
    D --> E[4. 真会话人工核对<br/>session_before_compact 观测 preparation]
    E --> F[5. 同步文档<br/>docs/compaction.md 与 settings.md]
    F --> G[6. 跑 eval:audit<br/>确认文档与实现一致]
    G --> H{需要自动化吗}
    H -->|是| I[7. 写 evals/compaction-policy.eval.ts<br/>结构断言型 host eval]
    H -->|否| J[完成]
    I --> K[8. 视需要加 A/B 变体<br/>仿 codemode-tools 的 VARIANTS]
```

具体命令：

```bash
# 第 1-3 层（注意：不要跑 npm test）
node "$(git rev-parse --show-toplevel)/node_modules/vitest/dist/cli.js" --run test/compaction.test.ts
node "$(git rev-parse --show-toplevel)/node_modules/vitest/dist/cli.js" --run test/agent-session-compaction.test.ts

# 第 6 层：文档一致性
cd packages/evals && npm run eval:audit

# 第 7 层：新写的压缩 eval（host project，不需 Docker）
cd packages/evals && PI_PROVIDER=<provider> PI_MODEL=<model> \
  npx vitest run --config vitest.evals.config.ts --project host evals/compaction-policy.eval.ts
```

**关键取舍**：前 3 层是**回归防护**（必须每次都绿，成本极低）；eval 是**效果评估**（贵、慢、但才能回答"新策略是不是更好"）。**不要用 eval 代替前 3 层。**

---

## 7. 源码索引

### 7.1 压缩实现

| 内容 | 路径 |
|---|---|
| 核心模块 | `packages/coding-agent/src/core/compaction/`（`compaction.ts` 1106 行、`utils.ts` 164、`branch-summarization.ts` 399、`index.ts` 7） |
| 阈值判定 | `compaction/compaction.ts:267` `shouldCompact` |
| 默认设置 | `compaction/compaction.ts:126` `DEFAULT_COMPACTION_SETTINGS`；`core/settings-defaults.ts:9-13` |
| 切点算法 | `compaction/compaction.ts:448` `findCutPoint`；`:791` `findProjectedCutPoint` |
| 压缩准备 | `compaction/compaction.ts:861` `prepareCompaction`；类型 `:761` `CompactionPreparation` |
| 摘要 prompt | `compaction/compaction.ts:509` / `:579` / `:931`；系统提示 `compaction/utils.ts:162` |
| 摘要执行 | `compaction/compaction.ts:954` `compact`（普通 LLM completion，`cacheRetention: "none"`，拒绝 tool call 与 `stopReason: length\|error`） |
| 落盘条目 | `core/session-manager.ts:91` `CompactionEntry`；`:1304` `appendCompaction`；`:372` `getLatestCompactionEntry` |
| context 重建 | `core/session-manager.ts:476` `buildContextEntries`；`:546` `buildSessionProjection` |
| 摘要消息类型 | `core/messages.ts:64-69, 118-129, 185-192` `compactionSummary` |
| 手动压缩 | `core/agent-session.ts:3043` `compact()` |
| 自动压缩 | `core/agent-session.ts:3226` `_checkCompaction`；`:892` `_compactBeforeNextAssistantResponse`；`:2095` 预检；`:3278` 溢出恢复 |
| 事件 | `core/agent-session.ts:224` `compaction_start`、`:229` `compaction_end` |
| 统计 | `core/agent-session.ts:4457` `getSessionStats()`；`:4511` `getContextUsage()` |
| 设置解析 | `core/settings-manager.ts:859-919`；三级回退 `:872-901` |
| 设置 schema | `core/settings-schema.ts:13-27`（`CompactionSettingsSchema`）、`:278`（挂载）、`:496-497`（类型） |
| 扩展钩子类型 | `core/extensions/types.ts:839-875`；结果类型 `:1569`；`ctx.compact()` `:393` |
| 扩展分发 | `core/extensions/runner.ts:205, 218, 1104`；`core/agent-session.ts:3071, 3138, 3399, 3464` |
| RPC | `modes/rpc/rpc-mode.ts:551` `compact`、`:556` `set_auto_compaction` |
| slash 命令 | `core/slash-commands.ts:40` `/compact` |
| TUI | `modes/interactive/components/compacted-history-notice.ts:14`；`interactive-mode.ts:4467-4478, 4548-4554`；`components/tree-selector.ts:833`；`program-status-reporter.ts:111` |
| 官方范例 | `packages/coding-agent/examples/extensions/custom-compaction.ts`（接管）；`examples/extensions/trigger-compact.ts`（阈值触发） |
| 文档 | `packages/coding-agent/docs/compaction.md`（463 行）；`docs/settings.md`（压缩键表） |

### 7.2 测试

| 内容 | 路径 |
|---|---|
| 压缩测试（12 个） | `packages/coding-agent/test/compaction.test.ts`、`agent-session-compaction.test.ts`、`compaction-extensions.test.ts`、`compaction-extensions-example.test.ts`、`compaction-nested-calls.test.ts`、`compaction-serialization.test.ts`、`compaction-summary-reasoning.test.ts`、`interactive-mode-compaction.test.ts`、`settings-manager-compaction.test.ts`、`trigger-compact-extension.test.ts`、`agent-session-auto-compaction-queue.test.ts`；另 `test/suite/agent-session-compaction.test.ts` |
| 回归（12 个） | `packages/coding-agent/test/suite/regressions/*compaction*.test.ts`、`3688-tree-cancel-compacting`、`9178-tree-during-compaction`、`pre-prompt-compaction-no-continue` |
| faux provider | `packages/ai/src/compat.ts:167` `registerFauxProvider`；`packages/coding-agent/test/suite/harness.ts` |

### 7.3 Evals 侧

| 内容 | 路径 |
|---|---|
| host harness | `packages/evals/src/harness.ts`；`createPiCodingAgentHarness`；output 回调 `:64`、调用点 `:417`；`extensions` 选项 `:57` |
| docs harness | `packages/evals/src/harness.ts:519-538`（`:528` 强制容器沙箱） |
| 输入类型 | `packages/evals/src/harness.ts:43` `PiCodingAgentInput` |
| 变体硬编码 | `packages/evals/src/plan.ts:1`；`src/report.ts:192-193`；`src/harness.ts:489-494` |
| 多变体范式 | `packages/evals/evals/codemode-tools.eval.ts:176` `VARIANTS` |
| 文档审计 eval | `packages/evals/evals/documentation-audit.eval.ts`（43 页，含 `compaction.md`） |
| project 划分 | `packages/evals/vitest.evals.config.ts`（docs / host / audit 三个 project） |
| 脚本 | `packages/evals/package.json`：`eval` / `eval:host` / `eval:docs` / `eval:audit` / `test` |
| CI 现状 | `.github/workflows/` 下**无任何 workflow 跑 eval** |
