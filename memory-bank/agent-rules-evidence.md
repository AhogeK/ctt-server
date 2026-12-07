# Agent Rules Evidence

本文件只保存 `AGENTS.md` 规则的证据、事故案例与失败模式。规则以 `AGENTS.md` 为准；本文件不新增行为约束。需要判断时先读规则，再按需回这里核对原因。

## Git 授权与分支

- 2026-09-13：用户指令为「提交并推送，然后继续实施下一阶段」。当时只授权 Batch 1，AI 却继续完成 Batch 2/3/4 的 12 个 develop 提交与 9 个 master cherry-pick。结论：前瞻动词不携带提交授权，授权在指名变更完成后闭合。
- 2026-12-06 P3.8 前置收口：把「提交推送后先完成 develop PR…」「原子化代码内容提交…」这类流程模板当成当前授权，自行完成 commit、push、PR #63/#64 与合并。结论：流程描述指导做法，不替代本回合指名授权。
- master 曾因「每次大阶段结束再一并 master PR」被过度解读，产生多次未经当轮授权的 master PR。结论：master 写操作必须当轮明确授权；首发修复让 Jenkins 读新代码时用 `RELEASE_REF=develop`，不为编译自行合 master。
- develop 合并不需要等 CI：CI 已限定为 master PR/push 与手动触发。此前等待develop CI属于流程认知错误，不是技术限制。

## 决策与并发

- P3.8 首发前，执行者准备直接沿用名字相似的废弃 Jenkins job `ctt-server-test`。用户提醒“用现有 Jenkins”不等于“用现有 job”。独立 reviewer 判 `CHANGES REQUIRED`，并指出除 Prometheus 外，management/app、edge admin、edge public 与回滚路径也有同类 loopback 问题。
- 结论：重大决策（生产入口、凭证、网络暴露、CI/CD 身份、数据迁移、不可逆操作）必须由非执行 reviewer 先审；用户授权只决定做不做。
- PR #73 的 develop 合并由子 agent 在 `.worktrees/pr-merge` 完成，主工作树未被占用；证明验收/合并可以用独立 worktree 并发，避免共享 Git 索引。
- 2026-12-07：裸 `gh run watch` 在 run `47735481790` 已 `completed/success`、5/5 checks 全绿时卡到 1200s deadline。CI 没慢，是监听逻辑坏了；随后改为 `.github/scripts/wait-for-pr.sh` 的 `gh event listen` 事件订阅，禁止 10 秒级轮询 GitHub API。
- 后台任务要结束本轮再让完成通知唤醒下一轮。之前多次在后台任务启动后继续调用工具，界面一直显示「Waiting for background job」，用户错过中途结论。只有后续动作真依赖结果时才等待。

## 证据支撑能力判断

- 对“能不能/行不行/能不能修”不能只下结论。R32 要求给出官方文档、上游源码、本机安装版本源码、命令输出、测试/构建结果或可重现实验，并写清版本/环境。
- 浏览器案例：Chrome tab group 属扩展 API（`chrome.tabs.group` / `chrome.tabGroups`），CDP 没有 tab-group 域；CDP 只提供 `Target.createBrowserContext` 与 `Target.createTarget`。本机 browser-harness 1.0.13 的 `new_tab()` 直接 `Target.createTarget(url=about:blank, background=True)`，未传 `browserContextId`/`newWindow`，源码无 `release_tabs`/分组 helper。文档与本机 CLI 能力不一致，以本机实测为准。
- 结论不是禁用 browser-use，而是按证据选隔离：用户 Chrome 优先 `magpie-browser` MCP group；CLI 用时 `BH_OWNER` + 单工作 tab + `targetId` 清理 + 停 daemon；profile 隔离用云端 profile 或 `profile-use`。

## 浏览器自动化事故

- 遗留三个 Jenkins tab：`job/ctt-server-prod/build?delay=0sec`、`job/ctt-server-prod/2/console`、Jenkins Dashboard；Chrome 显示「Chrome is being controlled by automated test software」。
- 根因：browser-use CLI attach 用户当前 Chrome，无 tab group/owner 标记；结束时只查了 `owner=you` 为空，没有检查实际 CDP tab 与 daemon。
- 清理动作：按 `targetId` 逐个 `close_tab`，`kill` browser-harness daemon，`browser-use --doctor` 确认 daemon stopped。已向 Browser Use 团队反馈文档与 CLI 能力不一致。

## preflight / CI / 构建

- `jacocoTestCoverageVerification` 曾带阈值却没有任务依赖，本地 `check` 从不执行，只有 CI 点名才生效。门必须挂进本地聚合任务，并用一次故意失败证明会红。
- `gradle/verification-metadata.xml` 补完不等于补全：暖缓存直接取已存在模块描述符，`--offline` 也绿；冷缓存才暴露 `Dependency verification failed`。判据是空 `GRADLE_USER_HOME` 重放真实解析与测试侧任务。
- preflight 优化后：版本-only 改变跳过 cold resolve/image build（约 22s）；`--tree` 强制全门并行约 2m41s；独立门并行并汇总退出码。
- `gh run watch <id> --exit-status | tail -6` 的退出码取自 `tail`，无 `pipefail` 会把红灯显示成绿。master 合并后必须等该 merge commit 上的全部 run（CI、Publish、workflow_run），任一失败即红。
- cosign 对 buildx 内联证明曾报 `no matching attestations`：证明挂在平台清单，注册表不暴露给 cosign。处置是从 build metadata 取证明并用 `cosign attest` 绑到被签 digest；一次失败只证明一层原因。

