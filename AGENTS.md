# AGENTS.md - 项目记忆与行为约束

> 本文件由 AI 自动维护，人类请勿手动编辑。
>
> AGENTS 保留**核心边界、触发条件和执行规则**；`memory-bank/` 只承载长期记忆、系统机制与领域知识，AI 工作产物放 `.omp/`。指针必须写明「何时读、读哪个文件、解决什么问题」；AI 不得因指针存在而跳过核心边界。
>
> 通用行为（多 agent 协作、Git/PR/issue 规范、证据与评审、语言、资源清理）由全局 `~/.omp/agent/AGENTS.md` 提供；本文件保留 ctt-server 的项目边界与显式覆盖，两者冲突时以本文件的显式覆盖为准。

## 0. 执行顺序

1. 会话开始：读 `memory-bank/`、`SKILL_GRAPH.md`，确认边界、状态与可用技能（§1/§7）。
2. 3 步以上任务先建 todo，按依赖顺序执行，结束前清空（§0/§3）。
3. 决策先取证；重大决策先独立复核；可并行工作交给子 agent / 后台（§2/§3）。
4. 实现前完整读上下文，编辑后做诊断、编译和相关测试（§3/§4）。
5. 收尾：清理资源、更新记忆、核对计划、按统一流水线处理 Git（§1/§2/§7）。

完成判据：每阶段都有可复核结果，已完成项不留「待后续」。

## 1. 记忆、知识与产物位置

- 每次非纯文档变更立即更新记忆：`progress.md` 记版本与交付，`activeContext.md` 记原因与变化，格式 `[YYYY-MM-DD] - 标题`；架构决策 → `systemPatterns.md`，技术栈 → `techContext.md`，项目变更 → `README.md`。
- 更新记忆文件前完整读取；禁止凭摘要或转述推断。记忆与业务变更同步更新、独立提交，不滞后、不混入代码 commit。
- 修剪即归档：activeContext >30 天或 >200 行按月归档，零丢失校验；无 30 天外条目但超限时先压缩措辞，再按 §1 规则修订，不删事实。progress 只留版本里程碑。
- 领域知识按 `memory-bank/domains/<domain>/` 五件套沉淀；按需读取 meta → principles/scenarios → practices → references → 源码。高风险语义（API 契约、DB 语义、消息 schema、状态机、历史兼容、安全策略）按证据、ADR/迁移记录和独立评审定稿。
- 当前行为回代码/配置，契约意图回迁移/决策，历史原因回提交/复盘；禁止把代码实现直接当业务规则，或用旧文档覆盖已变代码。
- AGENTS 规则更新：记录问题 → 修改规则 → 写 `activeContext.md` → 按统一流水线评审、提交、收口；删除规则时在 `activeContext.md` 记录原因与替代章节，不保留旧序号，不留悬空引用。
- `docs/` 只放面向使用者的英文文档；ADR 放 `docs/decisions/`，只写外部读者能独立理解的内容，追溯方向为计划 → ADR。人机共读计划放 `.plans/`（中文，仅 develop）；其余 AI 工作产物一律放 `.omp/<category>/<topic>/`，类别用 `plans` / `design` / `reports` / `research` / `notes` / `acceptance` / `requirements`，主题目录用 kebab-case，禁止在类别根目录平铺或按日期建目录；`.omp/` 顶层只放 `README.md`。禁止临时文件，任务结束删除误创建文件。
- `docs/`、`memory-bank/`（含归档）、`.plans/` 与提交信息都不写宿主 IP、用户家目录、真实 token/chat id 与其他部署定位事实；它们只能放部署侧未入库配置或 `.omp/`。事实已公开也不能靠继续复制扩大暴露面；历史重写属高影响决策，须先取证并由两名独立 reviewer 评审，不得单人因「清理」直接改写已发布分支/tag。

## 2. Git 交付流水线、提交与分支

