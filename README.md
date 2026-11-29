# hermes-local-stack

A rootless Podman (Quadlet) stack that serves a Hermes **Webapp** over **Tailscale**.
The agent runs entirely on **OpenRouter**: the main model, its side tasks (titling,
compression, approval, vision) and delegated children all use
`deepseek/deepseek-v4.1-flash-1017`. There is no local model server and no GPU access.

## Topology

```text
device ──Tailscale──▶ hermes-tailscale (container, userspace mode)
                         │  tailscale serve → 127.0.0.1:9120
                         ▼
        hermes-web shares this netns, binds 0.0.0.0:9120 (gateway run)
                         │  HTTPS → openrouter.ai
                         ▼
        deepseek/deepseek-v4.1-flash-1017
```

- Only the Webapp is reachable, and only through Tailscale Serve → loopback: it needs a
  device on your tailnet, and nothing listens on the host's interfaces.
- `hermes-web` shares Tailscale's network namespace
  (`Network=hermes-tailscale.container`); the dashboard (9119) is not run.
- No devices are passed into any container, so the host GPU is not part of this stack.
- Every port is listed once, in [`docs/quadlet.md`](docs/quadlet.md#ports).

## Prerequisites

1. **Podman ≥ 5.4** with a systemd user session, cgroup v2, **crun** and **pasta**.
   `runc` cannot start the rootless `keep-id` container.
2. A **Tailscale auth key** (`TAILSCALE_AUTHKEY`) from the console.
3. An **OpenRouter API key** (`OPENROUTER_API_KEY`).

No model weights, GPU, or Vulkan setup are needed.

## Setup

```bash
cp env.example .env && chmod 600 .env    # fill in the three secrets
$EDITOR runtime/hermes-home/config.yaml  # model.default, webapp.public_url

bash scripts/install-quadlet.sh --dry-run
bash scripts/install-quadlet.sh
loginctl enable-linger "$USER"
systemctl --user start hermes-web.service   # pulls in tailscale
```

In `config.yaml`, `model.default` and the matching key under `provider_routing.models`
must be the same slug — routing is keyed by it and is otherwise silently ignored.

Open `http://hermes-tailscale.<your-tailnet>.ts.net:9120` from a tailnet device and sign
in with the basic-auth credentials from `.env`.

## Files

| Path | Meaning |
|---|---|
| `deploy/quadlet/` | Units: network, Tailscale sidecar, gateway |
| `scripts/` | Installer, env renderer, invariant checks, shared helpers, host browser |
| `docs/` | Quadlet reference, browser automation, working notes |
| `runtime/hermes-home/` | Instance state + `config.yaml`; git-ignored except the config |
| `.env`, `deploy/podman/env/` | Secrets and generated per-service env files (git-ignored) |

`runtime/hermes-home/` stays owned by *you*: `hermes-web` maps your UID onto the image's
internal `hermes` UID (10000), so no `chown` and no `HERMES_UID` step is needed. The
mapping and its failure modes are explained in
[`docs/quadlet.md`](docs/quadlet.md#ownership).

## Operation

```bash
systemctl --user status hermes-web.service hermes-tailscale.service
systemctl --user restart hermes-web.service              # after config.yaml edits
journalctl --user -u hermes-web -u hermes-tailscale -f   # logs
bash scripts/check.sh                                    # static invariants + dry-run
```

Image tags are pinned in the units. To update: `podman pull` the new tag, bump `Image=`
in the unit, re-run `scripts/install-quadlet.sh`, then restart. Editing a unit does not
recreate a running container until the service restarts.

## Backup

```bash
rsync -a runtime/hermes-home/ runtime/hermes-home-backup-$(date +%Y%m%d%H%M%S)/
# Restore: rsync -a runtime/hermes-home-backup-<ts>/ runtime/hermes-home/
#          && systemctl --user restart hermes-web
```

## Known gaps

- **No HTTPS on the tailnet**, so notifications and some browser APIs stay unavailable.
  The options are Tailscale HTTPS (publishes machine names, pins the tailnet ID) or a
  self-signed certificate.
- Open questions and things to try later live in [`docs/notes.md`](docs/notes.md).

## Reference

- [`docs/quadlet.md`](docs/quadlet.md) — units, ownership, env files, ports, caveats,
  troubleshooting.
- [`docs/browser-automation.md`](docs/browser-automation.md) — driving a real Chrome.
