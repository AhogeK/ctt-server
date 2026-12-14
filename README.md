<p align="center">
  <img src="./assets/readme/hero.svg" width="100%" alt="CTT Server — sync and analytics backend for Code Time Tracker">
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3DA639.svg?style=flat-square" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/Java-25-E76F00?style=flat-square&logo=openjdk&logoColor=white" alt="Java 25">
  <img src="https://img.shields.io/badge/Spring_Boot-4.2.0-6DB33F?style=flat-square&logo=springboot&logoColor=white" alt="Spring Boot 4.2.0">
  <img src="https://img.shields.io/badge/PostgreSQL-4169E1?style=flat-square&logo=postgresql&logoColor=white" alt="PostgreSQL">
  <img src="https://img.shields.io/badge/Redis-DC382D?style=flat-square&logo=redis&logoColor=white" alt="Redis">
</p>

<p align="center">
  <strong>Sync and analytics backend for <a href="https://github.com/AhogeK/code-time-tracker">Code Time Tracker</a>.</strong><br>
  Cross-device coding history, statistics, achievements and leaderboards — self-hosted.
</p>

## Features

- **Sync without losing history.** The JetBrains plugin keeps its local SQLite database; the server resolves
  conflicts, records every accepted change and lets a reinstall pull the complete history.
- **Statistics that match the client.** Timezone-aware day boundaries and the same merge rules as the desktop
  plugin, backed by materialized per-UTC-day rows.
- **Leaderboards with real activity.** Redis-backed rankings use competition ordering and omit users with no
  measured activity, except on the growth board where zero is a measurement.
- **Security by default.** Short-lived JWTs, TOTP and passkeys, scoped API keys, rate limits, account lockout,
  and an audit trail that never records request bodies.
- **Operable from the first run.** Health probes and Prometheus metrics are served by a loopback-only
  management server, and the business counters — sync, rate limits, mail backlog, leaderboard backlog and
  audit — carry a bounded label set, so a dashboard or an alert cannot be broken by user data.
  Nineteen symptom-based rules ship with the stack — request latency, 5xx and 429 ratios, connection-pool
  saturation, the age of the oldest undelivered mail, exhausted daily mail budgets, stale leaderboards,
  dropped audit rows, public endpoint and tunnel reachability, certificate expiry, disk, a page that never
  reached Telegram, and failed or stale backups — graded by blast radius and routed by severity:
  `critical` pages the operator through Alertmanager's own Telegram integration, with the bot credentials
  mounted as files, `warning` notifies with a longer repeat interval, and `info` stays on the dashboards.
  Three dashboards ship as code with the same stack — requests and sync, background work, and edge and
  hosts — each drawing the value the deployment promises as a contract line on the chart, and the rule
  threshold beside it where the rule deliberately waits longer.
- **Traceable end to end.** Each request carries one trace id — the W3C `traceparent` value when the caller sends
  one — and the same id appears in the log line, the `X-Trace-Id` response header and the span exported over OTLP,
  so a log search and a trace view describe the same request. Every authenticated request also puts the user's id
  (a UUID, never the email) into the log context, so per-user troubleshooting does not require reading the audit trail.
- **Gates, not judgement.** One workflow runs the formatting check, the full suite and the coverage
  thresholds, checks that a schema change leaves the running release able to serve (a static gate plus a
  drill that runs the previous release and the new one against one database), scans the whole history for
  committed credentials, scans manifests and the built image with
  Trivy, and publishes a CycloneDX SBOM beside a SLSA v1 provenance attestation — the scanned image and the
  attested image are the same build. A second workflow builds the image that can be deployed, signs its
  digest with a keyless OIDC certificate and re-verifies the provenance it carries. The deploy job ships only
  that digest: it checks the signature against the publishing workflow's own identity, replaces the colour
  that is not serving, and refuses to call the release done unless the container it leaves behind is running
  exactly that digest — so the window is judging deployed bytes, not a tag that moved. It holds no plaintext
  credentials, and renders them from the encrypted payload with a file-based identity.
- **Rehearsed before it ships.** A staging stack (`deploy/staging/`) runs the same release
  implementation on its own ports, containers and database, so a release, a rollback and a
  database restore are proven on one machine before the cutover reaches the host that serves users.
