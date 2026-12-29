# Pi Roam 原理与实现机制

> 分析对象：`@earendil-works/pi-roam` v1.12.0（`pi/apps/roam/`），其底层为 `@earendil-works/chord` 与 `@earendil-works/pi-durable`（`pi/packages/`）。
> 代码规模：`apps/roam/src` + `apps/roam/plugins` 约 64 万行 TypeScript/TSX。
> 本文只讲**原理与实现机制**：系统由哪些进程构成、如何通信、插件如何装载与热更新、数据与权限如何流动。不复述产品用法。

---

## 目录

- [1. 一句话概览](#1-一句话概览)
- [2. 分层模型：Roam / Chord / Durable](#2-分层模型roam--chord--durable)
- [3. 进程拓扑与生命周期](#3-进程拓扑与生命周期)
- [4. 通信通道](#4-通信通道)
- [5. 插件系统：facet、registry 与三宿主](#5-插件系统facetregistry-与三宿主)
- [6. 插件生命周期与 apply/rollout 流程](#6-插件生命周期与-applyrollout-流程)
- [7. Things 层：thing / kind / workspace / role / tick](#7-things-层thing--kind--workspace--role--tick)
- [8. 会话与 Agent 运行时](#8-会话与-agent-运行时)
- [9. 页面层（web facet）](#9-页面层web-facet)
- [10. 关键常量速查](#10-关键常量速查)
- [11. 源码索引](#11-源码索引)
- [12. 设计要点与取舍](#12-设计要点与取舍)

---

## 1. 一句话概览

Pi Roam 是**「一个人的操作系统」**：每个人在自己的机器上跑一个 Pi（Pi Roam 的一个实例），Pi 是一台**本地的多进程服务器**，浏览器、手机、桌面 App 通过它进入；服务器之上，一个会话（session）对应一个**独立的 worker 进程**，里面跑着一个 agent。

它的实现上最关键的三件事：

1. **一切皆插件**：服务器、worker、页面三个"宿主（host）"上跑的代码，除了极小的 base（`src/`），全部是插件。插件通过 *facet*（一种宿主相关的声明模块）在三个宿主上同时存在；插件之间不直接调用，只通过 *registry*（扩展点）和 *object*（对象契约）互相连接。
2. **热更新而非重启**：改一个插件的代码 → `pi-roam apply` → 服务器、运行中的 worker、页面三者依次滚动更新（rollout）；每个插件**独立成败**，失败者保留旧代码。只有 base（`src/`）的改动才需要重启。
3. **数据即世界**：Things 层（`src/things/`）是共享数据模型——"地方（place）"持有"东西（thing）"，角色（role）与权限档位（tick）决定谁能做什么。世界（World）是这层数据的内存镜像，所有权限判断都从它出发。

---

## 2. 分层模型：Roam / Chord / Durable

```mermaid
graph TB
    subgraph L3["Pi Roam — apps/roam（产品层）"]
        BASE["base / src<br/>服务器·worker·CLI·插件装载·apply"]
        THINGS["things 层 / src/things<br/>place·thing·role·tick·World"]
        PLUG["44 个内置插件 / plugins/<br/>sessions·harness·coding·things·radius …"]
    end

    subgraph L2["Chord — packages/chord（对象内核）"]
        HOST["host / link / principal"]
        OBJ["object · contract · reference · ctx"]
        TBL["store · table · cached table · live query · list"]
        REG["registry · facet · plugin runtime · reload"]
    end

    subgraph L1["Durable — packages/durable（agent 运行时）"]
        CONV["Conversation · Entry · Submission"]
        TASK["Task 状态机 · Harness"]
        EXT["Extension · Tool · Hook · Code Mode"]
    end

    subgraph L0["底座"]
        AI["pi-ai — 模型与 provider"]
        ENV["pi-env — 机器与 daemon"]
        CM["pi-codemode — 脚本沙箱"]
    end

    BASE --> L2
    THINGS --> L2
    PLUG --> L2
    PLUG --> L1
    L1 --> L2
    L1 --> AI
    L2 --> ENV
    L1 --> CM
```

**三层的分工非常干净**：

| 层 | 解决什么 | 关键概念 |
| --- | --- | --- |
| **Chord** | 分布式的"对象与状态"内核 | host（进程/标签页/DO）、link（连接）、principal（谁在调用）、object（契约实例）、reference（引用）、document、table、live query、list、registry、facet、plugin runtime（装载与热更） |
| **Durable** | 可持久化、可中断恢复的 agent 运行时 | Conversation（会话记录）、Entry（不可变记录）、Task（状态机）、Submission（提交）、Extension（工具/钩子/提示词段）、Code Mode |
| **Pi Roam** | 产品语义与多宿主编排 | place/thing/kind/role/tick（Things 层）、session/agent（会话层）、插件的三 facet 分发、apply/rollout、CLI 与页面 |

**它们如何咬合**：

- Chord 提供"一个进程里的一堆对象 + 跨进程引用"，Pi Roam 在其上定义 `PiRoamPrincipal`（`src/app.ts:13`）：

  ```ts
  export const PiRoamPrincipal = union([
    obj({ kind: lit("person"), person: PersonId, name: str(), signIn: opt(SignInId) }),
    obj({ kind: lit("worker"), session: SessionId }),
    obj({ kind: lit("server") }),
  ]);
  ```

  一个 principal 是**"你是谁"，永远不是"你能做什么"**——后者是 Things 层的权限数据。

- Durable 提供 agent 运行时，Pi Roam 在**会话 worker 进程内**用它（`plugins/harness/runtime.ts`）。**服务器进程里没有 Durable**：服务器只是转述与路由。

- Pi Roam 的插件在三个宿主上跑，同一份源码被**分别打包**（esbuild），各自对着该宿主的 host packages 编译（`src/app.ts:38` 的 `KINDS`）：

  ```ts
  export const KINDS = {
    server: { platform: "node",   hostPackages: ["/v1", "/v1/server"] },
    worker: { platform: "node",   hostPackages: ["/v1", "/v1/worker"] },
    web:    { platform: "browser", hostPackages: ["/v1", "/v1/web", "/v1/web/kit", "react", "react-dom", "elanor-react", "marked", …] },
  } as const;
  ```

  这条设计解决了两个真问题：worker facet **不可能**把 Chord 的 HTTP 栈拖进来（server 专属）；web facet **不可能**自带第二份 React（第二份 React 有自己的 context，Elanor 的组件包在它里面会找不到根）。

### 2.1 Chord：对象内核

Chord 的十条规定里，与 Pi Roam 最相关的几条（`packages/chord/docs/design.md:20`）：

1. **不重启就 reload**。插件的新代码在运行的应用里接管：宿主继续跑，数据、打开的连接、能存活的工作都尽量存活。reload 是**显式**的（一个按钮或一条命令），**绝不在保存时自动触发**。
2. **所有权**。每样东西有**恰好一个**拥有它的对象——最小到它所属的那一层。拥有者持有数据，在自己的方法里强制自己的规则，提供别人需要的操作。**没有人越过它**。
3. **工厂只声明，Chord 负责激活**。工厂是同步的，只声明；Chord 做激活。工厂拿到的句柄在对象的整个生命期都有效。
4. **native 只在对象里**。OS 级的值由拥有它的对象打开与关闭，只通过那个拥有者的方法、状态或 registry 条目到达别的插件。
5. **错误长得像断线**。没有 request-id 框架；消费者处理一次失败的调用，就像处理一条掉掉的链路。引用会自己重新 hold。
6. **永远是 tagged union**。状态、结果、结局都由 `kind` 区分；每个状态只带自己的字段。
7. **可移植的内核**。一个宿主是"逻辑身份 + 一个世代"；facet 可以预先 import；值是 JSON 加字节，与传输无关。**Node 优先**，Cloudflare Durable Objects 之类留在可能性里。
8. **context 在最后**。参数是必需参数，然后是 context，然后是可选参数。

**核心概念表**（Chord design §2）：

| 概念 | 是什么 |
| --- | --- |
| **host** | 一个参与者（一个进程、一个标签页、一个 DO）：逻辑身份 + 世代 |
| **link** | 两个宿主之间的连接 |
| **host kind / address** | 可寻址宿主的类型化描述 / 这种宿主的一个（`Session({id})`） |
| **facet** | 一个插件对一种宿主的声明：它服务的类型、它的贡献；**自身无状态无行为** |
| **object type** | 一个契约：名字、params（是哪个实例）、宿主地址、成员、版本 |
| **object** | 每个 (type, params, principal key) 一个实例；`local` 是每个 (type, params) 一个 |
| **principal** | 谁在调用；由链路盖戳，由应用定型 |
| **reference** | `get` 返回的东西；让对象活着；被 await 时是活的、已 hydrate |
| **event member** | 对象发出的一个 JSON 值（`self.events`）；发给绑在它上面的引用，**发完即弃** |
| **document** | 一个对象拥有的、有名字的 JSON 值，在事务里写 |
| **derive** | 从 watchable 算出来的值 |
| **named query** | 一个 store 以名字提供的查询，参数 schema 在契约里（`queries`，`self.queries`） |
| **live query** | 由 commit 保持最新的行：所有者自己的窗口（`self.query`），或任何对象在 store 宿主上读的命名查询（`self.liveQuery`） |
| **list** | 屏幕加载更多的行：命名查询或有序成员，从顺序的一端起 |
| **cached table** | 一张表的行由 commit 步骤存在内存里，按声明的索引归档，同步读（`self.cache`） |
| **step check** | 一个事务声明的函数，在它的 commit 步骤里对缓存跑；抛了就拒绝这次 commit |
| **admission** | 一个远端类型或一条路由的、**在构造或启动之前**的决定：一个有类型的值，或一次拒绝 |
| **native** | 用 `self.open` 打开的 OS 级值；只在对象里 |
| **routine** | 对象的常驻行为：`self.on(source, fn)`、`self.onLive(fn)` |
| **job** | 一次调用启动的、活得比它久的活：意图、运行、完成 |
| **registry** | 所有者的扩展点：每个贡献者一份贡献，由所有者组合 |
| **shared store** | 一个 `local` 对象，在 per-principal 的 `remote` 视图后面持有共享数据 |
| **ctx** | 每次调用：取消、principal、调用域内的引用 |
| **revision** | （服务器世代，序号）：一个宿主运行的完整代码集 |

**Chord 的宿主形状**（design §3）——这正好是 Pi Roam 的进程拓扑：

```text
client client client      浏览器、TUI：不可寻址
   └──────┼──────┘
        server            恰好一个，可寻址
   ┌──────┼──────┐
worker worker worker      按类型化地址寻址，按需启动
```

- **client**：只服务 `local` 类型（不可寻址）；没有 principal 或没有地址的宿主拒绝服务远端类型；client 调 server 时，principal 由 client 的认证盖戳；
- **server**：恰好一个，可寻址，由自己的声明定 principal；
- **worker**：多个，可寻址，principal 由**父进程盖戳**，由应用按需启动。

**client 只能通过 server 到达 worker，worker 之间也只能通过 server**。这正是 Pi Roam 的路由形态。

### 2.2 Durable：agent 运行时

Durable 的核心概念（`packages/durable/README.md:92`）：

- **Harness**：一个打开的存储 + 在它上面跑 agent 的机器。所有变更走**一条原子提交线**，**没提交的东西不展示**。
- **Conversation**：一段转录。`root()` 首次使用时创建根 conversation；还可以创建更多并 fork。
- **Entry**：一条**不可变**的转录记录：`pi.user` / `pi.assistant` / `pi.tool-result` / `pi.system` / `pi.reset`，或你自己的 kind。**模型看到的是最近一次 reset 之后的 entries**。
- **Commit**：一次原子写。`conversation.commit((tx) => …)` 可以把追加 entries、编辑 documents、创建 tasks **一起**做——要么全存，要么全不存。
- **Document**：存在转录旁边的、有类型的 JSON 状态，在 commit 里改。内置的有：每 conversation 的 agent 选择（`pi.agent`）、面向 provider 的会话身份（`pi.provider`）、进行中的生成与工具（`pi.live`）、排队的提交（`pi.inbox`）、花费（`pi.usage`）。
- **Task**：一个**持久的状态机**，每一步存一个检查点，所以重启后的进程从最后一个继续。每个 task 有归属：它的 conversation，或另一个 task。Harness 把回答作为内置 task 跑：`pi.generation` 调模型并拥有它工具调用的 `pi.tool` tasks，等它们，把 run 交给下一次 generation。
- **Submission**：交给 conversation 的东西，或是用户输入或是一条要写的 entry，可以等待它。
- **Turn 与 run**：turn 是一次模型响应及其工具调用；run 是从一个输入到它最终答案的所有 turn。**conversation 在有 run 进行时是 busy 的**。
- **Extension**：一组命名的工具、系统提示词段、钩子、包装器与 tasks。
- **Registry**：这个进程安装的 extensions。**它可以在 Harness 运行时改变**；新的工作用新的状态。
- **Agent**：一个 conversation 用什么跑：模型、思考级别、选中的 extensions、工具、指令、工作目录。**按 conversation 存为 `pi.agent` 里的名字，每次使用时对 registry 解析**。

Durable 的核心规则（`packages/durable/docs/spec.md:31`）：

> A Session atomically commits immutable entries, full task records, and Chord-tracked documents. Only committed state is observable. A commit marked deferred may be observed before it is stored.

Durable 与 Chord **对齐**（Chord design §1.10）：在解决同一个问题的地方（commits、lines、loads、storage errors、watches）用**同一套规则与机制**。

---

## 3. 进程拓扑与生命周期

### 3.1 总图

```mermaid
graph TB
    subgraph M["本机（POSIX / Windows）"]
        CLI["`pi-roam` 命令<br/>src/bin.ts"]
        SUP["supervisor 进程<br/>src/supervisor.ts<br/>detached"]
        SRV["server 进程<br/>src/server.ts<br/>host = Server()"]
        W1["session worker<br/>session A<br/>host = Session({A})"]
        W2["session worker<br/>session B<br/>host = Session({B})"]
        CM1["code-mode 线程<br/>QuickJS VM"]
    end

    BROWSER["浏览器页面<br/>Chord client host"]

    CLI <-->|"`<data>/server.sock`<br/>JSON 逐行<br/>（Windows: 命名管道 + HMAC 证明）"| SRV
    CLI <-->|"`<data>/supervisor.sock`"| SUP
    SUP -->|"spawn + IPC<br/>`{kind:'listening'}`"| SRV
    SRV -->|"IPC link (ipcLink)<br/>`{piRoam: …}` 控制消息"| W1
    SRV -->|"IPC link"| W2
    W1 -->|"worker 线程<br/>QuickJS 沙箱"| CM1
    BROWSER <-->|"WebSocket `ws://host:port/chord`<br/>Chord 二进制线路协议<br/>子协议 `pi-roam` / `pi.token.<token>`"| SRV
```

四类进程、三种传输：

| 进程 | 代码 | 与对端的传输 |
| --- | --- | --- |
| supervisor | `src/supervisor.ts` | `supervisor.sock`（JSON 行） |
| server | `src/bin.ts:540` 的 `serve()` → `src/server.ts` | `server.sock`（JSON 行）+ HTTP/WS（TCP 端口）+ 到 worker 的 IPC |
| session worker | `plugins/runner/worker-process.ts` fork `src/worker.ts` | 到 server 的 IPC link |
| CLI | `src/bin.ts` | 只用 Unix socket / 命名管道 |

**关键设计：CLI 从不直接说 HTTP。** 它通过 socket 问 server 的 `status`，从 `ServerStatus.port` 得知端口（`src/local-socket.ts:69`）。socket 同时是**锁**：先监听临时名，再在 Chord 的 `processLock` 守卫下 `rename` 就位（`src/local-socket.ts:558`），所以两个竞争者不可能同时获胜，路径也永远不会"没有 socket"。

### 3.2 server 的启动顺序

`startServer()`（`src/server.ts:327`）——每一步都通过 socket 的 `status.step` 向 CLI 汇报：

1. `openPiDirs` → `homeFolder` → **`takeSocket(server.sock)`**（先拿 socket，它是锁；被别人持有则直接拒绝启动，`src/server.ts:351`）
2. `takeStaged`（恢复暂存的数据）、`refusePreResetData`
3. 插件根集合 `rootSetOf(...)` + `resolve`（不信任的目录会拒绝启动）
4. `SourcesBase`（插件来源：npm / git / 文件夹）
5. `PluginSelection`（插件开关的裁决）+ `requiredPlugins`（必需插件）
6. `openPrivateStore(<data>/server/store.sqlite)`
7. `createHost<PiRoamPrincipal>({ address: Server(), principal: SERVER, principalKey: callerKey, store })`
8. `createHttp(host, { listen, links: { path: "/chord" } })` —— WebSocket 升级点在这里
9. `ObservedPlugins(createPlugins({ roots, select, api, kinds: KINDS, codeCache, … }))`
10. `webSurface(...)` —— 页面 surface 与静态资源
11. `host.route(Session, { authorize, admit: admitRoute, resolve })` —— **到 worker 的路由**
12. `Applying`（apply 路径的三个 step）
13. `plugins.scripts("server")` → `plugins.load(host, { kind: "server", core, modules: SERVER_MODULES })` —— **装载插件**
14. `await http.listening()` → `answering.status = { kind: "running", port, … }`

关闭顺序与启动相反，最后才释放 socket（`src/server.ts:365`）。

### 3.3 supervisor 的职责

supervisor **不管 worker**，只做四件事（`src/supervisor.ts`）：

1. 每个数据目录**保证恰好一个 server 进程活着**（`supervisor.sock` 由它持有，所以两个启动之间没有 server 时 `pi-roam stop` 也找得到它）；
2. **串行化重启**：server 以退出码 `RESTART_EXIT = 75` 退出 = "请立刻重启我"（用于 server 自己请求重启）；
3. **崩溃后带退避重启**：1s 起，连续崩溃翻倍，上限 30s；跑满 60s 视为"稳定过"，退避重置；
4. **记录启动失败**（`start.json`），供 `pi-roam status` 与 agent 说明。

"启动前就死掉"的启动（例如端口被占）：若本 supervisor 尚未成功服务过一次 → 直接以子进程退出码结束，不无限重试；若曾服务过 → 按 1/2/4/8/16 秒重试 5 次后放弃。

### 3.4 会话 worker 的生命周期

一个 session **同时最多一个 worker**（`plugins/runner/local-runner.ts` 的 `WorkerQueue` 串行化 `tail`）。

```mermaid
sequenceDiagram
    autonumber
    participant S as server (Chord host)
    participant R as LocalRunner
    participant P as worker 进程

    R->>P: fork(src/worker.ts)，detached 自成进程组<br/>stdio=[ignore,inherit,inherit,ipc]
    P->>P: delete NODE_COMPILE_CACHE
    P->>P: ipcLink(process) → TellingLink
    S->>P: {kind:"start", session, dir, lock, idleMs, codeCache, scripts, excluded, contracts}
    P->>P: contracts 不匹配 → {kind:"outdated"} → exit(0)
    P->>P: privateDirectory(dir)
    P->>P: processLock("pi-roam-session:{dir}")  ← 前一个 worker 先收尾
    P->>S: {kind:"locked"}
    P->>P: openPrivateStore({dir}/store.sqlite)
    P->>P: createHost(Session({session}), principal=worker(session))
    P->>S: host.connect(parent, {principal: SERVER, trusted: true})
    P->>P: plugins.load(host, {kind:"worker", core, scripts, modules: WORKER_MODULES})
    P->>P: flushCompileCache()  ← 下一个 worker 启动即热
    P->>S: {kind:"ready", report, runs}
    Note over S,P: 之后：{kind:"reload"} / {kind:"excluded"} / {kind:"shutdown"}
```

**退出有三种，语义完全不同**（`plugins/runner/worker-process.ts:270`）：

- **clean**：被要求停的（runner 发 `shutdown`，或 server 关闭链路）→ 优雅关闭 host 再关 store，退出 0；
- **lost**：运行中的 worker 退出 0 且不是被要求的 → 链路丢失（server 心跳 30s 或 worker 心跳 5min 触发）→ **不算崩溃**，session 下次直接再 fork 一个；
- **crash**：非零退出 → **失败该 session**，退避自愈（1s 起翻倍，10 分钟封顶；1 小时内连续失败才继续翻倍）。

一分钟内第二次 lost link 也算失败（`RECOVERY_MS = 60_000`）。

**worker 空闲自停**：`idleMs`（默认 5 分钟）内既无引用、又无调用、又无 job、且 `WorkerBusy` 计数为 0 → worker 自行关闭并退出（`closed`）。有 agent 在跑时 harness 会贡献 busy 计数，所以不会误停。

---

## 4. 通信通道

### 4.1 四条通道对照

| 通道 | 端点 | 协议 | 用途 |
| --- | --- | --- | --- |
| CLI ↔ server | `<data>/server.sock`（Windows: `\\.\pipe\pi-roam-<sha256>`） | 一行一个 JSON | `status` / `command`（stop、apply、config、plugin-*…） |
| CLI ↔ supervisor | `<data>/supervisor.sock` | 一行一个 JSON | `status` / `stop` / `hand-over` |
| server ↔ worker | fork 出来的 IPC channel | `{piRoam: …}` 信封 | `start` / `reload` / `excluded` / `shutdown` ←→ `outdated`/`locked`/`ready`/`reloaded`/`reload_failed`/`ending`/`closed` |
| 页面 ↔ server | `ws://host:port/chord` | Chord 二进制线路协议（帧：`hold`/`release`/`call`/`abort`/`bound`/`state`/`event`…） | 引用、调用、跟随成员 |

**CLI 请求/应答形状**（`src/local-socket.ts:61`）：

```ts
export type ServerRequest =
  | { readonly kind: "status" }
  | { readonly kind: "command"; readonly name: string; readonly args?: JsonValue };

export type ServerStatus =
  | { readonly kind: "starting"; readonly pid: number; readonly workers: readonly number[]; readonly step?: string }
  | { readonly kind: "running";  readonly pid: number; readonly workers: readonly number[];
      readonly port: number; readonly host: ListenHost; readonly publicHosts: readonly string[];
      readonly version: string; readonly build: string | null; readonly startedAt: EpochMs;
      readonly applying: { readonly on: string; readonly since: EpochMs } | null;
      readonly failedStarts: readonly FailedStart[]; readonly failing: readonly string[] };
```

**Windows 的身份证明**：命名管道的名字本身不证明持有者就是这个 Pi 的。管道持有者会在 socket 旁写一个 0600 的 key 文件；客户端先发 16 字节 nonce，持有者回 `HMAC-SHA256(key, "pi-roam-channel-v1\0" + nonce)`，客户端用 `timingSafeEqual` 比对。**证明不了就不发请求**，答案为 `unproven`。

### 4.2 页面怎么到达某个 session worker

```mermaid
sequenceDiagram
    autonumber
    participant PG as 页面 (Chord client host)
    participant SV as server
    participant AD as admitRoute
    participant RR as RouteRecovery
    participant RN as LocalRunner
    participant WK as worker (Session)

    PG->>SV: WebSocket 升级 /chord<br/>子协议 pi-roam, pi.token.<token>
    SV->>SV: 校验 token → principal = person{…}
    SV->>SV: signInLinks.record(signIn, closeLink)<br/>（撤销 sign-in 即可关掉这条链路）
    PG->>SV: hold Session({session}) 上的对象
    SV->>AD: 路由准入
    AD->>AD: server 永远放行；<br/>别的 session 的 worker 拒绝；<br/>person 看 SessionAccess
    AD-->>SV: 允许 / 拒绝
    SV->>RR: resolve(address)
    RR->>RN: start(address)
    RN->>WK: fork + {kind:"start"}
    WK-->>RN: {kind:"ready"}
    RN-->>SV: {link, refused()}
    SV-->>PG: 链路就绪，转发 hold/call
```

要点：

- **没有负载均衡**。路由是**按地址**的：`Session({ session })` 一个地址对应一个 worker、一个 session 同一时刻只有一个 worker。
- 准入由 `admitRoute`（`src/server.ts:1290`）决定；worker 内部再由 `admitBySessionAccess`（`src/api/v1/worker/admit-by-session-access.ts`）按 `SessionAccess` 的 Read/Send/Stop 判断具体 person。
- `RouteRecovery`（`src/route-recovery.ts`）负责把"重试/恢复"意图挂在一个尚未 settle 的启动上。

### 4.3 页面如何拿实时数据

页面是一个 Chord **client host**（client 不可寻址，只服务 `local` 类型）。它 `hold` 一个远端对象的引用，并**跟随它读到的成员**：

- `useHeld(Type, params, read)`（`src/api/v1/web/held.ts`）——每个 contract + params 在页面上只有一个引用，被所有插件的所有组件共享；
- 首次应答带上被跟随的成员；此后 host 侧成员变化就推送过来；
- 结果是一个 tagged union：`loading` / `unavailable`（被拒、撤销、gone）/ `failed` / `ready`（带快照）。**重连本身不改变对象身份**，所以重连后 UI 不会重建。

转录（transcript）另外走一层：`plugins/transcript/live-store.ts` 把 Durable 的 `pi.live` / `pi.inbox` 切成"片（slice）"，**只有对象变了的片**才标记变化——一次流式 token 只重渲染正在流式输出的那段，不会重建整棵树。

---

## 5. 插件系统：facet、registry 与三宿主

### 5.1 插件长什么样

一个插件 = **一个目录**：

```
plugins/sessions/
├── plugin.json      # 清单：name / version / title / description / icon / requires / default
├── plugin.ts        # 名字制造者：export const sessionsPlugin = plugin("pi.sessions")
├── contract.ts      # 契约：本插件对"每个宿主"的 API（纯数据）
├── contract.server.ts / contract.worker.ts / contract.web.ts
├── own.ts           # 只给本插件自己的 facet 共享的名字（不发布给别人）
├── messages.ts      # 本插件的文案目录
├── store.ts         # store 对象：表、命名查询、写
├── server.ts        # ← facet 文件，名字即宿主种类
├── worker.ts        # ← facet 文件
├── web.tsx          # ← facet 文件
├── README.md        # 必须：一行 `# 标题` + 一段说明
└── test/            # 一个源文件一个测试文件
```

**清单的 schema**（`src/api/v1/shared/plugin-manifest.ts:10`）：

```ts
export const PluginManifest = obj({
  name: PluginName,                       // 品牌化的字符串
  version: str(),
  title: str(),
  description: str(),
  icon: union([str(), nul()]),            // Pi Roam 图标集里的名字（约 95 个 Material 名）
  requires: arr(PluginName),
  default: oneOf("on", "off"),
});

export const MANIFEST_BOUNDS = {
  file: 16_384,          // 清单（与制造者）文件上限 16 KiB
  name: pluginNameMax(), // 128
  title: 200,
  description: 600,
  version: 256,
} as const;
```

读取规则（`src/plugin-manifest.ts:25`）：

- **先判名字**，即使别的字段被拒绝也要把名字答出来（`ManifestRead.refused` 保留 `name`），好让 selection 先用名字规则裁决；
- 名字是**点分的 kebab-case**，每段以字母开头，≤128 字符，不能是 `pi`，不能以 `mcp` 开头；
- `version` 在**随发行版附带的插件之外是必填**；Pi Roam 自带的插件用 Pi Roam 的版本号，写了会警告；
- `icon` 未知 → **警告并回落到默认图标**，不拒绝；
- `requires` 里不能有重复；`default` 缺省是 `"on"`；**未知字段只警告**。

**制造者 `plugin("<name>")`**（`src/api/v1/shared/plugin.ts:244`）返回一个 `Plugin<P>`，它的每个方法都造出 `<插件名>.<短名>`：

```ts
export const markdownDocumentsPlugin = plugin("pi.markdown-documents");
```

方法包括 `id` `thing` `thingValue` `text` `workspace` `request` `interface` `local` `remote` `table` `job` `document` `registry` `columns` `hostKind` `messages` `mark` `preference` `selection` `view` `app` `modalRoute` `kindName` `role` `route` `entry`。其中 `route(path)` → `/x/<插件名>/<path>`（插件的 HTTP 路由都在 `/x/` 下）。

**制造者的名字是"静态读"出来的**：`pluginTsName(text)`（`src/plugin-manifest.ts:186`）对 `plugin.ts` 做词法分析（注释丢弃，字符串与模板各算一个 token），要求**恰好一个** `export const <标识符> = plugin("<名字>")`，且**没有别的 `plugin(` 调用**；读不出来就"弃权"（注释未闭合、字符串未闭合、字符串里有 `plugin(…)`、模板带插值、正则或除法歧义）。制造者的名字必须等于清单的名字，否则该目录被拒。

### 5.2 一个仓库如何变成一个或多个插件

插件根目录下放的是**仓库（repository）**；仓库的 `package.json` 的 `chord.plugins` 列出它的插件：

| 布局 | 仓库 | Chord 给它的名字 |
| --- | --- | --- |
| A | 一个插件，平铺：`acme-polls/{package.json, plugin.ts, server.ts, web.tsx}` | `acme-polls` |
| B | 一个插件在 `src/` 里：`acme-polls/src/{plugin.ts, server.ts, web.tsx}` | `acme-polls` |
| C | 多个：`acme-suite/{polls/server.ts, stats/server.ts}`，`chord.plugins: ["polls","stats"]` | `acme-suite/polls`、`acme-suite/stats` |
| D | 多个在 `src/` 里：`chord.plugins: ["src/*", "!src/shared"]` | `acme-suite/src/polls` … |
| E | npm workspaces：`chord.plugins: ["packages/*"]` | `acme-tools/packages/lint` … |
| F | Pi Roam 的内置：`plugins/package.json` = `{ "chord": { "plugins": ["*"] } }` | `sessions`、`things`、`sign-in` … |

Pi Roam 自己就是布局 F：一个仓库，每个子目录一个插件，**每个插件没有自己的 `package.json`**。

**契约的可见性**（这是插件边界的关键规则）：

- `contract.ts` = 对**每个宿主**的 API（kind、interface、token、共享 schema），纯数据；
- `contract.<facet>.ts` = 只给那个 facet 用的部分；
- `own.ts` / `own.<facet>.ts` = **只给本插件自己的 facet 共享**的名字，不发布；别的内置插件 import 它会被边界测试拒绝；
- facet 文件 import `contract.ts`，但**绝不 re-export 它**（边界测试专门查这一条）。

**身份规则**（`docs/plugins.md:169`）：*插件 import 的一切都是它自己的副本*，host packages 除外。一个内置插件的 contract、一个相对路径 import、一个打包进来的包——在每个 importer 里都是**第二个模块实例**，冻结在它构建的那一刻；改它会重建每个 importer。插件之间只通过 base 提供的机制共享身份：component token（`useComponent`）、registry、命名的 React context，以及**按名字与版本绑定、绝不按对象绑定**的契约。

### 5.3 facet 是什么

Chord 的 **facet** 是"一个插件在一种宿主上的声明模块"（Chord design §16）：

```ts
export default defineFacet((host, self) => {
  host.serve(WorkerRuntime, { compose: () => runtime });          // 服务一个契约
  self.contribute(ServerCommands, { name: "stop", run: async () => { /* … */ } });  // 往注册表里放一份贡献
  contribute(host, controlPlugin.id("stop"), (self) => { /* 一个宿主生命周期的对象 */ });
});
```

facet 里**只允许声明**，不允许有状态和行为：`host.serve`、`self.contribute`、`host.references`、`host.principalKey`；**不许**有 native、document、routine、job。所有运行时行为都在**对象**里做。这是 Chord 的核心纪律：**工厂只声明，Chord 负责激活**。

### 5.4 registry：插件之间唯一的连接方式

> 「Between plugins only: object types and registries. No natives across plugins except through registry entries.」——Chord design §16

registry 是**所有者的扩展点**：每个贡献者最多贡献一个值，所有者用一个 `compose` 函数把它们组合成一个值。

```ts
export const Http = defineRegistry<HttpContribution, Router>("chord.http", { version: 2 });
host.serve(Http, { compose: (table, { report }) => buildRouter(table, report) });
self.contribute(Http, { routes: { … } });
const router = self.registry(Http);
```

Pi Roam 自己的 registry（`serverCoreFacet`，`src/server.ts:1174`）：

| Registry | 组合方式 | 含义 |
| --- | --- | --- |
| `ServerRuntime` | 直接给值 | 进程级运行参数（数据目录、缓存目录、worker 脚本、路由句柄…） |
| `WorkerRunners` | 首个贡献者胜，第二个报冲突 | **唯一的 runner**（谁负责起 worker） |
| `WorkerRunnerWraps` | 按插件名排序的列表 | 包在 runner 外面的装饰器 |
| `WorkerRefusals` | 表合并 | 明确拒绝启动 worker 的 session 与原因 |
| `LinkOpened` | 组合成钩子 | 每条被接受的 `/chord` 链路的回调 |
| `PageHeadScripts` | 组合成一段内联脚本 | 页面 `<head>` 里的脚本 |
| `ServerCommands` | 按名字首个胜 | CLI 通过 socket 调的插件命令 |

worker 侧则更小：`WorkerRuntime`（进程值）、`WorkerBusy`（busy 计数之和）。

**组合顺序按插件名排，不按加载顺序**（Chord design §17）——为了在每个宿主、每次 reload 后都完全确定，且顺序本身**无意义**；有意义的顺序由所有者的 `compose` 决定。

### 5.5 同一插件如何同时存在于三个宿主

```mermaid
graph LR
    PL["插件目录<br/>plugins/sessions/"]

    PL --> F1["server.ts<br/>服务端：提供对象、注册命令"]
    PL --> F2["worker.ts<br/>worker 侧：agent 的运行时"]
    PL --> F3["web.tsx<br/>页面：React 视图"]

    F1 --> S["server 进程<br/>plugins.load(kind:'server')"]
    F2 --> W["每个 worker 进程<br/>scripts 随 start 消息下发<br/>plugins.load(kind:'worker')"]
    F3 --> B["浏览器<br/>web surface 发布脚本<br/>页面 load(kind:'web')"]

    S -.->|"IPC: {kind:'reload', scripts}"| W
```

要点：

- **每个宿主单独打包**（esbuild），对着该宿主的 host packages 编译，**不可能**互相拖入依赖；
- **模块实例是每个进程一份**：`SERVER_MODULES`（`src/server.ts:1142`）与 `WORKER_MODULES`（`src/worker.ts:308`）把本进程的实例注入插件，插件 import 的 `@earendil-works/pi-roam/v1` 解析到的是**这个进程的那一份**，不是打包进去的副本；
- 但**插件的 contract（`/v1/<plugin>`）不同**：每个 import 者打包自己的一份，所以改一个 contract 是它 import 者的 reload，而不是重启。

### 5.6 谁有资格跑起来：裁决的五步

"admission" 在 Pi Roam 里有**两个不同的意思**，必须分开说：

- **(a) 进入运行集（插件级闸门）**：一个插件在每次 discovery 后被允许加载，当且仅当
  1. 它的目录裁决是 `chosen`（清单合法、名字唯一且不保留、制造者匹配）；
  2. **设备策略**不拒绝它（`admitsSource`，`src/plugin-policy.ts:128`：`allowSources` 的模式，或文件夹来源时的 `ownFolder`）；
  3. 它的**开关**选中它（required，或 free 且 on）；
  4. 它不在"必需插件"的失败集里（缺/被拒/被 deny 的必需插件会拒绝整个 discovery → 启动失败）。

- **(b) Chord 的 admission（逐调用者闸门）**：Chord 在对象的工厂之前决定某个 principal 拿到它、以及拿到**哪个档位**（`packages/chord/src/host/admission.ts`；Pi Roam 的 `admitThing`，`src/things/admission.ts`）。一件 thing 的"答案"就是调用方的 tick 集合。

**裁决的固定五步**（`src/selection-hook.ts:123`，`SelectionHook.select`）：

1. **清单规则**（`src/plugin-selection.ts:266`）：单文件 → "一个插件需要一个含 plugin.json 的目录"；无 plugin.json；清单读不了；**保留名**（`pi`/`earendil`，随发行版附带的之外）；Pi 自己的副本遮蔽共享副本；**另一个目录也声称的名字**（**两个都被拒**——没人能悄悄占一个名字）；制造者指向别的插件；其他任何坏字段。否则 `chosen`。
2. **插件来源的裁决**（`src/source-admission.ts:36`）：owner 的某个来源若被设备策略不许 → 以策略的理由拒绝；别的根目录下的顶层文件夹若与某个来源的链接同名 → 拒绝（"这个名字留给插件来源"）。
3. **必需集**（`src/required-plugins.ts:104`）。
4. **定向 apply 捕获的身份**：被 hold 或被 claim 的目标现在拒绝该 discovery。
5. **开关**（`src/plugin-switches.ts:99`）。

裁决结果是一个 tagged union（`src/api/v1/shared/plugin-state.ts:197`）：

```ts
export const PluginVerdict = union([
  obj({ kind: lit("chosen") }),
  obj({ kind: lit("shadowed"), by: ShadowedBy }),
  obj({ kind: lit("refused"), reason: str() }),
]);
```

**被拒或被遮蔽的目录会被列出，但永远不在任何宿主上被构建或加载**；一个之前跑过的被拒目录会显示 "refused · still running"，直到一次 Apply 把它撤掉。

### 5.7 必需插件、开关、依赖与冲突

**六个 base 必需的插件**（`src/required-plugins.ts:27`）：

| 插件 | 缺了会怎样 |
| --- | --- |
| `pi.sign-in` | 认证每条链路、做 owner 链接 |
| `pi.chrome` | 填上页面的根、画 Plugins 页 |
| `pi.things` | 画 base 的页面组件 |
| `pi.host-bridge` | 在 App 的窗口里露出页面 |
| `pi.control` | 提供 owner 的插件状态、apply、restart、stop |
| `pi.runner` | 起每个 session 的 worker |

完整的必需集 = base 的 + 设备策略的 `required` + **每个 admin 来源的所有插件** + 测试自己的插件 + 它们 `requires` 的传递闭包。必需插件**加载失败**会**阻止启动**："<名字> failed to start, and Pi can't run without it"。

**开关**（`src/plugin-switches.ts:112`），按顺序取第一个来源：

1. `required` → 永远开；
2. `locked`（锁定）：设备策略的 `deny` → 关；base 的常开列表 → 开；Pi 的 `pi.json` 的 `plugins.off` / `plugins.on` → 关/开；
3. 应用的开关（selection store）；
4. 清单的 `default`。

```ts
export const PluginSwitch = union([
  obj({ kind: lit("required"), why: RequiredWhy }),
  obj({ kind: lit("free"),     on: bool(), from: oneOf("app","default") }),
  obj({ kind: lit("locked"),   on: bool(), by: SwitchLock }),
]);
```

base 的常开列表只有一个：`pi.backup`（"backups need it"）——备份没有开关但必须开着，否则没人裁剪 store 的 outbox。

**关掉一个插件 = 在任何宿主上都不构建、不加载，且不需要重启**。别的插件依赖它不是你的错：你手里它的东西等 `not_served`，你贡献给它的 registry 的东西没人读。

**`requires` 是"软"的，永远不阻止加载**。它只塑造开关的提示：

- **打开**一个插件时，**提议**打开它的 requirements；
- **关掉**一个插件时，**提议**关掉依赖它的插件。

两趟遍历都是传递的、环与自环安全的。跟不上的插件（required、被锁、被拒、缺失）是**终止性阻碍**，带出从该插件出发的链；否则只是多一个 `also` 提议。

**冲突的处理**：

| 冲突 | 后果 |
| --- | --- |
| 两个目录声称同一个名字 | **两个都被拒**——没人能悄悄占一个名字 |
| Pi 自己的副本遮蔽共享副本 | 共享的那个是 `shadowed`（列出，但不是问题） |
| 保留名（`pi`/`earendil`） | 拒绝，并建议改名（如 `acme.<末段>`） |
| registry 里两个贡献同名 | Chord 的 "served twice" 或 registry 的重复报告 |

**设备策略**（`src/plugin-policy.ts:62`）：

```ts
export type PluginPolicy = {
  readonly ownFolder:    { on: boolean; origin: ConfigSource | undefined };
  readonly sources:      { specs: readonly AdminSource[]; origin: ConfigSource | undefined };
  readonly allowSources: { patterns: readonly CompiledPattern[]; origin: ConfigSource } | undefined;
  readonly required: PolicyNames;
  readonly deny:     PolicyNames;
};
```

`allowSources` 存在时，**只由模式说话**；不存在时，除文件夹来源（受 `ownFolder` 管）外都准入。`required` / `deny` 是插件名列表，连同设它们的文件一起记着；同时出现在 required 与 deny 里、或同时是 base 必需的，都作为策略问题被拒。

### 5.8 一个插件能注册什么

| 注册什么 | 怎么做 | 例子 |
| --- | --- | --- |
| 一个 kind 的服务端 | `thingServer(host, Kind, {implement, making, made, deleted, values, texts, accepts, policy})` | `plugins/markdown-documents/server.ts` |
| 一个 workspace kind | `workspaceServer(host, Project, {making})` | `plugins/coding/server.ts` |
| 一个 kind 的页面注册 | `thingPage(self, Kind, {title, icon, views, settings, make, face, configuration})` | `plugins/tools/web.tsx` |
| 一个 interface | `thingInterface(host, Face, {restrict})` | `plugins/environments/server.ts`（`Machine`） |
| 一张表 | `plugin.table("versions", {version, columns, key, indexes})` → Chord 的 `defineTable` | `plugins/html-widgets/store.ts` |
| 一个 store | `plugin.local("store", …)` + `host.serve(Store, factory)`；base 的 helper `self.table` / `self.queries` / `self.tx` | 同上 |
| 命名查询与列表 | `self.queries(table, {map, reads}, {ofWidget: (args) => query(…)})` | 同上 |
| 一个 registry 贡献 | `host.serve(Registry, {compose})`（提供）或 `self.contribute(Registry, value)` | `src/web/page-facet.ts:36` |
| 一个 component token | `useComponent(token)`；`Components` registry | `src/api/v1/web/component-tokens.ts:57` |
| 一条 HTTP 路由 | 贡献给 Chord 的 `Http` registry，键是 `"<METHOD> <path>"` | `plugins/sign-in/providers.ts` |
| 给 agent 的工具 | `switchedTools(self, Kind, tools, namespace)` + `thingHarness(self, Kind, parts)` | `plugins/harness/tool-switches-worker.ts:87` |
| 文案 | `plugin.messages(catalog)`；命名空间就是插件名，键是名字，绝不是英文 | `plugins/markdown-documents/messages.ts` |
| 一个页面 slot | `pageSlot`（跨插件 reload 保留状态） | `src/api/v1/web/page-slot.ts` |
| 一个命名的 React context | `namedContext(name, fallback)` | `src/api/v1/web/named.ts:22` |
| 一个偏好 | `plugin.preference(short, {version, schema, default, migrate})` | `plugins/preferences/` |

---

## 6. 插件生命周期与 apply/rollout 流程

### 6.1 从源码到运行

```mermaid
flowchart TD
    A["插件目录<br/>roots: shipped / installed / owner / sources"] --> B["发现 discovery<br/>Chord: 找 plugin.json + facet 文件"]
    B --> C["裁决 selection<br/>SelectionHook.select<br/>· 插件开关 on/off<br/>· pi.json 的 plugins.off/on<br/>· 设备策略 deny<br/>· requiredPlugins"]
    C -->|拒绝| X["不入列，报告原因"]
    C -->|允许| D["构建 build<br/>esbuild → PluginScript<br/>（按 kind 分别打包）"]
    D -->|构建失败| Y["failed: 保留旧代码 / 新插件不入列"]
    D -->|成功| E["应用 apply<br/>Applying.apply<br/>三步：server → workers → web"]
    E --> F["装载 load<br/>plugins.load(host, {kind, core, scripts, modules})"]
    F --> G["运行中：facet 服务契约，registry 组合，job/routine 生效"]

    G -->|插件文件变了| D
    G -->|base(src/) 变了| R["需要重启<br/>apply 只报告 restartNeeded"]
```

**发现（discovery）**：Chord 扫描插件根目录，识别 `plugin.json` 与 facet 文件。根目录（`src/root-set.ts:131`，按发现顺序）：

1. **shipped** —— 随发行版附带的 `apps/roam/plugins`（`origin: "earendil"`，必需）；
2. **admin 的仓库目录**（`origin: "installed"`，必需）；
3. **来源根** `<data>/plugin-sources`（`origin: "per_plugin"`，非必需）——每个插件的来源由它的链接决定；
4. **测试自己的根**（`origin: "yours"`，必需）；
5. **owner 的两个插件目录**：Pi 自己的 `~/.config/pi/server/<name>/plugins/`，以及家族目录 `~/.config/pi/plugins/`（`layer: "own" | "shared"`，非必需）。**Pi 自己的副本遮蔽共享的**。

**来源（source）与副本（copy）是两回事**（`src/files.ts:82`）：

```ts
export function sourceDirs(dataDir: string): { sources: string; copies: string } {
  return { sources: join(dataDir, "plugin-sources"), copies: join(dataDir, "plugin-copies") };
}
```

| | **source（来源）** | **copy（副本）** |
| --- | --- | --- |
| 是什么 | 一份**请求**：`npm:<名>[@版本]`、`git:<host>/<路径>[@ref]`、一个 git URL、或一个文件夹 | 请求**解析出来的、被拥有的目录** |
| 类型 | `SourceSpec` = `{kind:"npm",name,want}` \| `{kind:"git",transport,host,path,want}` \| `{kind:"dir",path}` | `Artifact`（解析到的确切物：npm 名+版本、git url+ref+commit、或文件夹路径） |
| 键 | `sourceKey(spec)` = `npm:<名>` / `git:<host>/<路径>` / `dir:<路径>` | 副本的 id（UUIDv7）+ 它的 `copy.json` |
| 文件夹来源 | **没有副本**——它的目录**就地使用**，Pi Roam 永不碰它 | — |

所以：**来源是请求，副本是它被拥有的物化结果**。Pi Roam 只删自己拥有的东西：来源根里一个保留名的链接、副本目录里一个含 `.pi-roam-copy` 标记的文件夹。

一个副本目录的结构（`src/plugin-sources/disk.ts:14`）：

```
<copies>/<uuid>/
├── .pi-roam-copy     标记：这是 Pi Roam 的
├── package/          取回来的仓库
└── copy.json         最后写；没有它 = 副本不完整（取到一半）
```

**取插件的流程**（`src/plugin-sources/staging.ts`）：先**不运行其中任何东西**地取进一个自有副本 → 取完才让发现去读它（walk 只接受常规文件与文件夹，有上限）→ 再原子发布链接（POSIX：临时链接再 `rename`；Windows：junction 只在启动时替换）。

**裁决（selection）**：`SelectionHook.select`（`src/server.ts:553`）在每次 discovery 后裁决哪些插件入列。依据三处：
- 应用的插件开关（selection store）；
- `pi.json` 的 `plugins.off` / `plugins.on`（停机时生效）；
- 设备策略的 deny；
- `requiredPlugins`（必需插件缺失 → 拒绝启动）。

**构建（build）**：每个 kind 单独 esbuild 打包，产物是 `PluginScript`。构建失败 → 该插件进 `failed`，**旧代码保留**（若是新增插件则不入列）。

### 6.2 apply：三步 rollout

```mermaid
flowchart TD
    CLI["`pi-roam apply` / 插件页 / agent 的 apply 工具"] --> S["Applying.apply（串行，每次到 settle）"]
    S --> P0["prepare：reader.reconcile + checkPluginRoots"]
    P0 --> P1["acceptInstalls（仅完整 apply）"]
    P1 --> CMP["比较 base 文件的代码<br/>→ restartNeeded"]
    CMP --> ST1

    subgraph ST1["step 1 — server"]
        A1["plugins.step('server', host)<br/>host.reload(facets)"]
        A1 --> A1b["staging：每个新 setup 进暂存表<br/>每个受影响对象用新工厂预演"]
        A1b --> A1c["commit：一个批次，原子切换"]
        A1c --> A1d["fate：每个对象取命运"]
    end

    ST1 --> ST2
    subgraph ST2["step 2 — workers"]
        B1["runner.reload：把新 scripts 发给每个运行中的 worker"]
        B1 --> B2["IPC {kind:'reload', scripts}"]
        B2 --> B3["worker: runtime.reload(host, scripts)<br/>答 {kind:'reloaded'|'reload_failed'|'ending'}"]
    end

    ST2 --> ST3
    subgraph ST3["step 3 — web"]
        C1["web.step('web')：发布页面的插件脚本"]
        C1 --> C2["守卫：base 变了 → PAGE_BASE_CHANGED，不发布"]
    end

    ST3 --> REC["写 ApplyRecord<br/>seq / appliedAt / steps / restartNeeded / comparison"]
```

**apply 的记录**（`ApplyRecords`，`src/apply-records.ts`）持久化在 `<data>/server/last-apply.json`，**比请求者活得久**：请求者的中止只在 rollout 第一步开始前有效，之后 rollout 用服务器自己的 context 跑到底并被记录（`src/applying.ts:1`）。记录的 `seq` 按 rollout 顺序递增，所以"第 N 次 apply"的编号在重启后继续。

记录的内容（`ApplyRecord`，`src/api/v1/shared/plugin-state.ts:96`）：

| 字段 | 含义 |
| --- | --- |
| `seq` | 编号，按 rollout 顺序递增，跨重启继续 |
| `appliedAt` | 时刻 |
| `steps` | 每个宿主的结果：reload 了什么、停了什么、失败了什么 |
| `unreported` | **构建失败但没有任何宿主报告过的**那些插件 |
| `stopped` | 这次 apply 停掉的插件 |
| `restartNeeded` | base 文件的比较结果（就是"要不要重启"） |
| `comparison` | base 的比较详情 |
| `scope` / `installs` | 定向 apply 的范围；这次被接受的安装 |

### 6.3 reload 的语义（Chord design §21）

reload **不是全有全无**，而是**逐插件**：

1. **load**：新 bundle 求值；某个插件求值失败 → 保留它已加载的 facet；
2. **staging**：每个新 setup 进暂存表（不动活的）；每个受影响对象用**新工厂 + 当前 params/principal** 预演，记录它会声明什么、检查重复声明、版本冲突等；
3. **commit**：**一个批次**，宿主原子切到新代码；被移除的插件的 registry provider 撤下，被 reload 的替换；
4. **after**：每个对象取命运。

对象的命运（fate）：

| 对象状态 | 命运 |
| --- | --- |
| 类型被移除 | **ended**：native 关闭、内存中的 document 丢弃、持久化的保留 |
| failed / parked / activating / 等待退避 | **retried**：用新代码重试 |
| live | **restarted**：旧实例继续服务旧工作直到排空，新实例接管 |
| 重启后继任者找不到依赖 | **parked**：报告原因，依赖到位后激活 |

**闭包规则（closure rule）**：一个被改动的插件，如果它记录的请求因为"它需要的那个插件被保留了旧代码"而绑定不上，**它自己也保留旧代码**。这样"消费者和提供者一起改、提供者坏了"的组合仍然跑在旧代码上，而不是半新半旧。

**每个插件的失败是独立的**：一个插件的 reload 失败 → 保留它的旧代码，staging 去掉它重跑，其他插件照常生效。报告里 `failed: [{ plugin, error }]`。

**永不半途拒绝**：commit 之后的每一步都逐项隔离（每个对象的 fate 各自 catch），失败只报 `reload_step_failed`，不会让整次 reload 半途而废。

### 6.4 什么能热更、什么必须重启

| 改了什么 | 结果 |
| --- | --- |
| 插件的源文件 | **热更**：server、运行中的 worker、页面三者依次 rollout。运行中的调用跑完旧代码；数据表不动 |
| 插件 `package.json`（依赖变了） | apply 先"接受安装"（npm install 后从 `node_modules` 重建）；顶层列出的 `chord.external` 包需要**重启** |
| base（`src/`、Chord 本体） | **需要重启**：apply 不动它，只报告改了哪些文件。页面的 step 直接失败并报 `PAGE_BASE_CHANGED = "base code changed: restart first"` |
| 发行版 | 附带的插件被安装（不 watch），不比较 base |

页面的 step 还有一个守卫：若页面的 base 读到的文件是"重启后会加载的新版本"，该 step **失败自己的宿主并不发布任何东西**——因为对着新版 `/v1` 构建的插件脚本，跑在旧 base 的页面里会失败。

### 6.5 热替换的世代

apply 在页面、服务器、worker 都跑着的时候换掉一个插件的 facet。旧的世代在**没有任何东西再到达它**之后被回收；**同一时刻最多"当前世代"与"上一个世代"活着**（`docs/plugins.md:713`）。

失败是**按宿主记的**（`src/plugin-failures.ts`）：`{kind:"server"}` / `{kind:"web"}` / `{kind:"session", session}`，每个宿主一份"现在在这儿失败的插件"。页面的那份有**两个来源**：构建失败，和 owner 的页面**报告回来**的加载失败（`pageFailed`）。列表只在**变化时**才发布。

### 6.6 重启的三条路（一条代码路径）

1. **`pi-roam restart`**：先做启动检查（checkout 的 lockfile、构建产物不比源码旧、设备策略），再向 **supervisor** 发 `{kind:"hand-over", helper}`，supervisor 拉起一个**脱离的 helper 进程**，helper 停掉旧 server、启动新 server。新 server 沿用旧的监听参数（从 supervisor 记着的命令行里解析出来）。
2. **server 代码自己请求**：server 以退出码 `RESTART_EXIT = 75` 退出，supervisor **立刻**重启它。
3. **插件页 / agent 工具**：调用 `ServerRuntime.restart()`，落到第 2 条。

---

## 7. Things 层：thing / kind / workspace / role / tick

Things 层（`src/things/`，203 个文件，约 5.2 万行）是 Pi Roam 的**共享数据模型**，也是权限模型的所在。

### 7.1 概念

| 概念 | 含义 |
| --- | --- |
| **place（地方）** | 树上的一个位置：最上面是 Global，往下是各种 workspace，再往下是 session。**地方持有东西** |
| **workspace** | 一种有特定种类的 place（如"项目"）。workspace 本身**不是 thing**，它有自己的 tick |
| **thing（东西）** | 某个 kind 的一件东西：文档、指令、SSH 主机、模型 provider 的登录……有名字、有内容、活在某个地方 |
| **kind（种类）** | 东西的种类，由插件声明（`defineThing`，`src/things/kind.ts:577`）。一个 kind 声明它的**成员**和**tick** |
| **role（角色）** | 人 / 群 / agent 在一个地方或一件东西上的角色 |
| **tick（权限档位）** | 某个 kind 定义的权限单位（Read / Write / Use …），**从某个 role 往上给** |
| **rung（梯级）** | 角色的固定四档：`viewer < participant < editor < admin`（外加 `none` 表示移除） |
| **elevation（提升）** | 一方在某地临时是 Admin（agent 的提权），有期限 |

**thing 到底是什么**：things store 的 `things` 表里的一行，加上它的 place、它的 role 行、它的 kind。表有 `things` `workspaces` `places` `records` `roles` `elevations` `elevationEnds` `switches` `marks` `kindForms` `archiveClock` `home` 和人群相关的表（`src/things/tables.ts`）。**store 是这些表的唯一写者**。

一个 workspace 是一个特殊的 thing：它持有别的 thing。所有 workspace 通过**一个契约** `Workspace`（params `{ workspace }`）持有。

**kind 是纯数据声明**：

```ts
export type KindInfo = {
  name, contract, for, atLeast, here, roles, table,
  make, placeAtLeast, override, appliesOnlyBelow,
  input, seed, interface, summary, versions
};                                                        // src/things/kind.ts:109
```

`defineThing` 通过 Chord 的 `remote(name, { version, params: THING_PARAMS, hostAddress: () => Server(), admission: ThingAdmission, state, methods, events, ticks })` 造出契约。`THING_PARAMS = { workspace, thing }`——**每个 thing 对象都按 (workspace, thing) 寻址**。

Chord 不知道的声明策略在装载时检查（`src/things/declaration.ts:34` 的 `checkTicks`）：每个 tick 要有 label；tick 名不含 `/`；**没有 tick 给 `name`**；一个 tick 只能给出它覆盖的受众的 tick。

### 7.2 tick：一种"权限档位"

一个 tick 是命名的能力（"read" "write" "configure" "spawn"），它的声明是：

- `for`：`"people" | "agents" | "all"`；
- `atLeast`：最低的、拥有它的 rung；
- `here`：`true` 表示这个 rung 是**在打开它的那一层地方读的、不封顶**；
- `gives`：这个 tick 顺带给出的成员与 tick。

`plugins/markdown-documents/contract.ts:133` 是最好的例子：

```ts
export const DocumentKind = markdownDocumentsPlugin.thing("document", {
  version: 1,
  make: { atLeast: editor },
  state: { ...DocumentText.state },
  methods: { edit, send, readText, writeText, ...DocumentText.methods },
  events: { ...DocumentText.events },
  ticks: {
    read:  { label: …, gives: ["readText", "send", …],        atLeast: viewer },
    write: { label: …, gives: ["read", "writeText", "edit", …], atLeast: participant },
  },
  input: obj({ markdown: opt(DocumentMarkdown) }),
});
```

**这一层强制的不变式**：*能编辑的 tick 必须给出能读的那个*——没人能写一份自己看不见的文档。

### 7.3 授予模型：place + role，而不是所有权

**workspace 持有东西，靠的是 place + role，不是所有权**：

- thing 的 **place** 是一条 workspace id 的路径；workspace 的 children 是归在它下面的东西（`src/things/tree.ts`、`filed-below.ts`）；
- 一个 party（人或 agent）在某个 place 上有一行 **role 行**（`RoleRow`，由 `src/things/role-rows.ts` 写），给出一个 rung 或一个插件 role；
- 从 rung + kind 的 rung 表，调用方拿到这件东西的 **tick 集合**。**这就是全部的授予模型**。

所以"持有" = *调用方在这件东西的 place（或其上方某个 place）有角色，且该角色的 rung 够到调用方想要的 tick*。

**rung 表**（`src/things/rung-table.ts:46` 的 `rungTableOf`）把 kind 声明的 tick 折叠成：

```ts
type RungTable = { rungs, roles, here };
```

- `rungs`：每个 rung × 每个受众，有哪些 tick；
- `roles`：每个插件 role 的 rung 与它带的 tick；
- `here`：`here: true` 的 tick。

`rungTableOf` 会**闭包这张表**：一个 tick 若 *gives* 另一个 tick，就把后者传播到所有拥有前者的 rung（`checkParties`、`checkClosed`）。

### 7.4 三条规则

`src/things/rules.ts`——"无状态的访问规则"：

- **规则 (a)** `accessHere(above, own, kinds)`（`:85`）：一个 workspace 在它的 place 上**有什么可用**：switch（它自己的 override kind、"quiet" kind）、seed，以及从上面继承下来的 kind。
- **规则 (b)** `ticksOfRole(table, role, audience)`（`:134`）与 `ticksThrough(table, role, through, audience)`（`:144`）：一个角色的 tick，以及一个角色*穿过*下方某个地方得到的 tick（加上那个地方的 `here` tick）。
- **规则 (c)** `src/things/thing-rung.ts:42` 的 `thingRole({home, thingNone}, opened)`：**一件东西对某个调用方的角色**。`homeWalkOf`（`:18`）走那条 place 路径；`thingSideOf`（`:32`）在"home 角色"和"没有角色"之间选；`thingRole` 把穿过下方地方得到的角色**封顶到 `participant`**，再取它与 home 角色的较高者。这就是"从上方来的东西"的规则：**通过下方的 place 打开一件东西，那条路最多给 Participant**。

`thingAnswerOf`（`rules.ts:158`）造出 **Answer**——"这个调用方能对这件东西做什么"的线上形状：

```ts
// src/things/contract.server.ts:373
{ kind, version, ticks, depth, name, implements, above?, makes? }
```

`ticks` 是**已经通过 `gives` 展开过的**扁平 tick 名集合，加上这些 tick 给出的成员。`depth` 是答案来自那条路径的深度。

> **铁律**：永远不要手工展开一个 answer。只有两种形式——`granted`（集合）和 `answer`（同样的 tick 作为数据）。

### 7.5 访问规则：一个规则集，两个读者

`src/things/access-rules.ts`（997 行）：

```ts
export class AccessRules implements Asks {           // :241
  who(caller): Who                                    // :279
  roleAt(who, workspace): RoleAnswer                  // :326
  answer(workspace, thing, caller): Answer | undefined  // :428
  available(workspace, thing): ThingHere | undefined     // :440
  ownRole(workspace, own, who): RoleAnswer | undefined   // :560
  walkOf(workspace): WalkStep[] | undefined             // :597
}
```

- `Who` = `{ key, entries, server, parties, audience }`——调用方的身份：它的人、它的 agent（一个 session 的 worker）、它的群，以及它是不是 server。
- `roleAt` 从东西的 place **向上**走 role 行：**路上第一个有该 party 的行赢**；一个没有行的私有 place 递归到父级。
- `answer` 把规则 (a)（`available`）、规则 (b)（穿过该地方的 tick）与规则 (c)（`thingRole`）组合成 Answer。

模块级 helper：`computeAccess`（`:930`）、`stepAccess`（`:946`）、`stepRoles`（`:965`）——后两个在**某一步自己的快照**上建立访问规则，这就是写如何自我检查（见下）。

### 7.6 两次准入

Things 层有**两个不同的准入**：

**(a) 读侧准入：谁到底能不能持有这件东西**

`src/things/admission.ts:61` 的 `admitThing(contract)`——"每个 kind 唯一的准入"。每个 kind 的对象都用它服务（`src/things/thing-server.ts:207`）：

```ts
serve(Kind.contract, factory, { admit: admitThing(Kind.contract), accepts: … });
```

- **server** 分支：全部 tick，只要东西的行与它的 holder 行还在（server 是受信代码，它直接读行）；
- 其他调用方：World 给出的 **Gives 答案**（`givesOf`）——调用方在那个 workspace 上的 tick 集合；
- `admissible(answer, contract)`（`:135`）裁决三种结果：`DENIED`（"things: nothing given here"）、`CATCHING_UP`（**World 还没对这个调用方答过——读者要等，而不是被告知"没有"**）、或允许；
- `allow({granted, caller})` 给工厂一个 `granted: ReadonlySet<GrantedName<C>>`——tick、这些 tick 给出的 tick，以及它们给出的成员（Chord 的那一个集合）。

> **没有存在性预言机**：一件被拒的东西的方法就是不存在；`name` 是**实时读**的，所以改名不会重新准入任何人。

**(b) 写侧准入：权限与结构**

见 7.7。

### 7.7 写路径：权限如何被强制

```mermaid
flowchart TD
    CALL["调用方：person / worker / server<br/>（principal → callerKey）"] --> OBJ["thing 对象（已在 serve 时准入）<br/>granted 集合已在手上"]
    OBJ --> TX["store.write(fn, ctx, guarded(...))<br/>→ writeIn(gated) → writeOnce"]
    TX --> CHK{"tx.check(read => …)"}
    CHK --> PERM["① permission：调用方的权限<br/>stepAccess / stepRoles<br/>读这一步自己的快照"]
    PERM -->|拒绝| REF["抛 forbidden<br/>调用方学不到目标是什么"]
    PERM -->|允许| STRUCT["② structure：这次写的结构对不对"]
    STRUCT -->|不合法| REF2["抛 invalid / forbidden"]
    STRUCT -->|合法| BODY["写的主体：只 stage，不拒绝"]
    BODY --> EFF["同一 commit 内必须落地的效果<br/>cleanup.settle · lifecycle.retireIn ·<br/>removal.removeIn · personsRemoved.removedIn"]
    EFF --> COMMIT["commit"]
    COMMIT --> PUB["world.apply(commit)：<br/>丢掉失效的 memo、重算 answers、<br/>问并通知 views 与 lists"]
    PUB --> LIFE["commit 后：archivedChanged、pendingRun.cut"]
    PUB --> ANS["写返回"]
```

三个关键点：

1. **权限先判，结构后判**。被权限拒绝的调用方**学不到任何关于目标的信息**（不泄漏"这个 thing 存不存在"）。
2. **判断发生在 commit step 里**（`tx.check`），而且读的是**这一步自己的快照**（`readsOf(this.#c, read)` + `stepAccess`/`stepRoles`）。于是**权限判定与它守卫的写是"commit 时刻的一个决定"**——在判定与写之间，东西不能变。
3. **写的主体只 stage，不拒绝**——拒绝集中在 check 里，保证"要么整写生效，要么完全不生效"。

store 的写路径（`src/things/store.ts`）：

- `write`（`:718`）→ `gated`（`:707`，**恢复进行中时拒绝一切写**）→ `writeIn`（`:768`，`OWNERS_CHANGED` 时重试）→ `writeOnce`（`:783`）：
  1. `checks.put(tx, checked)`——把判定**装进事务**，不是在事务之前；
  2. 跑主体；
  3. 同一 commit 内必须落地的效果；
  4. commit 之后：`archivedChanged` `archivedRemoved` `pendingRun.cut` `pendingRun.removed`。

`Checks.put` 的形状（`src/things/checks.ts:98`）：

```ts
tx.check((read) => {
  const asks = this.#rulesOf(read);
  if (permission && !permission.allowed(asks)) throw permission.refusal();
  structure?.(asks);
});
```

### 7.8 World：内存里的世界

World（`src/things/world.ts`，2929 行）是 things store 的**表在内存中的镜像**（Chord 的 cached tables，`caches.ts`）加上算在上面的规则与跟随它们的视图。

**它替代了手工的访问索引**：不手工加载/遗忘任何东西，不在 commit 后重读；一次写什么都不用手工说，**缓存的变更流**告诉你哪些行变了。

**它做什么**：

| 方法 | 作用 |
| --- | --- |
| `attach(at, caller, observer)`（`:603`） | 读侧：在某 workspace 上挂一个读者，算出它的答案（`Gives`）并流给观察者。`admitThing` 读的就是它 |
| `answerNow(workspace, thing, caller)`（`:1069`） | 一次性答案，不挂载 |
| `attachView` / `attachChildren` / `attachOnPath` / `attachLine` / `attachActivity` / `attachKindPulse` / `attachMovePulse` / `attachArchived` / `attachGroup` / `attachList` / `attachValue` | 各种视图的挂载 |
| `held()`（`:1109`） | 当前挂着的���（记忆化的 workspace、视图、计算列表、被观察的 workspace、询问者的 presence 路径） |
| `close()`（`:1138`） | 全部卸载 |
| **`apply(commit)`**（`:1205`） | **每次 commit 的对账** |

**`apply(commit)` 的对账过程**——store 订阅它（`src/things/store.ts:569`）：

```ts
self.subscribeCommit((commit) => world?.apply(commit));
```

所以 World 在**commit 的发布之内**对账：一次 commit 的帧先于描述它们的答案被发布。`apply` 读 `commit.changes(...)`（workspaces / things / places / elevations / roles / switches / invites / groups / persons / groupMembers），填一份 `Pending` 记录，然后依次：

- `#askGives(pending)`（`:1383`）——重答变更 workspace 及其下方的视图、变更的人的视图、role 行所在 party 的视图；
- `#askLists`（`:1411`）——整表地问，或**按 key 打补丁**；
- `#askRolePlaces` / `#askWatched` / `#askTargetNames`，然后 `views.apply(...)`。

World 自己在 `WORLD_APPLY` 直方图里计时；计数器（`world-attaches` `world-asks` `world-computes` `world-makes` `world-lists` `world-patches` `world-apply`）是这一层的延迟仪器。

**记忆化**：`#memos` `#memoKids` `#roles` `#rolesOf` `#rolesAt` `#holds` `#views` `#viewsAt` `#viewsOf` `#viewsByParty` `#lists` `#watches` `#paths` `#infos` `#archived` `#pickers` `#rolePlaces` `#targetNames` `#pulses` `#expiries`。

**一次 commit 只跟一次**，而且是在 commit 的发布之内：memo 丢弃、视图被问并被通知，**都发生在这次 commit 里，在写返回之前**。所以调用方的下一次准入看到的就是最新状态。

### 7.9 列表：两种

`src/things/lists.ts`——每行的形状是统一的：

```ts
export const ThingListRow = obj({ thing, kind, implements, name, view, from, level, hidden,
                                  available, letIn, fixed, kept, blocked, shares, ticks, places });  // :78
export type RowAccess = { private, count, elevated };                                              // :118
```

- **整表**（things、管理列表、人群、picker）：每个 (list, workspace, caller, filter) 一个对象，每一行都在里面；
- **分页表**（agent picker、一个 Selection、归档列表）：每个**屏幕**一个对象，屏幕保留一个窗口并要下一页。

页大小 `PAGE = 50`（`src/things/list-objects.ts:117`）。

服务端每个列表对象**为某个调用方服务，并对那个调用方准入**。整表用 Chord 的 list 读（**不带页大小**）读一个*源对象*的有序成员——源是 `ThingRows` `ShareRows` `LinkRows` `PickerRows` `AgentRows` `ManagedRows` `ArchivedRows` `PiLinkRows`——**全程跟着 World 走（经 `AccessHandles`）**。所以一行只对 World 准入的调用方产生。

**实时路径**：World 算出行，每次 commit 发出**拼接（splice）**或**按 key 的补丁**；页面通过 `src/things/lists-page.ts` 订阅（每个列表对象一个 hook：`useSelection` `useLocate` `useTargetNames` `useWorkspace`）。

一个 hold 的答案有四种：**loading**、**unavailable**（不在那里；picker 会说"那里没有 Share"）、**failed**（hold 被拒，用它自己的话）、**ready** 带它的行。

### 7.10 缓存表

`src/things/caches.ts`——store 的表在内存中，带索引：

- `LIVE = { archivedAt: NOT_ARCHIVED }`、`FACTS`、`RUNS`；
- `THINGS`（索引 `byKind`）、`WORKSPACES`（索引 `children` `childrenOf` `under` `underOf` `attentive`；有序 `recent`）、`PLACES`（`here` `ofKind`）、`ROLES`（`here` `byParty` `bySource`）、`ELEVATIONS`、`INVITES`、`SWITCHES`、`MARKS`、`PERSONS`。

World **只读这些缓存**，store 是底层表的唯一写者。这就是"不要从别的插件读 things store"是铁律的原因——你会读到陈旧或未写的状态。

---

## 8. 会话与 Agent 运行时

### 8.1 session 是什么

一个 **session 是一个 workspace kind**（`plugins/sessions/contract.ts`）：

```ts
export const SessionWorkspace = sessionsPlugin.workspace("session", {
  leaf: true, agent: true, make: { atLeast: editor },
  input: obj({ shared, model, location, opensWith, nameFromFirstMessage }),
  summary: SessionSummary,
});
```

- `leaf: true`——session 之下没有 workspace；
- `agent: true`——它可以持有 agent；
- `make: { atLeast: editor }`——一个地方的 Editor 可以在那里建 session。

**agent 是一个 thing kind**（`AgentKind`），它的 tick 表就是整个 agent 权限模型：

| tick | for | gives | atLeast |
| --- | --- | --- | --- |
| `read` | all | — | viewer |
| `send` | people | read | participant |
| `stop` | people | read | participant |
| `configure` | all | read, setModel, moveLocation, setCompaction, setMain | editor |
| `archive` | all | read, archiveAgent | participant |
| `spawn` | agents | read, addAgent, setTools | editor |

注意 `spawn` 的 `for` 是 **agents**——只有 agent 能加 agent；`send`/`stop` 的 `for` 是 **people**——只有人能对它说话或叫停。

**建一个 session 一定同时建恰好一个 agent**（`plugins/sessions/session.ts` 的 `making`）：

```ts
things: [{ kind: AgentKind, name: "Agent", input: { model, location, standIn }, fixed: true }]
```

`fixed: true` 表示 workspace 的 make 与 agent 的 make **在同一个 commit 里**发生。

### 8.2 Durable 在哪里跑

**Durable 只在 session worker 进程内跑**，在 harness 插件的 worker facet 里（`plugins/harness/runtime.ts:110` 的 `harnessRuntime`）：

- `READY_MS = 10_000`——一次 submit 等 holding 第一个值的最长时间；
- `open(runtime, sources, opening)` 依次造出：code mode 扩展、`ConversationSettings`、Durable 的存储（`StoreStorage.open(runtime.store, STORAGE_OWNER, context)`）、`Harness.open(storage, { models, identity, registry, settings, env, conversationCreated, onWake, onReport })`、`own`（harness 自己的扩展，前后两段）、`AgentParts`、`AppliedHolding`，最后 `await durable.root(context)`；
- `own.before` = `[codemode, SENDERS]`，`own.after` = `[REPLIES, createFitImagesExtension(runtime.images)]`（`runtime.ts:519`）——**harness 自己的扩展在插件的之前与之后**。

`harness` 对象暴露 `durable` `closing` `deadline` `active` `objects` `location` `locations` `env` `ready` `submit`。`submit` 的 deadline 是 `epochPlus(epochNow(), READY_MS)`，它做 mentions 展开、图片适配、构造 `inputDraft(author, text, placed, entry, chat)`，然后 `target.submit({ ...draft, requestId, whenBusy })`。

**服务器进程里没有 Durable**。它只是把 Durable 的类型 re-export 给插件（`src/api/v1/server.ts:100`）。

### 8.3 一次对话的内部结构

```mermaid
flowchart TD
    IN["用户输入 submit(input)"] --> E1["Entry: pi.user"]
    E1 --> G1["Task: pi.generation"]
    G1 --> E2["Entry: pi.system（提示词或工具变了才有）"]
    E2 --> E3["Entry: pi.assistant（带工具调用）"]
    E3 --> T["Task: pi.tool × n<br/>（归 generation 所有，generation 等它们）"]
    T --> E4["Entry: pi.tool-result × n"]
    E4 --> G2["Task: pi.generation"]
    G2 --> E5["Entry: pi.assistant（最终答案）"]
    E5 --> DONE["submission 完成"]
```

Durable 的核心不变量：**Session 原子地提交「不可变 entry、完整 task 记录、Chord 跟踪的 document」三者，只有被 commit 的状态才可被观测**。所有流式输出、partial 工具结果、生成进度，都是这条 commit 线之后的投影。

**Things 层从不写这些行，它只投影它们**：

- **session workspace 行**带着 `busy` `run` `answeredAt` `wakeAt`——页面与 start pass 读的状态；
- **报告路径**：worker 的 `onReport` 经 `OwnAgent.report`（`plugins/sessions/own-agent.ts`）到服务器，调 `store.report({ session, incarnation: ctx.incarnation, report })`。**incarnation 来自 context，绝不来自报告本身**——调用方不能冒充一个世代。

### 8.4 报告围栏（report fence）

`plugins/sessions/store.ts:886`：

```ts
export function fence(row, incarnation, report, current): "apply" | "sendWhole" | "behind" | "stale" {
  if (!current) return "stale";
  if (row.incarnation !== incarnation) return report.kind === "whole" ? "apply" : "sendWhole";
  if (report.seq <= row.seq) return "behind";
  return report.kind === "whole" || report.seq === row.seq + 1 ? "apply" : "sendWhole";
}
```

| 结果 | 含义 |
| --- | --- |
| `apply` | 这是下一条：把它应用到行上 |
| `sendWhole` | 不能作为增量应用（序号有缺口，或新世代来了个部分报告）：服务器必须把整个对话发过去 |
| `behind` | 比行上已有的还旧：丢掉 |
| `stale` | worker 没了（`current` 为假）：拒绝 |

围栏是**两级的**：先在行上做一个便宜的决定，然后**在 commit 内部再查一次**：

```ts
tx.check(() => { if (!current()) throw new StaleReport(); });
```

所以一个在决定与提交之间被换掉的 worker **无法污染这一行**。

### 8.5 转录：纯函数 + 活的尾巴

`plugins/transcript/rows.ts`（886 行）——**无 I/O**，从 Durable 的 items 到显示行的纯函数。

- `Row`（`:82`）的种类：`edge` `gap` `user` `answer` `activity` `call` `step` `thought` `results` `nested` `entry` `marker` `failed`；
- `RunState = "settled" | "going" | "answered"`（`:150`）；`TailRow`（`:153`）：`working` `streaming` `queued` `handed` `compacting` `run-failed` `live-nested`；
- `committedRows(items, cache, calls, standalone, placement, detail)`（`:266`）——**一遍**扫 items 找出结果与已发生的调用，**再一遍**出行。它发出 `edge` 行（之前还有历史吗）、`gap` 行、`user` 行、compaction 与 reset/handoff 的 `marker` 行、插件 entry 的 `entry` 行；
- `tailRows(slices, committed, last, standalone, detail, previous)`（`:692`）——底部的**活**行：run 的 `working` 行、`streaming` 的答案（**按它提交后的答案的键**，这样列表保持高度）、排队的输入、进行中的 compaction、失败的 run、活的嵌套工具调用；
- `withRunHeads(rows, cache)`（`:769`）在 agent 的每段 run 上加一个头。

**live store**（`plugins/transcript/live-store.ts`）是页面看到的"现在正在做什么"：

```ts
export type LiveSlices = { answer, busy, failure, compactions, queued, slots, nested };
export type SliceKey = keyof LiveSlices | "slot:<id>" | "nested:<id>";
export class LiveStore { set(docs); get(key); subscribe(key, listener); settle(); }
```

`LiveStore.set(docs)` 读 `docs["pi.live"]` 与 `docs["pi.inbox"]`，标脏切片，并安排**下一动画帧**的一次 flush。数组没变的 slot 不再走一遍；flush 只把**变了**的切片发给它的订阅者。

> **关键性质**：已提交的历史来自 Durable 的 entries（分页，有 gap）；**活的尾巴**来自 `pi.live`/`pi.inbox`；`tailRows` 把两者合成一个列表，**保持绘制相同的行是同一个对象**（`sameTail`）——所以一次流式 token 只重渲染正在流式输出的那段。

### 8.6 harness：agent 运行时怎么被组装

`plugins/harness/` 是 agent 运行时的**组合层**：决定 agent 里有哪些 **part**（插件的贡献）、这些 part 贡献哪些**工具**、**提示词**怎么拼、以及一个 part 什么时候必须**刷新**（"again-when"）。

**一个 part 的形状**（`plugins/harness/harness-part.ts`）：

```ts
type HarnessPart = {
  description, instructions,
  tools, namespaces, ownNamespace,
  kindTools: "withheld",
  prompt?: readonly PromptSection[],
  hooks?, tasks,
  effect(h, context), again(refresh), env(location, context),
  providers, ready(context),
};
```

**组合规则**（`plugins/harness/compose.ts`）：

- `pluginsByName`（`:13`）——**每个 extension 名字一个 owner**；重名的被报告，先到者保留；
- `runSettings`（`:46`）——**每个顶层字段一个 owner**；第二个 owner 被报告；
- `onlyContribution`（`:69`）——每个 session 输入一份贡献；第二份被报告。

**安装**（`plugins/harness/installs.ts:59` 的 `Installs`）：**每个 extension 名字一个 owner、每个工具名字一个 owner**；`Entry` 带 `source`（`"own" | "plugin" | "kind"`）、`why`（`"install" | "name" | "withheld"`）与等待项；`change(source, changes)` 让先到的离开、后到的到达，报告（`InstallReports）说明谁输了、为什么。

**工具的可见性**（`plugins/harness/installed-tool.ts:32`）：

```ts
export function installedTool(tool: Given): Installed {
  const { deferred: _deferred, callers, ...given } = tool.scope === "main" ? mainOnly(tool) : tool;
  const bound: Installed = { ...given, execute: (args, api, context) =>
      given.execute(args, api, withRequestInvocation(api, context)) };
  if (tool.direct !== true) return { ...bound, deferred: true, callers: ["tools"] };
  return callers === undefined ? bound : { ...bound, callers };
}
```

- `tool.direct !== true` ⇒ 工具**藏在 code mode 后面**：它是 `deferred`，调用者是 `["tools"]`——**脚本调它，模型不直接调**；
- `tool.direct === true` ⇒ 工具保留自己的调用者（模型可以直接调）；
- `tool.scope === "main"` ⇒ `mainOnly` 包住 `execute`，除非 `topLevel(api, context)` 否则 `forbidden`——**只有主 agent 能跑的工具**（subagent 不行）。

**again-when**（`plugins/harness/again-when.ts:11`）：

```ts
export function againWhen<T, D>(watchables, decides)
```

返回一个 part 的 `again`：它观察每个 `NativeWatchable`；当某个被观察的值到来、且 `decides(value)` 与给过的不同，就调 `refresh()` **一次**。`againAll(...)`（`:43`）合并多个 `again`，在第一个变化时**只**调一次 refresh。

> 所以一个 part 声明**自己什么时候过时**（"我持有的东西的答案变了，就刷新我"），harness 重跑这个 part，而不是端上一个过时的形状。

**系统提示词**的拼装顺序（Durable 的 prompt sections）：

1. harness 自己的扩展 `own.before`——**code mode** 段与 **SENDERS** 段；
2. 每个已安装 part 的 `prompt` 段；
3. `own.after`——replies 与 fit-images。

### 8.7 start pass：谁该有 worker

`plugins/sessions/start-pass.ts:45` 的 `serveStartPass` 贡献对象 `sessionsPlugin.id("start-pass")`。它观察 `WorkerRunners` 与 `WorkerRunnerWraps` 两个 registry；**registry 一变就取消正在跑的 pass** 并给计数器加一。

- `start(session, context)` 在服务器根上 hold `SessionStart`；
- `startLive` 用 `things.archivedOf` 过滤归档的 workspace，然后**同时最多起 4 个**（`AT_ONCE = 4`）；
- 每个 pass 先 `sweepGone(runner, store, context)`，再翻页 `store.agents.pending`（`pending` = `busy>0 || wakeAt>0 || active===1`）。

它的来源是 **A 自己的行**——worker 在报告它的那个 commit 里写下的——**不是** World 的 `attention`（后者是 commit 之后发布的投影，没有唤醒）。

### 8.8 会话侧插件

| 插件 | 职责 |
| --- | --- |
| `pi.sessions` | session workspace kind、agent thing、conversations、subagents、start pass、sweep |
| `pi.harness` | agent 的运行时：kind 的工具与 part、things 工具、code mode、工具开关 |
| `pi.transcript` | conversation 的转录与 composer |
| `pi.subagents` | subagent 的卡片与切换 |
| `pi.context` | agent 检索自己对话的历史、handoff 到新上下文 |
| `pi.prompt` | 什么进入 agent 的提示词：指令、AGENTS.md、skills、模板 |
| `pi.tools` | 编码工具 read/write/edit/bash 及其卡片 |
| `pi.terminals` / `pi.files` | 终端与文件 |
| `pi.environments` / `pi.ssh` | 机器接口：This device、SSH 主机 |
| `pi.providers` / `pi.model-tools` | 模型 provider 与其工具 |
| `pi.mcp` | MCP 服务器 |

### 8.9 Code Mode：脚本沙箱

大多数工具藏在 code mode 后面：agent 写脚本调用 `api("<namespace>")` 来描述某个命名空间的工具（`plugins/harness/codemode.ts`）。

- 每个脚本跑在**自己的 worker 线程 + 自己的 QuickJS VM** 里，所以计算脚本永远不阻塞 session worker 的线程，Stop 能立刻结束它；
- VM 堆上限 `CODEMODE_HEAP_BYTES = 64 MiB`（固定值：它是 VM 指纹的一部分，Durable 在脚本开始时记录，改了会让所有脚本变成"沙箱变了"的中断重启）；
- 沙箱**在第一个脚本时才创建，永不关闭**：它的线程只有脚本的线程，每个线程随脚本结束。

### 8.10 一个插件怎么定义一个新 kind（四步）

以 `plugins/markdown-documents/` 为例（文档推荐的范本）：

**① `contract.ts`**——kind 作为数据：

```ts
export const DocumentKind = markdownDocumentsPlugin.thing("document", {
  version: 1,
  make: { atLeast: editor },
  state: { ...DocumentText.state },
  methods: { edit, send, readText, writeText, ...DocumentText.methods },
  events: { ...DocumentText.events },
  ticks: {
    read:  { label: messages.message("tickRead"),  gives: ["readText", "send", ...], atLeast: viewer },
    write: { label: messages.message("tickWrite"), gives: ["read", "writeText", "edit", ...], atLeast: participant },
  },
  input: obj({ markdown: opt(DocumentMarkdown) }),
});
export type DocumentId = IdOf<typeof DocumentKind>;
```

声明规则：短名是 kebab-case；kind、workspace kind 与 interface **共用一个名字空间**；**一个插件服务一个 kind**；**每个成员都挂在某个 tick 下**；能编辑的 tick 给出能读的那个；`make: { atLeast }` 说谁可以建；`input` 是 make 交出的东西，**在服务器上检查，绝不是秘密**；`override: true` 表示"每地一个，最近的赢"，默认是叠加；`placeAtLeast` 是禁用/移动/删除它需要的 rung。

**② `server.ts`**——服务端：

```ts
export default defineFacet((host) => {
  thingServer(host, DocumentKind, {
    texts: [Text],
    implement: ({ thing, workspace, caller, self }) => {
      const text = Text.at(self, thing, caller);            // 只在工厂里
      const given = self.get(Gives, { workspace, callerKey: callerKeyOf(caller) }).answers;
      return {
        ...text.members,
        readText: async (_args, ctx) => ({ markdown: (await text.read(ctx)).text }),
        writeText: async ({ markdown }, ctx) => { await text.setText(markdown, ctx); return null; },
        edit: async ({ edits }, ctx) => { await text.replace(edits, ctx); return null; },
        send: (args, ctx) => sent({ … }, args, ctx),
      };
    },
    making: async ({ thing, input }, ctx) => { await Text.start(thing, input.markdown ?? "", ctx); },
  });
});
```

`thingServer`（`src/things/thing-server.ts:107`）替你做这些事：把 kind 的数据贡献给 `ThingKinds` registry；**每个 (thing, caller) 服务一个对象**并带**唯一准入** `admitThing(Kind.contract)`；把每个方法换成**被计数的**（每次调用都归到它自己的 thing 与 workspace 下）；加上实时的 `name` 成员（**实时读，永不准入**，所以改名不重新准入任何人）；服务 kind 的 `values` 与 `texts`。

**kind 的五个钩子**：

| 钩子 | 何时 | 规则 |
| --- | --- | --- |
| `implement` | 每个调用方 | `{thing, workspace, caller, granted, self}`；**不做访问检查**——没给的东西在对象上就不存在 |
| `making` | make 的 commit 之前 | 只准备该 thing 的 `deleted` 会清掉的东西 |
| `made` | commit 之后 | 幂等，会被重试 |
| `deleted` | thing 没了之后，或 make 被拒 | 会重试，在旁边的调用之后重跑 |
| `workspaceGone` | 一个 workspace 没了 | 清掉按 workspace 的数据 |

**③ `worker.ts`**——给 agent 的工具：

```ts
export default defineFacet((_host, self) => {
  switchedTools(self, DocumentToolsKind, ({ here }) => [read(), write(), edit(), make(here)], DOCUMENTS);
  switchesTools(self, DocumentToolsKind, { namespace: DOCUMENTS, makes: "a document", names: DOCUMENT_SWITCHES, seed: "Document tools" });
  thingMention(self, DocumentKind, { expand: documentText });
});
```

- `switchedTools`——一个**工具集 kind** 的工具：每个工具在它的开关开着时可用。集合本身是一个 thing，开关是它的值，kind 用 `toolSwitches(...)` 声明；
- `switchesTools`——这个集合自己的 make/配置/开关列表；
- `thingMention`——提到这个 kind 时展开成什么；
- 一个**塑形（shaping）**的 kind 则用 `thingHarness`（一个 part，不是工具）。

每个工具"**为它这一次调用打开它要操作的东西**，像 agent 那样，然后检查它的 tick"——这个 tick 检查就是 `withTicks` / `getThingWith` 的模式。

**④ `web.tsx`**——页面侧：

```ts
export default defineFacet((_host, self) => {
  thingPage(self, DocumentKind, {
    title: messages.message("kindTitle"),
    icon: DraftIcon,
    views: [{ id: DocumentView, title: messages.message("view"), area: "main",
              component: DocumentScreen, read: DOCUMENT_READ, keepMounted: true }],
  });
  switchesPage(self, DocumentToolsKind, { … });
  thingMention(self, DocumentKind, { title: …, icon: DraftIcon });
  entryRenderer(self, DocumentComments, DocumentCommentsBody);
  self.contribute(Translations, messages.translations);
});
```

- `views` 是 `{ id, title, area, component, read, keepMounted }`；
- **配置类 kind**（设置、凭据、指令）声明 `configuration: true`，**内容类**（文档、看板）不声明——Pi Roam 于是按 place 共享它，并把前者折进 "+ New" 里的 Configuration；
- `make: { component }` 注册一个新建表单。

---

## 9. 页面层（web facet）

### 9.1 页面是一个 Chord client host

```mermaid
flowchart LR
    HTML["HTML + 内联脚本<br/>页面入口 src/web/page.tsx"] --> CH["startPage：Chord client host"]
    CH -->|"WebSocket /chord"| SV["server"]
    HTML --> SW["service worker<br/>（离线可用：页面与代码，无数据）"]
    HTML --> NAV["Navigation API<br/>历史：地址栏、前进后退、sheet"]
    CH --> REG["页面 registry<br/>PageRoot / Components / Commands /<br/>KeyRules / PageConnection / LinkBase"]
```

页面启动（`src/web/page.tsx:190`）：

```ts
new WebSocket(`${location.origin.replace(/^http/, "ws")}/chord`,
              [LINK_PROTOCOL, `${TOKEN_PROTOCOL}${token}`])
```

- `LINK_PROTOCOL = "pi-roam"`，`TOKEN_PROTOCOL = "pi.token."`；
- 页面启动前先问一次 `/_pi-roam/signed-in`：token 若已失效（401）就清掉并重新加载；
- token 存在 `localStorage`（origin 作用域），页面本次生命周期的副本存 `sessionStorage`（同源多标签页互不干扰）；
- 页面需要 **Navigation API**（Chrome 102 / Safari 26.2 / Firefox 147），没有就显示"浏览器太旧"；
- service worker 是特性检测，没有就照旧运行。

### 9.2 页面 registry 与"谁画这个界面"

页面 facet（`src/web/page-facet.ts`）服务：

| Registry | 规则 | 作用 |
| --- | --- | --- |
| `PageRoot` | 首个贡献者胜，第二个报冲突 | **页面的根组件**——没有它，页面显示"插件没能填上根" |
| `Components` | 每个组件声明的覆盖优先，否则按插件名首个贡献 | 组件的换法 |
| `PageConnection` | 贡献连接状态 | `connecting` / `connected` / … |
| `LinkBase` | 首个非 null 的基址 | 宿主桥（桌面 App、Radius shell）给的基础地址 |
| `Commands` | 按 id 声明，重复报冲突 | 命令面板 |
| `KeyRules` / `CommandMenu` / `KeyLog` | 首个贡献胜 | 快捷键 |

"哪个 app / view 画"由 app 的注册表决定；链接跟随由 `/v1/web` 的 history owner 处理（`followLinks`），地址栏用 Navigation API。

### 9.3 桌面 App

`apps/roam-mac`（Swift，macOS）与 `apps/roam-windows` 是原生外壳：它们**包装服务器进程**（起停、端口、窗口），页面仍是同一套 web facet。`pi.host-bridge` 插件是页面与这些外壳（以及 Radius shell）之间的通道侧。

---

## 10. 关键常量速查

| 常量 | 值 | 位置 |
| --- | --- | --- |
| `DEFAULT_PORT` | 8799（默认 Pi） | `src/files.ts:69` |
| `DEFAULT_PI` | `"default"` | `src/files.ts:66` |
| `RESTART_EXIT` | 75 | `src/files.ts:528` |
| `PINNED_DIRS` 环境变量 | `PI_ROAM_PI_DIRS` | `src/bin.ts:263` |
| `HAND_OVER` 环境变量 | `PI_ROAM_HAND_OVER` | `src/bin.ts:269` |
| `FAILED_STARTS` 环境变量 | `PI_ROAM_FAILED_STARTS` | `src/files.ts:551` |
| `IDLE_MS`（worker 空闲自停） | 5 min | `src/server.ts:318` |
| `SERVER_SILENCE_MS`（worker 心跳） | 5 min | `src/worker.ts:48` |
| `FORCED_EXIT_MS`（worker 强制退出） | 3 s | `src/worker.ts:39` |
| `HTTP_CLOSE_MS`（server 排空） | 3 s | `src/server.ts:944` |
| `START_MS`（CLI 等待启动） | 30 s | `src/bin.ts:206` |
| `STOP_MS` | 10 s | `src/bin.ts:220` |
| `APPLY_MS` | 5 min | `src/bin.ts:223` |
| `MAX_SOCKET_PATH_BYTES` | 108 / 103 | `src/local-socket.ts:299` |
| `ASK_MS`（socket 应答超时） | 5 s | `src/local-socket.ts:238` |
| `GUARD_MS`（socket 夺取守卫） | 10 s | `src/local-socket.ts:235` |
| supervisor `FIRST_DELAY_MS` / `LONGEST_DELAY_MS` / `SETTLED_MS` / `TRIES` | 1 s / 30 s / 60 s / 5 | `src/supervisor.ts:35-45` |
| runner `START_MS` / `GRACE_MS` | 60 s / 5 s | `plugins/runner/local-runner.ts:67`、`worker-process.ts:84` |
| runner `RECOVERY_MS` / `RETRY_MS` / `RETRY_MAX_MS` / `FAILURES_MS` | 60 s / 1 s / 10 min / 1 h | `plugins/runner/local-runner.ts:70-79` |
| `CODEMODE_HEAP_BYTES` | 64 MiB | `plugins/harness/codemode.ts` |
| `AT_ONCE`（start pass 同时起几个 worker） | 4 | `plugins/sessions/start-pass.ts` |
| `PAGE_BASE_CHANGED` | `"base code changed: restart first"` | `src/applying.ts:121` |
| `BASE_PREFIX` / `OLD_BASE_PREFIX` | `/_pi-roam/` / `/_p4/` | `src/app.ts:133`、`:141` |
| `SIGN_IN_STORAGE` / `PAGE_SIGN_IN_STORAGE` | `pi.sign-in` / `pi-roam.page-sign-in` | `src/app.ts:96`、`:109` |

---

## 11. 源码索引

### 11.1 Pi Roam base（`apps/roam/src/`）

| 路径 | 内容 |
| --- | --- |
| `src/bin.ts` | `pi-roam` 命令：全部子命令 |
| `src/server.ts` | 服务器引导：目录、socket、store、host、HTTP、插件、路由、apply |
| `src/worker.ts` | 会话 worker 引导 |
| `src/supervisor.ts` | 后台服务器的守护与重启 |
| `src/local-socket.ts` / `src/local-pipe.ts` | Unix socket / 命名管道通道与锁 |
| `src/app.ts` | principal、`KINDS`、页面常量、路由前缀 |
| `src/applying.ts` / `src/apply-records.ts` | apply 路径与记录 |
| `src/plugin-manifest.ts` / `src/plugin-selection.ts` / `src/selection-hook.ts` | 插件清单与开关裁决 |
| `src/plugin-sources/` / `src/installable.ts` / `src/install.ts` | 插件来源（npm/git/文件夹）与安装 |
| `src/base-code.ts` / `src/base-routes.ts` | base 代码的比较与路由 |
| `src/route-recovery.ts` / `src/current-workers.ts` | 路由恢复与 worker 世代跟踪 |
| `src/things/` | **Things 层**（约 5.2 万行，约 200 个文件） |
| `src/web/` | 页面入口与页面 facet |
| `src/api/v1/` | 插件可 import 的 API：`/v1`、`/v1/server`、`/v1/worker`、`/v1/web`、`/v1/web/kit`、`/v1/testing` |

### 11.2 内置插件（`apps/roam/plugins/`，44 个）

| 组 | 插件 |
| --- | --- |
| 会话与 agent | `sessions` `harness` `transcript` `subagents` `context` `prompt` `tools` `mentions` `agent-to-agent` `model-tools` `debug` |
| 编码、文件与机器 | `coding` `files` `environments` `terminals` `shell-env` `ssh` `git` `vcs` `ports` |
| 东西与内容 | `things` `markdown-documents` `html-widgets` `canvas` `search` `preferences` `docs` `layout` `chrome` `home` `onboarding` |
| 身份、密钥与 provider | `sign-in` `auth` `secrets` `providers` `radius` `public-address` |
| 平台与集成 | `runner` `control` `commands` `mcp` `backup` `host-bridge` `translations` |

其中 6 个是 base 必需的：`sign-in` `chrome` `things` `host-bridge` `control` `runner`。

### 11.3 插件可 import 的 API 表面

`@earendil-works/pi-roam/v1`（`src/api/v1/index.ts`，1001 行）re-export：

- **Chord 的根，去掉它的命名器**——全部 schema（`arr` `obj` `str` `int` `num` `bool` `opt` `oneOf` `lit` `nul` `map` `union` …）、store API（`openStore` `OwnerTable` `keyed` `keyedEntries` `listOf` `method` `event` `query` `prefix` `inArray` `eq` `exists` …）、错误（`ChordError` `invalid` `forbidden` `deny` `allow` `broken`）、watch API（`Followed` `followMembers` `keepConnected`）、i18n、document API，以及 **pi-schema 的整个根**；
- **pi-ai 的 provider 类型**；
- **`defineFacet`**，已用 Pi Roam 的 principal 类型化；
- **`plugin()`**——插件造名字的唯一方式；
- **Pi Roam 的宿主种类与 id**：`Server = hostKind("server")`、`Session = hostKind("session", {session})`、`ThingId` `WorkspaceId` `SessionId` `PersonId` `PluginName` `KindName` `CallerKey` `PartyKey` …；
- **给插件的 helper**：`contribute` `until` `reportError` `reportWarning` `withTicks` `checkValue` `described` `uuidv7` `epochNow` `callerKey`；
- **Things 层的共享名字**：kind、interface、workspace、role、tick、mark、selection、list；
- **页面的登录常量与 base 的地址**：`BASE_PREFIX` `OLD_BASE_PREFIX` `INVITE_PATH` `SIGNED_IN_PATH` `SIGN_OUT_PATH`；
- **插件状态的数据类型**：`PluginRow` `PluginVerdict` `PluginSwitch` `ApplyRecord` `BaseComparison` `FailedPlugin` `HostFailures` `PluginsPolicy` `PluginManifest` …

分宿主的入口：

| 入口 | 内容 |
| --- | --- |
| `/v1/server` | `thingServer` `workspaceServer` `thingInterface` `ConfigFiles` `defineConfigFile` `ServerRuntime` `WorkerRunners` `WorkerRuntime` `PageHeadScripts` `ServerCommands` `LinkOpened` `Things` |
| `/v1/worker` | `WorkerRuntime` `WorkerBusy`；`/v1/worker/harness` 下是 `switchedTools` / `thingHarness` |
| `/v1/web` | `thingPage` `pageSlot` `useComponent` `namedContext` `Components` `PageConnection` `useHeld` `useThing` `useWorkspace` |
| `/v1/web/kit` | 只给 base 的 chrome：`PageRoot` `CommandMenu` `KeyRules` `KeyLog` |
| `/v1/testing`、`/v1/testing/component`、`/v1/testing/register` | 测试入口；`register` 会把从 npm 安装的别的插件的契约的类型剥掉 |

### 11.4 基础包（`pi/packages/`）

| 包 | 内容 |
| --- | --- |
| `chord` | 对象内核：`src/host`（host/link/route）、`src/store`（表/文档/迁移）、`src/plugins`（发现/构建/运行时）、`src/react`（页面侧绑定）、`src/http`（HTTP/WS）、`src/remote`（线路协议）、`src/documents` |
| `durable` | agent 运行时：`src/codemode`、`src/harness`、存储与任务 |
| `ai` | 模型与 provider 抽象 |
| `env` | 机器与 daemon（Rust 侧的 `pi-env daemon`） |
| `codemode` | 脚本沙箱（QuickJS/WASI） |
| `schema` `telemetry` `mcp` `images` | 支撑包 |

---

## 12. 设计要点与取舍

### 12.1 为什么 CLI 不走 HTTP

**问题**：一个命令要停掉服务器、读它的状态、让它 apply——如果走 HTTP，就需要一个 HTTP 客户端，而端口可能还在变（0 = 随机端口、端口被占要换）。

**做法**：CLI 与服务器之间用**数据目录里的 Unix socket**。socket 的路径是确定的（数据目录固定），而端口是服务器启动后才知道的。CLI 通过 socket 问 `status` 得到端口。

**附带的好处**：socket 天然是**锁**。0700 的数据目录 + socket 文件 = 只有 owner 能连，**不需要任何 token**（信任边界是 OS 用户）。

**Windows 的代价**：命名管道上任何本地用户都可能抢占名字，所以要加一层 **HMAC 身份证明**（nonce + key 文件 + `timingSafeEqual`），证明不了就不发请求。

### 12.2 为什么一个 session 一个进程

**问题**：agent 会跑任意代码（bash、脚本沙箱、终端）。一个 session 的崩溃、内存泄漏、CPU 打满，不应该影响其他 session 和服务器本身。

**做法**：每个 session 一个**独立进程**，自带 store、自带锁、自带插件运行时。跨进程的一切（服务器↔worker）走一条 Chord 的 IPC link，走的是同一套"引用/调用/跟随"语义，所以看起来像本地调用。

**代价**：一个 session 的启动成本（fork + 插件构建 + 加载）不小，所以有 `idleMs`（空闲自停）与**启动 pass**（最多同时起 4 个，避免一次 fork 一堆）。

### 12.3 为什么插件分三个 facet 而不是一个包

**问题**：一个插件要同时在服务端、worker 侧、页面侧存在。若它们打进同一个包，worker 会拖进 HTTP 栈，页面会拖进 Node API。

**做法**：**按宿主种类分别打包**，每个包只允许 import 该宿主的 host packages（`KINDS`）。插件的**契约**（`contract.ts` 导出的类型与 schema）是纯数据，三个宿主都 import 它。

**一个坑**：React、Base UI、Marked、Elanor 必须是**页面提供的那一份**。插件自带第二份 React 会有自己的 context，Elanor 的组件包在它里面会找不到根。所以这些是 host package，不是插件的依赖。

### 12.4 为什么权限在 commit step 里判

**问题**：如果权限在请求进来时判，之后到提交之间角色可能变了（人被降级、分享被撤销）。先判后写就会出现"以 Editor 的身份做成了只有 Admin 能做的事"。

**做法**：判定放进**这次写的 commit step**（`tx.check`）。写的事务序列化，判权限与提交在同一把锁下。

**附带的好处**：**权限先于结构**——被拒绝的调用方学不到目标的存在与形状，不泄漏信息。

### 12.5 为什么 World 在 commit 内被更新

**问题**：如果权限规则读的是"上次 commit 后的状态"，那么"我刚写的东西，别人立刻就读不到"，会出现自己写完自己看不到的窗口。

**做法**：World 订阅 commit，**在 commit 的发布之内**做全部失效与通知。于是调用方拿到写成功的那一刻，下一次准入看到的就已经是新状态。

**代价**：commit 内要多做工作，所以 World 用 **memo 化 + 变更流**把成本压到"只处理能到达的变更"（没被影响的 workspace 不重算）。

### 12.6 为什么 apply 要分三步而不是一次全换

**问题**：服务器、worker、页面是三个独立进程，新旧代码必须**协同**：页面里的插件脚本是对着某个版本的 `/v1` 构建的。

**做法**：固定顺序 **server → workers → web**，每步到 settle 再走下一步。页面的 step 有守卫：base 变了就**不发布**，报 `PAGE_BASE_CHANGED`。

**为什么 worker 排中间**：worker 是服务端与页面之间传递语义的中枢（agent 的工具、转录）。先让 worker 换，再让页面换，页面就不会拿到一个"新页面 + 旧 worker"的组合。

### 12.7 为什么逐插件成败而不是全有全无

**问题**：一个插件坏了，整个 Pi 停摆是不可接受的——尤其是 Pi Roam 自己的定位是"实验性的 agent 操作系统"，插件生态必然会有坏插件。

**做法**：reload 逐插件（Chord design §21）。失败的插件保留旧代码，其余照常生效。再加上**闭包规则**：依赖失败插件的消费者也保留旧代码，避免半新半旧。

**代价**：需要 staging（把新 setup 预演一遍再提交），这让 reload 变贵；但换来的是"改一行代码不会杀掉正在跑的 agent"。

### 12.9 值得带走的铁律

这一层文档自己的 footguns（`docs/things.md`、`docs/sessions.md`、`docs/harness.md`），每条都是踩过的坑：

- **不要手工展开一个 answer。** 只有两种形式：`granted`（集合）和 `answer`（数据）。
- **不要从别的插件读 things store。** World 读的是缓存表，store 是唯一写者——你会读到陈旧或未写的状态。
- **事实要写在 kind 自己的 commit 里**，不要放在后续的写里。
- **一个后台写可能把已删除东西的行带回来**——退休流程会在旁边的调用之后再跑一次。
- **方法的工作必须被 await**——`made` 会被重试，但里面一个没 await 的写会丢。
- **`made` 钩子不能放 workspace 的行**——workspace 已经存在了。
- **最近的那一行不能盲目取**——`roleAt` 往上走，路上第一个行赢，还要处理私有 place 的递归。
- **报告的 incarnation 来自 context**，绝不来自报告；围栏在 commit 内部还要再查一次。
- **整值 setter 会丢掉并发的部分修改**——一个方法只改它点名的部分。

### 12.10 已知的取舍与代价

- **多层抽象的代价**：一个"加一个工具"的动作要穿过 kind → tick → harness → Durable 四层。仓库里 44 个插件、约 30 万行插件代码，正是这个抽象的价格。
- **文档的体量**：`apps/roam/docs/` 约 3 万行，`target-api.md` 一篇就 1.1 万行；`docs/README.md` 明确要求"永远不要通读"，按任务给行号范围。这套系统自身已经需要一套"读法"。
- **强依赖 Chord 的语义**：reload 的 fates、registry 的组合、route 的准入，全部来自 Chord。理解 Pi Roam 等于先接受 Chord 的模型。
- **单点仍是 server**：worker 可以崩溃自愈，但 server 崩了要 supervisor 拉起（1s 起退避）。数据在 store.sqlite，事务性提交，但**没有跨机的复制**——"一个人的 Pi"是刻意的边界。

---

## 附：关键流程一览

| 流程 | 入口 | 关键步骤 |
| --- | --- | --- |
| 启动一个 Pi | `pi-roam` → `src/bin.ts` | 定位数据目录 → 问 socket → 无 server 则 detached spawn supervisor → supervisor spawn server → server 装载插件 → 监听端口 → `status.running` |
| 打开页面 | 浏览器 | 读 token → 问 `signed-in` → WebSocket `/chord` → 页面 load(web facet) → `useHeld` 拿数据 |
| 发起一次对话 | 页面 composer | 写入会话 → worker 被 start（若未运行）→ Durable 提交 `pi.user` → `pi.generation` → 工具调用 → 答案 → 页面经 live slices 更新 |
| 改一个插件 | 编辑文件 → `pi-roam apply` | 比较 base → server step → worker step（IPC reload）→ web step → 写 ApplyRecord |
| 改 base 代码 | 编辑 `src/` → `pi-roam restart` | 启动检查 → supervisor hand-over → helper 停旧起新 → 新 server 装载新 base |
| 一次写入 | 任何写调用 | tx → `tx.check`（permission → structure）→ body stage → commit → World 更新 → 返回 |
