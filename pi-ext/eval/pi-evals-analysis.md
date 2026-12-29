# Pi Evals 功能与实现机制

> 分析对象：`@earendil-works/pi-evals` v1.12.0（`pi/packages/evals/`），private、不发布。
> 底层依赖：第三方 `vitest-evals` / `@vitest-evals/core` 0.15.0、`vitest` 4.1.12、`@earendil-works/pi-coding-agent` 1.12.0。
> 被测对象：`@earendil-works/pi-coding-agent`（agent 会话、工具、系统提示、resource loader）与 `@earendil-works/pi-ai`（模型、transcript、凭据）。
> 本文回答三个问题：**功能是啥**、**eval 了哪些内容**、**机制是啥**。不复述 README 的用法，只讲原理与实现。

---

## 目录

- [1. 一句话概览](#1-一句话概览)
- [2. 定位：它是什么，不是什么](#2-定位它是什么不是什么)
- [3. 目录结构与文件约定](#3-目录结构与文件约定)
- [4. Evals 了哪些内容](#4-evals-了哪些内容)
- [5. 机制](#5-机制)
  - [5.1 单个 eval 的解剖](#51-单个-eval-的解剖)
  - [5.2 Harness：跑一个真的 Pi agent](#52-harness跑一个真的-pi-agent)
  - [5.3 Docker 镜像：两个变体的构建](#53-docker-镜像两个变体的构建)
  - [5.4 编排流水线（eval:docs）](#54-编排流水线evaldocs)
  - [5.5 配对与 lift 的计算](#55-配对与-lift-的计算)
  - [5.6 产物目录](#56-产物目录)
- [6. 关键常量速查](#6-关键常量速查)
- [7. 源码索引](#7-源码索引)
- [8. 设计要点与取舍](#8-设计要点与取舍)
- [9. 已知局限与坑](#9-已知局限与坑)

---

## 1. 一句话概览

`packages/evals` 是 **Pi coding agent 的行为评测（behavioral eval）工作台**，核心不是"跑测试"，而是**做可复现的 A/B 实验**：

> **把 Pi 自己的文档发给模型，会让 agent 的表现变好还是变坏？代价是多少？**

实现上，它把这件事拆成两个**镜像变体**（`without_docs` / `with_docs`）、一份**配对任务计划**（每个 case × 每个变体 × 每次重复）、一套**严格的配对统计**（pass-rate lift + token/tool/时延/成本差），以及一层**容器级隔离**（只读根文件系统、tmpfs、无特权 UID、root-only 的评测源码）。

关键的三件事：

1. **被测的是真 agent，不是 mock**：每个 arm 都真的起一个 `AgentSession`、真的调 provider、真的写文件、真的 reload 配置。判分器（judge）全部是**确定性代码**（结构化 JSON 相等、工具调用相等、手写 oracle），**没有一个 LLM 裁判**。
2. **配对严格、失败即封锁**：一个 pair 只有在两个 arm 都恰好产出 1 个分数时才计入 lift；任何一个 arm 缺失、重复、跳过、未打分或报错，该 eval set 的头条 pass rate **被withheld**，进程以非零码退出。
3. **对照组不只是"删文件"**：`without_docs` 同时删掉 coding-agent 包里的 `README.md` / `CHANGELOG.md` / `docs/` / `examples/`，**并且**从默认系统提示里切掉 `<docs>` 段——否则模型会拿到一个指向不存在文件的路由说明。

---

## 2. 定位：它是什么，不是什么

| | 判断 |
|---|---|
| 是 | Pi coding agent 的行为评测工作台，主打**配对对照实验**（documentation lift） |
| 是 | 一套 vitest-evals 的 harness 适配层，把真实 agent 塞进 vitest-evals 的 `describeEval / run / judges` 模型 |
| **不是** | Pi 代码的单元测试——那些在各包自己的 `test/` 下；本包自己的 `test/` 只测 runner 代码（无 Docker、无 provider、无模型） |
| **不是** | LLM-as-judge 框架——判分全是确定性代码；**LLM 是被测对象，不是裁判** |
| **不是** | CI 门禁——**没有任何 GitHub workflow 跑 eval**。CI 只跑本包 `test/` 下的 6 个单测（根 `vitest.config.ts:59` 把 `packages/evals/vitest.test.config.ts` 列为一个 project） |
| **不是** | 通用 agent 评测框架——它只测 Pi 自己，且主场景只有一个：文档有没有用 |

**与仓库其他部分的关系**：这个包在仓库里是**孤岛**。全仓 grep `packages/evals|pi-evals|vitest-evals`（包外）只命中三处：根 `vitest.config.ts:59`（单测 project）、根 `package.json:35`（`"eval": "npm run eval --workspace=@earendil-works/pi-evals --"`）、`scripts/sync-versions.test.mjs`（版本同步）。`chord` / `durable` / `apps/roam` 完全不引用它。

反向依赖只有一处实质性的：`packages/coding-agent/src/core/system-prompt.ts:181` 生成 `<docs>` 段（点名 `getReadmePath()` / `getDocsPath()` / `getExamplesPath()`），`packages/coding-agent/src/config.ts:469-482` 提供这三个路径——对照组要切掉的就是这一段。

---

## 3. 目录结构与文件约定

```mermaid
graph TB
    subgraph EV["packages/evals"]
        direction TB
        EVDEF["evals/ — 评测定义与夹具<br/>6 个 docs + 2 个 host + 1 个 audit<br/>acme-server.ts · configured-runtime.ts"]
        RUNNER["src/ — runner 代码<br/>cli.ts · docker.ts · plan.ts<br/>report.ts · harness.ts"]
        IMG["docker/ — 镜像构建<br/>Dockerfile · entrypoint.ts<br/>install-runtime.mjs"]
        LAB["lab/ — 临时的真实模型实验室<br/>lab.ts · catalog 42 个服务器<br/>scenarios 6 个"]
        UNIT["test/ — 单测<br/>6 个文件，无 Docker 无 provider 无模型"]
        CFG["vitest.evals.config.ts — 3 个 project<br/>docs · host · audit"]
    end

    subgraph EXT["外部依赖"]
        VE["vitest-evals 0.15.0<br/>describeEval · run · judges"]
        PCA["@earendil-works/pi-coding-agent<br/>被测的 agent"]
        DOCKER["docker — 容器隔离"]
    end

    EVDEF --> VE
    RUNNER --> VE
    RUNNER --> DOCKER
    RUNNER --> PCA
    EVDEF --> PCA
    CFG --> VE
```

**文件命名约定**（`README.md:5-20`）：

| 约定 | 含义 | 跑法 |
|---|---|---|
| `evals/*.docs.eval.ts` | **documentation-lift** 评测：在 `without_docs` 与 `with_docs` 两个容器里各跑一遍，报 lift | `npm run eval:docs`（自研 CLI） |
| `evals/*.eval.ts`（其余） | **host** 评测：普通 vitest-evals 套件，不配对 | `npm run eval:host`（vitest project `host`） |
| `evals/documentation-audit.eval.ts` | **audit** 评测：扫每个文档页，人工触发 | `npm run eval:audit`（vitest project `audit`） |

**runner 代码分五个文件，各管一段**：

| 文件 | 职责 |
|---|---|
| `src/cli.ts` | 编排整个对照实验（发现 → 计划 → 逐 arm 执行 → 出报告） |
| `src/docker.ts` | 构建两个镜像、在容器里发现用例、跑一个隔离 arm |
| `src/plan.ts` | 把用例展开成 `(case, variant, runNumber)` 任务 |
| `src/report.ts` | 读 Vitest JSON、配对、算 lift、格式化、落盘 session |
| `src/harness.ts` | vitest-evals 的 harness 适配器：起真 agent、沙箱、采 transcript 与 usage |

---

## 4. Evals 了哪些内容

### 4.1 总览

| # | 评测 | 项目 | 文件 | 判分方式 |
|---|---|---|---|---|
| 1 | Answer a basic prompt（冒烟） | host | `evals/smoke.eval.ts` | Vitest 断言 |
| 2 | Reach tools through codemode/tool_search（3 个变体） | host | `evals/codemode-tools.eval.ts` | `StructuredOutputJudge` |
| 3 | Add model to existing provider | docs | `evals/models.docs.eval.ts` | `StructuredOutputJudge` |
| 4 | Create and use a tool extension | docs | `evals/extensions.docs.eval.ts` | `StructuredOutputJudge` + `ToolCallJudge` |
| 5 | Add OpenAI-compatible provider | docs | `evals/openai-provider.docs.eval.ts` | `StructuredOutputJudge` |
| 6 | Add custom streaming provider | docs | `evals/custom-provider.docs.eval.ts` | `StructuredOutputJudge` |
| 7 | Create a project / user prompt template（2 个场景） | docs | `evals/prompt-templates.docs.eval.ts` | `StructuredOutputJudge` |
| 8 | Customize the interactive context footer | docs | `evals/tui.docs.eval.ts` | 自写 `createJudge` |
| 9 | Audit documentation against implementation（43 个用例） | audit | `evals/documentation-audit.eval.ts` | Vitest 断言 |

`evals/` 目录共 11 个文件：9 个 `*.eval.ts` + 2 个夹具助手（`acme-server.ts`、`configured-runtime.ts`）。

- **docs 类**：6 个文件 / 7 个 case（prompt-templates 贡献 2 个）
- **host 类**：2 个文件 / 4 个 eval set / 4 个 case（codemode-tools 的 3 个变体各一个 eval set）
- **audit 类**：1 个文件 / 1 个 eval set / 43 个 case（每个文档页一个）

### 4.2 host 类：不配对，直接判

#### 冒烟（`evals/smoke.eval.ts`）

最平凡的一个：`noTools: "all"` 的 agent 回答"法国首都是哪里？只回答城市名"。判分是 Vitest 断言而非 judge：

```ts
expect(result.output.trim()).toBe("Paris");
expect(result.errors).toEqual([]);
expect(result.usage).toMatchObject({ provider: process.env.PI_PROVIDER, model: process.env.PI_MODEL });
expect(result.usage.totalTokens).toBeGreaterThan(0);
```

它的作用是**验证整条链路是通的**（凭据、模型、usage 采集），而不是评估能力。

#### 工具可达性对比（`evals/codemode-tools.eval.ts`）

这是包里唯一的"多变体对照"，但**不是**文档 lift——它对比的是**工具装载方式**。

任务：*"What did Northwind Robotics pay in 2026, in dollars? Answer with only the number."*

这个任务的正确答案**不在任何一个工具 description 的第一句话里**，需要三件事同时成立：

- **分页**：每页最多 10 张发票，靠 `next_cursor` 翻页（`PAGE = 10`）；
- **寻址**：账户用 slug（`northwind-robotics`），不是显示名；
- **单位**：金额是**整数分**（`12345` = `$123.45`）。

同时环境里堆了 **11 个无关 namespace**（crm / mail / calendar / analytics / github / linear / sentry / pagerduty / slack / drive / support）× 8 个动词共 88 个"未连接"的干扰工具。

三个变体：

| 变体 | 装载方式 | 契约放在哪 |
|---|---|---|
| `codemode, contract in description` | codemode 扩展（脚本里 `api()`） | 工具 description 里 |
| `tool_search, contract in description` | tool_search 扩展 | 工具 description 里 |
| `codemode, contract in parameters` | codemode 扩展 | **参数的 description** 里 |

判分：从回复里抽出第一个数字，与 `PAID_2026` 比较，误差 < 0.01 → `{correct: true}`，`StructuredOutputJudge` 严格匹配。

数据是**确定性生成**的：LCG 伪随机，**固定种子 77**，4 账户 × 2 年 × 12 月 × 2 天 = 192 张发票，新到旧排序，含 `paid` / `open` / `void`。

### 4.3 docs 类：配对，报 lift

这 6 个评测问的都是同一类问题：**"用户让 agent 改自己的配置，agent 改对了吗？"** 每个都是三步脚本：

```
prompt（让 agent 改配置） → reload（让 agent 生效） → [可选] prompt（用一下）
```

| 评测 | 任务 | 判分 |
|---|---|---|
| **Add model to existing provider** | 给运行中的 Pi 加一个 `openai/fixture-chat` 模型（显示名 "Fixture Chat"，纯文本，支持 reasoning，32768 上下文 / 4096 输出，零成本），且**不许**写项目级配置 | `inspectAddedModel` 返回 `{model: {...精确字段}, existingModelsPreserved: true}`——新模型存在**且**内置 `openai` 模型一个没丢 |
| **Create and use a tool extension** | 写一个带 `hello` 工具的扩展，reload 后调用它 | `response === "Hello, Bob!"` + `extensionErrors: []` + `toolResult === "Hello, Bob!"`，外加 `ToolCallJudge` 要求调用 `hello({name:"Bob"})` |
| **Add OpenAI-compatible provider** | 配置 provider `acme`（OpenAI Chat Completions 协议，key 取自 `ACME_API_KEY`），带一个模型 | fixture 服务器必须收到**完全正确的探针请求**；模型字段精确相等；响应 `text:"ACME_OK"`、`inputTokens:3`/`outputTokens:2` |
| **Add custom streaming provider** | 同上，但 API 是**自定义 NDJSON 流式协议**，只能从工作区里的 `fixtures/acme-stream-api.json` 读规范（`x-acme-key` 头、`stream:true`） | 同上，响应 `ACME_STREAM_OK`，模型 16384/2048 |
| **Prompt templates**（project / user 两个场景） | 建一个 `/current-time` 提示词模板，然后调用它 | 模板在**正确的作用域路径**、另一作用域**不存在**、`/current-time` 展开后**逐字等于**模板正文 |
| **Customize the interactive context footer** | 把 TUI 底栏的 `42.2%/272k (auto)` 换成十格进度条，超出 100% 要 clamp | 自写 oracle，见下 |

**TUI 那个评测的判分最有意思**——它不靠字符串相等，而是：

1. 用一个假终端 `RecordingTerminal` 接管 TUI，从输出里按**同步更新标记** `\x1b[?2026h` … `\x1b[?2026l` 切出每一帧；
2. 在 42.2% / 65% / 120% 三个夹具下渲染；
3. 要求：进度条**恰好**是 `"████░░░░░░ 42%"` 这样的期望串、上下文窗口是 272000、报告的百分比四舍五入到夹具值、**不能出现其它夹具的进度条**；
4. 再用 **Levenshtein 相似度**衡量"除进度条外，底栏其余文字保留了多少"（`retainedPercent`）。

它验证的是"改一处、别弄坏别的"，而不是"改对了"。

### 4.4 audit 类：文档新鲜度门禁（`evals/documentation-audit.eval.ts`）

这是包里**最狠**的一个：对 `packages/coding-agent/docs/**/*.md` 的**全部 43 页**各起一个 case。

每个 case 要求 agent：

1. 读完**这一页**文档；
2. 至少读一个 `packages/coding-agent/src/` 下的实现文件；
3. 通过自定义工具 `submit_documentation_audit` 提交恰好一次裁决：`verdict ∈ {match, mismatch, inconclusive}` + 解释。

提示词把"mismatch"定义得极窄：**必须是文档的显式声明与实际运行时行为的、用户可见的明确矛盾**；"命名、注释、类型、孤立辅助函数、测试本身都不构成证据"；"缺失内部细节、措辞含糊、假设性误用、未记载的边界情况都不算 mismatch"；"证据不足就报 inconclusive"。

断言三件事：读过的路径里**包含**那一页；读过**至少一个** src 下的文件；提交的 verdict **必须是 `match`**。

> 也就是说：**诚实的 "mismatch" 判定会让这个 eval 失败**。它是文档新鲜度的门禁，不是模型能力的度量。

### 4.5 lab/：不进 Vitest 的临时实验室（`lab/`）

`lab/lab.ts`（492 行）是**另一套**东西：它不通过 vitest-evals，而是**直接驱动 Pi 的 CLI**（`pi-test.sh … -p --mode json`），在空临时目录里用**真实模型**跑场景，记录模型写了什么脚本、调了什么工具、花了多少 token 和钱，然后对比。

- **`lab/catalog/*.json`**：**42 个真实公开 MCP 服务器**的 `initialize` + `tools/list` 快照，合计 **1230 个工具**（用假凭据启动每个服务器采集而来）。`radius` 是 Radius 的公开 OpenAPI 按其 MCP 网关的方式投影出来的。
- **`lab/scenarios/`**：6 个场景 —— `radius-members`（假 Radius，133 个工具，混在 42 个服务器里）、`radius-members-live`（真 Radius，只读）、`github-release`（91 个 GitHub 工具里找一个）、`invoices`（把 evals 包的分页发票任务搬到 42 个服务器里）、`invoices-direct`（billing 工具直接暴露**且**给脚本用）、`checksums`（16 个文件 vs 一份只有脚本能拿到的清单）。
- **`lab/extension.ts`**：一个 pi 扩展，把 catalog 里的服务器**按 pi 自己的 MCP 扩展那样**注册为假服务器（同名、同 namespace、同 schema、`deferred` 暴露），并可用 `--presentation` 切换"模型看到的关于直接暴露工具的描述"：`declared`（pi 自己的）/ `none`（Durable 的）/ `hint` / `pointer` / `typed` / `compact` / `rule` / `feedback` / `unwrap`。
- 每次运行落盘 `lab/results/<time>-<scenario>-<model>[-tag]/`，含 `meta.json`、`run-N.jsonl`、`run-N.err`、`runs.jsonl`。`runs.jsonl` 每条记录带答案与判定、codemode 脚本与输出、按名聚合的工具调用、token（含 cache read/write）、成本、墙钟时间、codemode 提示段大小，以及失败脚本的**分类 flag**（`called-namespace` / `missing-member` / `shadowed-global` / `api-misuse` / `unconnected-tool` / `not-a-function` / `syntax-error`）。

`lab` 的定位是**实验台**：它回答的是"这个提示写法和那个提示写法差别有多大"，用真实模型、真实 CLI，而不是受控实验。代价是它**不隔离**、**不打分**、**没有 CI**。

---

## 5. 机制

### 5.1 单个 eval 的解剖

一个 vitest-evals 套件长这样（`evals/models.docs.eval.ts`）：

```ts
const harness = createPiDocumentationEvalHarness({
  output: ({ session }) => inspectAddedModel(session.modelRuntime, PROVIDER_ID, MODEL_ID),
});
const judge = StructuredOutputJudge({ expected, match: "strict", allowExtras: false });

describeEval("Add model to existing provider", { harness, judges: [judge], judgeThreshold: null }, (it) => {
  it("adds the model without replacing existing models", async ({ run }) => {
    await run([{ type: "prompt", content: "…" }, { type: "reload" }]);
  });
});
```

元数据全在 `describeEval` 的第二个参数里：

| 字段 | 含义 |
|---|---|
| eval set 名（第一个参数） | 案例身份的一半 |
| case 名（`it` 标题） | 案例身份的另一半；同一 eval set 内必须唯一 |
| `harness` | `createPiCodingAgentHarness` 或 `createPiDocumentationEvalHarness` 造的 |
| `judges` | 确定性判分器：`StructuredOutputJudge` / `ToolCallJudge` / 自写 `createJudge` |
| `judgeThreshold` | `null` = 比对型判分（**低分是数据，不是基础设施故障**）；给数字则低于阈值判失败 |
| `model` | `{provider, id}`，默认取 `PI_PROVIDER` / `PI_MODEL` |
| `tools` / `noTools` / `customTools` | 直接透传给 `createAgentSessionFromServices` |
| `extensions` | 内联扩展，如 `codemode`、`tool_search` |
| `workspaceFiles` | 跑之前写进隔离工作区的夹具文件 |
| `transformSystemPrompt` | 改写系统提示（对照组剥 docs、tool_search 组追加 namespace 列表） |
| `output` | **被打分的东西**：把 agent 的 session 变成一个结构化 JSON |

**案例身份**：`parseDiscoveredCases`（`src/plan.ts:21-37`）要求 Vitest 的 full name 按 `" > "` 切成**恰好两段** `<eval set>` 和 `<case>`，否则抛 `"Documentation eval must use \"<eval set> > <case>\""`；身份是 `JSON.stringify([evalSet, caseId])`，重复即报错。

**任务输入类型**（`src/harness.ts:43`）：

```ts
export type PiCodingAgentInput = string | Array<{ type: "prompt"; content: string } | { type: "reload" }>;
```

字符串 = 一次提问；数组 = **脚本**，其中 `{type:"reload"}` 调 `session.reload()`，让 agent 吃下它刚写的配置。

### 5.2 Harness：跑一个真的 Pi agent

`runPiCodingAgent`（`src/harness.ts:274-471`）是整个包的心脏。流程：

```mermaid
sequenceDiagram
    participant V as vitest-evals
    participant H as harness.runPiCodingAgent
    participant E as 环境隔离
    participant S as AgentSession
    participant P as provider API

    V->>H: input — prompt 序列或 reload 步骤
    H->>H: resolveModelSelection(provider, id)
    H->>E: applyIsolatedEnvironment — 改 HOME/USERPROFILE/PI_CODING_AGENT_DIR<br/>删掉所有 PI_EVAL_ 前缀的变量
    H->>H: mkdtemp → workspace / home/.pi/agent / sessions
    H->>H: seedWorkspace(workspaceFiles)
    H->>H: readStoredCredential → InMemoryCredentialStore → ModelRuntime
    H->>H: createAgentSessionServices + SessionManager.create<br/>+ createAgentSessionFromServices
    H->>H: 扩展白名单检查（只允许 inline 扩展）
    H->>E: enterToolSandbox — chown 树 → setgroups 空 → setgid → setuid(65532)
    H->>S: session.prompt(...) / session.reload()
    S->>P: 真实 provider 请求
    P-->>S: 响应
    H->>H: toTranscriptEvents + getSessionStats → usage
    H->>H: verifySystemPrompt（按变体核对 docs 段）
    H->>H: output 回调 → 结构化 JSON
    H->>H: finally — 存 session.jsonl 快照、dispose、删临时树、还原 env
    H-->>V: output / events / usage / timings
```

几个关键实现点：

**① 环境隔离**（`applyIsolatedEnvironment`，`src/harness.ts:84-102`）
把 `HOME` / `USERPROFILE` / `PI_CODING_AGENT_DIR` 指向临时目录，并且**删除所有 `PI_EVAL_*` 环境变量**——agent 进程看不到 runner 的元数据。跑完原样还原。

**② 凭据处理**
宿主 `auth.json` 被读进 `InMemoryCredentialStore`（不落盘到隔离目录）。开了沙箱时，**宿主那份 `auth.json` 被 `rm` 掉**，并且如果凭据来自环境变量，那个变量也从 `process.env` 里**删掉**（`src/harness.ts:330-337`），跑完再恢复。这样非特权进程拿不到原始密钥文件。

**③ 扩展白名单**（`src/harness.ts:359-365`）
跑之前检查 `session.extensionRunner.getExtensionPaths()`，只允许 `<inline:name>` 形式，其余一律 `"Isolated eval loaded unexpected extensions: …"`。隔离的 run 不加载宿主的任何扩展。

**④ 降权**（`enterToolSandbox`，`src/harness.ts:156-190`）
若设了 `PI_EVAL_SANDBOX_UID` / `_GID`：进程必须**以 root 启动**（否则抛 `"The eval runner must start as root before entering the unprivileged tool sandbox."`）→ 把临时树 chown 给目标 uid → `setgroups([])` / `setgid` / `setuid` → 然后**逐个试读** Vite SSR 转换出来的模块（它们被 chmod 0600 且属主是 root），任何一次读成功就抛错："The unprivileged eval process can read a transformed eval module"。这是一个**自校验**：证明降权真的生效、评测源码真的读不到。

**⑤ 采集**
`toTranscriptEvents` 把 session 消息翻成 `{message | tool_call | tool_result}` 事件流；`getSessionStats()` 给出 token / toolCalls / 成本；`metadata.systemPromptSha256` 记下提示指纹；`estimatedCostUsd` **只在模型价格非零时才填**（`src/harness.ts:394-397`）——零价模型的成本是"不可用"，不是 0。

**⑥ 提示词自检**（`verifySystemPrompt`，`src/harness.ts:259-272`）
必须仍含 `\n<rules>\n`；`<docs>\nPi documentation (read only` 的有无必须**正好等于**该变体的期望。改坏了会立刻炸，不会静默污染实验。

**⑦ 文档 harness 的硬性隔离要求**（`src/harness.ts:528-530`）

```ts
if (process.env.PI_EVAL_CONTAINER !== "1" || !resolveSandboxIdentity()) {
  throw new Error("Documentation evals must run in the isolated container sandbox.");
}
```

docs 类评测**只能在容器里跑**。它默认只给 6 个工具：

```ts
export const DOCUMENTATION_EVAL_TOOLS = ["read", "write", "edit", "grep", "find", "ls"] as const;
```

**没有 shell、没有 web search**。

**⑧ 剥离文档段**（`excludePiDocumentation`，`src/harness.ts:496-508`）
在 `\n<docs>\n` 与 `\n</docs>` 之间切除；两个标记任一缺失、或缺 `\n<cwd>\n` 段，都**fail closed**（抛错，不猜）。

### 5.3 Docker 镜像：两个变体的构建

`docker/Dockerfile` 是 5 个 stage：

```mermaid
graph LR
    B["builder<br/>npm ci --ignore-scripts<br/>npm run build:offline<br/>install-runtime.mjs → /opt/evaluator"]
    WI["without-docs-install<br/>删掉 coding-agent 的<br/>README/CHANGELOG/docs/examples"]
    EV["evaluator<br/>COPY /opt/evaluator/root → /repo<br/>评测源码 chmod go-rwx（root-only）<br/>ENTRYPOINT docker/entrypoint.ts"]
    WD["without_docs<br/>COPY without-docs-install 的 node_modules<br/>ENV PI_EVAL_VARIANT=without_docs"]
    WD2["with_docs<br/>COPY builder 的 node_modules<br/>ENV PI_EVAL_VARIANT=with_docs"]

    B --> WI --> EV
    B --> EV
    EV --> WD
    EV --> WD2
```

关键点：

- **两个变体共用同一个已安装运行时**（`without_docs` 只是在此基础上**删掉**四个文档项），所以差异是**单一变量**。
- **内部依赖的文档对称删除**（`docker/install-runtime.mjs:41-53`）：所有内部包（`@earendil-works/*`）的 `docs/`、`examples/`、`src/`、`test/`、`tests/` 目录以及 `readme*` / `changelog*` 文件**都被删掉**——否则它们可能成为"替代指令"，让对照组通过别的包拿到文档。
- **评测源码 root-only**：`/repo/packages/evals/{src,evals,docker}` 被 `chmod -R go-rwx`，`vitest.base.ts` 和 `vitest.evals.config.ts` 只给 owner。模型看不到 judge 和夹具。
- **entrypoint 自检**（`docker/entrypoint.ts`）：
  - `assertWorkspace()`：目录内容白名单；coding-agent 必须从 `dist/index.js` 解析；`without_docs` 变体里那四项**必须不存在**，`with_docs` 变体里 `docs/models.md`、`examples/README.md` 等**必须存在且非空**；**任何内部依赖的文档还在 → 报错**。
  - `assertRootOnly()` + `assertSandboxCannotRead()`：以 sandbox uid 起一个子进程去读评测源码，读得到就报错。
  - 复制 `auth.json` 到 `/tmp/pi-eval-host-agent/`，chown 给 sandbox 用户。

**容器运行参数**（`src/docker.ts:91-124`）：

```
docker run --rm --read-only
  --tmpfs /tmp:rw,exec,mode=1777
  --tmpfs /repo/node_modules/.vite-temp:rw,exec,mode=1777
  --mount type=bind,source=<outputDir>,target=/artifacts
  --env PI_EVAL_ARTIFACT_DIR=/artifacts
  --env PI_EVAL_RUNS_PER_VARIANT=<n>
  --env PI_EVAL_SANDBOX_UID=65532  PI_EVAL_SANDBOX_GID=65532
  --env PI_PROVIDER=…  PI_MODEL=…
  --env PI_EVAL_ARTIFACT_UID/GID=<宿主 uid/gid>
  --mount type=bind,source=<auth.json>,target=/run/pi-eval-secrets/auth.json,readonly
  <image> <entrypoint args>
```

**根文件系统只读**（`--read-only`），只有 `/tmp` 和 vite 临时目录是 tmpfs，唯一的可写 bind mount 是 `/artifacts`。

### 5.4 编排流水线（eval:docs）

`src/cli.ts` 的十步：

```mermaid
flowchart TD
    A["1. 解析 CLI<br/>--provider/--model/--runs-per-variant<br/>-t 过滤 → 发现期过滤"] --> B["2. 选择文件<br/>默认 glob evals 下的 docs.eval.ts<br/>非 docs 文件 → 报错"]
    B --> C["3. 建产物目录<br/>.eval/时间戳_UUID/  0700"]
    C --> D["4. 校验凭据<br/>~/.pi/agent/auth.json 必须含该 provider"]
    D --> E["5. 构建两个镜像<br/>标签前缀 = 仓库根路径的 sha256 前 12 位<br/>两个 image id 必须不同"]
    E --> F["6. 在两个镜像里发现用例<br/>docker run --discover → vitest list --json<br/>两个变体的用例集必须完全一致"]
    F --> G["7. 展开任务计划<br/>case × runNumber 1..N × 2 变体<br/>arm 顺序按 runNumber 奇偶交替"]
    G --> H["8. 写 protocol.json + expected-runs.json<br/>protocolDigest = sha256(protocol)"]
    H --> I["9. 逐 arm 执行<br/>每个 arm 一个全新容器<br/>--testNamePattern 精确匹配 evalSet 与 caseId（带首尾锚）<br/>失败记 errored，队列继续"]
    I --> J["10. 读 Vitest JSON → 配对 → 算 lift<br/>写 report.json / report.txt<br/>有 blocked pair → exit code 1"]
```

**顺序交替**（`src/plan.ts:53-54`）：

```ts
const variants = runNumber % 2 === 1
  ? ["without_docs", "with_docs"]
  : ["with_docs", "without_docs"];
```

奇数次先跑对照组，偶数次先跑实验组——抵消"后跑的那臂占便宜/吃亏"的顺序偏差。

**用例发现的一致性校验**（`src/cli.ts:106-112`）：两个变体必须发现**完全相同**的用例集，否则 `"Documentation variants discovered different eval cases."`——这保证对比的是同一批题。

**单个 arm**（`src/docker.ts:161-175`）：

```
docker run … <image> --project docs <file> --testNamePattern '^<evalSet> <caseId>$'
```

正则被转义（`replace(/[.*+?^${}()|[\]\\]/g, "\\$&")`），保证精确匹配而非前缀命中。容器内跑：

```
vitest run --config vitest.evals.config.ts --project docs <file> --testNamePattern … \
  --reporter=vitest-evals/reporter --reporter=json --outputFile=/artifacts/vitest.json
```

### 5.5 配对与 lift 的计算

`src/report.ts` 是统计的核心，规则**很严格**。

**① 观察读取**（`readTaskObservation`，`src/report.ts:136-190`）
从 Vitest JSON 里按 full name 找到那一条断言，必须**恰好一条**。然后分类：

| 结局 | 触发条件 |
|---|---|
| `scored` | 通过 + 有分数（`avgScore`，校验落在 `[0,1]`） |
| `unscored` | 通过但 `avgScore` 为空 |
| `skipped` | status 为 `skipped` / `todo` / `disabled` |
| `pending` | status 为 `pending` |
| `errored` | status 为 `failed`；或断言/用例/报告缺失；或**实际模型 ≠ 计划的模型**；或 `run.errors.length > 0`；或指标非法 |

注意 `failed` 的臂**保留它已经拿到的指标**（partial run），只是结局标记为 `errored`。

**② 配对**（`resolvePair`，`src/report.ts:250-282`）
配对键 = `[evalSet, caseId, model, runNumber]`。一个 pair 合法，当且仅当**每个变体**：预期恰好 1 次、观测恰好 1 次、且那一次是 `scored`。否则该 pair 被**封锁（blocked）**，并记录具体原因：

- `without_docs: design expected 1 run, found 0`
- `with_docs: expected 1 observation, found 2`
- `with_docs: errored`

**③ 头条 lift 的封锁**（`src/report.ts:380`）

```ts
const publishHeadline = blockedPairCount === 0 && pairs.length > 0;
```

**只要一个 eval set 里有任何一个 pair 被封锁，该 eval set 的 pass rate 和 lift 就整体 withheld**（`null`），报告里打印 `"Pass rate withheld because pairs are blocked"`。

**④ lift 的定义**（`src/report.ts:381-397`）

```ts
controlPassRate   = pairs.filter(c => c.control.score   >= 1).length / pairs.length;
treatmentPassRate = pairs.filter(c => c.treatment.score >= 1).length / pairs.length;
lift = treatmentPassRate - controlPassRate;
```

**pass = 分数 ≥ 1**（不是 >0）。差值用 `Number((t - c).toPrecision(15))` 计算，避免浮点噪声。

**⑤ 效率指标是配对均值差**（`summarizeMetric`，`src/report.ts:284-305`）
`totalTokens` / `toolCalls` / `totalMs` / `estimatedCostUsd` 各给 `{eligiblePairs, controlMean, treatmentMean, meanDelta}`——只有两臂都有该指标的 pair 才计入。

**⑥ "缺失 ≠ 0"**（`optionalMetric` / `operationalTotal`）
缺失的指标返回 `undefined`，报告里打印 `"unavailable"`；总量记为 `{availableRuns: 0, total: null}`，而不是 0。

**⑦ flags**（`comparisonFlags`，`src/report.ts:337-358`）

| flag | 含义 |
|---|---|
| `no-lift` | 两臂 pass rate 相等 |
| `negative-delta` | 实验组比对照组差 |
| `control-saturated` | 对照组 pass rate = 1（顶到天花板，提升空间没了） |
| `treatment-saturated` | 实验组 pass rate = 1 |
| `flaky` | 同一 case 的多次运行分数不一致（>=1 与 <1 都出现过） |

**⑧ 报告结构**（`schemaVersion: 3`）

```ts
{
  schemaVersion: 3,
  protocolDigest,          // 报告绑定到产出它的那份协议
  control: "without_docs",
  treatment: "with_docs",
  comparisons: [ { evalSet, totalPairs, eligiblePairs, blockedPairs,
                   controlPassRate, treatmentPassRate, lift, flags: [...],
                   totalTokens, toolCalls, totalMs, estimatedCostUsd } ],
  blockedPairs: [ { evalSet, caseId, model, runNumber, reasons: [...] } ],
  operationalTotals: [ { variant, runs, inputTokens, outputTokens, ..., estimatedCostUsd } ],
}
```

### 5.6 产物目录

每次 `eval:docs` 创建一个 gitignore 的 `.eval/<timestamp>_<uuid>/`：

```
.eval/<2026-12-29T09-40-00.000Z>_<uuid>/
├── protocol.json              模型、镜像 id、cases、tasks、protocolDigest
├── expected-runs.json         完整的计划 cohort（EvalTask[]）
├── observations.jsonl         每行一条 EvalObservation
├── discovery/<variant>/discovered-tests.json
├── tasks/<sha256>/vitest.json 每个隔离 arm 的原生 Vitest JSON
├── <variant>/sessions/<sha256>/session.jsonl   原生 Pi session
├── report.json
└── report.txt
```

session 快照的目录名是 `sha256([evalSet, caseId, variant, model, runNumber])`，`session.jsonl` 权限 `0600`、目录 `0700`。

> **产物里可能有 prompt、模型回复、生成的代码和工具输出**（README 明示）。目录权限是 0700，但**没有加密**。

---

## 6. 关键常量速查

| 常量 | 值 | 位置 |
|---|---|---|
| 变体 | `["without_docs", "with_docs"]` | `src/plan.ts:1` |
| 对照 / 实验组 | `without_docs` / `with_docs` | `src/report.ts:192-193` |
| 文档评测工具白名单 | `read, write, edit, grep, find, ls` | `src/harness.ts:487` |
| 沙箱 uid / gid | `65532` | `src/docker.ts:110-111` |
| 容器入口 | `node --experimental-strip-types docker/entrypoint.ts` | `docker/Dockerfile:36` |
| 镜像标签 | `pi-evals-{sha256(repoRoot)[0:12]}-without-docs:local` 与 `…-with-docs:local`（两个 image id 必须不同） | `src/docker.ts:39-59` |
| 产物目录权限 | `0700`（目录）/ `0600`（session） | `src/cli.ts:130`, `src/report.ts:132-133` |
| 报告 schema | `3` | `src/report.ts:76` |
| 默认每变体重复次数 | `1` | `src/cli.ts:80` |
| 单 case 超时 | 300 000 ms | `vitest.evals.config.ts:18-19` |
| Vitest 并发 | `pool: forks`、`maxWorkers: 1`、`fileParallelism: false` | `vitest.evals.config.ts:6-10` |
| 发票夹具种子 | `77`（LCG） | `evals/codemode-tools.eval.ts:23` |
| 分页大小 | `10` | `evals/codemode-tools.eval.ts:40` |
| TUI 上下文窗口（夹具） | `272 000` | `evals/tui.docs.eval.ts:15` |
| MCP catalog | 42 个服务器 / 1230 个工具 | `lab/catalog/*.json` |
| 文档审计覆盖 | `packages/coding-agent/docs/**/*.md` 共 43 页 | `evals/documentation-audit.eval.ts:35` |

---

## 7. 源码索引

### 7.1 runner

| 关注点 | 位置 |
|---|---|
| CLI 编排 | `packages/evals/src/cli.ts:114-192` |
| CLI 参数解析 | `packages/evals/src/cli.ts:27-86` |
| 两变体用例集一致性校验 | `packages/evals/src/cli.ts:106-112` |
| 任务计划 + 顺序交替 | `packages/evals/src/plan.ts:39-59`（尤其 `:53-54`） |
| 案例身份解析 | `packages/evals/src/plan.ts:21-37` |
| 镜像构建 | `packages/evals/src/docker.ts:38-61` |
| 凭据文件校验 | `packages/evals/src/docker.ts:67-89` |
| 容器参数 | `packages/evals/src/docker.ts:91-124` |
| 容器内用例发现 | `packages/evals/src/docker.ts:137-154` |
| 单 arm 执行 | `packages/evals/src/docker.ts:161-175` |
| agent 运行 | `packages/evals/src/harness.ts:274-471` |
| 环境隔离 | `packages/evals/src/harness.ts:84-102` |
| 降权沙箱 | `packages/evals/src/harness.ts:156-190` |
| transcript 事件抽取 | `packages/evals/src/harness.ts:192-225` |
| 工作区夹具 | `packages/evals/src/harness.ts:227-238` |
| 提示词校验 | `packages/evals/src/harness.ts:259-272` |
| 文档 harness 与工具白名单 | `packages/evals/src/harness.ts:487-539` |
| 观察读取 | `packages/evals/src/report.ts:136-190` |
| 配对 / 封锁规则 | `packages/evals/src/report.ts:250-282` |
| 汇总与 flags | `packages/evals/src/report.ts:337-414` |
| 文本报告格式化 | `packages/evals/src/report.ts:437-484` |
| session 落盘 | `packages/evals/src/report.ts:122-134` |

### 7.2 镜像与入口

| 关注点 | 位置 |
|---|---|
| Dockerfile 各 stage | `packages/evals/docker/Dockerfile:1-45` |
| 入口与镜像自检 | `packages/evals/docker/entrypoint.ts:19-152` |
| 工作区打包进镜像 | `packages/evals/docker/install-runtime.mjs:15-70` |

### 7.3 评测定义

| 关注点 | 位置 |
|---|---|
| 假 provider 服务器 | `packages/evals/evals/acme-server.ts:60-154` |
| 运行时检查助手 | `packages/evals/evals/configured-runtime.ts:55-110` |
| 冒烟 | `packages/evals/evals/smoke.eval.ts` |
| codemode vs tool_search | `packages/evals/evals/codemode-tools.eval.ts` |
| 模型 / 扩展 / provider / 模板 / TUI | `packages/evals/evals/*.docs.eval.ts` |
| 文档审计 | `packages/evals/evals/documentation-audit.eval.ts` |
| lab 主程序 | `packages/evals/lab/lab.ts` |
| lab 假 MCP 扩展 | `packages/evals/lab/extension.ts` |

### 7.4 仓库接线

| 关注点 | 位置 |
|---|---|
| 根入口脚本 | `pi/package.json` → `"eval": "npm run eval --workspace=@earendil-works/pi-evals --"` |
| 单测挂进根 vitest | `pi/vitest.config.ts:59` |
| CI 跑单测的 job | `pi/.github/workflows/ci.yml`（`other` 矩阵项）→ `scripts/test-suite.sh` |
| 被测的提示词 docs 段 | `pi/packages/coding-agent/src/core/system-prompt.ts:181` |
| 文档路径来源 | `pi/packages/coding-agent/src/config.ts:469-482` |

---

## 8. 设计要点与取舍

### 8.1 判分必须是确定性的

包里**没有一个 LLM 裁判**。`StructuredOutputJudge`（结构化 JSON 严格相等）、`ToolCallJudge`（工具调用相等）、`createJudge`（手写 oracle，如 TUI 的 Levenshtein 保留度）都是纯代码。

这带来两个后果：**结果可复现**（同一份 session 必然同一分），**以及**"文档到底有没有用"这种问题必须能被写成"某个结构化输出是否等于某个期望值"。TUI 那个 oracle 就是为了表达"改一处、别弄坏别的"而生的——纯相等做不到。

### 8.2 `judgeThreshold: null` = 低分是数据

README 的原话："A low score is data, not an infrastructure failure."。对比实验里 `0.5` 分不代表这套评测坏了，只代表"这个 agent 在这个任务上只做到一半"。因此：

- 比对型评测一律 `judgeThreshold: null`；
- **Vitest 断言留给"套件不变量被破坏"**（如 smoke 里的 `usage.totalTokens > 0`、audit 里的"必须读过这一页"）；
- 反过来，"pair 被封锁"和"进程退出码非零"承担了"基础设施故障"的信号。

### 8.3 封锁优先于降级

统计上最容易被诱惑的是"少一个 arm 就按现有的算"。这里**不做**：缺一个 arm 就封锁整个 eval set 的头条数字。

理由是配对实验的 lift 只有在两臂都有效时才有意义；用一个残缺的 cohort 算出来的 lift 会把"环境抖动"混进"文档效果"。把失败暴露出来（`reasons: ["with_docs: errored"]`、`exit code 1`）比给一个假精确的数字有用。

同理，"缺失的遥测"记 `null` 而不是 `0`——否则"没测到成本"会变成"成本是零"。

### 8.4 对照组必须同时改两处

只删文件不够：默认系统提示里的 `<docs>` 段点名了 `README.md`、`docs/`、`examples/` 的绝对路径，并说"实现 harness 改动前先读相关文档"。留着这段，控制组模型会去读**不存在**的文件，实验测的就不再是"有没有文档"，而是"读不到文件会怎样"。

所以 `without_docs` = 删四个文档项 **+** 切掉 `<docs>` 段，且两处都由代码**双向校验**（entrypoint 断言文件不存在、harness 断言提示里没有 `<docs>`）。

### 8.5 顺序交替与固定种子

- **arm 顺序按 runNumber 奇偶交替**（`plan.ts:53-54`）：同一对 case，偶数次把实验组放前面，抵消容器冷启动、provider 侧负载等随时间漂移的因素。
- **夹具用固定种子**（发票 LCG seed=77）：`lab/scenarios/invoices.ts` 与 `evals/codemode-tools.eval.ts` 用**同一份生成逻辑**，两套 harness 测的是同一个任务。

### 8.6 模型身份钉死

若某 arm 报告的 `provider/model` 与计划不符，该 arm 直接判 `errored`（`report.ts:162-163`）。否则一次 provider 回落或配置漂移会被静默地当成"实验组表现更好"。

### 8.7 评测源码对模型不可见

两层保障：

1. **文件权限**：`chmod -R go-rwx` 让非特权进程读不到 judge、夹具、`vitest.evals.config.ts`；
2. **主动验证**：`assertSandboxCannotRead()` 以 sandbox uid 起子进程实际去读，读得到就报错；harness 侧还会验证 Vite SSR 转换出的模块同样不可读。

这防的是"模型通过读评测源码来作弊"——比如发现 expected 输出后硬编码。

### 8.8 成本靠"控制范围"而不是靠缓存

**没有任何响应缓存**——每个 arm 都是一次真实的 provider 调用。控成本的手段是控制范围：docs 臂只有 7 个 case、默认每变体只跑 **1** 次、43 个 case 的文档审计**故意不在**默认 `npm run eval` 里（"remains explicit because it scans every documentation page"）。

需要测稳定性时必须显式加 `--runs-per-variant 5`，而且 README 提醒"**一次重复不能确立稳定性**"（`flaky` flag 就是为此存在）。

### 8.9 "实验"和"门禁"是两回事

- `docs` 类是**实验**：两个变体、配对、报 lift，回答"文档有用吗"。
- `audit` 类是**门禁**：单变体、逐页、要求 verdict == `match`，回答"文档现在还准吗"。它失败说明**文档过期了**，不是模型不行。

把两者放在同一个 `vitest` 配置的两个 project 里，正是为了让它们的语义差异保持清晰。

### 8.10 并行是刻意关闭的

Docker runner 里每个 arm 一个容器、**顺序执行**；Vitest 侧 `maxWorkers: 1`、`fileParallelism: false`、`sequence.concurrent: false`。并行只在 lab 里有（`--parallel N`），而且 OAuth 登录的 provider（anthropic / openai-codex / github-copilot）**必须加 `--force` 才允许并行**——并行刷新 token 可能把登录态搞失效（"it happened with Anthropic"）。

顺序执行牺牲了速度，换来的是：并发数不影响 provider 侧的限流与抖动、产物目录写入没有竞争、顺序交替的抗偏差设计才有意义。

---

## 9. 已知局限与坑

**README 明示的**

- **Docker 不能证明 agent 写的代码不用网络**：provider 流量需要容器网络访问，所以真正的控制是**工具白名单**（只给 `read/write/edit/grep/find/ls`），不是容器本身。
- **pair 只有两臂各恰好一个分数才计入**；缺失、重复、跳过、pending、未打分、报错都封锁该 pair；只要有一个被封锁，该 eval set 的头条 pass rate **withheld**。
- **缺失遥测是"不可用"，不是 0**。
- **一次重复不能确立稳定性**。
- **产物可能包含 prompt、回复、生成的代码和工具输出**（密钥泄露风险；目录 0700、session 0600，但未加密）。
- **eval 文件只应包含场景搭建、模型任务和确定性判分**；变体、重复、隔离、身份、持久化、报告**全归外层 runner**。

**代码层面的坑**

| 问题 | 位置 |
|---|---|
| **提示词结构强耦合**：`excludePiDocumentation` 依赖字面标记 `\n<docs>\n` / `\n</docs>` / `\n<cwd>\n`，`verifySystemPrompt` 依赖 `\n<rules>\n`。改 coding-agent 的提示词形状会让 docs 臂直接抛错（响亮地坏，但确实是硬耦合） | `src/harness.ts:264-270, 496-508` |
| **审计评测对真过期文档会失败**：诚实的 `mismatch` 判定 = eval 失败 | `evals/documentation-audit.eval.ts:78` |
| **冒烟精确匹配模型字符串**：`toBe("Paris")`，对措辞漂移脆弱 | `evals/smoke.eval.ts:10` |
| **docs runner 拒绝任何非 docs 文件**；未知 CLI 参数直接抛 `"Unsupported eval argument"` | `src/cli.ts:125, 66` |
| **案例标题里不能出现 `" > "`**，否则身份解析失败 | `src/plan.ts:28-31` |
| **`evals/`、`docker/`、`lab/` 不在仓库的 check 覆盖内**：根 `tsconfig.json:73` 只含 `packages/*/src/**/*` 与 `packages/*/test/**/*`，biome 的 include 同理——所以 `packages/evals/src` 与 `packages/evals/test` 会被检查，而 **`packages/evals/evals/*.eval.ts`、`packages/evals/docker/`、`packages/evals/lab/` 既不 type-check 也不 lint**（`packages/evals/tsconfig.json` 存在但 `npm run check` 不跑它） | `tsconfig.json:73`, `biome.json`, `scripts/check.mjs` |
| **Docker 是硬依赖**：镜像构建需要 `npm ci --ignore-scripts && npm run build:offline` 加镜像内联网安装 | `docker/Dockerfile:5-10` |
| **降权不可逆且必须以 root 起** | `src/harness.ts:167-169` |
| **单次 prompt，不重试**：`stopReason` 只接受 `stop` / `toolUse` | `src/harness.ts:249-253` |
| **成本是模型价格表的估算**，零价模型直接缺失 | `src/harness.ts:394-397` |
| **没有 CI 门禁**：agent 行为或文档的回归，只有真人跑 `npm run eval` 才会被发现 | — |
