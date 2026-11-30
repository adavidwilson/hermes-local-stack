# Quadlet deployment

Three containers and one network, all owned by the invoking user's systemd session. This
file is the single reference: units, TLS, ownership mapping, env-file format, ports, and
the failure modes that have already happened here.

## Layout

```text
deploy/quadlet/
  hermes-stack.network        NetworkName=hermes-stack
  hermes-tailscale.container  Tailscale sidecar, userspace mode
  hermes-web.container        gateway, shares tailscale's netns
  hermes-caddy.container      TLS gateway, shares tailscale's netns
deploy/caddy/
  Caddyfile                   the only TLS/certificate configuration
deploy/podman/env/            generated, git-ignored, 0600
  tailscale.env
  caddy.env
  hermes-web.env
```

`@REPO@` in the units is replaced with the absolute repo path by
`scripts/install-quadlet.sh`; installed units always carry absolute paths.

## Ports

| Port | Defined in | Purpose |
|---|---|---|
| 443 | `deploy/caddy/Caddyfile` (site address) | HTTPS, on the tailnet IP only |
| 9120 | `runtime/hermes-home/config.yaml` (`webapp.port`) | Webapp, bound to 127.0.0.2 in the sidecar's namespace — not a tailnet port |
| 8642 | `deploy/quadlet/hermes-web.container` (`HealthCmd`) | Gateway health endpoint |
| 9222 | host Chrome, `scripts/brave.sh` | CDP endpoint for browser automation |

No unit publishes a port with `PublishPort=`: every listener lives in the Tailscale
network namespace, so nothing is bound on the host or LAN. Nothing listens on 80 —
`auto_https disable_redirects` keeps Caddy from opening it.

**Loopback in that namespace is not private.** With `TS_USERSPACE=true` there is no
`tailscale0` interface; `tailscaled` terminates each inbound connection in its own
netstack and dials the service itself, rewriting a connection to this node's own tailnet
IP to `127.0.0.1` (`wgengine/netstack.go`, `case isTailscaleIP: dialIP = ipv4Loopback`).
A service bound to `127.0.0.1:<port>` is therefore reachable from every peer allowed to
open `<port>` — which is why `:9120` worked while `webapp.host` said `127.0.0.1`. The
gateway binds **127.0.0.2** instead: still local to the namespace, so Caddy reaches it,
but not the rewritten address, so a peer's dial finds nothing.

This applies to every listener in that namespace, not just 9120: the gateway's health/API
port (`8642`) is reachable the same way. Close the class of problem with a tailnet ACL
rather than trusting a bind address — grant `<node>:443` and nothing else:

```json
{ "grants": [ { "src": ["autogroup:member"], "dst": ["hermes-tailscale:443"], "ip": ["tcp:443"] } ] }
```

A pre-existing `*:*` or `tcp:*` grant also covers 9120 and 8642; narrow or drop it. The
ACL is the only layer that survives a regression in a bind address.

## Units

### hermes-stack.network

`NetworkName` keeps the Podman network named `hermes-stack` instead of Quadlet's default
`systemd-hermes-stack`.

### hermes-tailscale.container

`TS_USERSPACE=true` is the only mode that works rootless without `NET_ADMIN` or
`/dev/net/tun`. It joins the stack network, so it takes part in outbound traffic, and it
owns the network namespace the other two containers join. State lives in
`runtime/tailscale-state`.