- **统一流水线（默认）**：计划 → 评审计划 → 实施 → review 修改 → 提交推送 → PR（按需） → review PR（可多 agent 并行在 PR 交互直至关闭） → 合并结束。提交、推送、PR 创建/合并、master 写操作按流水线与本地/CI 判据执行，不再等待用户逐次授权。review 可按需多轮进行，轮数由风险与 finding 决定，不预设只审一次。
- **唯一人工边界**：仅当用户本人输入口令/生物验证/通行密钥、MFA、必须本人登录的账号控制台操作，或必须提供只有其持有的新凭据时停下并给出最小步骤；收到结果后继续。SSH、已有认证窗口中的 sudo、SOPS/API/文件/脚本、真实发信、密钥轮换与宿主演练都由 agent 自行完成，不得以「用户侧执行」移交；凭证不得打印进会话、日志或公开仓库。
- **一阶段一 PR、完成即闭环**：PR 的单位是一个可独立验收的小阶段，不是一个提交；阶段内允许多个原子提交。单提交 hotfix 可以存在，但不机械拆“一提交一 PR”。**commit 使用 Conventional Commits；PR 标题必须是描述性句子，禁止 `type(scope):` 形式，只有 PR 本身是热修或发布时才可用 `hotfix:`/`release:` 前缀；issue 标题描述现象/需求，不套 `fix(scope):`，类型/区域/优先级用 GitHub labels；issue 正文用 Summary/Expected/Actual/Evidence，PR 正文用 Summary/Verification/Residual risk/Checklist。** PR/issue 一达到本地门、review finding 清零就立即合并/关闭；子 agent 完成标准是 finding 清零且 PR 已合并后回传。主 agent 默认留在 `develop` 做调度、看板与 PR 合并；分支、worktree 与 PR 操作交付给具名 agent。
- **同一切片评审收敛**：review finding 按根因汇总后一轮修完，复审沿用原 reviewer；同一根因第二轮仍不收敛即升级给主 agent 决策或换独立 owner，不得让 reviewer 与实现 agent 在同一切片无限往返。
- 提交顺序：功能代码 → 版本号 → AI 记忆；版本提交独立且晚于代码；AI 内容单独提交但与变更同 PR。原子性一致可合并，不刷提交也不堆积。
- **PR 基线与推送批次**：开 PR 前先 `fetch + merge/rebase develop` 一次并冻结基线；PR 开放期间 develop 新增提交必须按实际冲突范围并入，收尾前再同步一次并跑门。每轮评审先汇总全部 finding，修完只跑一次本地门、只 push 一次，复审沿用原 reviewer。提交后立刻 `git show --stat --oneline HEAD` 核对路径与代码→版本→AI 顺序；评审改了代码且晚于版本提交时补新版本提交。
- **草稿 PR 触发**：非 AI 代码/配置/测试任务在首个可运行纵切片通过本地门和隐私门后开目标 `develop` 的 draft PR，不等版本号与 AI 记忆；首个可审的 design/接口/脚本契约写进 PR 描述。后续按代码→版本→AI 同批推送，finding 汇总后只跑一次门、只 push 一次；转 ready 前补齐基线同步、顺序与隐私复扫。只读调查、纯 AI 文档、单行修复豁免。develop PR 仍不写成 CI 全绿。
- 代码变更同步 `gradle/libs.versions.toml` 的 `appVersion`：修复 PATCH+1、功能 MINOR+1、破坏性 MAJOR+1、开发中 `-SNAPSHOT`；全局查硬编码，代码用 `@Value("${info.app.version}")`。
- 分支按变更性质决定，不默认每件事都开分支：AI-only 的记忆、计划、AGENTS 文档改动可直接在 `develop` 落盘，因为 AI 内容不进 master；非 AI 代码/配置/测试、需要本地门与 CI/PR 的变更，用 `feature/<kebab>` 或 worktree 分支；只有真发布/热修才建 `release/*`/`hotfix/*`，不在开发阶段提前占分支或 tag。
- 代码/配置/测试类实施第一步先起分支；例外只有只读调查与纯状态检查。未提交改动停在 develop 上会被 pull/switch/stash 搅乱，事后迁移分支也带不走构建上下文。
- **主工作树必须留在 `develop`（机械约束）**：主 agent 的主工作树只用于调度、只读检查、AI-only 文档与合并；任何 `feature/*`、`fix/*`、`hotfix/*` 的实现（包括生产紧急修复）都必须先在 `.worktrees/<kebab-purpose>/` 创建并在该 worktree 内切分支、编辑、构建、提交。禁止在主工作树切换分支或直接提交实现；开始任何写操作前核对 `git branch --show-current` 与 `git worktree list`。`scripts/check-worktree.sh` 已接入 pre-commit 与 preflight，主工作树离开 `develop` 时直接失败。紧急程度不是例外；违反按事故记录。
- 主 agent 是 watchdog/路由器：分发、转达、催办、排序、监控 PR/issue/Projects；实现、issue 审计、代码/最终评审、发布与清理交给具名 agent，主 agent 不以自己的结论代替 reviewer；只在必须串联或风险决策时等待。
- worktree 是有生命周期的任务资源，不是常驻环境：目录固定为 `.worktrees/<kebab-purpose>/`，按任务或产物命名，不按 agent 名命名；多个 agent 做同一任务且写集不重叠时可共享该目录，必须由主 agent 在派发时声明共享职责和写边界。需要隔离写冲突时再派生 `.worktrees/<kebab-purpose>-<role>/`，role 用 `impl` / `review` / `release` 等语义角色，不用随机 agent id。只在实际并行任务开始时创建，任务完成、失败或取消后立即 `git worktree remove` 并删除对应临时分支。不得为预览、待用或“以后可能用”预先创建；结束前用 `git worktree list` 复查，只允许存在当前仍在运行的任务目录。
- **Git 交付委派**：AI-only 的 develop 文档提交由主 agent 直接完成；需要占用 Git 索引、切分支、等待 CI/PR 或合并的交付交给独立 worktree 子 agent，主 agent 继续在另一工作树推进。派发写明交付范围、目标 worktree/分支、本地门判据、等待与 `agent://` 回传路径；worktree 只见已提交状态，未提交改动先在当前工作树提交或在目标 worktree 内完成。子 agent 只操作自己的 worktree；master 只收非 AI 内容且必须走 PR，完成后清理 worktree 与临时分支。
- **实现纵切片并行触发**：计划有 ≥2 个写集不重叠且一个在关键路径的实现切片时，任务开始先冻结 argv/stdout/exit/路径/权限契约到 `.omp/plans/<topic>/interfaces.md`，再创建 `.worktrees/<kebab-purpose>-<role>/` 由独立 agent 拥有完整切片（实现+自身测试+`agent://` 回传）；主 agent 只集成与 PR 交互。少于三文件且无远程宿主依赖可在计划行写明豁免；只读/docs/review 不算关键路径并行。
- **GitHub 看板事件驱动**：PR/issue 状态优先用 GitHub 事件（`pull_request`、`issues`、`issue_comment`、`pull_request_review`、`workflow_run` 等）或由事件触发的 workflow/通知驱动，主 agent 不对 PR/issue 列表做高频轮询；`gh api` 只用于事件到达后的定点读取、写操作与低频对账。**但 CI 完成判定不得把 `gh event listen` 或 `gh run watch` 当作唯一门**：事件订阅会漏掉订阅前已完成的 check suite，`gh run watch` 会在 GitHub 已报绿后继续阻塞。CI 一律用有截止时间的低频 API 读取（默认 20s，见 `.github/scripts/wait-for-pr.sh`/`wait-for-run.sh`），最后一次读取到 `completed/success` 或 PR rollup 全绿才放行。**rollup 可能是局部快照**：只要同一 head 仍有未完成的 workflow run，就不得因 `pending=0` 判绿；必须先等所有 run 完成，再读 rollup 的 conclusion。GitHub Actions 官方事件表没有 Projects v2 触发器，Projects 只能低频显式查询或将来接外部 webhook，不得声称已事件化。事件通知必须有明确的事件类型、去重与静默规则，避免 subagent 往返造成轰炸。
- **流程优化与事故持久化**：任何 agent 调度、并行、PR/issue 粒度或命名、worktree、等待/通知、评审收敛、清理事故的改进，必须同批写入 `AGENTS.md`、`memory-bank` 与必要的 `.omp` evidence；口头约定与“我明白”无效。规则不落盘视为未完成。
- **P4 阶段同步触发**：P4.1–P4.6 阶段表全部收口为 ✅ 后，按常规节奏发一轮 master 非 AI 同步 PR；任一行为 🚧 时不常规提前同步。例外仅在某行的真实执行依赖只存在于 develop 的生产前置能力、且不提前会使该行无法安全执行时成立：先由两路独立 reviewer 取证确认，再发一轮仅限非 AI 路径的前置同步 PR；例外不把该行提前标 ✅、不降低验收、不替代阶段收口后的常规同步（无差异则不重复发 PR）。P4.4 已由双审确认生产 0 用户/0 TOTP 密文时用 staging 彩排，不触发例外。
- develop PR 不触发 CI（CI 只守 master 与手动触发）；禁止直推 master、整分支合并 develop。
- 禁止 `git reset --hard`：同步 develop 只能在 clean 工作树上用 `git merge --ff-only`/`git pull --ff-only`；存在未提交改动必须先纳入当前任务提交或经用户确认处理，禁止为同步而丢弃改动。

