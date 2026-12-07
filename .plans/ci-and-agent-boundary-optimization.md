# Plan: CI/Jenkins 流程与 Agent 边界优化

Date: 2026-12-07 · Status: archived

## Objective

消除当前每次小修复都要走 develop PR + develop push CI + master PR + master CI/Publish 的低效循环；在不降低 PR 准入的前提下，让紧急发布修复可以直接从 develop 由 Jenkins 触发，并把用户已明确纠正的授权边界固化进 agent 规则。

## Affected Files

- `.github/workflows/ci.yml`：只保留 master 的 push CI；PR CI 与 workflow_dispatch 不变。
- `docs/ci.md`：同步触发说明与「合并后等新 run」的适用范围。
- `Jenkinsfile`：新增 `RELEASE_REF` 参数（默认 master），Checkout 使用该参数。
- `docs/ops-runbook.md`：说明紧急修复可用 `RELEASE_REF=develop`，master 仍需明确授权。
- `AGENTS.md`：强化 master 授权、批量修复、浏览器标签清理、临时源切换禁止静默化。
- `memory-bank/activeContext.md`：记录本次决策与证据。
- `scripts/tests/ci-workflow-boundary-test.sh`：新增可执行断言，先红后绿。

## Implementation Steps

1. 自测官方 Gradle distribution URL，确认无需换源。
2. 写配置断言并跑红：develop push CI 不再触发、master push 仍触发、Jenkinsfile 有 RELEASE_REF 且 Checkout 使用它。
3. 修改配置与文档让断言转绿；跑本地 YAML/脚本校验。
4. 更新 AGENTS.md 与记忆；运行 complete preflight（官方 URL）。
5. 原子提交并走 develop PR；master 只在用户明确授权时处理。

## Dependencies

- 用户已授权本次优化；网络已由用户修复。
- 首发仍待流程优化后按最优路径重试。

## Success Criteria

- develop 上不再因 push 产生 CI run；PR 到 develop 的门仍在。
- Jenkins 可用 `RELEASE_REF=develop` 触发同一份 job，默认仍是 master。
- 新增测试先失败后通过；YAML/local gate 全绿。
- AGENTS.md 明确「无明确指令不合并 master」「临时换源必须明示且不进提交」「浏览器 tab 必须清理」。

## Outcome

已完成并验证：`ci.yml` push 仅保留 master；`Jenkinsfile` 的 `RELEASE_REF` 默认 master、可显式 develop；`scripts/tests/ci-workflow-boundary-test.sh` 先 RED 后 PASS 并接入 `preflight.sh`；官方 Gradle URL 自测 `http=200`，没有换源；`PREFLIGHT: green`（3m26s）。`AGENTS.md` 已固化 master 授权、临时源与浏览器资源边界。develop PR 合并后不再等待 push run；首发改用 `RELEASE_REF=develop`，不再为让 Jenkins 读新代码而自行合并 master。