## 部署与运行判据

- P3.8 首发的 #55 在验签、数据面、密钥、镜像和容器启动成功后，观察窗失败，因为 Jenkins controller 在 bridge 容器里，`127.0.0.1:9090/18080` 不是宿主地址；随后又发现 management/app、edge admin、edge public 与回滚同样写死 loopback。修法是 `DEPLOY_HOST` 统一驱动五类端点并在日志打印。
- 生产正式 job 名为 `ctt-server-prod`；废弃 `ctt-server-test` 已删除。正式 job 从 SCM develop 读取 Jenkinsfile，参数含 `IMAGE_REF`、`OBSERVE_SECONDS`、`DEPLOY_HOST`、`RELEASE_REF`。
- bridge 容器中的 Jenkins 与宿主网络不同：数据面 5432/6379、Prometheus 9090、edge admin 2019、edge public 18080、应用 8090/8093、管理 8081/8082 都要从宿主可达地址探测；应用容器仍用 loopback 访问宿主 PostgreSQL/Redis，因为它们是 host-networked。
- Caddy 入站 `X-Forwarded-For` 默认不信任，会替换链；`handle_errors` 不写状态匹配会把所有错误改写成 503。用共享 netns 探针证明头与状态码，而不是读配置。
- Prometheus 对不存在的序列返回空向量；5xx 没发生时 `sum(rate(...))` 为空是健康态，写 `or vector(0)`；`probe_success` 为空是真没采到，必须判破损。刚启动的颜色没有 `http_server_requests` 序列，先发一次请求再等可算 rate 的样本。
- 灰度演练要证明声称证明的东西：同一 jar 起两色后 `--build` 不重建，必须 `--force-recreate --no-deps`；readiness 的 `SELECT 1` 证明不了业务表还在，必须对齐 `pg_tables`。

## 安全、日志与观测

- Logback `conversionRule` 只对 `PatternLayout` 生效，JSON encoder 会直接序列化 `arguments`/`kvpList`，pattern 脱敏静默失效；2026-11-08 查实 prod JSON 明文写入 `password=` 与查询串 `token=`。断言要检查真实渲染行。
- MDC 写入可分散，清理只能由最外层 `RequestContextInitializerFilter` 负责；内层删除会让 ACCESS_LOG 变 anonymous。`UserMdcFilter` 放在条款网关之前，网关 403 才有用户维度。只写 UUID，不写邮箱。
- 业务指标标签值必须来自枚举；`Device.platform` 这类自由文本会形成无界基数。耗时只发直方图分桶，`histogram_quantile()` 在查询期跨实例聚合；gauge 读取失败返回 NaN，告警用 `metric != metric`，PromQL 没有 `isnan()`。
- 追踪单一来源：日志、响应头、span 都取服务端 trace id；`TraceIds.current()` 是唯一写回入口。client `X-Trace-Id` 只在无 span 时采信。Boot 4.1.2 导出关闭时装配 no-op 传播器，必须补 W3C 传播器；`RequestLoggingFilter` 要晚于上下文过滤器，否则 ACCESS_LOG 没有 traceId。
- 观测栈整目录挂载，单文件 bind mount 钉住 inode，`/-/reload` 返 200 也可能毫无变化。保留期写在 Prometheus/Loki/Tempo 各自执行配置的命令或块里；验收看 `probe_success`、Tempo span、Loki 日志，不看容器 Up。
- 告警阈值等于对外承诺；比例规则带流量守卫；`promtool test rules` 行为单测放 `rules/tests/`，`rule_files: rules/*.yml` 会把测试文件当规则加载。Telegram 原生接收器自 Alertmanager v0.24.0 起存在，第三方镜像普遍弃维护不构成自建 relay 的理由；凭证走文件，投递失败本身也要告警。

## 文档与知识边界

- `docs/` 面向 GitHub 读者，不放部署实例 IP、主机名、内部计划坐标、内部版本号、验收快照；ADR 只写外部读者能独立理解的机制与理由，追溯方向是计划 → ADR。
- `.plans/` 是人机共读计划与交付记录，仅 develop；`.omp/` 按 `<category>/<YYYY-MM-DD>/<kebab-topic>.md` 分类归档，报告每轮新起文件，旧文件不再改。
- 统计面语义的权威表在 `memory-bank/domains/stats-aggregation/references.md` 的 "Duration semantics per surface"，`StatsCalculator` 注释、README 与领域 references 必须三处同批对齐。
- 记忆里的 SHA、run ID、PR 号、「已修」结论引用前必须回源：`git cat-file -t`、`gh run view`、`gh pr view`、`git log -S`。曾有一轮把从未发生的「CI 判据修复」写进计划与记忆，所有回源命令均查不到。
