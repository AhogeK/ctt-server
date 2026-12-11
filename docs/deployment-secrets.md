# Deployment Secrets

Credentials never travel through the Compose environment. The repository keeps two
SOPS-encrypted payloads — `secrets.enc.yaml` for development and `secrets.prod.enc.yaml` for
production — and a render step turns the selected one into mode `0440` group-readable files on the
host. Compose mounts those files as secrets, so `docker inspect` shows no password, secret key or
token — only the mount paths.

Install the pinned `sops` with `./scripts/install.sh --tool sops` (or `--tool all` for `cosign`
too); the version and its checksum come from the repository, not from a release page.

## What lives where

| Path | Committed | Purpose |
| --- | --- | --- |
| `.sops.yaml` | yes | SOPS creation rule and the age recipient |
| `deploy/secrets/secrets.enc.yaml` | yes (ciphertext only) | development values |
| `deploy/secrets/secrets.prod.enc.yaml` | yes (ciphertext only) | production values |
| `deploy/secrets/render.sh` | yes | decrypts one payload (`--env dev` by default, or `--env prod`) into `0440` files for the container secrets; it also writes `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` **empty** when the payload has no value yet, because a bind mount of a missing path becomes a directory and the container can only report a misleading read error |
| `deploy/secrets/frp-token.sh` | yes | renders `FRP_TOKEN` to a `600` file, locally or over SSH |
| `deploy/secrets/redis-exporter-passwords.sh` | yes | renders the JSON URI→password map the Redis exporter reads, locally or over SSH |
| `deploy/secrets/pgbackrest-cipher.sh` | yes | renders `PGBACKREST_REPO1_CIPHER_PASS` from the production payload to a host-local pgBackRest include file, locally or over SSH |
| `deploy/secrets/run/` | no (gitignored) | rendered files that Compose mounts |
| `~/.config/sops/age/keys.txt` | **never** | age private key (mode `600`) |
| `deploy/backup/keys/pg-dump-offsite.age.pub` | yes (public key only) | recipient for the weekly offsite dump; not a SOPS recipient |
| backup age private key | **never** | generated and kept offline on the operator recovery machine; no copy on the deployment or access host |
| dedicated offsite SSH key | no (host-local) | deploy host only; forced receiver command on a least-privileged, non-root access account |
| pinned offsite known_hosts file | no (host-local) | strict host-key checking for the transfer |

The development payload carries `POSTGRES_PASSWORD`, `DB_PASSWORD` (the same value, used by the
application), `REDIS_PASSWORD`, `JWT_SECRET_KEY`, `OAUTH_TOKEN_ENCRYPTION_KEY`,
`GRAFANA_ADMIN_PASSWORD`, `RESEND_API_KEY` and `FRP_TOKEN`. The production payload carries
`DB_PASSWORD` (the `ctt_app` role), `REDIS_PASSWORD`, `JWT_SECRET_KEY`, `OAUTH_TOKEN_ENCRYPTION_KEY`,
`TOTP_ENCRYPTION_KEY`, `GITHUB_CLIENT_SECRET`, `HCAPTCHA_SECRET_KEY`, `GRAFANA_ADMIN_PASSWORD` and
`RESEND_API_KEY`; it has no `POSTGRES_PASSWORD` because production
uses the host database, not the Compose container, and no `FRP_TOKEN` because
the tunnel is host infrastructure shared by every stack on that host and is stored once. The
production payload also carries `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`, the paging bot's
credentials and its single destination chat; the development payload has neither, and the renderer
writes both files empty there so the Alertmanager mounts stay valid.

The production payload also carries `PGBACKREST_REPO1_CIPHER_PASS`, a dedicated
high-entropy passphrase for the encrypted pgBackRest repository. It is not a
container secret: `render.sh` skips it and
`deploy/secrets/pgbackrest-cipher.sh` renders it directly to
`/etc/pgbackrest/conf.d/90-cipher.conf` (mode `0440`, owner `root`, group
`postgres`). That produces one readable copy instead of a second one under
`deploy/secrets/run/`. The cipher must be in place before `stanza-create`;
changing it afterwards makes existing backups unreadable. Rotation therefore
requires a new verified repository before the old passphrase is retired.

## Offsite backup identity

The weekly offsite dump never uses the SOPS age identity. Its public recipient
is the committed `deploy/backup/keys/pg-dump-offsite.age.pub`; the matching
private key is generated and stored offline on the operator recovery machine,
mode `600`. `render.sh` never writes it, and neither the deployment host nor
the access host holds it. Only the offline key holder can decrypt a retained
dump.

