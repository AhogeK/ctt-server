# Plan: Jenkins release entrypoint and host-address contract

Date: 2026-12-07 · Status: locally verified, awaiting commit authorization

## Objective

Make P3.8 production release safe to execute from the existing Jenkins server without reusing deprecated configuration or mistaking the controller's loopback for the deployment host.

## Affected Files

- `Jenkinsfile`: replace `DATA_PLANE_HOST` with `DEPLOY_HOST`; preflight host services; pass host-derived endpoint overrides to the release stage.
- `deploy/lib/load-stack.sh`: keep an explicit caller-provided Prometheus URL after sourcing a stack file.
- `deploy/lib/release.sh`: use `CTT_EDGE_URL` and `CTT_APP_HOST`; fail loudly if the rollback switch does not return traffic.
- `deploy/lib/switch-colour.sh`: use `CTT_EDGE_ADMIN_URL`, `CTT_EDGE_URL` and `CTT_APP_HOST`; fail loudly when restoring the previous configuration.
- `docs/ops-runbook.md`: declare `ctt-server-prod` as the canonical job and forbid `ctt-server-test`.
- `AGENTS.md`: R27 for production entrypoint identity, R28 for independent review of consequential decisions.
- `memory-bank/`, `.plans/`, version: record the incident, decision and fix.

## Implementation Steps

1. Independent reviewer checks the proposed decision before implementation — done, `CHANGES REQUIRED`; four additional loopback paths and the silent rollback were identified.
2. Apply reviewed endpoint overrides and rollback guards.
3. Add `scripts/tests/deploy-address-overrides-test.sh`; all shell scripts must pass `bash -n`.
4. Create the canonical `ctt-server-prod` pipeline job on the existing Jenkins server, disable the deprecated `ctt-server-test`, and read both back.
5. Commit to develop, open a PR, wait with the event-driven waiter and merge.
6. Trigger `ctt-server-prod` with a verified digest, `DEPLOY_HOST=192.168.5.178`, `RELEASE_REF=develop` and an observation window; verify release and rollback.
7. Record evidence in this plan and memory.
8. Reviewer verdict `CHANGES REQUIRED` applied in `.worktrees/p3-8-host-helper`: one named host-network helper for Data plane/Deploy/Report, volumes-from, socket group, loopback env, `/dev/tcp`, required-file assertions, post-always cleanup; fixed premature `image-ref` assertion and Report failure propagation. Local verification: `host-network-helper: PASS`, `bash -n`, `git diff --check`, Groovy braces 76/76, `PREFLIGHT: green`. No commit, push, Jenkins trigger or production command performed.

## Dependencies

- The existing Jenkins server at `192.168.5.178:8080`; no new Jenkins server.
- `ctt-sops-age-identity` and optional `ctt-ghcr-registry` credentials already exist.
- The image digest must be verified by `deploy/verify-image.sh` before triggering.

## Success Criteria

- `ctt-server-prod` exists, is Pipeline from SCM, and `ctt-server-test` is disabled.
- Every host-derived endpoint is printed and used by the Jenkins preflight and release scripts.
- `deploy-address-overrides-test.sh` passes; `bash -n` passes for all changed shell scripts.
- One production release and one rollback succeed with digest, probe, 5xx and p95 evidence.
- Develop PR is green and merged; master unchanged unless separately authorized.