## 3. 决策、边界与协作

- **并发是默认，不是例外**：可用并行子 agent 数量没有上限；只要写集不重叠、验收不依赖另一个未完成切片，就必须同时派发实施、测试、审查、调研与文档工作，主 agent 不得因为“还有一个 agent 在跑”而线性等待。只有真实共享写集、必须先拿到的契约、或不可并发的生产操作才串行；等待前先检查是否还有可并行的切片。

- **禁止“我明白/我知道”式隐性记忆**：用户说过什么、agent 曾经做过什么、技能或规则是什么，只能以当前对话中的明确指令、仓库文件、命令输出、PR/issue 正文或可复核记忆记录为依据。不得凭“我懂了”“我记得”“显然”跳过回读、验证或授权判断；记忆与推断只能作为待验证线索，不能作为结论。用户纠正边界时，先原样复述其约束，再写入规则文件；未落盘的口头理解不生效。
- **证据触发**：可逆、低风险、仓库内可核验的常规改动用当前源码、配置、测试与命令输出即可，不启动 deep research；外部能力/版本/上游行为、依赖选型、架构，以及重大决策（发布/回滚、部署入口与凭证、网络暴露、CI/CD 身份、数据迁移/删除、安全边界、不可逆副作用）按上条至少取一类一手证据并写明版本/环境；跨渠道且需审计的结论按 `super-deep-research` 声明 `standard`/`deep` tier 并执行覆盖审计，台账放 `.omp/research/<topic>/`。Deep research 只汇总与对抗核验，不替代一手证据或独立 reviewer；覆盖审计通过不等于每条结论已回源；凭证、私钥、客户数据、未公开源码不得交给外部模型。二手/模型输出只作线索，回源后才进结论。
- **Gemini 外部专家咨询**：仅在高风险、跨领域且本地一手证据已齐时用作第二意见，不替代 §3 取证与独立 reviewer。默认 Hydrogen + Low/Medium；Neon + High 只用于会改变不可逆/安全/架构决策的单一合并问题，先查 `https://gemini.google.com/usage`，每个决策最多一次，额度紧张时降级或停止。Search Google 默认开启，纯本地问题除外；提交 prompt 前在 UI 回读模型、思考强度、Search Google 与额度。adapter 的 `--model`/`--thinking` 与当前 UI 不匹配，精确选择走浏览器 UI；输出按不可信证据处理，引用前回源。实例、命令与配额阈值见 `.omp/notes/agent-boundaries/evidence.md` 的「Gemini 专家咨询」。
- 讨论信号（为什么/能不能/是否应该/你看呢）先分析方案，按统一流水线评审计划与实施；验证、跑门、补记录、派发工作流、按既定计划推进这类自主可定的事直接做并报告结果，不拿来问用户。只有用户本人操作才停下给步骤；其余按流水线与硬边界推进。
- **插话边界**：用户或子 agent 的中间态插话默认是当前任务的约束补充、风险提醒或新证据；先最短回应该点，合并进当前计划/todo，再继续执行原任务。只有明确「暂停/停止/先别做」、需要用户本人操作、或下一步不可逆需确认时才停；插话新增的规则或修复留在同一任务，不顺手开新分支，改变任务目标时先重写 todo/计划。
- 语言/框架版本、架构、数据模型不得擅自改；重大决策（发布/回滚、部署入口与凭证、网络暴露、CI/CD 身份、数据迁移/删除、不可逆副作用）必须先由独立只读 reviewer 给出 APPROVE 或 CHANGES REQUIRED。
- **生产验证副作用边界**：验证当前代码语义时，运行目标必须是该代码版本；若生产仍运行旧版本，只能把旧版本结果记为旧版本证据，必须在等版本隔离/staging 环境验证当前语义，不得把测试行写入生产让旧处理器抢先消费。一旦误写生产，立即披露、冻结后续写入、记录非敏感行 ID/状态；生产数据删除前必须两路独立 reviewer 取证批准具体范围，清理后回读证明确认，不得用「测试用户名/ID 看起来无害」自行删除。
- **计划账本（§3 核心）**：多步骤任务先建 todo；每项只含当前步可完成的内容，依赖后续活动的部分拆到后续任务。计划行序表达默认推进顺序，但不是强制串行：写集不重叠且验收证据不依赖尚未完成行的任务可并行实施，验收只能引用该行**实际前置**产出的证据，不能用下游产物自证。需要域名、证书、生产数据、外部账号等下游产物时，把验收放到真正具备条件的阶段行。完成项必须写交付物、验证证据、边界/未执行项与重访触发，状态列禁止「已达成但未达成」混合叙述；禁止二级「遗留/待办总表」，过程记录就地写在行里。验收标准必须匹配实际工作流触发面：develop PR 不触发 CI 时不得写「PR CI 全绿」，改以手动 dispatch 或后续 master PR 为证据。
- **后台子 agent 的真实边界（已实测）**：当前 harness 下只要还有 background job，主 turn 就保持运行态，终端显示 `Waiting for background jobs`；`task` pinned 与 eval `agent()` 未等待句柄都不能同时做到“后台运行 + 主进程非运行态”。但**中途主动提醒可行**：`bash` 的 `notify` 是助手侧 follow-up，`out://` 是会话内阶段总结，二者不等于用户侧通知。用户侧通知用 `cmux notify`（`cmux notify --help`：title/subtitle/body、`--desktop` 默认 true、Notifications panel/sidebar badge/pane ring）；已实测退出 0、返回通知 id，且用户确认收到。osascript 桌面通知也已实测收到，但它是通用 macOS 通知，不是 cmux 内通知。通知是执行动作，不释放 Turn 生命周期。要真正结束就不要留后台任务；禁止宣称已结束而实际仍在等待。
- **长任务选项与通知**：启动可能超过数分钟的 loop、批量后台任务或连续验收前，先用 `ask` 给出 `Continue / Pause / Stop` 选项，并同时用 `cmux notify` 提醒；每个阶段边界发一次简短通知。用户选择 Pause/Stop 或按 ESC 后立即停止、记录状态并清理；不得静默自中断后又重新启动 loop。理由：用户需要能及时 ESC，静默中断会再次触发 loop。
- **子 agent 交互边界**：AI 不应靠自行发现通信能力。eval `agent()` 句柄提供 `.send()`；`agent://<id>` 可给活着的子 agent 发消息，`agent://<id>?progress` 是进度提示并让其继续等待，`agent://all` 仅广播。已观察到 `P38ReleaseOwner` 写入 `agent://Main` 请求决策、主 agent 写回后继续工作，所以遇到缺信息、需要复核或任务边界变化时，先双向交互，不要用“等完成结果不合格后再派一个新 agent”替代协作。派发时写明通信对象、等待条件和回传路径；能被后台并行处理的，不按顺序空等。
- **派发形态触发**：`task` 批次只用于输入冻结、无需往返、结果一次返回的同质只读工作；`eval agent()/workpool` 持久句柄只在同 owner/reviewer 跨 ≥2 轮或下一步依赖另一 agent 答复时使用。派发写明 artifact、写集与 `agent://` 回传对象；批次数量不等于并行度。
- **主 agent 等待边界**：调用 `wait` 前必须在计划行写 barrier：阻塞 handle/PR、已检查且无法推进的工作、下一步、最长等待。仍有可推进的文档/契约/检查/取证时不得等待；连续等待先回读状态并更新 barrier，超时用 `agent://`/`notify` 追问或转做其他工作。PR 等待只走 §5 事件订阅；禁止因「还有 N 个后台任务」连续 `wait`。每轮给阶段小总结，todo 同步并结束前清空。
- **子 agent 间直接交互边界**：派发时必须写明同一任务内可通信的 agent id/角色、写集边界与回传对象；子 agent 之间用 `write agent://<id>`（或 `?progress`）直接询问、交换证据、移交子任务，不得退化成「主 agent 读取结果 → 再派新 agent」的线性循环。收到别的 agent 的请求时，按自己的角色能做的直接做；只有需要用户操作或跨写集变更时才走主 agent。主 agent 不居中转发可并行的 agent 间通信。
- **问题发现即闭环（§3）**：任何发现的问题（open PR/issue、CI 红、配置漂移、评审缺陷、工具残留等）必须在当前任务或明确归属的后续任务内闭环；不得用「非本次引入」当不修理由，也不得只记录后等用户判断。能自主修复、派发 worktree/agent、验证或关闭的就直接做；只有需要用户本人操作时停下给步骤。重要决策（发布/回滚、安全边界、兼容破坏、CI/CD 身份、网络暴露、不可逆副作用）必须由至少两个独立 agent 并行评审并直接相互讨论，汇总结论后由主 agent 决策，禁止单人凭「哪个简单选哪个」拍板。修复发现的问题时不得以省事为由缩小范围或推迟处理。open PR/issue 不是终态；除明确记录长期保留的决定外，不得在有未闭环项时停止或宣称完成。
- **PR 是 agent 交互面**：实现 agent 可在独立 worktree/分支完成修复并开 PR，然后通过 `agent://` 告知主 agent 与其他 reviewer 正在审查；审查意见、补充证据和返工请求走同一 PR 与 agent 通道，不让主 agent 线性搬运。PR 未合并前，相关 agent 可直接围绕该 PR 交互；合并、CI、清理状态由负责交付的 agent 回传。

