# Pi Session Resume（会话恢复）实现分析

> 分析对象：`@earendil-works/pi-coding-agent` 的会话持久化与恢复机制
> 源码路径：`packages/coding-agent/src/`（本机副本：`/home/wangwei/wei/workspacePy/harness/pi`）
> 核心文件：`core/session-manager.ts`(2013 行)、`core/agent-session-runtime.ts`、`core/sdk.ts`、`core/agent-session.ts`、`main.ts`、`cli/args.ts`、`cli/session-picker.ts`、`modes/interactive/interactive-mode.ts`

---

## 目录

- [1. 一句话总览](#1-一句话总览)
- [2. 架构分层图](#2-架构分层图)
- [3. 磁盘格式：append-only 事件树](#3-磁盘格式append-only-事件树)
  - [3.1 文件位置与命名](#31-文件位置与命名)
  - [3.2 两种行](#32-两种行)
  - [3.3 Entry 类型与「是否进入 LLM 上下文」](#33-entry-类型与是否进入-llm-上下文)
  - [3.4 版本迁移](#34-版本迁移)
- [4. 加载与索引：`SessionManager.open()`](#4-加载与索引sessionmanageropen)
- [5. 上下文重建：投影管线](#5-上下文重建投影管线)
- [6. 运行时状态恢复：`createAgentSession()`](#6-运行时状态恢复createagentsession)
  - [工具装载 (tool loadout) 的恢复](#工具装载-tool-loadout-的恢复)
  - [每次请求再投影](#每次请求再投影)
- [7. 三种「恢复」入口](#7-三种恢复入口)
  - [会话查找策略（`resolveSessionPath`）](#会话查找策略resolvesessionpath)
  - [`--continue` 的「最近」定义](#--continue-的最近定义)
- [8. 会话发现与选择器](#8-会话发现与选择器)
- [9. 运行期热切换：`/resume` 的完整时序](#9-运行期热切换resume-的完整时序)
  - [UI 侧的历史重放](#ui-侧的历史重放)
- [10. cwd 丢失的降级路径](#10-cwd-丢失的降级路径)
- [11. 分支、压缩与 resume 的关系](#11-分支压缩与-resume-的关系)
- [12. 各模式的 resume 支持](#12-各模式的-resume-支持)
- [13. 设计取舍总结](#13-设计取舍总结)
- [14. 源码索引](#14-源码索引)

### 图表索引

| # | 图 | 类型 | 位置 |
|---|---|---|---|
| 1 | 六层架构与依赖方向 | `graph TB` | [§2](#2-架构分层图) |
| 2 | Entry 类型与上下文归属 | `graph LR` | [§3.3](#33-entry-类型与是否进入-llm-上下文) |
| 3 | `SessionManager.open()` 加载链路 | `flowchart TD` | [§4](#4-加载与索引sessionmanageropen) |
| 4 | 投影管线四步 | `flowchart TD` | [§5](#5-上下文重建投影管线) |
| 5 | 运行时状态恢复 | `sequenceDiagram` | [§6](#6-运行时状态恢复createagentsession) |
| 6 | 会话查找策略 | `flowchart LR` | [§7](#会话查找策略resolvesessionpath) |
| 7 | 会话发现与选择器 | `flowchart TD` | [§8](#8-会话发现与选择器) |
| 8 | `/resume` 热切换全时序 | `sequenceDiagram` | [§9](#9-运行期热切换resume-的完整时序) |
| 9 | cwd 丢失降级路径 | `flowchart TD` | [§10](#10-cwd-丢失的降级路径) |

---

## 1. 一句话总览

Pi 的 session resume **不是「反序列化一个 Agent 对象」**，而是：

> **把一份 append-only 的 JSONL 事件树重新读入内存 → 沿 leaf 回溯出一条路径 → 用纯函数把路径「投影 (projection)」成 LLM 消息列表 → 用这份消息列表 + 从事件里推导出的 model / thinkingLevel / 工具装载 (loadout) 重新构造一个全新的 Agent 运行时。**

因此恢复的本质是 **事件溯源 (event sourcing) + 投影重建**：磁盘上只有事实 (entries)，没有任何「运行时状态快照」；所有状态（当前模型、思考等级、激活工具、扩展私有状态、压缩边界）都必须能从事件流里重新推导出来。

三条推论：

1. **崩溃安全**：任何时刻断电，文件里已 append 的行都是完整事实；最后一行即使被截断也只会被跳过（`parseSessionEntryLine` 容错）。
2. **不可变历史**：分支 / 压缩 / 编辑上下文都不改写旧行，只追加新行，所以「回到过去」永远不会丢数据。
3. **运行时可整体丢弃重建**：`/resume` 切换会话时，pi 直接 `abort()` + `dispose()` 旧 AgentSession，再用同一个工厂函数造一个新的——不存在「原地换血」。

---

## 2. 架构分层图

```mermaid
graph TB
    subgraph CLI["入口层 CLI"]
        ARGS["cli/args.ts<br/>--continue/-c · --resume/-r<br/>--session &lt;id|path&gt; · --fork<br/>--session-id · --session-dir · --no-session"]
        PICK["cli/session-picker.ts<br/>selectSession() 启动期 TUI 选择器"]
        MAIN["main.ts<br/>createSessionManager()<br/>resolveSessionPath()"]
    end

    subgraph Runtime["运行时宿主层"]
        HOST["core/agent-session-runtime.ts<br/>AgentSessionRuntime<br/>switchSession / newSession / fork / importFromJsonl"]
        FACT["CreateAgentSessionRuntimeFactory<br/>（main.ts 中定义的闭包工厂）"]
        SVC["core/agent-session-services.ts<br/>cwd 绑定服务：settings / modelRuntime / resourceLoader"]
    end

    subgraph Session["会话层（状态唯一真相）"]
        SM["core/session-manager.ts<br/>SessionManager<br/>fileEntries · byId · labelsById · leafId"]
        PURE["纯函数投影管线<br/>buildSessionPath → buildContextEntries<br/>→ buildSessionProjection → buildSessionContext"]
        MIG["migrateV1ToV2 / migrateV2ToV3<br/>CURRENT_SESSION_VERSION = 3"]
    end

    subgraph Agent["Agent 层（可丢弃的派生物）"]
        SDK["core/sdk.ts<br/>createAgentSession()<br/>恢复 model / thinkingLevel / messages"]
        AS["core/agent-session.ts<br/>AgentSession<br/>prepareRequest 每次请求重投影<br/>_restoreToolsFromTranscript()"]
        AG["pi-agent-core Agent<br/>state.messages 只是缓存"]
    end

    subgraph UI["表现层"]
        IM["modes/interactive/interactive-mode.ts<br/>renderInitialMessages() · /resume · /tree · /fork"]
        SEL["components/session-selector.ts<br/>搜索 / 重命名 / 删除 / 排序 / 作用域切换"]
        RPC["modes/rpc/rpc-mode.ts<br/>switch_session · fork · new_session"]
        PRINT["modes/print-mode.ts"]
    end

    subgraph Disk["持久化"]
        DIR["~/.pi/agent/sessions/--&lt;encoded-cwd&gt;--/"]
        FILE["&lt;timestamp&gt;_&lt;sessionId&gt;.jsonl<br/>第 1 行 SessionHeader<br/>后续每行一个 SessionEntry"]
    end

    ARGS --> MAIN
    PICK --> MAIN
    MAIN --> SM
    MAIN --> HOST
    HOST --> FACT --> SVC --> SDK
    SDK --> AS --> AG
    SM --> PURE --> SDK
    SM --> MIG
    SM <--> DIR --> FILE
    HOST --> IM
    IM --> SEL
    IM --> AS
    RPC --> HOST
    PRINT --> HOST
    AS -->|appendXxx 追加事实| SM
```

**关键依赖方向**：`AgentSession` 单向依赖 `SessionManager`；反向只有「追加事件」这一条写路径。`prepareRequest` 里每次请求都重新调用 `buildSessionProjection()`，所以 `agent.state.messages` 只是缓存，磁盘事件树才是真相。

---

## 3. 磁盘格式：append-only 事件树

### 3.1 文件位置与命名

```text
~/.pi/agent/sessions/--<cwd 编码>--/<ISO时间戳转->_<sessionId>.jsonl
```

`getDefaultSessionDirPath()`：去掉 cwd 开头的 `/` 或 `\`，把 `/`、`\`、`:` 全部替换为 `-`，前后各加 `--`。
可用 `--session-dir` / `PI_CODING_AGENT_SESSION_DIR` / `sessionDir` 设置覆盖（CLI 优先级最高）。

### 3.2 两种行

| 行 | 类型 | 说明 |
|---|---|---|
| 第 1 行 | `SessionHeader` | `{type:"session", version, id, timestamp, cwd, parentSession?}`，**不属于树**（无 id/parentId） |
| 其余行 | `SessionEntry` | 均继承 `SessionEntryBase {type, id, parentId, timestamp}` |

`id` 由 `generateId()` 生成：`randomUUID().slice(0,8)`，最多重试 100 次做碰撞检测，兜底用完整 UUID。

### 3.3 Entry 类型与「是否进入 LLM 上下文」

```mermaid
graph LR
    subgraph Ctx["进入 LLM 上下文（sessionEntryToContextMessages 有输出）"]
        M["message<br/>user/assistant/toolResult/system/custom"]
        CM["custom_message<br/>扩展注入的可见消息"]
        BS["branch_summary<br/>离开分支时的摘要"]
        CP["compaction<br/>压缩摘要 + 可选 systemMessage"]
    end
    subgraph State["只改状态，不产生消息"]
        TLC["thinking_level_change"]
        MC["model_change"]
    end
    subgraph Meta["纯元数据 / 投影修正"]
        US["usage"]
        CU["custom（扩展私有状态）"]
        LB["label（书签）"]
        SI["session_info（会话名）"]
        CE["context_edit（覆盖/删除某条消息内容）"]
    end
```

要点：

- `custom` entry 是**扩展跨 resume 保存自身状态的官方通道**——文档明确写着「On reload, extensions can scan entries for their customType and reconstruct internal state」，它不参与上下文。
- `context_edit` 不删除原消息，而是记录 `targetId → replacement`（`null` 表示整条隐藏），在投影阶段生效。
- `compaction` 记录 `summary`、`firstKeptEntryId`、`tokensBefore`、可选的完整 `systemMessage`，是恢复时的「上下文检查点」。

### 3.4 版本迁移

`CURRENT_SESSION_VERSION = 3`：

| 迁移 | 动作 |
|---|---|
| v1 → v2 | 为所有 entry 补 `id` / `parentId`，把线性序列变成单链树；`compaction.firstKeptEntryIndex` → `firstKeptEntryId` |
| v2 → v3 | `message.role === "hookMessage"` → `"custom"`（扩展体系统一） |

`_loadEntries()` 中若 `migrateToCurrentVersion()` 返回 true，立刻 `_rewriteFile()` **整文件重写**（这是唯一会重写而非追加的场景）。

---

## 4. 加载与索引：`SessionManager.open()`

```mermaid
flowchart TD
    A["SessionManager.open(path, sessionDir?, cwdOverride?)"] --> B{"cwdOverride 未提供<br/>且文件存在?"}
    B -- 是 --> C["readSessionHeader()<br/>4KB 缓冲流式扫描<br/>上限 1MB"]
    C --> D{"超出 1MB 扫描上限?"}
    D -- 否 --> E["得到 header.cwd"]
    D -- 是 SessionHeaderScanLimitError --> F["降级：loadEntriesFromFile()<br/>整文件加载，取第 1 条作 header"]
    B -- 否 --> G
    F --> G["cwd = cwdOverride ?? header.cwd ?? process.cwd()"]
    E --> G
    G --> H["sessionDir = 显式参数 ?? dirname(path)"]
    H --> I["new SessionManager(cwd, dir, path, persist=true,<br/>undefined, preloadedFileEntries)"]
    I --> J["_setSessionFile()"]
    J --> K{"文件存在?"}
    K -- 否 --> L["newSession()<br/>但保留显式路径（--session 语义）"]
    K -- 是 --> M["loadEntriesFromFile()<br/>1MB Buffer + StringDecoder 逐行解析"]
    M --> N{"entries.length === 0 ?"}
    N -- 是 --> O{"文件大小 > 0 ?"}
    O -- 是 --> P["throw: Session file is not a valid pi session<br/>（绝不修改用户文件）"]
    O -- 否 --> Q["newSession() + _rewriteFile()<br/>写入合法 header"]
    N -- 否 --> R["_loadEntries()"]
    R --> S{"第 1 条是 session header?"}
    S -- 是 --> T["sessionId = header.id<br/>必要时迁移 + _rewriteFile()"]
    S -- 否 --> U["newSession() 后把旧 entries 拼在后面"]
    T --> V["_buildIndex()"]
    U --> V
    V --> W["byId: id → entry<br/>labelsById / labelTimestampsById<br/>leafId = 文件中最后一条 entry 的 id"]
```

设计细节值得注意的几处：

1. **leaf 指针不落盘**。`_buildIndex()` 顺序遍历，`leafId` 就是**物理上最后一行**的 id。因为 append 总是「当前 leaf 的孩子」，最后一行天然是活跃分支的末端。这让文件保持纯 append，也意味着「切换分支」只改内存 `leafId`，直到下一次 append 才在文件里留下新分支。
2. **两级读取策略**。发现/列举阶段用 `readSessionHeader()`（4KB 缓冲、1MB 上限、只解析第一条有效行），避免为了拿 cwd/id 而读入整个大会话；只有真正打开时才 `loadEntriesFromFile()` 全量加载。`readSessionHeaderForDiscovery()` 把所有异常吞成 `null`——**一个损坏文件不能阻止其他会话被发现**。
3. **容错解析**。空行、非法 JSON 行一律跳过；文件末尾缺换行时，加载后 `appendFileSync(path, "\n")` 自愈，保证下一次 append 不会把两行粘在一起。
4. **懒创建文件**。`_persist()` 首次写盘用 `flag: "wx"`，且只有 `_hasConversation()`（存在 user 或 assistant 消息）时才真正 flush。打开 pi 又退出、没聊过天 → 不留垃圾文件。从 user 消息（而非首条 assistant 回复）开始落盘，是为了首轮失败时 prompt 仍在磁盘上（issue #10000）。

---

## 5. 上下文重建：投影管线

这是 resume 的技术核心——四个纯函数，输入 `entries + leafId`，输出 LLM 可见消息。

```mermaid
flowchart TD
    START["buildSessionProjection(entries, leafId, byId)"] --> P1

    subgraph P1["① buildSessionPath —— 树回溯"]
        A1["leafId === null ?"] -- 是 --> A2["返回 []（resetLeaf 状态）"]
        A1 -- 否 --> A3["leaf = byId.get(leafId) ?? entries.at(-1)"]
        A3 --> A4["沿 parentId 一路走到根<br/>push 后 reverse()"]
        A4 --> A5["path: 根 → leaf 的完整事实链"]
    end

    P1 --> P2
    subgraph P2["② getSessionContextSettings —— 状态折叠"]
        B1["顺序扫描 path"]
        B1 --> B2["thinking_level_change → 覆盖 thinkingLevel（默认 off）"]
        B1 --> B3["model_change → 覆盖 model"]
        B1 --> B4["assistant message → model = 该消息的 provider/model<br/>（物理模型，最后一条胜出）"]
    end

    P1 --> P3
    subgraph P3["③ buildContextEntries —— 压缩感知裁剪"]
        C1["找 path 中最后一个 compaction"]
        C1 --> C2{"存在?"}
        C2 -- 否 --> C3["返回完整 path"]
        C2 -- 是 --> C4["结果 = [compaction]"]
        C4 --> C5["从 compaction 之前的部分里<br/>找到 firstKeptEntryId 起保留<br/>（跳过 system 消息）"]
        C5 --> C6["再拼上 compaction 之后的所有 entry"]
        C6 --> C7["被摘要掉的旧历史被省略<br/>但原始行仍在磁盘上"]
    end

    P3 --> P4
    subgraph P4["④ projectContextEntry —— 逐条转消息 + 编辑覆盖"]
        D1["sessionEntryToContextMessages(entry)"]
        D1 --> D2["message → 原消息<br/>（system/user/assistant/toolResult 的 null content 兜底为 ''/[]）"]
        D1 --> D3["custom_message → createCustomMessage(...)"]
        D1 --> D4["branch_summary → createBranchSummaryMessage(...)"]
        D1 --> D5["compaction → [systemMessage?, compactionSummaryMessage]"]
        D1 --> D6["其余类型 → []"]
        D2 --> D7{"存在 context_edit?"}
        D3 --> D7
        D4 --> D7
        D5 --> D7
        D7 -- "replacement === null" --> D8["整条丢弃"]
        D7 -- 有内容 --> D9["替换 content<br/>assistant/toolResult 的字符串自动包成 text block"]
        D7 -- 无 --> D10["原样保留"]
    end

    P2 --> OUT
    P4 --> OUT["SessionProjection<br/>{entries: ProjectedSessionEntry[], messages,<br/>thinkingLevel, model}"]
    OUT --> CTX["buildSessionContext() 只取 {messages, thinkingLevel, model}"]
```

`ProjectedSessionEntry` 保留 `sourceEntry → messages` 的映射，即**投影结果带溯源信息**，UI 可以从一条渲染出的消息反查到它的原始 entry id（`/tree`、`context_edit`、fork 都依赖这一点）。

一个微妙的边界处理：`buildContextEntries()` 有可能在保留区间里带上一个**更旧的** compaction 行（因为它的 id 恰好落在最新压缩的保留范围内）。`buildSessionProjection()` 里显式写了 `sourceEntry.type === "compaction" && index > 0 → []`：**只有 index 0 的那个压缩贡献检查点和摘要**，其余压缩 entry 不产生消息。

---

## 6. 运行时状态恢复：`createAgentSession()`

`core/sdk.ts` 的 `createAgentSession()` 拿到 `sessionManager` 后，做四件事把「事实」变回「可跑的 Agent」：

```mermaid
sequenceDiagram
    autonumber
    participant SDK as createAgentSession (sdk.ts)
    participant SM as SessionManager
    participant MR as ModelRuntime
    participant AG as new Agent(...)
    participant AS as new AgentSession(...)

    SDK->>SM: buildSessionContext()
    SM-->>SDK: existingSession {messages, thinkingLevel, model}
    Note over SDK: hasExistingSession = messages.length > 0<br/>hasThinkingEntry = branch 里有 thinking_level_change

    SDK->>SM: getBranch()
    SDK->>MR: getBranchSelection(branch, resolveModel)
    Note over SDK,MR: 虚拟模型只出现在 model_change 里；<br/>assistant 消息记录的是物理模型

    alt 未显式指定 --model 且 hasExistingSession 且 sessionModel 存在
        SDK->>MR: getModel(provider, modelId)
        alt 模型可用且该 provider 已配置鉴权
            MR-->>SDK: restoredModel
        else 不可用
            SDK->>SDK: modelFallbackMessage =<br/>"Could not restore model p/m"
        end
    end
    opt 仍无 model
        SDK->>SDK: findInitialModel(...)（settings 默认 → provider 默认）
    end

    alt thinkingLevel 未显式指定 且 hasExistingSession
        SDK->>SDK: hasThinkingEntry ? existingSession.thinkingLevel<br/>: settings 默认 ?? DEFAULT_THINKING_LEVEL
    end
    SDK->>SDK: clampThinkingLevel(model, thinkingLevel)

    SDK->>AG: new Agent({initialState:{model, thinkingLevel,<br/>messages: existingSession.messages, tools: []}})

    alt hasExistingSession 且 没有 thinking_level_change（老会话补元数据）
        SDK->>SM: appendThinkingLevelChange(thinkingLevel)
    else 全新会话
        SDK->>SM: appendModelChange(model) + appendThinkingLevelChange(level)
        Note over SDK,SM: 显式落盘初始 model/thinking，<br/>就是为了将来能被 resume 还原
    end

    SDK->>AS: new AgentSession({agent, sessionManager, usesDefaultTools, ...})
    AS->>AS: _restoreToolsFromTranscript()
    Note over AS: 从 buildSessionContext().messages 里取<br/>getCurrentSystemMessage()，读它的 toolsAdded<br/>→ applyToolModifiers → _setActiveTools()
```

### 工具装载 (tool loadout) 的恢复

没有独立的「prompt/tools 状态 entry」。系统消息本身就是状态载体：

- 会话首次请求持久化一条完整 system message（含所有 `sections` 与全部工具声明）；
- 之后的变更以**补丁形式**追加 system message：`sections` 按名覆盖（`null` 删除），`toolsAdded` / `toolsRemoved` 增量。

`_restoreToolsFromTranscript()` 因此只需要看**当前上下文里最后一条 system message** 的 `toolsAdded`，那就是完整装载清单。配合 `usesDefaultTools` 语义：resume 时用转录里的装载替换 `defaultTools` 设置，并叠加 `--tools` 的 `+name/-name` 修饰符；设置里新增的工具会被激活，被移除的保持移除。尚未注册的工具（如 MCP 工具启动慢）进 `_pendingToolNames`，等注册后补上；`_startRun()` 里 `_pendingToolNames.clear()`，保证从未注册成功的工具不会永久悬挂。

### 每次请求再投影

`AgentSession._installAgentRequestProjection()` 把 `agent.prepareRequest` 包了一层：**每个请求都用 `sessionManager.buildSessionProjection().messages` 覆盖 `request.context.messages`**。这意味着即使运行中发生了压缩、分支跳转、上下文编辑，下一次请求看到的永远是「当前事件树的最新投影」，resume 与运行期走的是同一条重建路径——没有第二套逻辑。

---

## 7. 三种「恢复」入口

`main.ts::createSessionManager()` 是唯一的分派点，优先级从上到下：

| 入口 | 行为 | 使用的 cwd | 底层调用 |
|---|---|---|---|
| `--no-session` | 内存会话，退出即丢，**不可 resume** | 当前目录 | `SessionManager.inMemory(cwd)` |
| `--fork <arg>` | 复制到当前目录成**新会话新 id**，header 记 `parentSession` | 当前目录 | `SessionManager.forkFrom()` |
| `--session <id\|path>` | 精确/前缀匹配 id，或直接给路径；命中**其他项目**时询问是否 fork | 会话 header 里的 cwd | `SessionManager.open()` |
| `--resume` / `-r` | 打开 TUI 选择器 | 会话 header 里的 cwd | `selectSession()` → `SessionManager.open()` |
| `--continue` / `-c` | 直接开当前目录最近的会话 | 当前目录 | `SessionManager.continueRecent()` |
| `--session-id <id>` | 已存在则打开，否则用该 id 新建（并告警） | 当前目录 | `findById()` → `open()` / `create()` |
| 无参数 | 新会话 | 当前目录 | `SessionManager.create()` |

`validateForkFlags()` / `validateSessionIdFlags()` 在分派前拒绝互斥组合（`--fork` 不能与 `--session`/`--continue`/`--resume`/`--no-session` 同用；`--session-id` 不能与 `--session`/`--continue`/`--resume` 同用），并用 `assertValidSessionId()` 校验 id 字符集。

### 会话查找策略（`resolveSessionPath`）

```mermaid
flowchart LR
    IN["--session &lt;arg&gt;"] --> Q1{"含 / \\ 或以 .jsonl 结尾?"}
    Q1 -- 是 --> PATH["type: path<br/>直接 resolvePath"]
    Q1 -- 否 --> E1["findById(cwd, arg)<br/>只读 header，最便宜"]
    E1 -- 命中 --> LOC["type: local"]
    E1 -- 未命中 --> L1["list(cwd) 前缀匹配"]
    L1 -- 命中 --> LOC
    L1 -- 未命中 --> G1["listAll() 全局：先精确 id 再前缀"]
    G1 -- 命中 --> GLB["type: global<br/>携带该会话的 cwd"]
    G1 -- 未命中 --> NF["type: not_found<br/>红字报错 + exit(1)"]
    GLB --> ASK["提示 'Session found in different project'<br/>promptConfirm 是否 fork 到当前目录"]
    ASK -- y --> FORK["forkSessionOrExit()"]
    ASK -- n --> ABORT["'Aborted.' + exit(0)"]
```

成本递增设计很明确：**精确 id 只读文件头 → 本项目前缀匹配读元数据 → 全局搜索遍历所有项目目录**。

### `--continue` 的「最近」定义

`findMostRecentSession(dir, cwd?)`：`readdirSync` 取所有 `.jsonl` → `statSync().mtimeMs` 降序 → 逐个 `readSessionHeaderForDiscovery()` 校验，第一个（可选）cwd 匹配的就是答案。整段包在 try/catch 里返回 `null`——目录不可访问或 stat 竞争时优雅降级为「新建会话」。

`continueRecent()` 里的 cwd 过滤是有条件的：只有当调用方传了自定义 `sessionDir` 且它不等于该 cwd 的默认目录时，才用 header.cwd 过滤（因为此时目录里可能混着多个项目导进来的会话）。

---

## 8. 会话发现与选择器

```mermaid
flowchart TD
    subgraph Discovery["发现（两级并发）"]
        D1["listAll()<br/>readdir(~/.pi/agent/sessions)"]
        D1 --> D2["mapWithConcurrency(dirs, 64)<br/>列出每个项目目录下的 .jsonl"]
        D2 --> D3["mapWithConcurrency(files, 64) → stat"]
        D3 --> D4["按 mtimeMs 降序<br/>同 mtime 用 basename 逆序（时间戳前缀）"]
        D4 --> D5["buildSessionInfosWithConcurrency(limit=10)"]
        D5 --> D6["每 100 个发布一次 partialSessions<br/>（当前目录列表是每 10 个）"]
    end

    subgraph Info["buildSessionInfo(filePath) 单文件流式扫描"]
        I1["readline + createReadStream（支持 AbortSignal）"]
        I1 --> I2["第一条必须是 session header，否则 return null"]
        I1 --> I3["session_info → name（取最新，含显式清空）"]
        I1 --> I4["message → messageCount++<br/>user/assistant 文本进 allMessages[]<br/>第一条 user 文本 = firstMessage"]
        I1 --> I5["getMessageActivityTime → lastActivityTime"]
        I5 --> I6["modified = lastActivityTime ?? header.timestamp ?? stat.mtime"]
        I2 --> I7["SessionInfo{path,id,cwd,name,parentSessionPath,<br/>created,modified,messageCount,firstMessage,allMessagesText}"]
        I3 --> I7
        I4 --> I7
        I6 --> I7
    end

    D5 --> Info
    Info --> SORT["sortSessionInfos: modified 降序"]
    SORT --> UI2["SessionSelectorComponent<br/>· 作用域：当前项目 / 全部项目（Tab）<br/>· 搜索：子串 · re:&lt;pattern&gt; 正则 · &quot;phrase&quot; 精确<br/>· 排序：threaded / 时间 · 只看有名字的<br/>· Ctrl+D 删除（优先 trash CLI）· 重命名<br/>· 加载进度实时增量渲染"]
```

`allMessagesText`（全会话文本拼接）就是模糊搜索的语料——这也是为什么发现阶段必须读完整文件而不能只读 header。为避免阻塞，加载是**流式增量**的：选择器边扫边显示，`AbortSignal` 保证用户提前选中时能取消剩余 IO。

`sortMode: "threaded"` 用 `parentSessionPath` 把 fork 出来的会话串成线程展示。

---

## 9. 运行期热切换：`/resume` 的完整时序

启动期 resume（第 7 节）是「先建 SessionManager，再建运行时」；运行期 `/resume` 则是**在活着的进程里整体换血**，由 `AgentSessionRuntime.switchSession()` 负责。

```mermaid
sequenceDiagram
    autonumber
    actor U as 用户
    participant IM as InteractiveMode
    participant SEL as SessionSelectorComponent
    participant HOST as AgentSessionRuntime
    participant EXT as ExtensionRunner
    participant SM as SessionManager (new)
    participant F as createRuntime 工厂 (main.ts)
    participant AS as AgentSession (new)

    U->>IM: /resume（或 app.session.resume 快捷键）
    IM->>SEL: showSessionSelector()<br/>loader: list(cwd, sessionDir) / listAll()
    Note over SEL: 传入当前 sessionFile<br/>用于在列表中高亮"当前会话"
    U->>SEL: 搜索 + 选中 + Enter
    SEL-->>IM: onSelect(sessionPath) → done()
    IM->>IM: handleResumeSession(sessionPath)
    IM->>HOST: switchSession(path, {projectTrustContextFactory, withSession})

    HOST->>EXT: emit session_before_switch {reason:"resume", targetSessionFile}
    alt 扩展 cancel === true
        EXT-->>HOST: {cancel:true}
        HOST-->>IM: {cancelled:true}（旧会话原样保留）
    else 未取消
        HOST->>HOST: previousSessionFile = session.sessionFile
        HOST->>SM: SessionManager.open(path, undefined, cwdOverride?)
        HOST->>HOST: assertSessionCwdExists(sm, this.cwd)
        alt header.cwd 不存在
            HOST-->>IM: throw MissingSessionCwdError
            IM->>U: promptForMissingSessionCwd()
            U-->>IM: Continue / Fork / Cancel
            IM->>HOST: switchSession(path, {cwdOverride}) 或 fork 或取消
        end

        HOST->>HOST: teardownCurrent("resume", newFile)
        Note over HOST: ① await session.abort()<br/>  先把进行中的 turn（含工具结果）落盘到旧会话<br/>② emit session_shutdown {reason:"resume"}<br/>③ beforeSessionInvalidate() → 同步卸载扩展 TUI 组件<br/>④ session.dispose()

        HOST->>F: createRuntime({cwd: sm.getCwd(), agentDir,<br/>sessionManager: sm,<br/>sessionStartEvent:{reason:"resume", previousSessionFile},<br/>projectTrustContext})
        F->>F: 按**新 cwd** 重建 settings / 项目信任 / resourceLoader<br/>（扩展、skills、prompt 模板、context files）
        F->>AS: createAgentSessionFromServices(...)<br/>→ 第 6 节的恢复流程
        AS->>EXT: emit session_start {reason:"resume", previousSessionFile}
        Note over EXT: 扩展在此扫描 custom entries<br/>重建自己的持久状态
        F-->>HOST: {session, services, diagnostics, modelFallbackMessage}
        HOST->>HOST: apply(result)

        HOST->>IM: rebindSession(newSession)
        IM->>IM: rebindCurrentSession({renderBeforeBind:true})<br/>chatContainer.clear() → renderInitialMessages()
        IM->>IM: themeController.applyFromSettings()
        HOST->>IM: withSession(session.createReplacedSessionContext())
        IM->>U: showStatus("Resumed session")
    end
```

几个非显然的设计点：

1. **`abort()` 在 `session_shutdown` 之前**：注释写得很直白——先 settle 掉活跃响应，让被中断的 turn（包括工具结果）写进**即将被替换掉的旧会话**，再换文件。否则中断态会丢，或者更糟：写进新会话。
2. **`beforeSessionInvalidate` 必须是同步回调**：宿主 UI 拆卸不能让出事件循环，否则旧扩展上下文失效后组件还挂在树上。
3. **cwd 绑定服务全部重建**：这是 `--resume` 能跨项目打开会话的关键。项目级 settings、扩展、skills、context files、provider 注册、模型目录都必须在**知道目标会话 cwd 之后**才解析。`main.ts` 里专门有注释说明：启动期的 settingsManager 只用于查找 sessionDir。
4. **项目信任 (project trust) 按 cwd 缓存**：`projectTrustByCwd: Map<string, boolean>`，切到不信任的新项目会走信任提示流程；不受信任的项目其 `.pi/` 资源被忽略，UI 会渲染警告。
5. **扩展有三个可介入的时机**：`session_before_switch`（可取消）、`session_shutdown`（清理）、`session_start`（重建状态，带 `reason` 与 `previousSessionFile`）。

### UI 侧的历史重放

`renderInitialMessages()`：

```ts
const entries = this.sessionManager.buildContextEntries();   // 压缩感知的活跃路径
this.renderSessionEntries(entries, { updateFooter: true, populateHistory: true });
this.renderProjectTrustWarningIfNeeded();
const compactionCount = this.sessionManager.getEntries().filter(e => e.type === "compaction").length;
if (compactionCount > 0) this.showStatus(`Session compacted ${n} time(s)`);
```

注意 UI 用的是 `buildContextEntries()`（entry 级、带全部类型，能渲染 model_change / usage / label 等非消息事件），而 LLM 用的是 `buildSessionProjection().messages`（消息级）——**同一棵树的两种投影**，各自服务于不同消费者。此外 changelog 只在非 resume 启动时显示（`hasExistingSession` 判定）。

---

## 10. cwd 丢失的降级路径

会话永远记录创建时的 cwd 且**从不修改**（工具、`@path`、项目配置、context files 都以它为准）。目录被改名/删除后：

```mermaid
flowchart TD
    A["getMissingSessionCwdIssue(sm, fallbackCwd)"] --> B{"有 sessionFile?"}
    B -- 否 --> OK["undefined（内存会话不检查）"]
    B -- 是 --> C{"sessionCwd 为空 或 existsSync?"}
    C -- 是 --> OK
    C -- 否 --> D["SessionCwdIssue{sessionFile, sessionCwd, fallbackCwd}"]
    D --> E{"appMode === interactive ?"}
    E -- 否 --> F["stderr 红字 MissingSessionCwdError<br/>process.exit(1)"]
    E -- 是 --> G["promptForMissingSessionCwd()"]
    G --> H{用户选择}
    H -- Continue --> I["SessionManager.open(file, sessionDir, selectedCwd)<br/>用当前 cwd 打开，**不持久化该选择**<br/>下次仍会再问"]
    H -- Fork --> J["复制成当前目录的新会话新 id<br/>原会话不变"]
    H -- Cancel --> K["保持原会话 / 启动期 exit(0)"]
```

运行期 `/resume` 走的是 `MissingSessionCwdError` 异常捕获 → 同样的三选一 → 带 `cwdOverride` 重试 `switchSession`。

---

## 11. 分支、压缩与 resume 的关系

resume 恢复的是**某一条路径**，而文件里可能有很多条。三个相关操作：

| 操作 | 对文件的影响 | 对 leafId 的影响 |
|---|---|---|
| `/tree` → `branch(id)` | 无（只追加后续新 entry） | `leafId = id`，下次 append 成为它的新孩子 |
| `/tree` → `resetLeaf()` | 无 | `leafId = null`，下次 append 成新根（重编辑第一条 user 消息） |
| `branchWithSummary(id, summary)` | 追加 `branch_summary` entry（记 `fromId` = 被离开的旧 leaf） | `leafId = id` |
| `/clone` `/fork` → `createBranchedSession(leafId)` | **新建文件**：header(`parentSession` = 旧文件) + 根到 leaf 的路径副本 + 重建的 label entries | 新会话的 leaf = 路径末端 |

`createBranchedSession()` 里有个不显眼但必要的处理：label 是**真实的树节点**，后续 entry 可能挂在 label 之下。所以复制路径时要剔除 label 并**重新链接 parentId**（`pathParentId` 逐个串起来），同时用 `replacementByLabelId` 修正 compaction 的 `firstKeptEntryId` 指向，避免产生孤儿子树。label 之后按解析出的 `labelsById` 重新追加到路径尾部。

**压缩与 resume**：`compaction` entry 只是路径上的一个检查点。resume 时 `buildContextEntries()` 自动从最后一个压缩点开始重建，被摘要的旧历史不进上下文但仍在磁盘上——所以「Session compacted N times」只是个状态提示，`/tree` 依然能回到压缩之前的任何节点。

---

## 12. 各模式的 resume 支持

| 模式 | 恢复方式 |
|---|---|
| interactive (TUI) | 启动期 `--continue/--resume/--session/--fork`；运行期 `/resume` `/new` `/tree` `/fork` `/clone` `/import` `/name` `/session`；退出时打印 `formatResumeCommand()`（TTY + 已持久化 + 文件存在时，输出 `pi [--session-dir X] --session <id>`） |
| print (`-p`) | 同一套 CLI flag；`runtimeHost.newSession()` 可用；无交互选择器 |
| rpc | `switch_session` / `fork` / `new_session` 命令走同一个 `AgentSessionRuntime`，之后 `rebindSession()` |
| SDK | 直接传 `sessionManager: SessionManager.open(path)` / `SessionManager.inMemory(cwd, opts, entries)` 给 `createAgentSession()` |

崩溃恢复也是同一机制：crash log 提示语直接是「run `pi -r` to resume the session, then run /bug」。

---

## 13. 设计取舍总结

| 决策 | 收益 | 代价 |
|---|---|---|
| **JSONL append-only，而非整文件序列化** | 崩溃只丢最后一行；O(1) 追加；可 `tail`/`grep` 直接排查 | 读放大：恢复需全量扫描；文件单调增长（压缩只影响上下文，不缩短文件） |
| **事件树 (id/parentId) 而非线性数组** | 分支/回溯零成本，旧分支永不丢失；v1 老文件可自动升级 | 每次上下文重建要 O(depth) 回溯 + Map 索引；`getChildren()` 是全表扫描 |
| **leafId 不落盘，取物理最后一行** | 文件保持纯 append，无「指针更新」写放大 | 「当前在哪个分支」隐含在写入顺序里，手工编辑文件容易误判 |
| **投影是纯函数** | 可单测、可复用（LLM 上下文 / UI 渲染 / token 估算 / 边界预览都调它）；resume 与运行期同一条路径 | 每次请求重算投影（靠 `byId` Map 与增量缓存缓解） |
| **状态从事件推导（model/thinking/tools）** | 无需维护「运行时快照」的一致性；system message 补丁序列即工具装载真相 | 推导规则分散（`getSessionContextSettings` + `getBranchSelection` + `getCurrentSystemMessage`），新增状态类型需同时定义「如何记录」和「如何折叠」 |
| **切换会话 = 销毁并重建整个运行时** | cwd 绑定资源（settings/扩展/skills/信任）天然正确；无残留状态 | 切换有可感知开销；必须靠 `abort()` 前置保证旧会话不丢数据 |
| **两级读取（header 扫描 vs 全量加载）** | 列举上百个会话时只读文件头；发现流程对损坏文件免疫 | 1MB header 扫描上限需要降级路径（`SessionHeaderScanLimitError` → 全量加载） |
| **搜索语料 = 全文拼接 `allMessagesText`** | 无需索引文件/数据库，选择器可直接模糊搜索历史内容 | 发现阶段必须读完每个文件；用并发 (10/64) + 增量发布 + AbortSignal 来掩盖延迟 |

---

## 14. 源码索引

| 功能 | 位置 |
|---|---|
| Entry 类型定义、版本号 | `core/session-manager.ts:41-197` |
| 迁移 v1→v2→v3 | `core/session-manager.ts:287-352` |
| 树回溯 `buildSessionPath` | `core/session-manager.ts:390-416` |
| 状态折叠 `getSessionContextSettings` | `core/session-manager.ts:418-437` |
| entry → 消息 `sessionEntryToContextMessages` | `core/session-manager.ts:439-474` |
| 压缩感知裁剪 `buildContextEntries` | `core/session-manager.ts:476-517` |
| 投影 `buildSessionProjection` / `buildSessionContext` | `core/session-manager.ts:543-583` |
| 默认会话目录编码 | `core/session-manager.ts:589-602` |
| 全量加载 `loadEntriesFromFile`（1MB 缓冲 + 自愈换行） | `core/session-manager.ts:627-670` |
| 头部有界扫描 `readSessionHeader` | `core/session-manager.ts:685-737` |
| 最近会话 `findMostRecentSession` | `core/session-manager.ts:749-768` |
| 会话元信息 `buildSessionInfo` | `core/session-manager.ts:799-880` |
| 并发列举 `list` / `listAll` | `core/session-manager.ts:901-986, 1900-2012` |
| 类主体、`_setSessionFile` / `_loadEntries` / `_buildIndex` / `_persist` | `core/session-manager.ts:987-1203` |
| 分支 `branch` / `resetLeaf` / `branchWithSummary` | `core/session-manager.ts:1579-1626` |
| 派生会话 `createBranchedSession` | `core/session-manager.ts:1632-1748` |
| 静态工厂 `create/open/continueRecent/inMemory/forkFrom/findById` | `core/session-manager.ts:1755-1900` |
| CLI flag 解析 | `cli/args.ts:100-120, 300-380` |
| 会话解析与分派 `createSessionManager` / `resolveSessionPath` | `main.ts:243-448` |
| cwd 缺失检测与文案 | `core/session-cwd.ts` |
| 运行时热切换 `switchSession/newSession/fork/importFromJsonl` | `core/agent-session-runtime.ts:130-400` |
| model/thinking/messages 恢复 | `core/sdk.ts:210-270, 410-460` |
| 工具装载恢复 `_restoreToolsFromTranscript` | `core/agent-session.ts:1810-1826` |
| 每请求重投影 `_installAgentRequestProjection` | `core/agent-session.ts:788-840` |
| 选择器 TUI | `cli/session-picker.ts`、`modes/interactive/components/session-selector.ts` |
| `/resume` 处理与 UI 重放 | `modes/interactive/interactive-mode.ts:3337, 5726-5805, 4222-4240` |
| 官方文档 | `docs/sessions.md`、`docs/session-format.md`、`docs/compaction.md` |
