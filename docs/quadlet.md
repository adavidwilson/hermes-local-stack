# Quadlet deployment

Two containers and one network, all owned by the invoking user's systemd session. This
file is the single reference: units, ownership mapping, env-file format, ports, and the
failure modes that have already happened here.

## Layout

```text
deploy/quadlet/
  hermes-stack.network        NetworkName=hermes-stack
  hermes-tailscale.container  Tailscale sidecar, userspace mode
  hermes-web.container        gateway, shares tailscale's netns
deploy/podman/env/            generated, git-ignored, 0600
  tailscale.env
  hermes-web.env
```

`@REPO@` in the units is replaced with the absolute repo path by
`scripts/install-quadlet.sh`; installed units always carry absolute paths.

## Ports

| Port | Defined in | Purpose |
|---|---|---|
| 9120 | `runtime/hermes-home/config.yaml` (`webapp.port`) | Webapp, relayed by `tailscale serve` |
| 8642 | `deploy/quadlet/hermes-web.container` (`HealthCmd`) | Gateway health endpoint |
| 9222 | host Chrome, `scripts/brave.sh` | CDP endpoint for browser automation |

Changing the Webapp port means editing `config.yaml` and the serve rule; no unit
hardcodes it.

## Units

### hermes-stack.network

`NetworkName` keeps the Podman network named `hermes-stack` instead of Quadlet's default
`systemd-hermes-stack`.

### hermes-tailscale.container

`TS_USERSPACE=true` is the only mode that works rootless without `NET_ADMIN` or
`/dev/net/tun`. Userspace networking does not forward inbound TCP on its own: inbound
access is `tailscale serve`, relaying inside `tailscaled`. State lives in
`runtime/tailscale-state`.

### hermes-web.container

`Requires=` + `After=` gate startup on Tailscale becoming healthy. `PartOf=` restarts the
gateway whenever Tailscale restarts, because the gateway lives in Tailscale's network
namespace.

## Ownership

`UserNS=keep-id:uid=10000,gid=10000` maps *your host user* onto the image's internal
`hermes` UID (10000 in v0.23.3). That single mapping is the whole ownership fix: container
UID 10000 **is** your host UID, so everything `hermes` writes under `/opt/data` lands
host-owned without any remap.

- Bare `UserNS=keep-id` maps your UID to container **1000** and leaves `hermes` at 10000.
  UID 10000 is then outside the mapping and resolves through `/etc/subuid`
  (`user:100000:65536` → host **109999**). Every `chown hermes` lands on a subuid and the
  next boot's `hermes` cannot read `installs/*/facts.json`: exit 1, restart loop.
- `User=0` keeps init as container root so the image's s6 bootstrap can chown/seed
  `$HERMES_HOME`. `keep-id` alone starts as the host UID and the image's `--user` guard
  rejects it.
- Do not pass `HERMES_UID`/`HERMES_GID`: the image would run `usermod -u <uid> hermes`,
  moving `hermes` off the UID the mapping is pinned to and back into the subuid range.
- `GlobalArgs=--runtime=crun` is required because `keep-id` creates an unprivileged user
  namespace and `runc` cannot mount `sysfs` there (`error mounting "sysfs": operation not
  permitted`). `crun` bind-mounts the host's `/sys`.

Verify on a running container:

```bash
podman exec hermes-web id -u hermes          # 10000
podman exec hermes-web cat /proc/self/uid_map
stat -c '%u %n' runtime/hermes-home          # your UID, never 109999
```

## Environment files

`.env` holds every secret. `scripts/render-quadlet-env.sh` writes one file per service
with only the keys that service needs, because a shared `EnvironmentFile` would inject
every secret into every container.

| File | Keys |
|---|---|
| `tailscale.env` | `TS_AUTHKEY` |
| `hermes-web.env` | `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`, `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`, `OPENROUTER_API_KEY` |

Quadlet's `EnvironmentFile=` becomes `podman --env-file`, and Podman takes each value
literally: no quote stripping, no escapes, no expansion. `KEY="secret"` therefore hands
the container a value whose first and last characters are `"`. The renderer writes bare
`KEY=value` and rejects newlines, the only thing the format cannot carry.
`OPENROUTER_API_KEY` reaches the container as an ordinary environment variable and is
read by the `openrouter` provider named in `config.yaml`.

## Install