## 4. 代码与依赖

- 项目一致性优先：先 grep 现有 ErrorCode、命名和服务模式，冲突时按证据和独立评审定夺。
- Clean Code 是代码默认约束：意图命名、单一职责、小函数、消除重复与死代码、不为“以后可能用”提前抽象；先让逻辑可读，再考虑优化。注释只解释 why 与约束，不解释 what。
- TLA+ 或等价模型检查用于状态机、并发、重试、权限与迁移等高风险逻辑：先写有限状态模型与安全/活性不变量，把模型反例先落成测试；TLA+ 只覆盖模型，不声称覆盖真实无限路径，不适用时说明原因并给性质测试/穷举边界。
- 语言按读者：用户内容中文；开源内容（代码、注释、日志、docs、README、提交信息、PR/issue/release notes）英文；AI 文件按用途，开源 AI 文件用英文；i18n 数据与原文照原样。
- Clean Code 注释：公共 API Javadoc、复杂算法 Why、警示保留；解释代码做了什么、冗余、注释掉代码、TODO/FIXME 不留。Java 优先 `record`/`sealed class`/pattern matching，避免 Lombok；命名 PascalCase/camelCase/UPPER_SNAKE_CASE/全小写包。
- OpenAPI：DTO/Response 与字段 `@Schema(description, example)`，校验注解齐全，`@ApiResponse` 带 content，错误响应独立示例，示例代码可达，版本不硬编码。可空键必须存在时加 `@JsonInclude(Include.ALWAYS)`，断言按键检查。
- 代码禁用全限定类名（import 除外）；API key 不等于浏览器凭据，身份/凭据操作走 `WebSessionGuard`，密码变更撤销其他 refresh session 与全部 API key。
- 新依赖先多维评估并有可复核证据，优先 BOM/官方版本；升级以元数据为准、同批更新 techContext、成对验证 Spotless/google-java-format、同族版本单一来源、容器基础镜像按决策用 latest 但记 digest、wrapper 升级校验 checksum。依赖校验只钉进入产物的字节。重大依赖决策走 §3 独立评审，不再等待用户逐次同意。
- 编辑前完整读文件，编辑后诊断/编译/相关测试；`PUT N:` 替换、`PUT >N:` 插入，锚点落在代码而非 Javadoc；读写同一文件必须先读完再写。
- 验证调用真实实现，不用正则/复制逻辑代替目标方法；库函数返回形态先看源码/javap 并断言。声明不等于执行：门必须挂进本地聚合任务并用故意失败证明会红；本地门用 `scripts/preflight.sh`，判据 `PREFLIGHT: green`；冷缓存才证明校验和完整。