- **Backups designed to be proven.** The encrypted pgBackRest mechanism ships with weekly fulls, daily differentials, WAL archiving, verified expiry and scratch-cluster restore drills; a separate weekly offsite layer streams encrypted `pg_dump` ciphertext to a restricted access host, keeps four verified copies, and alerts on failed or stale transfers. Production installation and live restore proofs are recorded separately from the code delivery.
- **A rollback is a switch.** Production runs two colours behind the edge. A release moves the edge to the
  colour that has just been verified and keeps watching; a rollback points the edge at the colour that is
  still running the previous digest. The same scripts run on a laptop, on staging and on the deployment
  host, so the mechanism that is rehearsed is the mechanism that ships.

## How it works

```mermaid
flowchart LR
    subgraph clients[Clients]
        A["JetBrains plugin<br/>SQLite"]
        B["JetBrains plugin<br/>SQLite"]
        W["Vue dashboard"]
    end

    A -- "push: LWW, one transaction" --> API["CTT Server<br/>Spring Boot"]
    API -- "pull: change log + cursor" --> B
    W -- "JWT" --> API
    API --> PG[("PostgreSQL<br/>sessions · changes · audit")]
    API --> RD[("Redis<br/>leaderboard · rate limits")]
```

An accepted push writes three things in one transaction: the session row, its change-log entry, and
the materialized UTC day. It also leaves a dirty mark, and a scheduled drain recomputes the
leaderboard from it shortly after — a push never waits on a full-history recompute. The change log is
the only pull source, so every device converges on the same state — including soft deletes.

A pull delivers the winning snapshot of each change, including the IDE that produced the session:

```json
{
  "changes": [
    {
      "changeId": 1042,
      "sessionUuid": "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
      "op": "UPSERT",
      "serverVersion": 3,
      "projectName": "ctt-server",
      "language": "Java",
      "ideName": "IntelliJ IDEA",
      "ideVersion": "2026.1",
      "startTime": "2026-08-25T09:00:00Z",
      "endTime": "2026-08-25T10:00:00Z"
    }
  ],
  "nextCursor": 1042,
  "hasMore": false
}
```

## Quick start

Requires **Docker**, `sops`, and the repository's age identity; **JDK 25** is needed for source runs.
`./scripts/install.sh --tool all` installs the pinned `sops` and `cosign` with their published checksums.

```bash
git clone https://github.com/AhogeK/ctt-server.git
cd ctt-server
export SECRET_GID="$(id -g)"
./deploy/secrets/render.sh
docker compose up -d --build
```

| Service | URL |
| --- | --- |
| API | <http://localhost:8080/ctt-server> |
| Swagger UI | <http://localhost:8080/ctt-server/swagger-ui.html> |
| Mailpit | <http://localhost:8025> |
| Metrics (loopback) | <http://127.0.0.1:8081/actuator/prometheus> |

For source runs, database/Redis setup, configuration and production deployment, see
[Deployment Secrets](docs/deployment-secrets.md) and
[Production Data Isolation](docs/production-data-isolation.md).

## API at a glance

| Area | Base path | What it covers |
| --- | --- | --- |
| Authentication | `/api/v1/auth` | register, verify email, login, two-factor challenge, passkey sign-in, refresh, logout, password reset, GitHub OAuth |
| API keys | `/api/v1/auth/api-keys` | create, list, revoke and delete device-bound keys |
| Users | `/api/v1/users/me` | profile, display name, password, email change, login sessions, two-factor authentication, passkeys, export, account deletion |
| Devices | `/api/v1/devices` | register, list and revoke installations; reports the most recently used IDE |
| Sync | `/api/v1/sync/pull`, `/api/v1/sync/push` | change-log pull with cursors, LWW batch push |
| Statistics | `/api/v1/stats` | summary, heatmap, streaks, distributions, hourly views, recent sessions, achievements |
| Leaderboard | `/api/v1/leaderboard` | total, streak, night-owl, early-bird, growth, active-days and per-language boards |
| Configuration | `/api/v1/config/public` | terms version and other public settings |

Full request/response shapes, error codes and rate limits live in the [API Reference](docs/api-reference.md).
Local and development profiles serve OpenAPI at `/ctt-server/v3/api-docs` and Swagger UI at `/ctt-server/swagger-ui.html`;
the production profile disables both paths (HTTP 404).

## Data model

| Table | Holds |
| --- | --- |
| `users`, `devices`, `api_keys` | accounts, installations and their credentials |
| `coding_sessions` | session history; soft deletes keep the change log consistent |
| `session_changes` | append-only change log, the pull source of truth |
| `sync_cursors` | per-device pull watermark |
| `daily_stats` | materialized per-user per-UTC-day seconds |
| `audit_logs` | security events with JSONB details |
| `mail_outbox` | transactional email queue with retry state |

Schema history lives in [`src/main/resources/db/migration`](src/main/resources/db/migration);
migrations are append-only.

