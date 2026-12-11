# Edge vhost for the access host

`nginx/ctt-server.conf` is the TLS terminator in front of the tunnel. It is the
only hop that learns two facts the application needs: who the caller is, and
that the caller used HTTPS. It also decides what the public hostname serves:
the API under `/ctt-server/`, and everything else belongs to the web frontend.

The file lives in the repository before it serves traffic: installing it is part
of bringing the public hostname up, which also needs a DNS record and a
certificate, and the checks that prove it are run against that hostname from
outside.

## One origin, two kinds of traffic

| Path | Served by | State |
| --- | --- | --- |
| `/ctt-server/` | the application, through frps → frpc → the Caddy edge | live once installed |
| every other path | the web frontend, as a `location` to be added to this vhost | **not deployed** — answers 404 |

The frontend is planned as the same origin as the API (`FRONTEND_BASE_URL` =
`https://<host>`), with the API keeping its `/ctt-server` context path. A
missing frontend must not be "fixed" by pointing `location /` at the tunnel:
that would put the API on the origin root and leave the frontend nowhere to
live. The root 404 is the current, honest answer until the frontend is added.

HSTS is stated for two different kinds of response. The application emits it on
its own responses. This vhost states it on every response nginx generates
itself — the 80→443 redirect, the `/ctt-server` context-root redirect, the root
404, the maintenance 503, and the 413/429 from its body and rate limits — and
deliberately not on proxied `/ctt-server/` responses, where the application's
header is already present. An upstream 503 passes through with the header its
hop already states, so exactly one header reaches the browser per response.
A frontend added later must state the policy in its own location.

## What the host must already have

| Requirement | Why | How to check |
| --- | --- | --- |
| nginx ≥ 1.18 | the file uses `listen … ssl http2`, which every 1.18+ release accepts; 1.25+ prints a deprecation warning and can switch to a bare `http2 on;` | `nginx -v` |
| a certificate for the public hostname | TLS terminates here; it must exist before the file is enabled, or `nginx -t` fails | `ls /etc/letsencrypt/live/<host>/` |
| frps listening on `127.0.0.1:18080` | the `upstream` block dials the tunnel's local end | `ss -lntp \| grep 18080` |
| nothing else listening on 80/443 for this name | two vhosts answering the same SNI is a silent misroute | `nginx -T \| grep -n 'server_name'` |

## Install

```bash
sudo cp nginx/ctt-server.conf /etc/nginx/conf.d/ctt-server.conf
# replace server_name, the two certificate paths and the upstream port with this host's values
sudo nginx -t && sudo systemctl reload nginx
```

`/etc/nginx/conf.d/*.conf` is included from inside `http` by the Debian/Ubuntu
and RHEL nginx packages. On a host that keeps vhosts in `sites-available`, copy
there and symlink into `sites-enabled` instead; that include sits inside `http`
too, which the file's `limit_req_zone` and `upstream` blocks require.

## Verify from outside, not by reading the file

The chain the application will see is the evidence. Ask a hop what it received:

```bash
# 1. The tunnel local end must not answer a plain client on the public interface.
ss -lntp | grep -E ':(80|443|18080)\b'

# 2. TLS-only and routing: port 80 redirects; the root is reserved; every
#    response this vhost generates itself carries HSTS; the proxied API keeps
#    exactly the application's one header.
curl -sI http://<host>/                                  | head -1   # 301
curl -sI https://<host>/                                 | head -1   # 404
curl -sI https://<host>/ctt-server                       | head -1   # 301
curl -sI https://<host>/ctt-server/api/v1/config/public | grep -ci 'strict-transport-security'  # 1

# 3. The client address and the scheme survive both hops. The application masks
#    addresses in its own log (203.0.113.***), so read the unmasked value from
#    this host's access log instead.
tail -n 5 /var/log/nginx/ctt-access.log
```

The rendered policy is exercised without touching a host by
`scripts/tests/edge-nginx-hsts-test.sh` (Docker and `nginx:1.27-alpine`): it renders the file with a
self-signed certificate and a stub upstream, then checks the 301/404/413/429/503 headers and that a
proxied response carries exactly one.

## What this file does **not** secure

- **The tunnel port itself.** `frps` publishes 18080 so the tunnel can reach this
  hop; the firewall rule that keeps it off the public internet is part of the
  trust boundary. Reaching 18080 directly lets a caller forge `X-Forwarded-For`
  and `X-Forwarded-Proto`, so changing that rule requires re-running the checks
  above. The restriction and its revisit triggers live in
  `docs/decisions/ADR-0003-redis-source-restriction.md` and the runbook.
- **The application's own limits.** Per-user fairness is enforced in the
  application; this file only decides whether a request survives long enough to
  reach it.

## Keeping the two hops in step

This vhost and the Caddy edge (`deploy/edge/Caddyfile`, shared by the local and
staging stacks) both cap the body at the same number of bytes — 4 MiB, stated as
`4194304` here and `4MiB` there. Change one and the other, then re-run the probes
in `docs/ops-runbook.md` ("Edge headers and limits").
