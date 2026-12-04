# Quadlet deployment

Four containers and one network, all owned by the invoking user's systemd session. This
file is the single reference: units, TLS, ownership mapping, env-file format, ports, and
the failure modes that have already happened here.

## Layout

```text
deploy/quadlet/
  hermes-stack.network        NetworkName=hermes-stack
  hermes-tailscale.container  Tailscale sidecar, userspace mode
  hermes-web.container        gateway, own netns on the stack network
  hermes-caddy.container      TLS gateway, shares tailscale's netns
  hermes-cost-rank.container  one-shot: ranks providers, writes provider_routing
deploy/caddy/
  Caddyfile                   the only TLS/certificate configuration
deploy/podman/env/            generated, git-ignored, 0600
  tailscale.env
  caddy.env
  hermes-web.env
scripts/
  or-cheapest-providers.py    the ranker the one-shot runs (keyless)
```

`@REPO@` in the units is replaced with the absolute repo path by
`scripts/install-quadlet.sh`; installed units always carry absolute paths.

## Ports

| Port | Defined in | Purpose |
|---|---|---|
| 443 | `deploy/caddy/Caddyfile` (site address) | HTTPS, in the sidecar's namespace — the only tailnet port |
| 9120 | `runtime/hermes-home/config.yaml` (`webapp.port`) | Webapp, on `10.89.71.3` on the private stack network |
| 8642 | `deploy/quadlet/hermes-web.container` (`HealthCmd`) | Gateway API, in the gateway's own namespace — not a tailnet port |
| 9222 | host Chrome, `scripts/brave.sh` | CDP endpoint for browser automation |

No unit publishes a port with `PublishPort=`, so nothing is bound on the host or LAN.
Nothing listens on 80 — `auto_https disable_redirects` keeps Caddy from opening it.

**Why 9120 is not a tailnet port.** With `TS_USERSPACE=true` there is no `tailscale0`
interface: `tailscaled` terminates each inbound connection in its own netstack and dials
the service itself, rewriting a connection to this node's tailnet IP to `127.0.0.1`
(`wgengine/netstack.go`, `case isTailscaleIP: dialIP = ipv4Loopback`). Anything listening
*inside that namespace* is therefore reachable from every peer allowed to open the port —
which is why `:9120` answered while the gateway shared the namespace. Keeping the
namespace is the only way to be behind that rewrite, so the gateway no longer shares it:
`hermes-web` runs in its own namespace on the private `hermes-stack` bridge, and 9120
does not exist in the sidecar's namespace at all. Caddy reaches it over the bridge.

The addresses are pinned rather than assigned, because both the `Caddyfile` and
`dashboard.trusted_proxies` name them:

| Container | Address | Why |
|---|---|---|
| `hermes-tailscale` | `10.89.71.2` | owns the namespace Caddy runs in, so this is the source address the Webapp sees for forwarded requests |
| `hermes-web` | `10.89.71.3` | the `Caddyfile`'s `reverse_proxy` target |

`Subnet=10.89.71.0/24` in `hermes-stack.network` makes those stable. Changing it (or any
of the three) requires deleting the existing network first:
`podman network stop hermes-stack && podman network rm hermes-stack`, then reinstalling
and starting the units.