```bash
bash scripts/install-quadlet.sh --dry-run   # render, substitute paths, run the generator
bash scripts/install-quadlet.sh             # install into ~/.config/containers/systemd
loginctl enable-linger "$USER"
systemctl --user start hermes-web.service
```

The installer refuses runtime directories owned by another UID (including subuid
leftovers), creates `runtime/hermes-home`, `runtime/tailscale-state` and
`runtime/hermes-home/home/.ssh`, checks that the pinned image's `hermes` account is UID
10000, and adds an optional `HERMES_EXTRA_WORKSPACE` drop-in. Units are generated with
absolute paths, so re-run it after editing a unit.

## Operate

```bash
systemctl --user status hermes-web.service hermes-tailscale.service
systemctl --user restart hermes-web.service        # after config.yaml edits
journalctl --user -u hermes-web -u hermes-tailscale -f
bash scripts/check.sh                              # invariants + generator dry-run
```

The Webapp is reached through `tailscale serve` on the tailnet, using the basic-auth
credentials from `.env`.

## Backup

```bash
rsync -a runtime/hermes-home/ runtime/hermes-home-backup-$(date +%Y%m%d%H%M%S)/
# Restore: rsync -a runtime/hermes-home-backup-<ts>/ runtime/hermes-home/
#          && systemctl --user restart hermes-web
```

## Caveats

- **Quadlet units are transient.** `systemctl enable` does not work; boot enabling comes
  from `[Install]` applied by the generator. `daemon-reload` is required after edits.
- **Network-unit updates are not applied in place**; changing `hermes-stack.network`
  requires deleting the Podman network and restarting the units.
- **`EnvironmentFile` is not a `.env` parser.** No `export`, no `${VAR}` expansion inside
  values, and different quoting rules. Do not point units at `.env` directly.
- **`Notify=healthy` requires a healthcheck** and turns the dependency's start into
  "healthy before dependent starts". A service that never becomes healthy blocks its
  dependents until `TimeoutStartSec`.
- **`Network=<unit>.container` ordering** is broken before Podman 5.4; pin ≥ 5.4.
- **Podman 6 quadlet install layout changed.** Copying units into
  `~/.config/containers/systemd/` avoids depending on `podman quadlet install`.

## Troubleshooting

- **`[stage2] ERROR: container started with --user 1000`** — `User=0` is missing from
  `hermes-web.container`, or the unit was not re-installed after an edit.
- **`PermissionError: ... /opt/data/installs/<key>/facts.json`, exit-1 restart loop, and
  `runtime/hermes-home` flips to UID 109999 on every start** — the volume reaches the
  container's `hermes` through the subuid map. Check that the *installed* unit
  (`systemctl --user cat hermes-web.service`) has `UserNS=keep-id:uid=10000,gid=10000`
  and that `HERMES_UID` is not in `deploy/podman/env/hermes-web.env`. Repair with
  `podman unshare chown -R 0:0 runtime/hermes-home` (you cannot chown a subuid file as
  your user; inside the namespace it is UID 10000), re-run `scripts/install-quadlet.sh`,
  then restart.
- **`error mounting "sysfs" ... operation not permitted` at container create** — the
  container ran under `runc`. Install crun (`sudo pacman -S crun` on Arch), confirm
  `podman info --format '{{.Host.OCIRuntime.Name}}'`, re-run `scripts/install-quadlet.sh`,
  then restart. The unit already pins crun; if it still happens, crun is broken.
- **Files under `runtime/hermes-home` owned by a subuid** — `scripts/check.sh` reports
  this before you start. Always the same two causes: bare `UserNS=keep-id` (hermes UID
  10000 unmapped → 109999) or a `HERMES_UID`/`HERMES_GID` value in the rendered env file
  triggering `usermod`. Fix the unit or env and repair ownership with
  `podman unshare chown -R 0:0 runtime/hermes-home`.
- **Webapp unreachable on the tailnet** — `podman exec hermes-tailscale tailscale serve
  status` must show the `:9120` rule; re-check `TAILSCALE_AUTHKEY` in `.env`.
- **401 / model errors from OpenRouter** — `OPENROUTER_API_KEY` is missing or stale in
  `deploy/podman/env/hermes-web.env`; re-run `scripts/render-quadlet-env.sh` and restart
  the unit. The slug in `config.yaml` must match its `provider_routing.models` entry, and
  `scripts/check.sh` verifies both.
