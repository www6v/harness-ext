# Pi Durable 与 Pi Session：两种“持久化”的分工

> 分析对象：
> - `@earendil-works/pi-coding-agent` 的 session 持久化（`packages/coding-agent/src/core/session-manager.ts`）
> - `@earendil-works/pi-durable` v1.3.0（`packages/durable/`，README 自标 **Experimental**）
>
> 结论先行：**pi 的 session 持久化的是“说过什么”，pi-durable 持久化的是“正在做什么、做到哪一步、接下来该谁做”。前者是对话日志，后者是可恢复的执行状态机。两者不是替代关系，而是不同层的两套东西。**

---

## 目录

- [0. 一页结论](#0-一页结论)
- [1. 两种“持久化”根本不在同一层](#1-两种持久化根本不在同一层)
  - [1.1 一句话区分](#11-一句话区分)
  - [1.2 一个具体崩溃场景](#12-一个具体崩溃场景)
  - [1.3 分层视角](#13-分层视角)
- [2. Pi Session 到底持久了什么](#2-pi-session-到底持久了什么)
  - [2.1 磁盘上只有事实](#21-磁盘上只有事实)
  - [2.2 恢复 = 事件溯源 + 投影](#22-恢复--事件溯源--投影)
  - [2.3 它明确不负责的东西](#23-它明确不负责的东西)
- [3. Pi Durable 持久了什么](#3-pi-durable-持久了什么)
  - [3.1 提交单元变了](#31-提交单元变了)
  - [3.2 Task 是核心增量](#32-task-是核心增量)
  - [3.3 恢复语义](#33-恢复语义)
  - [3.4 术语撞车：两个 Session](#34-术语撞车两个session)
- [4. 复用还是重造？](#4-复用还是重造)
  - [4.1 依赖图](#41-依赖图)
  - [4.2 真正复用的部分](#42-真正复用的部分)
  - [4.3 没有复用、重新实现的部分](#43-没有复用重新实现的部分)
  - [4.4 这是不是“重新造轮子”？](#44-这是不是重新造轮子)
- [5. 能力对照矩阵](#5-能力对照矩阵)
- [6. 使用场景](#6-使用场景)
  - [6.1 适合 pi-durable 的场景](#61-适合-pi-durable-的场景)
  - [6.2 不适合 pi-durable 的场景](#62-不适合-pi-durable-的场景)
  - [6.3 选型决策树](#63-选型决策树)
- [7. coding-agent 会不会迁到 durable？](#7-coding-agent-会不会迁到-durable)
- [8. 风险与注意点](#8-风险与注意点)
- [9. 一句话总结](#9-一句话总结)
- [附：关键源码索引](#附关键源码索引)

---

## 0. 一页结论

| 问题 | 回答 |
|---|---|
| pi session 已经有持久化，为什么还要 pi-durable？ | 因为 session 只能恢复**对话内容**，不能恢复**执行进度**。崩溃时正在跑的模型请求、正在执行的工具、排队中的输入、等待中的子任务、计划中的下一步，session 里都没有记录。 |
| pi-durable 重用了 pi 的哪些能力？ | `pi-ai`（模型/流式/重试/溢出判断/transcript 工具函数）、`chord`（文档状态与 delta）、`pi-codemode`（QuickJS 沙箱）、`pi-telemetry`。**没有**复用 `pi-coding-agent` 的 SessionManager，也没有复用 `pi-agent-core` 的 Agent/agent-loop。 |
| 是重新造轮子吗？ | **部分是，而且是有意的**。transcript 存储和 agent 循环被重写了；模型层、文档协议、沙箱没有重写。重写的动机是 session 的 append-only 日志模型无法提供跨 entry/task/document/submission 的原子提交与 phase 级 checkpoint。 |
| 两者现在的关系？ | v1.3.0 的 `pi-coding-agent` **完全没有引用** `pi-durable`（`grep` 零命中）。它们是同一 monorepo 里并行的两条运行时路线：CLI 用 coding-agent，长驻/服务端/可恢复场景用 durable。 |
| 什么时候用哪个？ | 本机交互式编码 → coding-agent；长任务、服务端、多租户、边缘运行时、需要断点续跑/后台子任务/延迟唤醒 → durable。 |

---

## 1. 两种“持久化”根本不在同一层

### 1.1 一句话区分

- **pi session = 事件日志（event log）**：把发生过的事实按顺序追加到磁盘，恢复时重新投影出 LLM 上下文。
- **pi durable = 工作流引擎（durable execution）**：把“要做的事”建模成状态机，每次状态迁移先落盘，进程死了从最后一个 checkpoint 继续。

用数据库类比：session 是 WAL/redo log，durable 是带 checkpoint 的事务型任务表。日志能告诉你“之前发生了什么”，但不能告诉你“那个跑了 3 小时的任务现在应该从哪一步继续”。

### 1.2 一个具体崩溃场景

假设一个 agent 任务要执行 20 个工具调用，第 12 个 `bash` 正在跑时进程被杀：

| 恢复能力 | pi session | pi-durable |
|---|---|---|
| 前 11 条消息与工具结果 | ✅ 在 JSONL 里 | ✅ 在 entry 里 |
| 第 12 个工具“已经开始执行”的意图 | ⚠️ 只体现为 assistant message 里有 toolCall，没有独立的执行记录 | ✅ `pi.tool` task 已 commit intent |
| 第 12 个工具能否重跑 | ❌ 无 replay 语义，只能靠人/模型猜 | ✅ 每个工具声明 `replay: "safe"` 或得到 `interrupted` 结果 |
| 当前处于任务的哪个 phase | ❌ 没有 phase 概念 | ✅ `TaskCheckpoint.phase` |
| 还有哪些子任务在等 | ❌ 没有 task 图 | ✅ `waiting on: TaskId[]` |
| 重启后是否自动继续 | ❌ 需要用户再发一条消息 | ✅ `harness.resume()` / `submit()` 隐式拉起调度器 |
| 排队的用户输入 | ❌ 只存在进程内存 | ✅ `pi.inbox` + submission 状态机，跨重启保留 |
| 一个 5 分钟后的重试/轮询 | ❌ 进程内 `setTimeout`，进程死即丢 | ✅ `sleeping` 状态持久化，`onWake` 通知宿主 |

这张表就是 pi-durable 存在的全部理由。

### 1.3 分层视角

```mermaid
graph TB
    subgraph L4["应用/产品层"]
        APP1[pi CLI<br/>coding-agent]
        APP2[服务端 agent<br/>多租户 SaaS]
        APP3[Cloudflare DO<br/>边缘 agent]
    end

    subgraph L3["执行持久化层"]
        DUR[pi-durable<br/>Session / Task / Document / Submission]
    end

    subgraph L2["会话持久化层"]
        SES[pi session<br/>append-only JSONL 事件树]
    end

    subgraph L1["模型与基础设施层"]
        AI[pi-ai]
        CH[chord]
        CM[pi-codemode]
        TEL[pi-telemetry]
    end

    APP1 --> SES
    APP2 --> DUR
    APP3 --> DUR
    DUR --> AI & CH & CM & TEL
    SES --> AI
    DUR -.同构但独立的 transcript 模型.-> SES
```

注意：**durable 没有把 session 当作下层依赖**。它自己实现了一套 transcript 存储（`src/session/`），只是概念上与 session 同构。

---

## 2. Pi Session 到底持久了什么

### 2.1 磁盘上只有事实

```text
~/.pi/agent/sessions/--<cwd 编码>--/<timestamp>_<sessionId>.jsonl
  第 1 行: SessionHeader { type:"session", version:3, id, timestamp, cwd, parentSession? }
  其余行:  SessionEntry  { type, id, parentId, timestamp, ... }
```

- 纯 append-only 事件树，`id/parentId` 构成分支；
- `leafId` **不落盘**，恢复时取物理最后一行（`session-manager.ts:390-416`）；
- 压缩、编辑上下文、分支都不改写旧行，只追加；
- 写入是 `appendFileSync`，**没有显式 `fsync`**（`session-manager.ts:1172-1190`）；
- 消息在 `message_end` 时落盘（`agent-session.ts:1148-1166`），流式 partial 不落盘。

### 2.2 恢复 = 事件溯源 + 投影

```mermaid
flowchart LR
    F[JSONL 全量加载] --> P[buildSessionPath<br/>leaf 沿 parentId 回溯]
    P --> C[buildContextEntries<br/>找最后一个 compaction 裁剪]
    C --> PR[buildSessionProjection<br/>entry → LLM message]
    PR --> RT[新建 AgentSession<br/>恢复 model / thinkingLevel / tools]
```

关键点：

- 恢复出来的是 **messages + model + thinkingLevel + 工具装载**；
- 所有运行时状态都从事件推导，磁盘上没有“运行时快照”；
- 运行期每个请求都会重新投影（`_installAgentRequestProjection`），保证 resume 与正常运行走同一条路径；
- 切换会话是 `abort()` + `dispose()` 旧运行时，再用工厂造一个新的，不存在“原地换血”。

### 2.3 它明确不负责的东西

| 不持久 | 后果 |
|---|---|
| 运行中的 run / turn | 崩溃后不会自动继续 |
| 工具执行单元 | 没有独立记录、没有 replay 策略、没有 owner |
| 调度器与等待关系 | 没有 task 图，没有 `waiting` / `sleeping` |
| 排队输入 | 进程内内存，崩溃即丢 |
| 应用自定义状态 | 扩展只能塞 `custom` entry，自己扫描重建，没有类型化文档与原子提交 |
| 多 conversation 的管理 | 一个 SessionManager 对应一个会话；fork 是复制文件 |
| 存储后端抽象 | 只有本地 JSONL 文件；没有 SQLite / DO / 内存后端接口 |
| 原子性 | 一行一个 entry，entry 与“应用状态”无法同事务提交 |

这不是缺陷，而是定位：**coding-agent 是一个单进程、单用户、本机交互式 CLI**。在这个定位下，“重启后把对话接上”已经足够。

---

## 3. Pi Durable 持久了什么

### 3.1 提交单元变了

session 的提交单元是 **一条 entry**；durable 的提交单元是 **一次跨记录类型的原子 commit**：

```ts
await conversation.commit((tx) => {
  tx.entry(AssistantEntry, answer);          // transcript
  tx.doc(Todos, conversation.id).items.push(...); // 应用状态
  tx.createTask(PaymentTask, input, ...);    // 执行单元
}, context);
```

四种记录一起成功或一起失败：

| 记录 | 作用 |
|---|---|
| **Entry** | 不可变 transcript（`pi.user` / `pi.assistant` / `pi.system` / `pi.tool-result` / `pi.reset` / `pi.compaction`） |
| **Task** | 持久化状态机：phase、checkpoint、owner、result |
| **Document** | 带类型的可变 JSON 状态，通过 Chord op 修改，支持 fork 规则与历史 |
| **Submission** | 一次输入/admission 的生命周期，`requestId` 去重，可 `wait()` |

规范里的硬不变量（`packages/durable/docs/spec.md` §1）：

> 1. 一次 Session commit 在所有记录与文档写入上原子；
> 2. 文档更新只有在存储 commit 成功后才发布；
> 3. **所有可见进度都是持久化的，不存在易失的发布路径**；
> 4. 外部副作用不在 Session mutation 事务内执行。

第 3 条是 session 模型做不到的：session 里“模型正在流式输出”这件事只存在于进程内存。

### 3.2 Task 是核心增量

```ts
type TaskDefinition<I, S extends { phase: string }, R, H> = {
  name: string;
  version: number;
  initial(input: I): S;
  phases: { [P in S["phase"]]: PhaseHandler<...> };
  abort(task, runtime, context): Promise<void>;
  migrate?(input, checkpoint, fromVersion): { input: I; checkpoint: S };
  hooks?: H;
};
```

- 每个 phase handler **必须** `runtime.commit()` 新 checkpoint 或终态，否则 task 被 fault；
- 崩溃后 task 回到 `pending`，`restarts += 1`，达到 `restartLimit`（默认 5）被 park；
- `waiting` / `sleeping` 是持久化状态，不占 invocation，可跨重启；
- 每个 task 有 owner（conversation 或另一个 task），abort 自底向上、busy 自顶向下；
- `background: true` 是边界：父任务结束后后台子任务继续跑。

pi-durable 自己就是用这套机制实现 agent 的：`GenerationTask`（`src/harness/generation.ts:122`）、`ToolTask`、`CompactionTask` 都是普通 task。**agent 循环本身就是一组可恢复的状态机**，这是与 `pi-agent-core` 最根本的分歧。

### 3.3 恢复语义

```mermaid
sequenceDiagram
    participant Host
    participant H as Harness
    participant S as Session
    participant Sch as Scheduler
    participant T as Task

    Host->>H: Harness.open(storage)
    H->>S: 读 storage，重建 records 索引
    Host->>H: resume()
    H->>Sch: 扫描 live tasks
    Sch->>T: pending/waiting/sleeping → 按规则推进
    T->>S: commit 新 checkpoint
    Note over T: 非 replay-safe 的 tool 得到 interrupted 结果<br/>replay-safe 的重跑
```

和 session 的“投影重建”相比，durable 恢复的不只是上下文，还有**待办事项本身**。

### 3.4 术语撞车：两个“Session”

| 词 | pi coding-agent | pi-durable |
|---|---|---|
| Session | 一个 JSONL 会话文件（一次对话） | 一个打开的存储 + 其上的 mutation line，可包含多个 Conversation |
| Conversation | 基本等价于 Session | 一个 transcript 作用域，可 fork，可被 task 拥有 |
| 持久化单元 | 一行 entry | 一次 commit（entry + task + doc + submission） |

所以“pi 已经有 session 持久化”与“durable 提供 Session”说的是两个不同粒度的东西。durable 的 `Conversation` 才大致对应 coding-agent 的 `Session`。

---

## 4. 复用还是重造？

### 4.1 依赖图

```mermaid
graph TB
    DUR[pi-durable]
    AI[pi-ai<br/>模型抽象 / 流式 / 重试 / overflow / transcript utils]
    CH[chord<br/>文档状态 + delta + watch + fork]
    CM[pi-codemode<br/>QuickJS 沙箱]
    TEL[pi-telemetry]
    COD[pi-coding-agent<br/>SessionManager / CLI / 扩展]
    CORE[pi-agent-core<br/>Agent / agent-loop]
    TOOLS[durable/src/tools<br/>read / write / edit / bash]

    DUR --> AI
    DUR --> CH
    DUR --> CM
    DUR --> TEL
    DUR --> TOOLS
    DUR -. 零依赖 .-> COD
    DUR -. 零依赖 .-> CORE
```

证据：`packages/durable/package.json:146-153` 的运行时依赖只有 `chord`、`pi-ai`、`pi-codemode`、`pi-telemetry`、`photon`、`diff`、`typebox`；`src/` 里搜不到 `pi-coding-agent`、`SessionManager`、`pi-agent-core`。

### 4.2 真正复用的部分

| 复用对象 | 具体内容 | 在 durable 里的位置 |
|---|---|---|
| **pi-ai** | `Model` / `Api` / `AssistantMessage` 类型、流式请求、`isContextOverflow`、`isRetryableAssistantError` / `retryDelayMs`、`getCurrentTools` | `src/harness/generation.ts:1-15` |
| **chord** | `Draft` / `Context` / `JsonValue`、文档状态、delta、watch、fork 协议 | `src/session/transaction.ts`、`src/harness/*` |
| **pi-codemode** | QuickJS 沙箱，让 code mode 脚本跨重启确定性重放 | `src/codemode/` |
| **pi-telemetry** | span / event / metric 契约 | `src/harness/telemetry.ts` |
| **概念与格式约定（非代码）** | entry kind 命名 `pi.user` / `pi.assistant` / `pi.system` / `pi.tool-result`；system prompt 用 `toolsAdded` / `toolsRemoved` 增量；compaction 语义；`watchEvents` 的 coding-agent 风格事件 | `src/entries.ts`、`src/harness/prompt.ts`、`src/harness/events.ts` |

`watchEvents()` 明确写着 “coding-agent style events”（README:590），说明它刻意保持了**事件形状的兼容**，但实现完全独立。

### 4.3 没有复用、重新实现的部分

| 被重写的东西 | 规模对比 | 为什么不能直接用 |
|---|---|---|
| **transcript 存储** | coding-agent `session-manager.ts` 2013 行 vs durable `session/session.ts` 1123 + `transaction.ts` 1071 行 | session 的存储契约是“append 一行”；durable 需要“一次 commit 原子写 entry + task + doc + submission”，还要支持 Memory / SQLite / JSONL / Cloudflare DO 四种后端 |
| **agent 循环** | `pi-agent-core/agent-loop.ts` 949 行 vs durable `harness/generation.ts` 774 + `tool.ts` + `compaction.ts` | `agent-loop` 是内存里的 `while` 循环，没有 phase 边界、没有 checkpoint、没有 scheduler；只要进程死，循环状态就没了 |
| **工具实现** | durable `src/tools/` 自带 read/write/edit/bash | coding-agent 的工具绑定它自己的扩展 API、UI、审批与 executor；durable 需要 `replay`、`callers`、`deferred`、嵌套调用等 tool task 语义 |
| **扩展系统** | `defineExtension({ tools, sections, hooks, wraps, tasks })` | coding-agent 的扩展是 CLI 生命周期插件；durable 的 extension 要注册进进程级 Registry，且 conversation 只存名字以支持热替换 |
| **会话文件格式** | durable JSONL 是 `commit marker + sidecar` 协议，`FORMAT_VERSION = 1` | 与 coding-agent 的 v3 事件树**互不兼容**，没有迁移层 |

### 4.4 这是不是“重新造轮子”？

分四个轮子看：

| 轮子 | 判定 | 理由 |
|---|---|---|
| 模型调用层 | **复用** | `pi-ai` 已经把 20+ provider、流式、重试、overflow 都封好了，没有理由重写 |
| 文档/状态协议 | **复用** | Chord 已经提供 delta、watch、fork、乐观并发，durable 只是把它接到自己的 commit 线上 |
| transcript 存储 | **重造（有意）** | 旧的 per-entry append 无法表达跨类型原子性；存储后端要可移植 |
| agent 循环 | **重造（有意）** | 旧的 loop 无法在 phase 边界 checkpoint；durable 需要“每一步都是 task” |

更准确的说法不是“重造轮子”，而是：**pi 原本有“会话日志 + 内存循环”两件东西；durable 把循环拆成了持久化状态机，并配了一套支持原子提交的存储。** 为了做到这一点，它必须自带存储和循环，但尽量把模型、文档、沙箱留在共享层。

**代价也要说清楚：**

1. 两套会话格式，不能互相打开；
2. 两套工具栈（`pi` CLI 的 read/bash 与 durable 的 read/bash 行为不完全一致）；
3. 两套扩展模型，插件不能直接复用；
4. 双份维护成本，功能会漂移（例如 coding-agent 的 auto-retry、UI 交互、MCP 集成在 durable 里需要另做）；
5. durable 仍是 **Experimental**，API 随时可能变（README 首行）。

---

## 5. 能力对照矩阵

| 能力 | pi session | pi-durable |
|---|---|---|
| 对话内容落盘 | ✅ append-only JSONL | ✅ entry + commit marker |
| 崩溃后恢复上下文 | ✅ 投影重建 | ✅ 投影 + 调度恢复 |
| 崩溃后继续未完成的 run | ❌ | ✅ task checkpoint |
| 工具调用作为独立持久单元 | ❌ | ✅ `pi.tool` task，每调用独立 commit |
| 工具 replay 策略 | ❌ | ✅ `replay: "safe"` / `interrupted` |
| 排队输入跨重启 | ❌ | ✅ submission + `pi.inbox` |
| 延迟/定时/轮询 | 进程内 timer | ✅ `sleeping` + `sleepUntil` + `onWake` |
| 多 conversation | 一个 SessionManager 一个会话 | ✅ 一个 Session 多个 Conversation |
| 分支/回溯 | ✅ 事件树 + `branch` | ✅ fork + 文档 fork 规则 |
| 应用自定义状态 | ⚠️ `custom` entry，自行扫描重建 | ✅ 类型化 Document，与 transcript 同事务 |
| 原子性范围 | 单行 entry | entry + task + doc + submission |
| 存储后端 | 本地 JSONL | Memory / SQLite / JSONL / Cloudflare DO |
| 多租户/多沙箱 | ❌ | ✅ `ExecutionEnv.id` per conversation |
| 子 agent | 扩展自建 | ✅ 子 Conversation + ownership + abort 级联 |
| 后台任务 | ❌ | ✅ `background: true` anchor task |
| 实时观测 | 事件回调 | ✅ `viewState` / `watch` / `watchEvents` / taskGraph |
| 遥测 | 各模式自行埋点 | ✅ `DURABLE_TELEMETRY_SCHEMA` |
| 崩溃循环保护 | ❌ | ✅ `restarts` + `restartLimit` park |
| 存储错误语义 | 写失败即异常 | ✅ Session 死亡 + 重开恢复 |
| 上手成本 | 低（CLI 开箱即用） | 高（要自己当宿主：模型、存储、UI、生命周期） |

---

## 6. 使用场景

### 6.1 适合 pi-durable 的场景

#### ① 长时间运行、可中断的 agent

数据迁移、批量重构、跨仓库改造、持续监控。任务可能跑几十分钟，中间会调几十个工具、睡几分钟重试、等外部系统。

- 用到的能力：task phase checkpoint、`sleepUntil`、`restartLimit`、`replay`。
- 示例：`test/examples/13-recovery.ts`、`24-child-tasks.ts`、`31-reload-and-restart.ts`。

#### ② 服务端 / 多租户 agent 产品

每个客户/会话一个 conversation，一个进程服务很多会话，部署在容器或长连接服务上。

- 用到的能力：SQLite `{ prefix }` 命名空间、per-conversation `ExecutionEnv`、ownership、`harness.taskGraph()`。
- 示例：`29-sandbox-per-conversation.ts`。

#### ③ 边缘运行时（Cloudflare Durable Objects）

DO 会被驱逐，进程随时可能消失；用 alarm 唤醒。

- 用到的能力：`sleeping` 持久状态、`onWake({ active, at })`、DO SQLite 适配、拒绝 background timer。
- 这是 session 模型完全无法覆盖的场景：没有进程能一直挂着 `setTimeout`。

#### ④ 人机协作 / 异步审批

用户发一条消息后离开，agent 继续跑；用户回来可以插话（steer）、追加（follow-up）、审批工具调用。

- 用到的能力：submission 状态机、`pi.inbox`、`whenBusy` 策略、`afterFailedRun`。
- 示例：`20-inbox.ts`。

#### ⑤ 子 agent 与后台 worker

主 agent 派生子 agent 做调研/评审，主调用结束子任务仍继续；或者一个持久 worker 常驻。

- 用到的能力：child conversation、`ownership`、`background: true`、abort 级联。
- 示例：`22-subagent-foreground.ts`、`23-subagent-background.ts`。

#### ⑥ 需要延迟/重试/轮询的工作流

等 CI、等外部 webhook、等限流窗口、指数退避重试。

- 用到的能力：`sleeping` 不占 invocation、跨重启、`onWake`。
- 对比：session 里只能用 `setTimeout`，进程退出即丢。

#### ⑦ 工具副作用需要审计与幂等

支付、下单、发邮件、改数据库。崩溃后不能盲目重跑。

- 用到的能力：tool task 的 `replay` 策略、嵌套调用的 key + journal、`structuredOutput`、usage 记录。

#### ⑧ 需要实时 UI / 远程客户端

Web 前端、移动端、多端同步看到 token 流与工具进度。

- 用到的能力：`viewState()`、`watch()`、`watchEvents()`、commit-first 的 partial 输出（默认 100ms 一次）。
- 关键差异：durable 的 partial 也是 commit 出来的，慢消费者不会拖慢 Session；session 的流式输出是纯内存的。

#### ⑨ 多分支探索 / 评审

同一段历史 fork 出多个方案，各自跑；或者 reviewer conversation 用不同模型审查。

- 用到的能力：`fork(entryId)`、document fork 规则、per-conversation `configure()`。
- 示例：`02-forks.ts`、`28-reviewer.ts`。

#### ⑩ 自建垂直 agent 产品（非 CLI）

客服、运维、法务、数据分析等嵌入自家系统的 agent。

- durable 提供的是“agent 运行时 SDK”，不是 CLI；宿主自己决定 UI、鉴权、存储、部署。

### 6.2 不适合 pi-durable 的场景

| 场景 | 原因 | 用什么 |
|---|---|---|
| 本机交互式编码 | durable 不提供 CLI/TUI、权限交互、MCP 集成、快捷键 | `pi`（coding-agent） |
| 简单问答/短生命周期脚本 | 引入 task/存储/生命周期是过度设计 | `pi -p` 或直接调 `pi-ai` |
| 只关心对话历史、不关心中断恢复 | session 的 append-only + resume 已经够 | coding-agent session |
| 需要现成插件生态 | durable 扩展模型与 CLI 插件不兼容 | coding-agent 扩展 |

### 6.3 选型决策树

```mermaid
flowchart TD
    Q1{"进程会不会在任务中途死？<br/>（部署、驱逐、长任务、人工离开）"}
    Q1 -- 否 --> A1["pi coding-agent<br/>session 足够"]
    Q1 -- 是 --> Q2{"崩溃后需要自动继续<br/>未完成的模型/工具/子任务吗？"}
    Q2 -- 否 --> A2["coding-agent + --continue<br/>人工重新发起"]
    Q2 -- 是 --> Q3{"需要多 conversation / 子 agent /<br/>后台任务 / 延迟唤醒？"}
    Q3 -- 否 --> A3["pi-durable + 单 conversation<br/>最小可用"]
    Q3 -- 是 --> Q4{"部署在 Cloudflare DO /<br/>多租户服务端？"}
    Q4 -- 是 --> A4["pi-durable + SQLite/DO 存储<br/>+ onWake + per-conversation env"]
    Q4 -- 否 --> A5["pi-durable + SQLite/JSONL<br/>+ Harness 生命周期管理"]
```

---

## 7. coding-agent 会不会迁到 durable？

截至 v1.3.0：

- `pi-coding-agent` 的 `src/`、`docs/`、`package.json` 对 `pi-durable` **零引用**；
- 两者版本号同为 1.3.0，但依赖树完全独立；
- durable 的示例 `26-coding-agent.ts` 只是“用 durable 拼一个类似 coding agent 的东西”，不是把 CLI 搬过去。

如果未来要迁移，会卡在几件事上：

1. **会话格式不兼容**：v3 事件树 vs durable `FORMAT_VERSION = 1`，没有 import 层；
2. **扩展 API 不同**：CLI 扩展的生命周期（`session_start` / `session_shutdown` / `before_tool_call`）与 durable 的 `defineExtension` 不是一一对应；
3. **UI/交互模型不同**：durable 不提供 TUI、审批弹窗、`/resume` 选择器；
4. **语义差异**：coding-agent 从事件推导 model/thinking/tools，durable 把 agent 配置显式存进 `pi.agent` document。

反过来，durable 更适合作为 **coding-agent 的“服务端内核”**：CLI 继续做交互层，后端用 durable 跑长任务和后台子 agent。这也解释了为什么两个包会同时存在。

---

## 8. 风险与注意点

1. **Experimental**：README 第一行就写明 API 会变；`docs/spec.md` 是规范，但版本仍在 1.x 快速演进。
2. **存储错误是致命的**：Storage 方法抛错会导致整个 Session 关闭（`SessionFailed`），不会重试；宿主必须 `reopen`。
3. **restartLimit 默认 5**：反复崩溃的 task 会被 park，需要 `retryTask()` 或人工介入。
4. **JSONL 默认不 fsync**：`fsync: true` 才保证 commit 标记前落盘；SQLite 用 WAL + `synchronous=NORMAL`，断电可能丢最后一次 commit。
5. **replay 不等于幂等**：`replay: "safe"` 只表示“可以重跑”，有外部副作用的工具仍需自己做幂等键。
6. **没有 coding-agent 会话迁移层**：两边数据不能直接互读。
7. **双份实现会漂移**：同一个 bug/功能可能要在两边各修一次。

---

## 9. 一句话总结

> **pi session 是“对话的持久化”，pi-durable 是“执行的持久化”。**
> session 让 agent 记得聊过什么；durable 让 agent 知道事情做到了哪、下一步该谁做、崩了以后怎么接着做。
>
> durable 复用了 pi 的模型层（`pi-ai`）、文档协议（`chord`）、沙箱（`pi-codemode`）和遥测（`pi-telemetry`），但重写了 transcript 存储与 agent 循环——这不是无意义的重复造轮，而是因为“原子提交 + phase checkpoint + 可移植存储”无法从 append-only 会话日志和内存循环里增量长出来。

---

## 附：关键源码索引

| 主题 | 位置 |
|---|---|
| coding-agent 会话持久化 | `packages/coding-agent/src/core/session-manager.ts`（2013 行） |
| coding-agent 投影管线 | 同文件 `buildSessionPath` / `buildContextEntries` / `buildSessionProjection`（390 / 476 / 543 行） |
| coding-agent 写盘 | 同文件 `_persist`（1172 行）；`agent-session.ts:1148-1166`（message_end） |
| durable 依赖 | `packages/durable/package.json:146-153` |
| durable task 定义 | `packages/durable/src/tasks.ts` |
| durable generation task | `packages/durable/src/harness/generation.ts:122` |
| durable session/事务 | `packages/durable/src/session/session.ts`、`transaction.ts` |
| durable 存储后端 | `packages/durable/src/storage/{memory,sqlite,jsonl}/` |
| durable 规范 | `packages/durable/docs/spec.md`（§1 不变量、§5 Tasks、§10 Storage、§13 Non-goals） |
| durable 可运行示例 | `packages/durable/test/examples/00`–`31` |