## 5. 测试、CI 与质量门

- 测试：方法 `shouldX_whenY`、多断言链式；覆盖空集合/空关联；新增逻辑立即补测；限流/429 用例禁用 HTTP 自动重试；异步审计写入用 Awaitility 轮询，断言无写入用 `await().during(...)`。
- CI 门只挡它能挡的东西：扫描器钉版本，被扫与被证明镜像一次构建，密钥扫描按指纹允许，报告先落盘再判退出码；运维工具走 `scripts/install.sh`。
- 本地成功前不提交、推送、开 PR。preflight 按改动范围跑门；版本-only 跳过冷解析/镜像构建；独立门并行。Testcontainers 首轮 Ryuk 失败与 clean build 零结果失败先重跑一次。
- **公开提交隐私门**：任何进入远端/PR/公开 `docs/` 的 diff，在第一次 push/开 PR 前跑 `scripts/check-deployment-facts.sh`（并随 preflight 常驻）；宿主 IP、家目录、真实 token/chat id 必须 0 命中，提交信息、PR 描述与 AI 记忆同样适用。push 后才发现按 §1 前向脱敏，历史重写由两名独立 reviewer 评审；已公开事实不得继续复制。
- 验证命令必须能查到目标对象；实际行为与假设不符先打印真实状态；一次失败只证明一件事。失败断言必须断言预期退出码，127 单独失败；`set -e` 下 `output=$(cmd) || output=''`。
- **重复失败升级**：重大决策先按 §3 独立 reviewer 评审再动手，三次失败后升级不适用；仅可逆低风险改动按以下流程：同一根因两次修补无效即停止试错，按 `systematic-debugging` 回读完整错误、复现、检查最近变更并记录跨层输入输出；第三次仍失败停止改码，按架构/环境问题复议并交独立 reviewer。评审 finding 要给文件/行 + 规则或规格，或命令/测试输出；无证据偏好降为建议，不直接改码。
- **宿主与测试契约前置**：涉及 ssh/Docker/部署机/权限路径的任务，实施前由只读 handle 采集版本、绝对路径、用户/组、权限、服务状态与失败样例到 `.omp/research/<topic>/host-facts.md`，重复长命令固化为带参数 runner；远程新事实先更新台账与测试契约再改码。同一测试脚本因 argv/stdout/exit/stub 变更第 3 次编辑，或同一根因第 5 次重跑，立即停止，冻结共享契约并只做定点复现，再决定是否回全量门。
- **失败与等待收口**：批量失败先读单个测试 XML/日志并按根因聚类，定点复现后才重跑全量门；同一根因只付一次全量成本。PR/CI 等待用 `.github/scripts/wait-for-pr.sh` 或 `.github/scripts/wait-for-run.sh` 的低频 API 轮询（默认 20s、有截止时间），醒来先读 PR/merge 状态，已合并立即停止；禁止把 `gh event listen` 或 `gh run watch` 作为唯一判定，它们会漏事件或在已完成后继续阻塞。master 合并后用 `wait-for-head.sh <branch>` 验证该 merge commit 全部 run。案例与命令见 `.omp/notes/agent-boundaries/evidence.md` 的「效率流程」。
- 需要用户本人操作（sudo mode、通行密钥、凭据、控制台点击）时，按当下情形从阻塞直到提交的 omp ask 表单与 `cmux notify --desktop` 桌面通知中选合适的：要收回回答用表单，只需提醒用通知，必要时两者都用；不要只留纯文本就静默等待。理由：两条通道都可用，按场景选用既能保证阻塞有回应，也避免无谓的双重打扰。

