# hermes-local-stack

A rootless Podman (Quadlet) stack that serves a Hermes **Webapp** over **Tailscale**,
with **HTTPS from a local CA** — no domain, no ACME, no certificate-transparency entry.
The agent runs entirely on **OpenRouter**: the main model, its side tasks (titling,
compression, approval, vision) and delegated children all use
`deepseek/deepseek-v4.1-flash-1017`. There is no local model server and no GPU access.

## Topology

```text
device ──tailnet──▶ hermes-caddy :443  (tls internal, own local CA)
                         │  reverse_proxy → 127.0.0.2:9120
                         ▼
        hermes-web shares this netns, binds 127.0.0.2:9120 (gateway run)
                         │  HTTPS → openrouter.ai
                         ▼
        deepseek/deepseek-v4.1-flash-1017
```

- Only **443** is reachable, and only on the tailnet IP: the listener lives in the
  Tailscale namespace, so nothing is bound on the host or LAN. The gateway sits on
  `127.0.0.2`, **not** `127.0.0.1` — in userspace mode `tailscaled` dials loopback on a
  peer's behalf, so `127.0.0.1` is a tailnet door. See
  [`docs/quadlet.md#ports`](docs/quadlet.md#ports).
- Every other listener in that namespace (the gateway's `8642` API port) is reachable the
  same way; restrict the node to `tcp:443` in the tailnet ACL rather than trusting a
  bind address.
- TLS comes from Caddy's embedded local CA (`tls internal`). Nothing is validated over
  the network and no name is published to a public log. The trade-off is that each
  client must trust the root once — see [`docs/quadlet.md`](docs/quadlet.md#tls).
- `hermes-web` shares Tailscale's network namespace
  (`Network=hermes-tailscale.container`); the dashboard (9119) is not run.
- No devices are passed into any container, so the host GPU is not part of this stack.
- Every port is listed once, in [`docs/quadlet.md`](docs/quadlet.md#ports).

## Prerequisites

1. **Podman ≥ 5.4** with a systemd user session, cgroup v2, **crun** and **pasta**.
   `runc` cannot start the rootless `keep-id` container.
2. A **Tailscale auth key** (`TAILSCALE_AUTHKEY`) from the console.
3. An **OpenRouter API key** (`OPENROUTER_API_KEY`).

No domain, public DNS, port forwarding, model weights, GPU, or Vulkan setup is needed.

## Setup

```bash
cp env.example .env && chmod 600 .env    # fill in the four values, including HERMES_PUBLIC_HOST
$EDITOR runtime/hermes-home/config.yaml  # model.default; public_url must match HERMES_PUBLIC_HOST

bash scripts/install-quadlet.sh --dry-run
bash scripts/install-quadlet.sh
loginctl enable-linger "$USER"
systemctl --user start hermes-caddy.service   # pulls in hermes-web, then tailscale
```

`HERMES_PUBLIC_HOST` is a bare hostname (no scheme, no port) — the MagicDNS name the
sidecar registers, e.g. `hermes-tailscale.tailnet-abc12.ts.net`. `scripts/check.sh`
compares it against `webapp.public_url` and fails if they disagree, because that name
feeds the sign-in callback and the Host/Origin guard.

In `config.yaml`, `model.default` and the matching key under `provider_routing.models`
must be the same slug — routing is keyed by it and is otherwise silently ignored.

Then trust the CA once per client and open `https://<HERMES_PUBLIC_HOST>` from a tailnet
device, signing in with the basic-auth credentials from `.env`:

```bash
sudo trust anchor --store runtime/caddy-data/caddy/pki/authorities/local/root.crt
```

## Files

| Path | Meaning |
|---|---|
| `deploy/quadlet/` | Units: network, Tailscale sidecar, TLS gateway, webapp gateway |
| `deploy/caddy/` | `Caddyfile` — the only TLS configuration |
| `scripts/` | Installer, env renderer, invariant checks, shared helpers, host browser |
| `docs/` | Quadlet reference, browser automation, working notes |
| `runtime/hermes-home/` | Instance state + `config.yaml`; git-ignored except the config |
| `runtime/caddy-data/` | Local CA root and issued leaves; git-ignored, back it up |
| `.env`, `deploy/podman/env/` | Secrets and generated per-service env files (git-ignored) |

`runtime/hermes-home/` stays owned by *you*: `hermes-web` maps your UID onto the image's
internal `hermes` UID (10000), so no `chown` and no `HERMES_UID` step is needed. The
mapping and its failure modes are explained in
[`docs/quadlet.md`](docs/quadlet.md#ownership).

## Operation

```bash
systemctl --user status hermes-caddy.service hermes-web.service hermes-tailscale.service
systemctl --user restart hermes-caddy.service            # after Caddyfile edits
systemctl --user restart hermes-web.service              # after config.yaml edits
journalctl --user -u hermes-caddy -u hermes-web -u hermes-tailscale -f
bash scripts/check.sh                                    # static invariants + dry-run
```

Image tags are pinned in the units. To update: `podman pull` the new tag, bump `Image=`
in the unit, re-run `scripts/install-quadlet.sh`, then restart. Editing a unit does not
recreate a running container until the service restarts.

## Backup

`runtime/caddy-data` holds the CA root: restoring it keeps every client's trust intact,
losing it means re-trusting all of them.

```bash
rsync -a runtime/hermes-home/ runtime/caddy-data/ \
  runtime/backup-$(date +%Y%m%d%H%M%S)/
# Restore: rsync -a runtime/backup-<ts>/hermes-home/ runtime/hermes-home/
#          rsync -a runtime/backup-<ts>/caddy-data/ runtime/caddy-data/
#          && systemctl --user restart hermes-caddy
```

## Known gaps

- **The CA is only as good as its distribution.** A new device shows a certificate
  warning until `root.crt` is imported; iOS additionally needs the
  "Certificate Trust Settings" toggle, and Firefox keeps its own store.
- **The tailnet ACL is the only real wall.** A default `*:*` (or `tcp:*`) grant exposes
  9120, 8642 and anything else bound inside the sidecar's namespace, whatever the bind
  address says. Narrow the node to `tcp:443`.
- **Caddy binds 443 inside the sidecar's namespace.** Unprivileged port start is a
  per-netns sysctl and that namespace belongs to `tailscaled`; if the unit fails with
  `permission denied` on bind, see
  [`docs/quadlet.md`](docs/quadlet.md#troubleshooting).
- Open questions and things to try later live in [`docs/notes.md`](docs/notes.md).

## Reference

- [`docs/quadlet.md`](docs/quadlet.md) — units, TLS, ownership, env files, ports,
  caveats, troubleshooting.
- [`docs/browser-automation.md`](docs/browser-automation.md) — driving a real Chrome.