The transfer uses a separate SSH key and a forced receiver command on a
least-privileged, non-root access account. The client pins the host key in a
dedicated `known_hosts` file and uses `BatchMode=yes`, `IdentitiesOnly=yes`, no
agent forwarding and cleared forwardings, so no interactive shell or forwarded
credential is part of the transfer path. The receiver writes a SHA-256 sidecar
after a verified upload and prunes only then: the digest proves transfer
integrity, not that a restore will work. A later restore drill is that proof.

Dumps contain audit rows and encrypted OAuth/TOTP material. Treat all four
weekly copies as secret-bearing for their roughly 28-day lifetime; deletion
happens only after a new copy has been verified and published.

The production stack (`deploy/prod/`) mounts three credentials the production profile requires:
`TOTP_ENCRYPTION_KEY`, `GITHUB_CLIENT_SECRET` and `HCAPTCHA_SECRET_KEY`. All three are in
`secrets.prod.enc.yaml`; if a rendered file is missing, `ProductionConfigurationGuard` rejects the
start and names it, which is why the deploy job checks the rendered files before it replaces a
colour. Edit either payload with `sops deploy/secrets/secrets.enc.yaml` or
`sops deploy/secrets/secrets.prod.enc.yaml`.

One constraint remains: the Redis password is **shared by every database on the instance**. Redis
has one `requirepass` and only the `default` user, and database `1` belongs to another service, so
rotating it is a coordinated change rather than a per-environment one.

## Setup on a new machine

An age keypair alone cannot open an existing payload: SOPS needs one identity that is already a
recipient. Import the operator's key, or add a machine from a machine that can decrypt:

```bash
# on the machine that can already decrypt (the authorized one)
age-keygen -y ~/.config/sops/age/new-machine.pub   # or paste the new machine's public key
# add that age1… value to the `age:` list in .sops.yaml, then:
sops updatekeys deploy/secrets/secrets.enc.yaml
sops updatekeys deploy/secrets/secrets.prod.enc.yaml

# on the new machine: import the existing private key, do not generate a fresh one
mkdir -p ~/.config/sops/age
cp /path/to/authorized-keys.txt ~/.config/sops/age/keys.txt
chmod 600 ~/.config/sops/age/keys.txt
```

Generating a brand-new identity with `age-keygen` on the new machine and running `sops updatekeys`
there fails: it has no key that can unwrap the data key (the observed error is
`no identity matched any of the recipients`).

`sops` looks for `$SOPS_AGE_KEY_FILE` first; the render script defaults it to
`~/.config/sops/age/keys.txt` and fails immediately when the file is absent.

## Daily flow

```bash
./deploy/secrets/render.sh                 # development payload → deploy/secrets/run
./deploy/secrets/render.sh --env prod      # production payload → deploy/secrets/run
./deploy/local/up.sh                       # renders the development payload again, then starts the stack
```

The rendered directory holds one environment at a time: the last `render.sh` invocation wins.

How each service consumes the files:

- **Application**: `SPRING_CONFIG_IMPORT=optional:configtree:/run/secrets/` turns every
  mounted file into a property named after the file, so the existing `${DB_PASSWORD}`,
  `${REDIS_PASSWORD}`, `${JWT_SECRET_KEY}`, `${OAUTH_TOKEN_ENCRYPTION_KEY}`,
  `${RESEND_API_KEY}` and `${HCAPTCHA_SECRET_KEY}` placeholders resolve without any code change.
- **PostgreSQL**: `POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password`.
- **Redis**: a small wrapper writes a config file on tmpfs, hands it to the `redis` user and
  execs the server, so the password stays out of the process list; the health check reads the
  mounted file directly.
- **Grafana**: `GF_SECURITY_ADMIN_PASSWORD__FILE=/run/secrets/grafana_admin_password`; the
  anonymous Admin session stays enabled locally, so the password is only a fallback.

Outside Compose (`./gradlew bootRun`) the application still reads the same names from
`.env`, which stays gitignored and is not used by the container stack.

On Linux, bind-mounted files keep the host owner and group. `render.sh` defaults to
mode `0440` and group `SECRET_GID` (default `1000`); Compose adds that GID to the
application and Grafana containers through `group_add`, so non-root processes can read
the secrets. `up.sh` and the Jenkins pipeline export the invoker's `id -g`; for a manual
render, export `SECRET_GID` yourself when the host group is not `1000`. Re-running the
script removes files for keys that disappeared from the payload, so a retired secret
cannot keep working.

## Failing fast

Missing values stop the deployment instead of starting a half-configured service:

- the age identity is absent → `render.sh` exits with `missing age identity at …`;
- a rendered file is absent → Compose refuses to create the container
  (`invalid mount config … bind source path does not exist`);
- the JWT key is empty → `SecurityProperties.JwtProperties` rejects the blank value at
  startup (`@NotBlank`);