No `tailscale serve` or `tailscale funnel` rule is configured, and none is needed: the
tailnet is a routable L3 network, so a peer connects straight to the tailnet IP on 443.
`serve` would only reintroduce a terminating proxy in front of Caddy — see
[TLS](#tls).

### hermes-web.container

`Requires=` + `After=` gate startup on Tailscale becoming healthy. `PartOf=` restarts the
gateway whenever Tailscale restarts, because the gateway lives in Tailscale's network
namespace. `webapp.host` is `127.0.0.2`, so the gateway is not reachable beside Caddy
(see [Ports](#ports) for why that is not `127.0.0.1`).

### hermes-caddy.container

Same namespace and same `PartOf=`, plus `Requires=` + `After=` on `hermes-web.container`
so the upstream exists before the proxy starts. The `Caddyfile` is mounted read-only;
`runtime/caddy-data` holds the CA and the issued certificates. The healthcheck is
`caddy version` — a liveness probe, since the admin API is disabled (`admin off`) and
nothing depends on this unit's health.

## TLS

`tls internal` makes Caddy issue from its **embedded local CA**. The first start
generates a root, then Caddy issues a short-lived leaf for the configured name and
rotates it on its own. No ACME account, no domain, no port 80, no renewal cron, and no
certificate-transparency entry: the name never leaves the tailnet.

The site address comes from `HERMES_PUBLIC_HOST`, which
`scripts/render-quadlet-env.sh` renders into `deploy/podman/env/caddy.env`. It must be a
bare hostname and must equal the host in `webapp.public_url`; `scripts/check.sh` enforces
both. An unset variable falls back to `unset.invalid` rather than failing with Caddy's
cryptic "server block without any key" parse error, so a missing env file shows up as a
certificate for `unset.invalid`.

The root is a file on disk, not a service setting:

```bash
runtime/caddy-data/caddy/pki/authorities/local/root.crt
```

Trust it once per client. On Linux the system store covers most tools:

```bash
sudo trust anchor --store runtime/caddy-data/caddy/pki/authorities/local/root.crt
```

Firefox keeps its own store and needs its own import even after that. On iOS, install the
profile and then enable it under Settings → General → About → Certificate Trust
Settings; on Android, import it as a CA certificate. Chrome on Linux reads NSS
(`~/.pki/nssdb`), which `trust anchor` does not update — import with `certutil -A` if
Chrome still warns.

Rotating or losing `runtime/caddy-data` replaces the root, and every trusted client
starts failing until it is re-trusted. It is part of the backup set for that reason.

## Ownership

`UserNS=keep-id:uid=10000,gid=10000` maps *your host user* onto the image's internal
`hermes` UID (10000 in v0.23.3). That single mapping is the whole ownership fix: container
UID 10000 **is** your host UID, so everything `hermes` writes under `/opt/data` lands
host-owned without any remap. `hermes-caddy` needs none of this: it runs as container root
under the default rootless mapping, so its `/data` files land owned by you.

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
  permitted`). `crun` bind-mounts the host's `/sys`. The other two units pin it for
  consistency.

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
| `caddy.env` | `HERMES_PUBLIC_HOST` (no secret) |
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
systemctl --user start hermes-caddy.service
```

The installer refuses runtime directories owned by another UID (including subuid
leftovers), creates `runtime/hermes-home`, `runtime/tailscale-state`, `runtime/caddy-data`
and `runtime/hermes-home/home/.ssh`, checks that the pinned image's `hermes` account is
UID 10000, and adds an optional `HERMES_EXTRA_WORKSPACE` drop-in. Units are generated with
absolute paths, so re-run it after editing a unit.

## Operate

```bash
systemctl --user status hermes-caddy.service hermes-web.service hermes-tailscale.service
systemctl --user restart hermes-caddy.service     # after Caddyfile edits
systemctl --user restart hermes-web.service       # after config.yaml edits
journalctl --user -u hermes-caddy -u hermes-web -u hermes-tailscale -f
bash scripts/check.sh                             # invariants + generator dry-run
```

The Webapp is reached at `https://$HERMES_PUBLIC_HOST` over the tailnet, using the
basic-auth credentials from `.env`.

## Backup

```bash
rsync -a runtime/hermes-home/ runtime/caddy-data/ runtime/backup-$(date +%Y%m%d%H%M%S)/
# Restore: rsync -a runtime/backup-<ts>/hermes-home/ runtime/hermes-home/
#          rsync -a runtime/backup-<ts>/caddy-data/ runtime/caddy-data/
#          && systemctl --user restart hermes-caddy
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
- **The CA root is state, not configuration.** `runtime/caddy-data` regenerates on first
  start; deleting it issues a new root and every client must re-trust it.
- **Binding 443 needs `CAP_NET_BIND_SERVICE` in the netns' user namespace.** Usually
  available to rootless container root; see Troubleshooting.
- **`tailscale serve` must stay off 443** while Caddy holds it. Enabling Tailscale HTTPS
  later would collide with, and re-terminate in front of, this listener.
- **Never bind a service to `127.0.0.1` in this namespace** (see [Ports](#ports)): with
  userspace networking, `tailscaled` dials `127.0.0.1:<port>` on behalf of peers, so
  loopback is a tailnet door. Use another `127.x` address for local-only services.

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
- **Certificate warning in the browser** — the client does not trust
  `runtime/caddy-data/caddy/pki/authorities/local/root.crt`, or it trusted an older root
  that was regenerated. Import the current root; for a name mismatch, compare the name in
  the certificate (`openssl s_client` or the browser's certificate viewer) with
  `HERMES_PUBLIC_HOST`.
- **Certificate for `unset.invalid`** — `deploy/podman/env/caddy.env` is missing or empty.
  Run `bash scripts/render-quadlet-env.sh` and restart `hermes-caddy`.
- **`hermes-caddy` fails with `bind: permission denied` on :443** — the netns refuses
  unprivileged port 443. Check the namespace's floor with
  `podman unshare --rootless-netns sysctl net.ipv4.ip_unprivileged_port_start`, then
  either add `Sysctl=net.ipv4.ip_unprivileged_port_start=0` to `hermes-caddy.container`
  or move the listener to `:8443` in the `Caddyfile` and include the port in
  `HERMES_PUBLIC_HOST` **and** `webapp.public_url`.
- **`http://<node>:9120` still answers after moving `webapp.host`** — either the gateway
  was not restarted (`systemctl --user restart hermes-web.service`; `config.yaml` is only
  read at start) or it is still bound to `127.0.0.1`, which netstack exposes. Confirm the
  bind inside the namespace with
  `podman exec hermes-tailscale cat /proc/net/tcp`, where `127.0.0.2:9120` is
  `0200007F:23A0`; a wildcard `00000000:23A0` means the host key is not being applied.
  Check the gateway's own API port the same way — `8642` is exposed by default and needs
  a tailnet ACL, not a bind address.
- **502 from Caddy** — `hermes-web` is not healthy or `webapp.host` does not match the
  Caddyfile's `reverse_proxy` target (`scripts/check.sh` compares them); check
  `podman exec hermes-caddy wget -qO- http://127.0.0.2:9120/` and
  `systemctl --user status hermes-web.service`.
- **Webapp unreachable on the tailnet** — confirm the sidecar is up
  (`podman exec hermes-tailscale tailscale status`) and that 443 is listening inside its
  namespace (`podman exec hermes-tailscale ss -ltn`); re-check `TAILSCALE_AUTHKEY` in
  `.env`.
- **401 / model errors from OpenRouter** — `OPENROUTER_API_KEY` is missing or stale in
  `deploy/podman/env/hermes-web.env`; re-run `scripts/render-quadlet-env.sh` and restart
  the unit. The slug in `config.yaml` must match its `provider_routing.models` entry, and
  `scripts/check.sh` verifies both.