`webapp.host` is `0.0.0.0` because the gateway has its own namespace: the wildcard is
that bridge, nothing else, and it keeps the sign-in gate on (a wildcard bind is not
"local-only", so `webapp.public_url`'s gate applies). `127.0.0.1` would be unreachable by
Caddy across namespaces *and* would be treated as local-only, skipping the gate. Loopback
aliases such as `127.0.0.2` are rejected outright — `gateway/webapp_listener.py` accepts
only `127.0.0.1`, `::1`, `localhost`, `0.0.0.0`, `::`, or a non-loopback address of this
machine, and anything else switches the Webapp off, which Caddy reports as **502**.

The ACL is no longer load-bearing, but keep it narrow anyway as defense in depth: with
default-deny, granting only the port you use means a future container that does share the
sidecar's namespace cannot leak a port.

```json
{ "grants": [ { "src": ["autogroup:member"], "dst": ["hermes-tailscale:443"], "ip": ["tcp:443"] } ] }
```

A pre-existing `*:*` or `tcp:*` grant also covers 443 and anything else; narrow or drop it.

## Units

### hermes-stack.network

`NetworkName` keeps the Podman network named `hermes-stack` instead of Quadlet's default
`systemd-hermes-stack`.

### hermes-tailscale.container

`TS_USERSPACE=true` is the only mode that works rootless without `NET_ADMIN` or
`/dev/net/tun`. It joins the stack network, so it takes part in outbound traffic, and it
owns the network namespace Caddy joins (and the fixed `10.89.71.2` on `hermes-stack`). State
lives in `runtime/tailscale-state`.

`TS_HOSTNAME=hermes-tailscale` pins the tailnet node name, and `TS_AUTH_ONCE=true` logs in
only when the persisted state is not already authenticated (the image default
re-authenticates on every container start). Both exist because MagicDNS records and the
Caddy certificate follow the node name: a re-registration that lands as
`hermes-tailscale-1`, or a container that boots unauthenticated, breaks every peer's
`https://hermes-tailscale.<tailnet>.ts.net` while the host still looks fine.

No `tailscale serve` or `tailscale funnel` rule is configured, and none is needed: the
tailnet is a routable L3 network, so a peer connects straight to the tailnet IP on 443.
`serve` would only reintroduce a terminating proxy in front of Caddy — see
[TLS](#tls).

### hermes-web.container

Its own network namespace, on `hermes-stack` only, at the fixed `IP=10.89.71.3`. That is
the whole point: the sidecar's namespace is the one `tailscaled` dials into on a peer's
behalf, so a gateway living there is a tailnet port no matter what address it binds. Here
`0.0.0.0:9120` means the private bridge and nothing else, and the sign-in gate stays on
because a wildcard bind is not "local-only" to the Webapp (see [Ports](#ports)).

Nothing orders it after the sidecar any more — it does need `hermes-stack.network`, which
Quadlet wires automatically. `Notify=healthy` on its `8642` health endpoint is what Caddy
waits for.

### hermes-caddy.container

Same namespace as the sidecar, same `PartOf=`, plus `Requires=` + `After=` on
`hermes-web.container` so the upstream exists before the proxy starts. The `Caddyfile` is
mounted read-only; `runtime/caddy-data` holds the CA and the issued certificates. The
healthcheck is `caddy version` — a liveness probe, since the admin API is disabled
(`admin off`) and nothing depends on this unit's health.

### hermes-cost-rank.container

A one-shot that runs before `hermes-web` on every boot. It re-ranks the model's provider
endpoints on the ledger's own token mix and writes the five cheapest into
`provider_routing.order`/`.only` plus each `auxiliary.<task>.extra_body.provider`, then
exits — that is why it sets `Type=oneshot` + `RemainAfterExit=yes` instead of a restart
policy (systemd rejects `Restart=` on a oneshot, and a container that stayed alive would
hold the boot chain).

`Entrypoint=/usr/bin/env` is load-bearing: the image's entrypoint is the hermes launcher,
so without the override `Exec=` would arrive as arguments to the agent rather than as
`python3 <script>`. The script itself mounts read-only and never needs an API key, so the
unit deliberately does not mount `deploy/podman/env/hermes-web.env` — that file carries
`OPENROUTER_API_KEY`, and the ranking reads only public endpoints.

`hermes-web` gets `Wants=` + `After=` on it, not `Requires=`. Ordering is what makes the
pin visible to the gateway at start; `Wants` keeps a failed ranking (openrouter
unreachable at boot, or a slug that has no servable ZDR rows) from failing the boot. The
previous `order` simply stays in force, and the log line says why:

```bash
journalctl --user -u hermes-cost-rank.service -n 40
systemctl --user restart hermes-cost-rank.service   # re-rank on demand
```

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
# one time, if hermes-stack.network predates the pinned subnet:
#   systemctl --user stop hermes-caddy hermes-web hermes-tailscale
#   podman network rm hermes-stack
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
- **Changing `hermes-stack.network` needs the network deleted.** The units pin
  `Subnet=10.89.71.0/24` and fixed container addresses; Podman will not update an
  existing network in place. Stop the units, then
  `podman network rm hermes-stack`, reinstall, and start.
- **A container address must be inside the pinned subnet.** `IP=10.89.71.3` on a network
  that still has an auto-assigned subnet fails with "requested IP address ... is not in
  any of the subnets" — the recreate above is the fix.
- **Assume every listener in the sidecar's namespace is on the tailnet** (see
  [Ports](#ports)). `127.0.0.1` does not make a port private there, and the Webapp refuses
  loopback aliases; keep the gateway in its own namespace and grant only `tcp:443`.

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
- **`ERR_NAME_NOT_RESOLVED` on a peer (the name, not the connection, fails)** — MagicDNS
  has no record for that FQDN. Ask the node what name it actually holds:
  `podman exec hermes-tailscale tailscale status --json | grep -E '"DNSName"|"HostName"'`.
  If it answers `hermes-tailscale-1.<tailnet>.ts.net`, the sidecar re-registered as a new
  machine and the old node is still in the admin console: delete the stale machine (or
  rename the live one back) and confirm with `tailscale status` on the phone. On the
  device, check that MagicDNS/"Use Tailscale DNS" is on and no DNS profile overrides it.
  Not `config.yaml` and not Caddy — `public_url` and the certificate only matter once the
  name resolves.
- **The sidecar does not log in after a state loss** — `TS_AUTH_ONCE=true` means it will
  not authenticate again on its own. If `runtime/tailscale-state` was wiped or the node
  was deleted from the tailnet, re-auth once:
  `podman exec hermes-tailscale tailscale login --authkey=<key>` (or stop the unit, empty
  the state dir, and start it). Without that it boots unauthenticated and every peer gets
  `ERR_NAME_NOT_RESOLVED`.
- **`http://<node>:9120` still answers** — the gateway is still sharing the sidecar's
  namespace. `webapp.host` cannot fix that (see [Ports](#ports)): `hermes-web` must run in
  its own namespace (`Network=hermes-stack.network`, no `PartOf=hermes-tailscale`).
  Confirm with `systemctl --user cat hermes-web.service | grep Network=`.
- **502 from Caddy with `webapp.host must be ...` in the log** — the host value was
  rejected and the Webapp turned itself off. Only `127.0.0.1`, `::1`, `localhost`,
  `0.0.0.0`, `::`, or a non-loopback address of this machine are accepted; use `0.0.0.0`.
- **502 from Caddy** — `hermes-web` is not healthy, or it is not at `10.89.71.3`; check
  `podman exec hermes-caddy wget -qO- http://10.89.71.3:9120/`,
  `podman inspect hermes-web --format '{{.NetworkSettings.Networks}}'` and
  `systemctl --user status hermes-web.service`.
- **Webapp unreachable on the tailnet** — confirm the sidecar is up
  (`podman exec hermes-tailscale tailscale status`) and that 443 is listening inside its
  namespace (`podman exec hermes-tailscale ss -ltn`); re-check `TAILSCALE_AUTHKEY` in
  `.env`.
- **401 / model errors from OpenRouter** — `OPENROUTER_API_KEY` is missing or stale in
  `deploy/podman/env/hermes-web.env`; re-run `scripts/render-quadlet-env.sh` and restart
  the unit. The slug in `config.yaml` must match its `provider_routing.models` entry, and
  `scripts/check.sh` verifies both.