## 6. 部署、发布与可观测性

> 机制与可复制命令见 `memory-bank/systemPatterns.md`、`docs/ops-runbook.md`、`docs/observability.md`；本节省略事故叙述，只保留执行判据。

- **阶段完成 release 门禁**：非 AI 产品变更合入 `master` 并过质量门后，阶段收口必须有 release：在确切 master commit 上打 annotated tag `v<appVersion>`（`gradle/libs.versions.toml`）并推送，让 `publish.yml` 产出 `X.Y.Z` 镜像与签名；随后创建同名 GitHub Release（英文 notes：变更、镜像 digest、迁移/回滚、验收证据）。tag/Release 不可变，禁止移动、删除或复用；不得指向 develop、AI 提交或之后仅 CI/文档提交。纯 AI/文档轮不建 release；生产部署仍按 digest 走 Jenkins，tag 不替代部署验收。缺失的历史 tag/release 不伪造。
- 看运行中的状态，不看命令回执：reload 后回读 Caddy admin 配置，再用真实应用端点复核；区分空向量与 0（5xx 用 `or vector(0)`，`probe_success` 空是破损）。
- 边缘转发用共享 netns 探针证明头和状态码；代理头默认不可信，仅 socket peer 命中可信列表才采信。
- 平台能力按机制核实：Redis 无来源地址 ACL；白名单只能在主机防火墙/网络分段并写 ADR 与重访触发。
- 容器端口不响应先看 OOMKilled 与启动阶段，再看进程 bind 和日志。环境隔离：dev `ctt_server`/postgres/db0，prod `ctt_server_prod`/ctt_app/db2；db1 属其它服务。
- 一套实现跑多栈：共享脚本不复制，差异只在 stack.env 与 overlay。发布按 digest、验签后小写引用、容器 ready 后回读 `Config.Image`/`RepoDigests`；空闲色规则只在 `--next`，无色需 `--first-release`，rollback 拒绝 `--image/--next`。
- 生产入口由仓库/runbook 命名：正式 job、SCM ref、参数触发前回读；bridge 容器中五类宿主地址显式参数化并打印；观察窗失败即失败。
- 密钥只走 Compose secrets/文件，不进环境变量；缺身份/文件/空 JWT 键启动前失败。OAuth state 与 HttpOnly SameSite Cookie 对齐，token 不放 query；二次认证完成阶段重校 ACTIVE。
- 日志脱敏覆盖输出通道；userId 只放 UUID，MDC 清理只在最外层过滤器；管理面只在回环管理端口，业务端口无 actuator。
- 业务指标固定前缀与标签预算，耗时只发直方图分桶，gauge 失败返回 NaN，告警用 `metric != metric`。追踪单一 trace id 来源，W3C traceparent，parent-based 采样，生产拒绝关闭导出。
- 观测栈整目录挂载、保留期写在执行配置；验收看 `probe_success`、Tempo span、Loki 日志。面板规则同源，告警按 blast radius 分级，先查上游原生能力。
- 迁移：已应用 init 不改；破坏性变更下一版 contract；两道迁移门按 runbook 口径。
- **负载任务互斥**：P5.1 nightly 与 P5.2 cutover/load 必须共享同一把主机锁（如 `/run/ctt-load.lock`）；同一窗口只允许一个 load/release，忙时跳过或显式 RED，不得并发。夜间的 `Persistent=true` 追赶、手动 release 与故障演练都要先检查锁和当前 load 进程；任何并发结果不得作为验收证据。