## Development

```bash
./gradlew test                          # unit and integration tests
./gradlew build                         # compile, format check and tests
./gradlew spotlessApply                 # apply formatting
./gradlew test jacocoTestCoverageVerification
```

Test layers use Testcontainers for PostgreSQL and Redis. Contributor-facing conventions and common tasks are in
the [Developer Handbook](docs/developer-handbook.md).

## Documentation

| Document | What it explains |
| --- | --- |
| [API Reference](docs/api-reference.md) | every endpoint, its contract, errors and limits |
| [Developer Handbook](docs/developer-handbook.md) | standard operations: error codes, audit events, exceptions, protected interfaces |
| [API Governance](docs/api-governance.md) | security tiers, rate limiting and idempotency rules |
| [Security Architecture](docs/security-architecture.md) | authentication, authorization and threat boundaries |
| [Security Policy](SECURITY.md) | how to report a vulnerability privately, response targets and the in-scope targets |
| [Observability](docs/observability.md) | the loopback management server, business metrics, trace correlation, the request log fields, the deployed stack, the alert rules it evaluates, the dashboards that ship with it and who gets told |
| [Time Strategy](docs/time-strategy.md) | UTC-first time handling across the system |
| [Case Normalization](docs/case-normalization.md) | email identity normalization |
| [Derived Score Invalidation](docs/derived-score-invalidation.md) | when stored scores and statistics must be recomputed |
| [Audit Boundary Spec](docs/audit-boundary-spec.md) | what is audited and what is deliberately not |
| [Audit Payload Boundary](docs/decisions/ADR-0001-audit-payload-boundary.md) | why request bodies stay out of the audit trail |
| [Audit Retention Policy](docs/decisions/ADR-0002-audit-retention-policy.md) | approved 180-day retention and whole-row deletion |
| [Redis Source Restriction](docs/decisions/ADR-0003-redis-source-restriction.md) | why Redis has no source allowlist, and when one becomes mandatory |
| [Tool Installation](docs/decisions/ADR-0004-tool-installation.md) | why `cosign` and `sops` come from a repository script instead of a release page |
| [Deployment Secrets](docs/deployment-secrets.md) | SOPS/age payload, rendered `0440` group-readable files, rotation and the frp token |
| [Production Data Isolation](docs/production-data-isolation.md) | production database, role, Redis logical database, data-plane network and verification |
| [Production Configuration](docs/production-configuration.md) | required production environment, startup guard rules and the API-documentation posture |
| [Operations Runbook](docs/ops-runbook.md) | what to do when an alert fires: first checks, per-alert triage, silencing, proving the paging path and rotating the bot credential |
| [Encrypted PostgreSQL Backups](docs/pgbackrest.md) | pgBackRest repository layout, encryption, retention, schedules, verification and scratch-cluster restore drills |
| [Continuous Integration](docs/ci.md) | what runs on every pull request, which gate turns red for what, how the CI identity is supplied and how to reproduce each gate locally |
| [Key Rotation](docs/key-rotation.md) | overlap windows and verified rotation steps for JWT, TOTP and GitHub OAuth secrets |
| [Email Delivery](docs/email-delivery.md) | Resend SMTP setup, permanent and temporary failure taxonomy, receipt logging and the 20-message self-test |

## Related projects

- [Code Time Tracker](https://github.com/AhogeK/code-time-tracker) — JetBrains plugin (Kotlin)
- [CTT Web](https://github.com/AhogeK/ctt-web) — Vue dashboard

## License

MIT — see [LICENSE](LICENSE).

<div align="center">

## 💖 Support

**Free and open source. No paid tiers.**

If CTT helps you see where your time goes, you can support its development:

<a href="https://ko-fi.com/ahogek"><img src="https://img.shields.io/badge/Ko--fi-FF5E5B?style=flat-square&logo=ko-fi&logoColor=white" alt="Ko-fi"></a>&nbsp;<a href="https://afdian.com/a/AhogeK"><img src="https://img.shields.io/badge/Afdian-946ce6?style=flat-square&logo=github-sponsors&logoColor=white" alt="Afdian"></a>&nbsp;<a href="https://solscan.io/account/55XnqvGKwH6LamJB7tSwUbrmJikEU2zwP3k1FjsdyEys"><img src="https://img.shields.io/badge/Solana-14F195?style=flat-square&logo=solana&logoColor=white" alt="Solana"></a>

<sub>Donations are optional and carry no rewards or privileges.</sub>

Made with ❤️ for developers who care where their time goes.

</div>
