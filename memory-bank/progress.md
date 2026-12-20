# 项目进度

两种问题分开回答：**当前版本是什么、什么已经交付**（本文件）；**最近具体改了什么**（`activeContext.md`，
30 天热窗口，逐条详情）。逐次变更的历史不在这里堆积。

## 当前状态

| | |
| --- | --- |
| 版本 | `0.126.1`（`gradle/libs.versions.toml` 的 `appVersion`；服务条款 `1.1.0` 覆盖 JetBrains 插件与 VS Code 扩展；生产 green 运行 `ghcr.io/ahogek/ctt-server@sha256:2aa4966b85f84d98818274203975aaaa1e76eedaa090b580064bdad99f33b895`，Jenkins #15 SUCCESS，blue 保留 `552a9432…` 回滚） |
| 运行时基础镜像安全刷新（P4.6 完成） | 运行时层在 `apt-get update` 后执行非交互 `apt-get upgrade`，再按原样安装 curl 并清理列表；CVE-2026-136270 涉及的 `libc6`/`libc-bin`/`locales` 从 `2.39-0ubuntu8.12` 升到 `2.39-0ubuntu8.13`。本工作树构建 OCI 镜像并用 pinned Trivy 扫描，`HIGH`/`CRITICAL` 为 0；证据 `.omp/acceptance/2026-12-09/p4-6-image-cve/`。不改写已完成的 P4 行，不设 Trivy suppression，不切换基础镜像。 |
| 领域知识 | 见 [`domains/README.md`](domains/README.md)：`stats-aggregation` / `leaderboard` / `sync-protocol` / `api-contract` / `auth-lifecycle` |
| 已交付能力 | 同步引擎（LWW + 游标 + 分页）、统计聚合、排行榜、成就系统、认证（JWT/API Key/OAuth/两步验证/通行密钥）、审计与限流（含 180 天保留策略，ADR-0002）、liveness/readiness health 探针、Prometheus 指标出口（回环管理端口）、六个业务指标（同步、限流、邮件、排行榜、审计）、W3C 追踪与 OTLP 导出、部署机观测栈（Prometheus/Alertmanager/Grafana/Loki/Tempo/Alloy + 四类 exporter，30 天保留）、日志用户维度（`userId` 进 MDC，请求结束清理）、告警规则（12 条：p95 300ms/5xx 0.5%/429/DB 池/磁盘/outbox 最老待发/排行榜陈旧/审计掉行/公网单点/隧道中断/证书 14 天/Telegram 投递失败）、Grafana 面板 as code（请求/后台/边缘与宿主机三份，随栈自动出现，每块画告警阈值的契约线）、值班路径（规则按 blast radius 定级，critical/warning 经 Alertmanager 原生 Telegram 集成投递到操作者的私聊与工作群，文件凭证、零新增依赖、已在生产通道实测送达，info 只看面板；两条抑制；投递失败本身有告警；runbook 首章 `Alerts and on-call`）、CI 质量门与供应链证据（GitHub Actions 四个 job（格式与测试、迁移兼容、密钥、供应链证据）：格式、全量测试与覆盖率、SOPS 渲染与 0440 断言、gitleaks 全历史按指纹允许、Trivy 文件系统、单次构建的 OCI 镜像 + SLSA v1 来源证明 + 镜像扫描 + CycloneDX SBOM；Jenkins 改为文件凭证 + `render.sh`，不再落明文 `.env`） |
| 镜像发布与签名 | `publish.yml` 在 master 与 `v*` 上单次构建推 GHCR，用 keyless OIDC 证书签 **digest**，并把 BuildKit 的证明从 build metadata 取出、用 `cosign attest` 重新绑到被签的 digest（注册表不把 buildx 的内联证明暴露给 cosign）；`deploy/verify-image.sh` 钉 workflow 身份与 issuer、拒绝 tag 引用；**首次发布与部署机验证均已通过**；Jenkins 以 `--no-build` 按 digest 部署，部署前先登录注册表（缺凭证时提示包需可公开拉取）；镜像 tag 语义按注册表实测校正——`latest` 只跟发布走（分支构建不动它）、`sha-<short>` 会被后续构建覆盖、镜像 tag 名是 `X.Y.Z`（无 `v`），部署与回滚一律用 digest |
| 边缘转发 | 两跳头契约：`deploy/edge/nginx/ctt-server.conf`（80 只放 ACME 并 301；443 追加 `X-Forwarded-For`、声明 `X-Forwarded-Proto https`、`client_max_body_size 4194304`（4 MiB）、`limit_req 50r/s burst=100`、上游故障收敛为 503）与 `deploy/edge/Caddyfile`（本地与 staging 共用，`trusted_proxies`、`request_body max_size 4MiB`、`handle_errors` 只接 502/503/504）。探针实测已钉住三件事：真实客户端进链条、超限 413、上游停 503（`docs/ops-runbook.md` 的 “Edge headers and limits”）。公网入口已于 2026-12-11 上线并验证：A 记录、Let's Encrypt 证书、只反代 `/ctt-server/` 的 vhost、根 `/` 404、http 301 / https 200、应用 HSTS 与真实 `clientIp` 均取得证据；接入机安装的仍是合并前修订，待按当前 develop 重装并复核 |
| 运维工具安装 | `scripts/install.sh`（+ `scripts/lib/install-functions.sh` 的工具表：仓库/钉版本/资产名/checksums 名/版本命令）按表解析 release 资产、用项目发布的 checksums 校验、**同目录暂存后 `mv` 覆盖**（`install`/`cp` 就地截断，中断会留坏二进制）、再用二进制自己的版本命令复验；钉 cosign `v2.6.0`（部署机实盘验证过这一版、v3 改了 `verify-image.sh` 用的旗标）与 sops `v3.13.3`；从不 `sudo`，二次运行为 no-op，`--verify-only` 只查不下载，退出码 `0/1/2`（2 = 装好了但版本不符）。单测 41 项无网络（`scripts/tests/install-functions-test.sh`，`assert_fails` 把 127 判为失败以防用例空过），端到端序列抽成 `scripts/tests/install-probe.sh` 供本机与容器共用，`scripts/test-install-matrix.sh` 在本机 + Debian/Ubuntu/Alpine 容器**各装两个工具**全部通过；`.github/workflows/installer-test.yml` 为 `workflow_dispatch` 探针，其步骤就是这同一份 probe（v0.115.0 删掉手抄副本——它已漂移掉 exit-2 断言）。决策见 ADR-0004 |
| CI 失败通知与等待判据 | `.github/workflows/ci-notify.yml`：`workflow_run` 监听 `CI` 与 `Publish` 的完成，只在 `failure` 时把仓库/分支/提交短号/第几次尝试/失败 job/链接发到 Telegram（仓库 secret，值来自 SOPS；fork 缺 secret 时打印并退出 0）；`.github/scripts/wait-for-run.sh`：阻塞式 `gh run watch` + 断言 `status=completed` 且 `conclusion=success`，退出码即结论。**端到端已证**：`ci-notify.yml` 进 `master` 后，探针分支上一次故意未格式化的提交让 `Check formatting` 变红，通知 run `43826795430` 成功、消息在手机上收到（`workflow_run` 只对本工作流已在默认分支之后生效） |
| 蓝绿发布与回滚 | edge 的上游是 `deploy/local/edge-upstream/{blue,green}.caddy` 两个手写变体，运行时 symlink `active.caddy` 指向当前色；切换 = 原子换链接 → `caddy reload`（admin `127.0.0.1:2019`）→ 读**运行中配置**断言 dial → 用应用端点复核流量；`deploy/lib/release.sh`（由 `deploy/local/stack.env` 或 `deploy/staging/stack.env` 注入参数）负责准备目标色、切上游、按窗口每 10 s 断言 `probe_success=1`、5xx `=0`、p95 ≤ 300 ms，任一破损立即切回，`--rollback` 一键回退。本机实测一次发布（90 s）一次回滚（60 s）样本全健康（决策见 ADR-0005）。v0.116.1 起判据只取**正在服务的那一色**：5xx 与 p95 按 `slot` 过滤（两色都在被抓取，空闲色描述的是上一分钟的构建），p95 为 `NaN` 或空记作 `n/a` 不计为健康、窗口结束若一次都测不到则失败，切上游前先等目标色在 Prometheus 出现可算 rate 的序列（新容器首个样本必然为空） |
| 生产发布（P3.8 已完成） | `deploy/prod/` 是第三个栈，只放差异：Compose overlay（`app-blue` 8090/8081、`app-green` 8093/8082、`ctt-prod-edge`，`env_file: prod.env`，宿主 PostgreSQL/Redis 不做容器，开发伴生服务进 `dev-data` profile 且 `depends_on: !reset []`，secrets 只声明 overlay 独有的两条、其余按 key 由基础文件合并）、`stack.env`、两色上游变体、`up.sh`（含拒绝 P3.8 前单容器的守卫）与三个 wrapper、`prod.env.example`、README；实现仍是 `deploy/lib/release.sh`/`switch-colour.sh`。`release.sh` 新增 `--image REF`（隐含 `--no-build`，按 digest 拉取）、`--first-release` 与 `--next`（空闲色由运行中的容器决定，不读 symlink），并在颜色 ready 之后、等可求率序列之前**断言运行中的容器就是该引用**（`docker inspect .Config.Image` + `RepoDigests`）。Jenkinsfile 改为「验签 → 选空闲色 → 按 digest 发布 → 打印回滚命令」；host-network helper 修复 Data plane 的 `image-ref` 断言顺序与 Report 的失败传播。2026-12-07 生产首发 build #4 → blue、同 digest build #5 → green、`--rollback` → blue，三个 300 秒窗口均健康（probe=1、5xx=0、p95≤8.3 ms），回滚后 edge 上游与运行 digest 复核通过；生产密钥、OAuth、Resend 已收口 |
| 质量门与依赖校验 | `jacocoTestCoverageVerification`（指令 80% / 分支 70%）现在被 `check` 依赖，本地与流水线同一条命令（此前只有 workflow 显式点名才跑，本地 `check` 从不执行）；`Test` 有任务级 20 分钟与 JUnit 每用例 5 分钟默认超时；`gradle/verification-metadata.xml` 钉住全部已解析组件的 sha256，判据是**空 `GRADLE_USER_HOME` 能重放 `bootJar -x test`**（暖缓存的 `check --offline` 会掩护缺口，PR #38 首跑即因此双红：`One artifact failed verification: junit-bom-5.14.4.module`）。实测指令 94.78%（32345/34126）、分支 83.41%（1880/2254）；阈值临时提到 0.99 时任务报 `Rule violated for bundle ctt-server: instructions covered ratio is 0.94, but expected minimum is 0.99` 并失败。依赖锁定与并行 fork 明确不做（理由见 `docs/ci.md`）。Renovate 只有配置、App 未装（P3.10） |
| 外部故障重试 | `.github/scripts/gradle-retry.sh` 是全仓唯一的分类器：只重试 `429 / Too Many Requests`、`Could not resolve / Could not GET`、`Read timed out / Connection reset`、`Could not connect to Ryuk`，一次；测试红、覆盖率不足、格式错误不重试。宿主构建（`ci.yml`）与**镜像构建**（`Dockerfile` 的 `bootJar`，经 `.dockerignore` 单项放行后 `COPY`）共用它——镜像构建是独立的下载路径，同一次 Maven Central 限流曾只打掉它。容器内双向验证：429 桩 → 两次尝试，测试失败桩 → 一次 |
| 依赖来源与本地门禁 | 依赖从 Google 的 Maven Central 镜像解析（`gradle.properties` 的 `artifactMirrorUrl` + `settings.gradle.kts` 的 `dependencyResolutionManagement`，`FAIL_ON_PROJECT_REPOS` 禁止项目级仓库）；插件**不**镜像——Plugin Portal 重写 marker POM，同一坐标两份不同 sha256 会让校验和验证失败或放宽。镜像构建拆成「依赖层（`downloadDependencies`）+ 编译层」两个**普通层**（cache mount 不随 `--cache-to` 导出、fresh runner 为空且遮住层内缓存），流水线 `--cache-to mode=max`；实测冷构建 2m56s → 二次 13.7s、`--network none` 12.1s，依赖层 412 MB。本地门禁 `scripts/preflight.sh`（按变更范围跑格式化/全套件/镜像构建，`--master` 拒绝 AI 路径）+ `.githooks/{pre-commit,pre-push}` + `.github/scripts/wait-for-head.sh`（按 `headSha` 认领自己那一轮并断言结论） |
| 容器镜像来源 | 测试容器与构建基础镜像都改走 Google 的 Docker Hub 镜像：工作流级 `TESTCONTAINERS_HUB_IMAGE_NAME_PREFIX: mirror.gcr.io/`（Testcontainers 改写它拉的每个镜像，Ryuk 旁车也算），builder 用 `buildkitd-config-inline` 把 `docker.io` 的首选指向同一库、取不到回落到 Docker Hub。两个基础镜像的 manifest digest 与 Docker Hub 完全一致（`eclipse-temurin:25-jdk` `sha256:884a2f86…`、`25-jre-noble` `sha256:e3b6f788…`） |
| 加密备份（P4.1 完成） | `deploy/backup/` 五个可执行脚本（archive wrapper、backup/check/metrics/restore drill）已入库；stanza 模板、root-only installer 与 systemd 三个 service/timer；生产 SOPS 专用 passphrase，通用 renderer 跳过，专用脚本只写一个 `0440` include；node_exporter textfile 与两条告警。count 保留 3 个成功全量、`expire-auto=n`、verify 成功后才 expire。恢复脚本用 `pg_config` 定位版本化二进制与 Debian 配置目录，生成 scratch 配置，支持 `time`/`lsn`；部署机 `pgbackrest check` exit 0，LSN `0/07000138` 真实 PITR 得到 `flyway=20261105120000`、`audit_logs=1`、`tables=19` 并清理。`pgbackrest-test` 46/0、`remote-sudo-test` 9/0；新增 `scripts/remote-sudo.sh` 复用认证 tmux pane。PR 复审后把 archive 配置抽成 `pgbackrest_render_postgres_config`，测试断言真实生成内容而不是 installer 源文本；文档不保留宿主家目录，安装注释不再写逐次授权。跨机副本归 P4.2 |
| 异地加密备份（P4.2 完成） | `deploy/backup/` 新增 pg-dump producer/receiver/list、backup-only age 公钥与用户级 service/timer；`pg_dump -Fc -Z6 | age -r` 流式加密，无明文文件；接入机 least-privileged 账户用 forced command 只接受 put/list，远端重算 SHA-256、匹配后原子落位，只验证过的副本计入保留 4 份。`scripts/install.sh` 钉 age `v1.4.0` 并以发布包 digest 验证；compose 为 offsite textfile 指标增加第二个只读目录，三条规则分别盯失败/陈旧/份数不足。真实生产库两次 dump verified 且列表显示两份产物，再三次后稳定 4 份；不可达目标退出 255、status=0、不删旧份，恢复后 status=1；timer active、Prometheus reload 200 并查到指标。最终双轴评审的四项硬 finding 已修复并复测；`pg-dump-offsite-test` 50/0、`install-functions-test` 51/0、`pgbackrest-test` 46/0、promtool 17 rules + tests PASS、`scripts/preflight.sh --base develop` green。私钥只在操作机，仓库只提交公钥/脚本/规则/文档。Digest 只证明传输完整性，可恢复性由 P4.3 恢复演练证明 |
| 恢复演练与密钥轮换（P4.3/P4.4 完成） | restore-drill 机制写入 append-only verdict+UTC 时间戳记录，live/restored `audit_logs` 与 `coding_sessions` 差值必须为 0；端口 `10#` 归一化、record 路径防写入 `docs/`、失败路径统一清理 scratch 集群并写一次性红记录。2026-12-09 部署机真实演练 green：LSN `0/10000138`，两表 1/1 与 0/0、delta 均为 0，Flyway `20261105120000`、19 表；证据在 `.omp/acceptance/p4-3-real-drill/`。JWT/TOTP optional overlap key 代码与双审完成，staging 等规格彩排 green：旧 JWT overlap 200、真实 15 分钟移除后 401、新登录 200、旧 TOTP 密文 2FA 200、新 `v1:` 密文、8181/8182 readiness 200、refresh session 未撤销。生产 0 用户/0 TOTP 密文，未执行生产轮换、无用户被登出；OAuth provider/DNS/hosts/proxy 未改，公网 callback/生产 GitHub 登录归 P7。加密载荷逐字节还原，工作树 clean |
| 邮件失败分类（P4.5 完成） | Resend SMTP 5xx/AUTH/LOCAL 一次尝试后 CANCELLED，4xx/NONE 走有限退避；`smtp_status_code`/`failure_class`/`outbox_id`/`retry_count` 写结构化日志，Resend idempotency key 用 outbox UUID；400/499/500/599/600 边界与 5xx 日志字段有断言。mail scoped tests 123/0、安全与逻辑复审 PASS。真实 20/20 SMTP 投递、Resend API/收件箱 20/20、SPF/DKIM/DMARC PASS；当前 v0.124 隔离库坏地址 CANCELLED、retry_count=1、单一 550/permanent、0 retry。误写生产的两对测试数据已双审授权清理：users/outbox 回读 0、审计残差 9 条 `user_id=NULL`、readiness 200；证据在 `.omp/acceptance/p4-5-real-mail/`。Forge SPF CNAME 委派与 SENT 行 next_retry_at 真实语义已进公共文档 |
| 压测与故障演练（P5 完成） | P5.1 三场景 harness 与 nightly timer 已落地；2026-12-12 一次干净夜间运行 PASS：steady p95 69.5 ms、drain 36.1 ms / 106 页、leaderboard 30.1 ms，0 错误，timer enabled/active，nightly 持 `/run/lock/ctt-load/staging.lock`。P5.2 干净切流 PASS（PR #132）：baseline 59.447 ms、限 139.171 ms、max 96.189 ms、5xx 0、300 s 覆盖；PR #133 把同一 host lock 接入 wrapper，staging 副本已更新，busy 实测 exit 75 且无 evidence。P5.3 六类演练 6/6 green，证据分别在 `.omp/acceptance/p5-1-nightly/`、`.omp/acceptance/p5-real-run/` 与 `.omp/acceptance/p5-3-fault-drills/`。 |
| P6 文档收口（完成） | `docs/ops-runbook.md` 增加新人发布 walkthrough、隧道恢复与六类故障矩阵（#108）；`SECURITY.md` 交付邮箱私密上报渠道、响应时限与 in-scope targets（#106）；README 文档索引同步 runbook 与 security policy。P6.3 由 0.125.1 文档/状态收口。 |
| P7 对外接入（完成） | 共用 origin、证书、vhost、CORS/Secure Cookie、hCaptcha 负向/正向路径、GitHub OAuth、Passkey、TOTP/恢复码与真实客户端 IP 均已取得生产证据；2026-12-14 owner 真实浏览器验收记录在 ctt-web#2，2026-12-18 复核生产 `audit_logs.ip_address` 214 条、`users.last_login_ip` 2 条非回环/私网。P7.1–P7.6 全部收口；仅 P3.11 定时复测（2027-06-05 后）保留。 |
| readiness 依赖检查有界（#125） | `db`/`redis` health contributor 各包 1 s 有界检查，readiness 在 4 s 探针内返回 503 `OUT_OF_SERVICE`；staging 停 DB/Redis 后 1 s 内 503、liveness/API 200、无重启。此前 30 s/60 s 阻塞正是 P5.3 首轮 RED 的根因。 |
| staging Redis 持久化修复（#124） | Redis 的 tmpfs `/data` 改为 `uid=999,gid=999,mode=700`，消除 `MISCONF ... unable to persist` 与重启空库；P5.3 rerun 观察到的 staging 残差由该修复覆盖，已在运行的容器需重建后生效。 |