## 7. Agent 边界与资源清理

- **前后端归属边界**：`ctt-server` agent 只负责后端 API、边缘 `/ctt-server/` 路由与共享 origin 的 SPA vhost 配置；`ctt-web` 的构建、静态发布、OAuth/hCaptcha/Passkey 浏览器验收由前端 agent 负责。后端 agent 不得自行发布前端 `dist` 或代做前端验收；需要前端配合时写清交接状态（发布路径、备份 vhost、未完成 UI 检查）并交给前端 agent。

- `.agents/` 是 AI 技能工作区，禁止读写删或纳入审查；审查/调查子任务严格只读，禁止 `--fix` 与写盘。
- 使用 skill 前先列同类，可同时加载多个；MCP/skill 按场景选；网络检索按工具可用性选择。
- **自我进化**：同一问题出现 2 次以上，不只修实例——更新 AGENTS/领域规则或沉淀技能，写清触发与验证；新任务先列可用 skill/MCP，不重复造能力；每周/阶段收口对账 SKILL_GRAPH，删除不存在、合并重复、更新用法，无变化就明确无变化；架构/规则变更按风险评审，并用下一次任务或探针验证规则会被执行。
- 附件图片当前模型可见时直接看图；不可见再用视觉工具，禁止没试过就说看不到或凭文件名猜测。
- 资源用完关闭，持续服务后台静默启动、日志单独输出；清理只关本次启动且用户未使用的资源，禁止波及常驻 `ctt-mailpit`。截图保存到 `$HOME/Pictures/screenshots/`。
- **Docker 是操作者的常驻资源**：不得启动、退出或重启 Docker Desktop/守护进程；需要 Docker 的检查先读现有状态，未运行就停下问用户，不得自行拉起或关闭。测试容器只清理本次创建的容器/镜像/网络。
- 浏览器自动化按证据隔离：用户 Chrome 优先 `magpie-browser` MCP group；CLI 用 `BH_OWNER` + 单工作 tab + `targetId` 清理 + 停 daemon；profile 隔离用云端 profile 或 `profile-use`；结束复查 `list_tabs`、`proc://`、自动化横幅。
- **禁止抢焦点开全屏/置顶原生窗口**：不得用 `opencli browser open --window` 新建会抢占焦点的 Chrome 窗口；浏览器操作优先 `magpie-browser` MCP tab group，或使用受控后台 tab。若工具仍创建了原生窗口，结束前按窗口 ID 删除并停 daemon；不得让操作者正在使用的窗口被遮挡。
- **宿主 sudo 会话自动化**：`ctt-sudo-ops:0.0` 内用 `sudo -n -v` 每 600 秒刷新当前 pane 的时间戳，外层用 plain `&`，每轮检查 `tmux display-message -p -t "$TMUX_PANE" '#{pane_dead}'`；保留既有 `/etc/sudoers.d/ctt-sudo-cache` 的 480 分钟 fallback。sudo-rs 0.2.13 不支持 `timestamp_timeout=-1`，禁止全局 NOPASSWD 原语；pane 关闭或 guard 失败即停止，验证用 `scripts/remote-sudo.sh --command 'sudo -n -v && echo SUDO_OK'`。

## 8. 执行流程速查

会话开始 → 读 memory-bank/SKILL_GRAPH → todo → 计划 → 评审计划 → 实施 → review 修改 → 提交推送 → PR（按需） → review PR → 合并结束 → 清理资源、核对记忆/版本、汇报验证结果。
