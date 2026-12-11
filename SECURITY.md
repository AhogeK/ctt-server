# Security Policy

CTT Server is a self-hosted sync and analytics backend for Code Time Tracker. This policy explains how to report a
security vulnerability, what to expect after you report it, what evidence helps us reproduce it, and which targets are
in scope for testing.

## Supported versions

The project has no tagged releases yet. Security fixes land on the default branch (`master`) and are available in the
next build from that branch; older commits and forks do not receive fixes. If you are unsure whether a finding affects
a supported build, report it anyway and include the commit you tested.

## Reporting a vulnerability

**Email: [ahogek@gmail.com](mailto:ahogek@gmail.com)**

Email is the only private reporting channel available today. As of this policy's latest update, GitHub private
vulnerability reporting is disabled for this repository; re-check the repository's Security settings for the current
state before relying on email alone. Public issues are not private. Do not disclose a suspected vulnerability in an
issue, pull request, discussion, or any other public place. The public issue tracker is for non-sensitive bugs only.

Please include as much of the following as you can:

- a description of the issue and its security impact;
- the version, commit, or container image digest you tested, and which deployment stack it came from
  (`deploy/local`, `deploy/staging`, or `deploy/prod`);
- the configuration and assumptions required to reproduce it, including whether the affected endpoint is public;
- minimal reproduction steps or a proof of concept, kept as small as possible;
- relevant logs, requests, or responses with credentials, tokens, personal data, and hostnames removed;
- whether you have shared the finding with anyone else, and how you would like to be credited.

First contact is plaintext email; no PGP key or fingerprint is published at this time. Do not send secrets, private
keys, or live personal data in your first message. If a report requires transferring sensitive material, ask for a
secure channel and wait for instructions before sending it.

## What to expect

- We acknowledge new reports within 3 business days.
- We complete an initial assessment, including severity and next steps, within 10 business days.
- The coordinated-disclosure clock starts when your report is received, not when it is acknowledged. We aim to
  publish 90 days after receipt, or earlier once a fix is available; if a fix takes longer, we agree on a new date
  with you instead of publishing silently.
- If we do not acknowledge your report within 3 business days, you may publish 90 days after receipt without further
  coordination.
- For critical or high-severity issues, we aim to provide a fix or documented mitigation within 30 days of
  acknowledgement. Lower-severity issues are scheduled with normal maintenance work.
- We credit reporters only with explicit consent and only after the coordinated disclosure date, in release notes or
  a separate acknowledgement; a public fix commit does not identify a reporter before then.
- We keep you informed when the assessment changes, when a fix is ready for verification, and before any public
  disclosure.

This is a single-maintainer project, so these are best-effort commitments rather than a commercial support contract.

## Safe disclosure expectations

We ask you to:

- report privately and keep the details private until a disclosure date is agreed;
- test only against your own local build or a deployment you own, not against shared, staging, or production
  instances operated by someone else;
- avoid privacy violations, data destruction, service interruption, and social engineering, and do not run denial of
  service or volumetric tests;
- use accounts and data you created for the test, and delete them when you are done;
- give us a reasonable opportunity to fix the issue before publishing details.

In return, the maintainer will not pursue legal action for good-faith research that follows this policy. That
commitment covers this project and its maintainer only; it cannot bind hosting providers, network operators, or other
third parties whose systems you test.

## Scope

In scope:

- the application code, build, and configuration in this repository;
- the deployment, backup, and release scripts under `deploy/` and `scripts/`;
- authentication, authorization, session, API-key, rate-limiting, and audit behavior described in
  [docs/security-architecture.md](docs/security-architecture.md) and
  [docs/api-governance.md](docs/api-governance.md).

Out of scope:

- vulnerabilities that exist only upstream in a third-party dependency or service and are not reachable in a build
  from this repository (report them upstream; a short note to us is still useful). A reachable `HIGH` or `CRITICAL`
  CVE in a shipped image is a release blocker under [docs/ci.md](docs/ci.md) and should be reported to us;
- automated-scanner output without a demonstrated security impact or reproduction;
- missing hardening headers or best-practice suggestions with no exploitable consequence;
- misconfiguration of your own deployment, unsupported modifications, and forks;
- issues that require physical access, compromised devices, or a malicious browser extension;
- social engineering, spam, and denial-of-service testing;
- user-enumeration findings with no demonstrated impact beyond confirming that an account exists (the public
  registration and resend-verification responses currently reveal account existence); enumeration with a concrete
  attack path, such as credential stuffing or targeted phishing, is in scope;
- self-XSS findings that require the victim to paste code into their own browser console, or clickjacking findings
  that need an abandoned or unsupported browser, with no path to another user's session or data.

When in doubt, report it. We would rather close a non-issue than miss a real one.