## 版本里程碑

由 `gradle/libs.versions.toml` 与提交历史推导，非手工维护；列取该版本交付的主线变更
（`chore: bump version to X.Y.Z` 提交之前、优先级最高的 feat/fix）。

| 版本 | 日期 | 主线交付 |
| `0.126.1` | 2026-12-20 | fix(ci): accept changed terms during migration drill |
| `0.126.0` | 2026-12-20 | feat(auth): publish terms 1.1.0 for JetBrains and VS Code clients |
| `0.125.11` | 2026-12-18 | perf(stats): cache dashboard responses and warm production stats paths |
| `0.125.10` | 2026-12-15 | fix(ci): wait for the first check before declaring a PR green |
| `0.125.9` | 2026-12-15 | fix(ci): verify PR and run completion with bounded API reads |
| `0.125.8` | 2026-12-15 | feat(mail): bound free-tier mail by client IP and business type |
| `0.125.7` | 2026-12-15 | feat(mail): bound daily sending and close email abuse paths |
| `0.125.6` | 2026-12-13 | fix(backup): read pgBackRest timestamps from the real JSON schema |
| `0.125.5` | 2026-12-13 | fix(auth): require explicit terms acceptance after OAuth registration |
| `0.125.4` | 2026-12-13 | fix(deploy): keep the rollback forward path on the verified switch |
| `0.125.3` | 2026-12-12 | fix(auth): keep the refresh token out of the OAuth success fragment |
| `0.125.2` | 2026-12-12 | fix(release): repair the Jenkins hCaptcha pre-render check and the master AI-path denylist |
| `0.125.1` | 2026-12-12 | fix(load): serialize the P5.2 cutover with the P5.1 nightly host lock |
| `0.125.0` | 2026-12-11 | feat(load): add the P5.1 load harness and P5.2 cutover wrapper; feat(drills): add guarded fault drills; docs(ops): add the runbook and security policy |
| `0.124.0` | 2026-12-09 | feat(ops): add zero-delta restore drills, key rotation overlap and Resend failure taxonomy |
| `0.124.2` | 2026-12-09 | fix(ci): refresh runtime OS packages to clear the image-scan CVE |
| `0.123.1` | 2026-12-09 | fix(workflow): add pre-push deployment-facts privacy gate and trigger-based delivery rules |
| `0.122.3` | 2026-12-09 | fix(deps): upgrade Gradle, Spring Boot and test dependencies |
| `0.123.0` | 2026-12-09 | feat(backup): add encrypted offsite pg_dump copies |
| `0.122.1` | 2026-12-08 | fix(backup): verify real PITR, isolate scratch config, and ship backup scripts |
| `0.121.11` | 2026-12-08 | chore(ci): route Renovate updates to develop with trigger-truthful CI evidence |
| `0.121.1` | 2026-11-26 | fix(deploy): keep the colours off the ports other services own
| `0.121.0` | 2026-11-24 | feat(deploy): run the production release as two colours behind the edge, on a verified digest |
| `0.120.4` | 2026-11-19 | chore(build): move to Gradle 9.9.1 and Flyway 13.13.0 |
| `0.120.3` | 2026-11-19 | fix(build): trust source and javadoc artifacts so an IDE that downloads sources can still build |
| `0.120.2` | 2026-11-18 | fix(ci): let the image build take the same dependency-source override as the cold resolve |
| `0.120.1` | 2026-11-18 | fix(deploy): make the release leg replace its container and the restore drill compare table lists |
| `0.120.0` | 2026-11-18 | feat(deploy): a staging stack for rehearsing a release and restoring a database |
| `0.119.1` | 2026-11-17 | fix(ci): resolve the waiter's commit from its argument instead of the checkout |
| `0.119.0` | 2026-11-17 | feat(release): gate schema changes on a static check and a two-version coexistence drill |
| `0.118.3` | 2026-11-17 | fix(ci): keep the cold resolve from re-downloading the distribution or reading transport noise as a defect |
| `0.118.2` | 2026-11-17 | fix(ci): retry a lost `gh run list` reply and give the waiter its own red verdict instead of a silent exit |
| `0.118.1` | 2026-11-17 | fix(build): resolve the plugin classpath from the mirror too, pin the two version ranges, gate pushes on a cold resolve, and wait for every run of a commit |
| `0.118.0` | 2026-11-17 | feat(build): resolve artifacts from a mirror, split the dependency layer and gate pushes locally |
| `0.117.2` | 2026-11-17 | fix(build): retry the image build through the same classifier as CI |
| `0.117.1` | 2026-11-17 | fix(build): record the checksums a cold cache verifies |
| `0.117.0` | 2026-11-16 | feat(build): enforce the coverage thresholds from `check` and bound the tests |
| `0.116.1` | 2026-11-16 | fix(deploy): judge the window on the serving colour and refuse an unmeasurable p95 |
| `0.116.0` | 2026-11-16 | feat(deploy): cut the edge upstream between two colours, watch the window and roll back |
| `0.115.0` | 2026-11-16 | fix(ci): run the same probe sequence as the local matrix |
| `0.114.0` | 2026-11-16 | chore(tooling): install cosign and sops from the repository, with the asset table under test |
| `0.113.0` | 2026-11-16 | feat(ci): announce a failed run on Telegram and make the wait read the API's conclusion |
| `0.112.0` | 2026-11-16 | feat(ci): skip the expensive gates on documentation-only pull requests |
| `0.111.0` | 2026-11-16 | feat(edge): carry the client address and TLS through both proxy hops |
| `0.110.0` | 2026-11-15 | fix(ci): name the published tags and move the actions to the Node 24 runtime |
| `0.109.0` | 2026-11-15 | fix(ci): publish the build provenance as a signed attestation so the deployment can verify it |
| `0.108.0` | 2026-11-15 | feat(ci): publish a signed image to GHCR and deploy it by digest |
| `0.107.0` | 2026-11-15 | feat(ci): gate merges on style, tests, secrets, vulnerabilities and build provenance |
| `0.106.0` | 2026-11-15 | feat(observability): route alerts by severity into Alertmanager's native Telegram integration |
| `0.105.0` | 2026-11-15 | feat(obs): provision Grafana dashboards with the stack and draw the alert thresholds on them |
| `0.104.0` | 2026-11-14 | feat(observability): alert rules for the business and edge signals + outbox oldest-pending age gauge |
| `0.103.0` | 2026-11-14 | feat(logging): put the authenticated user identifier into the request log context |
| `0.102.0` | 2026-11-13 | feat(obs): deploy the observability stack beside the application |
| `0.101.0` | 2026-11-12 | feat(tracing): continue W3C trace context and export spans over OTLP |
| `0.100.0` | 2026-11-11 | feat(metrics): publish business metrics with a bounded tag budget |
| `0.99.0` | 2026-11-11 | feat(metrics): expose Prometheus on a loopback management server |
| `0.98.2` | 2026-11-11 | feat(deploy): render the frp token from the SOPS payload and read it from a file |
| `0.98.1` | 2026-11-11 | feat(audit): enable the production retention period and log every sweep |
| `0.98.0` | 2026-11-10 | feat(config): lock down production configuration and secrets |
| `0.96.1` | 2026-11-09 | feat(deploy): bind edge/apps to loopback host networking; fix(secret): make rendered secrets group-readable |
| `0.95.0` | 2026-11-09 | feat(actuator): split liveness and readiness health probes |
| `0.94.1` | 2026-11-09 | chore(config): align the audit retention default comment |
| `0.94.0` | 2026-11-09 | feat(audit): add configurable audit retention cleanup |
| `0.93.9` | 2026-11-08 | fix(audit): keep personal data out of audit details |
| `0.93.8` | 2026-11-08 | refactor(audit): drop the unused DTO mask serializer |
| `0.93.7` | 2026-11-08 | fix(audit): remove the never-wired payload switch |
| `0.93.6` | 2026-11-08 | feat(deploy): move credentials to SOPS-backed Compose secrets |
| `0.93.5` | 2026-11-08 | chore(compose): harden every local service (read-only, caps, limits, logs) |
| `0.93.4` | 2026-11-08 | chore(build): keep the Docker context to build inputs |
| `0.93.3` | 2026-11-08 | fix(deploy): keep the mail sandbox running across teardowns |
| `0.93.2` | 2026-11-08 | feat(deploy): record local-stack image digests for upgrade rehearsals |
| `0.93.1` | 2026-11-08 | fix(logging): mask production JSON logs and their key/value fields |
| `0.93.0` | 2026-11-07 | feat(dev): one-command local stack with edge, blue/green and observability |
| `0.92.2` | 2026-11-07 | chore(deps): upgrade flyway, commons-codec, spotless, the versions plugin and Gradle |
| `0.92.1` | 2026-11-06 | perf(sync): stop writing on idle polls (cursor upsert and device heartbeat) |
| `0.92.0` | 2026-11-06 | feat(sync): per-account rate limits, a slimmer poll write path, deferred leaderboard recompute and a replay escape hatch（插件 0.22.0 已接入） |
| `0.91.4` | 2026-11-04 | fix(auth): treat legacy OAuth ciphertext as absent after key rotation |
| `0.91.3` | 2026-11-04 | fix(security): close review gaps in proxying, PII and contracts |
| `0.91.2` | 2026-11-04 | fix(auth): allow cookie-only refresh token submission |
| `0.91.1` | 2026-11-04 | fix(security): harden credential, OAuth, proxy and audit paths |
| `0.91.0` | 2026-11-03 | feat(auth): add passkey sign-in and second-factor authentication |
| `0.89.1` | 2026-11-02 | fix(auth): generate a single-encoded 160-bit TOTP secret |
| `0.89.0` | 2026-10-31 | feat(auth): add TOTP two-factor authentication |
| `0.88.0` | 2026-10-29 | feat(user): revoke several login sessions in one call |
| `0.87.3` | 2026-10-28 | fix(user): list sessions of accounts that have no device |
| `0.87.2` | 2026-10-27 | chore(deps): upgrade Spring Boot, springdoc, Flyway and the build tooling |
| `0.87.1` | 2026-10-26 | fix(sync): carry the session IDE on pull and keep it on update |
| `0.87.0` | 2026-10-26 | feat(sync): attribute sessions to their own IDE |
| `0.86.1` | 2026-10-26 | fix(device): record device activity on every sync |
| `0.86.0` | 2026-10-25 | feat(leaderboard): rank only members with activity |
| `0.85.1` | 2026-10-25 | fix(leaderboard): backfill the windowed streak scores |
| `0.85.0` | 2026-10-23 | feat(leaderboard): rank a windowed streak |
| `0.84.0` | 2026-10-20 | feat(leaderboard): add quarter and half-year periods |
| `0.83.1` | 2026-10-19 | test(user): close the remaining session and export acceptance gaps |
| `0.83.0` | 2026-10-19 | feat(user): login sessions + account export (plugin-importable) |
| `0.81.0` | 2026-10-19 | feat(auth): give logins a session identity and fix the plugin audience |
| `0.80.1` | 2026-10-18 | test(user): cover the profile rate limit and the deleted-account gate |
| `0.80.0` | 2026-10-18 | feat(user): let users change their display name |
| `0.79.0` | 2026-10-15 | feat(stats): expose the per-day hourly distribution |
| `0.78.1` | 2026-10-12 | fix(auth): gate credential and identity changes on an active account |
| `0.78.0` | 2026-10-12 | feat(stats): compare summary metrics against the previous complete period |
| `0.77.1` | 2026-09-19 | chore(deps): upgrade dependencies to their latest stable versions |
| `0.77.0` | 2026-09-18 | feat(user): expose account deletion over HTTP |
| `0.76.1` | 2026-09-17 | fix(leaderboard): stop ranking users in languages their data no longer covers |
| `0.76.0` | 2026-09-17 | feat(leaderboard): backfill scores after a scoring change |
| `0.75.0` | 2026-09-17 | feat(leaderboard): rank inside a single language |
| `0.74.4` | 2026-09-16 | fix(sync): enforce the constraints declared on pushed sessions |
| `0.74.3` | 2026-09-16 | fix(language): filter untrusted values before reporting them |
| `0.74.2` | 2026-09-16 | test(stats): pin the language wiring so raw grouping cannot return |
| `0.74.1` | 2026-09-16 | fix(stats): normalize languages before aggregating |
| `0.74.0` | 2026-09-16 | feat(language): add the cross-IDE language vocabulary and normalizer |
| `0.73.0` | 2026-09-15 | feat(leaderboard): correct rank computation and widen dimension coverage |
| `0.72.0` | 2026-09-14 | feat(stats): report achievement period history from the session data |
| `0.71.0` | 2026-09-13 | feat(stats): add windowed achievements that reset each period |
| `0.70.0` | 2026-09-13 | feat(stats): keep achievement progress monotonic across session deletes |
| `0.69.0` | 2026-09-13 | feat(stats): back-infer the instant an achievement was earned |
| `0.68.0` | 2026-09-13 | feat(stats): expand achievement ladders and project family metadata |
| `0.67.0` | 2026-09-11 | feat(stats): add heatmap-months and make year options timezone-aware |
| `0.66.0` | 2026-09-09 | feat(stats): clip distribution to a date window and apportion bucket precision |
| `0.65.0` | 2026-09-08 | fix(stats): align TIME_OF_DAY buckets with plugin slicing semantics |
| `0.64.0` | 2026-09-05 | feat(stats): clip hourly distribution to a date range |
| `0.63.0` | 2026-09-03 | feat(stats): weekly coding activity by hour endpoint |
| `0.62.0` | 2026-09-03 | feat(sync): page pull responses with hasMore cursor continuation |
| `0.61.0` | 2026-09-02 | fix(test): anchor streak test days to real today |
| `0.60.0` | 2026-09-01 | feat(stats): IDE filter across stats endpoints and ide-filters option |
| `0.59.0` | 2026-09-01 | feat(stats): IDE distribution derived from device registry |
| `0.58.0` | 2026-09-01 | test(stats): cover device dimension filtering and attribution |
| `0.57.0` | 2026-08-31 | refactor(common): shared RedisLockService |
| `0.56.0` | 2026-08-31 | feat(achievements): badge system with lazy idempotent unlock |
| `0.55.0` | 2026-08-31 | feat(leaderboard): period and fun-dimension rankings |
| `0.54.0` | 2026-08-31 | test(leaderboard): cover ranking, ties, concurrency and push trigger |
| `0.53.0` | 2026-08-31 | test(sync): cover content-level dedup and parameterize LWW cases |
| `0.52.0` | 2026-08-30 | test: keep rate limiting off by default, enable where asserted |
| `0.51.0` | 2026-08-30 | test(stats): cover calculator aggregation and stats endpoints |
| `0.50.0` | 2026-08-30 | test(device): cover revoked device status and sync rejection |
| `0.49.0` | 2026-08-29 | test(sync): cover sessionUuid in pull response |
| `0.48.0` | 2026-08-28 | test(device): cover device registration flow |
| `0.47.0` | 2026-08-26 | feat(sync): wire pull/push endpoints |
| `0.46.0` | 2026-08-25 | feat(sync): add LWW conflict resolution engine |
| `0.45.0` | 2026-08-25 | feat(sync): add data model and persistence layer for coding session sync |
| `0.44.0` | 2026-08-23 | feat(user): add password change endpoint |
| `0.43.0` | 2026-08-21 | feat(mail): precise retryAfter for MAIL_004 rate limit |
| `0.42.0` | 2026-08-12 | feat(apikey): allow direct deletion of expired API keys |
| `0.41.0` | 2026-08-10 | docs(apikey): document permanent deletion endpoint and AUTH_023 |
| `0.40.0` | 2026-07-16 | docs(apikey): add API key authentication rate limiting documentation |
| `0.39.0` | 2026-07-13 | docs(sync): add sync endpoints documentation |
| `0.38.0` | 2026-07-12 | docs(apikey): document scope-based authorization |
| `0.36.0` | 2026-07-09 | feat(apikey): implement Phase N API Key Management CRUD + endpoints |
| `0.30.0` | 2026-07-02 | feat(user): add GET /api/v1/users/me for current user profile |
| `0.29.0` | 2026-07-01 | feat(oauth): add DELETE /api/v1/auth/oauth/accounts/{provider} for OAuth unbind |
| `0.28.0` | 2026-06-29 | feat(oauth): add BIND flow for linking OAuth account to existing user |
| `0.27.0` | 2026-06-28 | feat(oauth): add GET /api/v1/auth/oauth/accounts endpoint for binding query |
| `0.26.0` | 2026-05-26 | feat(auth): add hCaptcha backend integration for login/register/password-reset |