- the production profile still carries a development value, a placeholder, or an empty or public
  test hCaptcha pair → `ProductionConfigurationGuard` rejects the startup and lists every offending
  property (see [Production Configuration](production-configuration.md)).

## Rotation

1. Edit the payload for that environment (`secrets.enc.yaml` or `secrets.prod.enc.yaml`), save.
2. Render with the matching environment: `./deploy/secrets/render.sh [--env prod]`.
3. Recreate the affected services: `docker compose … up -d --force-recreate <service>`.

Rotating `JWT_SECRET_KEY` invalidates every access and refresh token;
`OAUTH_TOKEN_ENCRYPTION_KEY` requires the rotation procedure in
[Security Architecture](security-architecture.md) so stored GitHub tokens stay readable.
Rotating the database password also needs the matching `ALTER ROLE` on PostgreSQL. Rotating the
Redis password changes the instance password for **every** database and client, including the
service that owns database `1` — coordinate it before touching that value. Rotating `FRP_TOKEN` is a
tunnel-wide change: render it on both hosts with `frp-token.sh` and restart `frps` and `frpc`.
`render.sh` never writes that file, so editing the payload alone rotates nothing.

## frp token (both tunnel ends)

The tunnel is host infrastructure, not part of this repository's Compose stack, so its token is
stored once in `secrets.enc.yaml` under `FRP_TOKEN` instead of being duplicated per environment.
Both ends read it from a file:

```toml
auth.method = "token"
auth.tokenSource.type = "file"
auth.tokenSource.file.path = "/etc/frp/frp-token"
```

The path differs per host because the processes do: `frps` runs as root and can read
`/etc/frp/frp-token`, while `frpc` runs as an unprivileged user that reads a file it owns —
`/home/<user>/frp/frp-token` on the deployment host. Render each one from the machine that holds the
age identity; `render.sh` skips `FRP_TOKEN` because these files are not container secrets:

```bash
./deploy/secrets/frp-token.sh --remote <access-host>                      # /etc/frp/frp-token, mode 600
./deploy/secrets/frp-token.sh --remote <deploy-host> /home/<user>/frp/frp-token
sudo ./deploy/secrets/frp-token.sh /etc/frp/frp-token                     # on the operator machine itself
```

The script decrypts, writes a fresh `mktemp` file beside the target (mode `600` from creation, so a
leftover cannot donate looser permissions) and renames it into place — a broken transfer cannot
truncate the value a running frp instance reads at its next start. It then reads the mode and size
back and fails unless the mode is `600` and the size is the token plus a newline. The remote form
uses `ssh -o BatchMode=yes`, so it needs a key that works without a prompt: an interactive prompt
would read the token from stdin. Decryption happens on the operator machine only — the frp hosts
must not hold the age identity. Restart the unit afterwards — `systemctl restart frps` as root on the
access host, `sudo systemctl restart frpc` on the deployment host.

To verify: `grep -c '^auth.token =' frps.toml frpc.toml` returns zero on both hosts, and the frps
log shows `client login info` followed by one `new proxy … success` line per proxy after the
restart. The token never enters shell history, a tracked frp config or `docker inspect`.

## Redis exporter password file

The Redis exporter authenticates from a file, but that file is not a bare password: the exporter
unmarshals it as a JSON object mapping each Redis URI to its password, so a plain-text file fails at
start-up with a JSON parse error and the container restarts. The image has no shell for an entrypoint
shim to convert it, so the map is rendered directly:

```bash
./deploy/secrets/redis-exporter-passwords.sh --remote <deploy-host> \
  <checkout>/deploy/secrets/run/redis-exporter-passwords.json
```

The target is the file the Compose project mounts, so on a remote host it must be given
explicitly; locally the script defaults to `deploy/secrets/run/redis-exporter-passwords.json`. The
map is keyed by the address the exporter dials (`redis://127.0.0.1:6379` in the host-networked
stack). The script follows the same rules as `frp-token.sh` — `mktemp` beside the
target, rename into place, mode and size read back, `ssh -o BatchMode=yes` for the remote form, age
identity only on the operator machine. Passwords may contain `@` and `:`; the charset guard rejects
only `"`, `\` and control characters, which cannot appear unescaped inside the JSON string.

## Verifying a deployment

```bash
# no secret value appears in any container environment
docker inspect ctt-app-blue --format '{{json .Config.Env}}'
# the mount exists and is group-readable (0440)
docker exec ctt-app-blue ls -l /run/secrets
```

The acceptance for this work is exactly those two checks plus a healthy
`/actuator/health/readiness` on the management port (`127.0.0.1:8081` by default, see
[Observability](observability.md)), with the missing-file case reproduced at least once.
