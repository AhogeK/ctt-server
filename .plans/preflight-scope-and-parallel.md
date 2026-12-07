# Plan: preflight 精确触发与并行化

Date: 2026-12-07 · Status: archived

## Objective

把本地门禁从「串行跑所有可能相关的门」改成「只对真正变化的输入跑门，并让互不依赖的门并行」，在不降低 CI 判据的前提下把常见代码 PR 的本地等待从 8–11 分钟压到约 4–6 分钟。

## Affected Files

- `scripts/preflight.sh`：识别 `appVersion`-only 改动；并行执行独立门；保留失败即红与 `PREFLIGHT: green` 契约。
- `scripts/tests/preflight-scope-test.sh`：新增断言，先红后绿。
- `docs/ci.md`：说明精确触发与并行门。
- `AGENTS.md`、`memory-bank/activeContext.md`、`memory-bank/progress.md`：固化边界、记录决策与版本。
- `gradle/libs.versions.toml`：版本 bump。

## Implementation Steps

1. 写失败断言：`appVersion` 单字段变化不应触发 cold resolve / image build；独立门应并行启动。
2. 修改 `preflight.sh`：比较 base 与当前 `gradle/libs.versions.toml`，仅忽略 `appVersion` 行；把 build、cold resolve、image build、migration drill 并行执行并汇总退出码。
3. 文档与记忆同步；官方 Gradle URL 下跑一次完整 preflight。
4. 原子提交：非 AI → 版本 → AI。仅 develop PR，不碰 master。

## Dependencies

- 用户已授权流程优化决策；Git 写操作按当前回合授权边界另行遵守。
- 官方 Gradle distribution 已自测可用。

## Success Criteria

- 仅 `appVersion` 变化时 preflight 打印对应 skip，不再跑 cold resolve/image build。
- build、cold resolve、image build 在独立门阶段并行启动。
- 任一门失败仍 `PREFLIGHT: RED`，全绿仍 `PREFLIGHT: green`。
- 新增测试先失败后通过；完整 preflight 用官方 URL 通过。

## Outcome

已完成并验证：`scripts/tests/preflight-scope-test.sh` 修改前 RED、修改后 PASS；版本-only 改动实测跳过 cold resolve 与 image build，22s 绿；`--tree` 强制全门并行实测 2m41s `PREFLIGHT: green`。并行门汇总任一失败为 `PREFLIGHT: RED`。