## 尚未落地

以下为**已核实当前仍缺失**的项（不是从旧清单照抄）：

| 项 | 核实方式 | 状态 |
| --- | --- | --- |
| 压力/负载测试 | `deploy/load/` 三场景 k6 harness、阈值 runner 与 `scripts/load/release-under-load.sh` 已入库；P5.1 在真实 staging 三场景一次性 PASS（steady p95 82.384 ms、drain 106/106 页 123.804 Mbps、leaderboard p95 31.575 ms），证据 `.omp/acceptance/p5-real-run/` | P5.1 一次性证据已取得；夜间 timer 未安装且 key 未固化 `READ`+`SYNC`，P5.1 仍 🚧。P5.2 真实切流已执行但 RED（绿侧 p95 505.359 ms vs 限 146.783 ms，release 50 s 回切 blue，issue #130），P5.3 6/6（frpc 已在操作窗演练） |
| 错误监控（Sentry 等） | 依赖与代码中无集成 | 未做 |
| CI 流水线 | `.github/workflows/` 有 `ci.yml`（四个门 job：格式与测试、迁移兼容、SOPS 渲染、密钥与供应链）、`publish.yml`、`ci-notify.yml`、`installer-test.yml`；`master-protection` ruleset 已强制四项检查；CI 仅对指向 master 的 PR 与 master push 触发，develop PR 无 CI，Renovate 更新靠该 head 的手动 dispatch 或后续 master 同步 PR 验证；Renovate App 仅装在本仓库，ci.yml 的 gitleaks/trivy pin 仍手动 | 已完成 |
| 部署脚本配套 | 本地蓝绿（`deploy/lib/` + `deploy/local/stack.env`）、staging 预演栈（`deploy/staging/`，发布/回滚/恢复）、`deploy/secrets` 渲染、`deploy/edge` 两跳边缘、`Jenkinsfile`、生产蓝绿（`deploy/prod/`）均已落地并完成首发与回滚实测 | 已完成 |
| 生产审计量级实测 | P3.9 首次生产基线实测：生产 `audit_logs` 已建表、180 天策略生效、1 行 / 139,264 B、18 轮零删除 sweep；开发参考同版本复测 29,884 行 / 10,166,272 B | 基线已完成；180 天稳态与非零删除由 P3.11 在 2027-06-05 后复测 |

旧 `progress.md` 中列出的「CodingSession 数据模型 / SyncCursor / SyncPullService / SyncPushService /
ConflictResolver(LWW) / Redis ZSet 排行榜」**均已交付**（v0.45–v0.73），当时清单已过期；其原文在归档中保留。
插件端条目（SQLite 表结构升级、同步调度逻辑）属只读关联项目 `../code-time-tracker` 的范围。

## 归档

> 逐条变更历史（2026-03 至 v0.49.0）见 [`archive/progress-completed.md`](archive/progress-completed.md)。
