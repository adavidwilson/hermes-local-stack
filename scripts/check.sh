#!/usr/bin/env bash
# Static invariants for this stack. No test framework, no dependencies beyond bash,
# grep and coreutils. Each check encodes something that has actually broken here, or
# a design decision that must not silently come back.
#
# Usage: bash scripts/check.sh
set -uo pipefail

. "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT"

fail=0
# lib.sh's bad() only prints; here it also records the failure for the exit status.
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }

config=$REPO_ROOT/runtime/hermes-home/config.yaml
section() { awk -v key="$1:" '$0 ~ "^"key"$"{f=1;next} /^[^[:space:]#]/{f=0} f' "$config"; }

# --- Units ---------------------------------------------------------------
for f in hermes-stack.network hermes-tailscale.container hermes-web.container hermes-caddy.container hermes-cost-rank.container; do
	[ -f "$UNITS_DIR/$f" ] && ok "$f present" || bad "missing deploy/quadlet/$f"
done

# Every reference must resolve: the generator aborts with "unable to translate
# dependency" otherwise.
missing=0
while IFS= read -r ref; do
	[ -f "$UNITS_DIR/$ref" ] || { bad "unit references missing $ref"; missing=1; }
done < <(grep -hoE '[A-Za-z0-9_.-]+\.(container|network)' "$UNITS_DIR"/*.container | sort -u)
[ "$missing" = 0 ] && ok "every referenced container/network unit exists"

# Every container unit must be bootable, named, and use a fully qualified image.
for f in "$UNITS_DIR"/*.container; do
	name=$(basename "$f")
	grep -q '^ContainerName=' "$f" || bad "$name has no ContainerName="
	if grep -q '^\[Install\]' "$f" && grep -q '^WantedBy=default.target' "$f"; then
		ok "$name installs into default.target"
	else
		bad "$name has no [Install] WantedBy=default.target (will not start at boot)"
	fi
	image=$(sed -n 's/^Image=//p' "$f")
	case $image in
		*/*:*) ok "$name image is fully qualified" ;;
		*) bad "$name image '$image' is not registry/repo:tag" ;;
	esac
done

# --- Rootless ownership contract -----------------------------------------
assert_line hermes-web.container 'UserNS=keep-id:uid=10000,gid=10000' \
	'bare keep-id maps host UID to container 1000 and leaves hermes (10000) in the subuid range (files become 109999)'
assert_line hermes-web.container 'User=0' \
	'the image s6 bootstrap guard rejects --user 1000'
assert_line hermes-web.container 'GlobalArgs=--runtime=crun' \
	'runc cannot mount sysfs inside a keep-id userns (error mounting "sysfs": operation not permitted)'
assert_line hermes-web.container 'Network=hermes-stack.network' \
	'the gateway must have its own namespace on the private stack network'
# Sharing the sidecar's namespace is what made 9120 a tailnet port: userspace
# netstack dials the node's own services on a peer's behalf, so a bind there is
# reachable from the tailnet whatever address it names.
if grep -qx 'Network=hermes-tailscale.container' "$UNITS_DIR/hermes-web.container"; then
	bad "hermes-web.container shares the tailscale netns; 9120 would be reachable from the tailnet"
else
	ok "hermes-web has its own network namespace (9120 is not a tailnet port)"
fi
assert_line hermes-tailscale.container 'Network=hermes-stack.network' \
	'the sidecar must join the stack network'
# Caddy must live in the sidecar's namespace: 443 is only ever bound on the
# tailnet IP, never on the host or LAN.
assert_line hermes-caddy.container 'Network=hermes-tailscale.container' \
	'the TLS gateway must share the tailscale network namespace'
assert_line hermes-caddy.container 'Volume=@REPO@/runtime/caddy-data:/data' \
	'the local CA root lives in /data; without it every client re-trusts a new root'
grep -qx 'NetworkName=hermes-stack' "$UNITS_DIR/hermes-stack.network" \
	&& ok 'network name is hermes-stack' \
	|| warn 'hermes-stack.network does not set NetworkName=hermes-stack'

# Notify=healthy is what makes After= wait for readiness.
for f in hermes-tailscale.container hermes-web.container; do
	assert_line "$f" 'Notify=healthy' 'After= will not wait for healthy'
done

# --- Boot-time cost ranking ----------------------------------------------
# The ranker must finish before the gateway reads config.yaml, must not keep a
# container alive after it writes the pin, and must stay keyless.
assert_line hermes-cost-rank.container 'Type=oneshot' \
	'a long-running container would leave podman waiting and the boot chain stuck'
assert_line hermes-cost-rank.container 'RemainAfterExit=yes' \
	'without it the unit reads inactive (dead) after writing the pin'
assert_line hermes-web.container 'After=hermes-cost-rank.container' \
	'the gateway would read config.yaml before the pin is rewritten'
grep -qxF 'Wants=hermes-cost-rank.container' "$UNITS_DIR/hermes-web.container" \
	&& ok 'ranking failure does not block the gateway (Wants, not Requires)' \
	|| bad 'hermes-web must Want (not Require) the ranking unit'
assert_line hermes-cost-rank.container 'Volume=@REPO@/runtime/hermes-home:/opt/data' \
	'state.db is read and config.yaml is written through this mount'
if grep -q 'hermes-web.env' "$UNITS_DIR/hermes-cost-rank.container"; then
	bad 'the ranker mounts hermes-web.env; it is keyless by design and needs no API key'
else
	ok 'the ranker carries no API key'
fi

# --- TLS front -----------------------------------------------------------
# hermes-caddy terminates TLS inside the sidecar's namespace and proxies over the
# private stack bridge to the gateway's fixed address. The gateway is *not* in
# that namespace, so its 9120 cannot be reached the way a peer reaches 443.
webapp_host=$(section webapp | sed -n 's/^[[:space:]]*host:[[:space:]]*//p' | head -n 1 | tr -d '"')
webapp_port=$(section webapp | sed -n 's/^[[:space:]]*port:[[:space:]]*//p' | head -n 1 | tr -d '"')
# webapp.host accepts only 127.0.0.1/::1/localhost, 0.0.0.0/::, or one non-loopback
# address of this machine (gateway/webapp_listener.py: _local_only, _is_wildcard,
# _specific_address). Anything else disables the Webapp entirely and Caddy answers
# 502 — that is how 127.0.0.2 failed. The wildcard is correct here because the
# gateway has its own namespace; 127.0.0.1 would also be unreachable by Caddy and
# would skip the sign-in gate.
case $webapp_host in
	0.0.0.0 | '::')
		ok "webapp.host is the wildcard: sign-in gate on, bounded to the private stack network" ;;
	127.0.0.1 | '::1' | localhost)
		bad "webapp.host $webapp_host is local-only for the Webapp (no sign-in gate) and still reachable from the tailnet; use 0.0.0.0" ;;
	127.*)
		bad "webapp.host $webapp_host is not a valid bind — the Webapp turns itself off and Caddy returns 502" ;;
	*)
		ok "webapp.host $webapp_host is a specific address (auth on, not a netstack rewrite target)" ;;
esac

# The Caddyfile must proxy to the gateway's fixed address on the stack network,
# and the gateway must trust exactly that address as its proxy.
gateway_ip=$(sed -n 's/^IP=//p' "$UNITS_DIR/hermes-web.container" | head -n1)
proxy_ip=$(sed -n 's/^IP=//p' "$UNITS_DIR/hermes-tailscale.container" | head -n1)
proxy_target=$(sed -n 's/^[[:space:]]*reverse_proxy[[:space:]]*\([^ {]*\).*/\1/p' "$REPO_ROOT/deploy/caddy/Caddyfile" | head -n1)
if [ -z "$proxy_target" ]; then
	bad "deploy/caddy/Caddyfile has no reverse_proxy target"
elif [ "$proxy_target" = "${gateway_ip}:${webapp_port}" ]; then
	ok "Caddyfile proxies to the gateway (${proxy_target})"
else
	bad "Caddyfile proxies to ${proxy_target} but hermes-web is IP=${gateway_ip:-unset} port ${webapp_port}"
fi

if [ -n "$proxy_ip" ] && section dashboard | grep -q "[\"']\\?${proxy_ip}[\"']\\?"; then
	ok "dashboard.trusted_proxies includes the Caddy source address ($proxy_ip)"
else
	bad "dashboard.trusted_proxies does not include ${proxy_ip:-the proxy IP}; Caddy's X-Forwarded-Proto would be ignored"
fi

public_url=$(section webapp | sed -n 's/^[[:space:]]*public_url:[[:space:]]*//p' | head -n 1 | tr -d '"')
case $public_url in
	https://*) ok "webapp.public_url is https" ;;
	'') bad "webapp.public_url is unset; sign-in callbacks and the Host guard are built from it" ;;
	*) bad "webapp.public_url '${public_url}' is not https:// — browser features need a secure context" ;;
esac
case $public_url in
	*CHANGE_ME*) warn "webapp.public_url still holds the CHANGE_ME placeholder" ;;
esac

public_host=${public_url#https://}
public_host=${public_host%%/*}
public_host=${public_host%:*}

# A mismatch here is not a cosmetic problem: Caddy would serve a name the
# Webapp's Host/Origin guard rejects, and sign-in would fail.
if [ -f .env ]; then
	env_host=$(sed -n 's/^[[:space:]]*\(export[[:space:]]*\)\{0,1\}HERMES_PUBLIC_HOST[[:space:]]*=[[:space:]]*//p' .env | tail -n 1)
	env_host=$(strip_quotes "$env_host")
	if [ -z "$env_host" ]; then
		bad "HERMES_PUBLIC_HOST is missing from .env — the Caddy site address has no value"
	elif [ -n "$public_host" ] && [ "$env_host" != "$public_host" ]; then
		bad "HERMES_PUBLIC_HOST ($env_host) and webapp.public_url ($public_host) disagree; Caddy would serve a name the Webapp rejects"
	else
		ok "Caddy site address matches webapp.public_url"
	fi
else
	skip "no .env — Caddy site address not cross-checked against webapp.public_url"
fi

if grep -qE '^[[:space:]]*tls internal[[:space:]]*$' "$REPO_ROOT/deploy/caddy/Caddyfile" 2>/dev/null; then
	ok "Caddyfile uses the local CA (tls internal)"
else
	bad "deploy/caddy/Caddyfile does not use 'tls internal' — a public CA would need ACME and a real domain"
fi

# Secrets stay out of the units.
if grep -qE '^(Environment=)?(TAILSCALE_AUTHKEY|OPENROUTER_API_KEY|HERMES_DASHBOARD_BASIC_AUTH_PASSWORD)=' "$UNITS_DIR"/*.container; then
	bad "a secret is set directly in a unit file; use deploy/podman/env/*.env"
else
	ok "no secrets in unit files"
fi

# --- Removed capabilities must stay removed ------------------------------
if [ -e compose.yaml ] || [ -e compose.podman.yaml ]; then
	bad "a compose file is back; the stack is Quadlet-only"
else
	ok "no compose files"
fi

if grep -rqiE '(docker|podman) compose|compose (up|down|ps|logs|pull|config)|compose\.ya?ml' --exclude=check.sh README.md docs/ scripts/ deploy/ 2>/dev/null; then
	bad "a compose command or file reference remains under README.md, docs/, scripts/ or deploy/"
else
	ok "no compose commands or file references in docs, scripts or units"
fi

if [ -e runtime/models ] || [ -e "$UNITS_DIR/hermes-inference.container" ]; then
	bad "local inference artifacts are back (runtime/models or hermes-inference.container)"
else
	ok "no local inference artifacts"
fi

if grep -qiE 'llama|/dev/dri|models\.ini|server-vulkan' --exclude=check.sh README.md docs/*.md scripts/*.sh deploy/quadlet/* env.example 2>/dev/null; then
	bad "a local-inference reference remains (llama, /dev/dri, models.ini, server-vulkan)"
else
	ok "no local-inference references in docs, scripts, units or env.example"
fi

# --- Model provider ------------------------------------------------------
default_model=$(section model | sed -n 's/^[[:space:]]*default:[[:space:]]*//p' | head -n 1 | tr -d '"')
provider=$(section model | sed -n 's/^[[:space:]]*provider:[[:space:]]*//p' | head -n 1 | tr -d '"')
if [ "$provider" = "openrouter" ]; then
	ok "model.provider is openrouter"
else
	bad "model.provider is '${provider:-unset}'; the stack runs on OpenRouter only"
fi

case "$default_model" in
	*/*) ok "model.default ${default_model} is an OpenRouter slug" ;;
	*) bad "model.default '${default_model}' is not a provider/model slug" ;;
esac

# Routing is keyed by the exact slug, so a mismatch silently disables it.
if grep -qx "    ${default_model}:" "$config"; then
	ok "provider_routing.models has an entry for ${default_model}"
else
	warn "provider_routing.models has no entry for ${default_model}"
fi

# A local provider would show up as its own `providers:` block or a llama.cpp
# server. `model.base_url` is expected and correct for OpenRouter, so only a
# base_url that points somewhere else is a failure.
base_url=$(section model | sed -n 's/^[[:space:]]*base_url:[[:space:]]*//p' | head -n 1 | tr -d '"')
if grep -qE '^(providers:|[[:space:]]+(llama-cpp|server-vulkan):)' "$config"; then
	bad "config.yaml still defines a local/self-hosted provider"
elif [ -n "$base_url" ] && [ "$base_url" != "https://openrouter.ai/api/v1" ]; then
	bad "model.base_url is ${base_url}, not the OpenRouter endpoint"
else
	ok "config.yaml defines no local provider"
fi

# --- Keys and env --------------------------------------------------------
missing=0
while IFS= read -r key; do
	grep -q "^${key}=" env.example || { bad "key_env ${key} missing from env.example"; missing=1; }
done < <(sed -n 's/^[[:space:]]*key_env:[[:space:]]*//p' "$config" | tr -d '"' | sort -u)
[ "$missing" = 0 ] && ok "provider key_env values are documented in env.example"

grep -q '^OPENROUTER_API_KEY=' env.example \
	&& ok "env.example documents OPENROUTER_API_KEY" \
	|| bad "env.example does not document OPENROUTER_API_KEY"
grep -q 'OPENROUTER_API_KEY' scripts/render-quadlet-env.sh \
	&& ok "env renderer passes OPENROUTER_API_KEY to hermes-web" \
	|| bad "env renderer never writes OPENROUTER_API_KEY"

# --- Docs and scripts ----------------------------------------------------
missing=0
while IFS= read -r path; do
	[ -f "$path" ] || { bad "docs reference missing ${path}"; missing=1; }
done < <(grep -ho 'scripts/[A-Za-z0-9_.-]*\.sh' README.md docs/*.md | sort -u)
[ "$missing" = 0 ] && ok "every script referenced by README/docs exists"

# Bind-mount sources must exist before the units start.
for src in runtime/hermes-home runtime/tailscale-state runtime/caddy-data runtime/hermes-home/home/.ssh; do
	[ -e "$src" ] || warn "bind source ${src} missing — run: bash scripts/install-quadlet.sh"
done

# The volume must be owned by the host user: a subuid owner (100000..165535 for
# /etc/subuid "user:100000:65536") means an unmapped UID chowned it and hermes can
# no longer read its own state.
if [ -d runtime/hermes-home ]; then
	foreign=$(find runtime/hermes-home ! -user "$(id -u)" -print -quit 2>/dev/null || true)
	if [ -n "$foreign" ]; then
		bad "runtime/hermes-home has non-user-owned files (e.g. $foreign) — subuid leftover; repair: podman unshare chown -R 0:0 runtime/hermes-home"
	else
		ok "runtime/hermes-home is owned by the host user"
	fi
fi

# Env files are generated and git-ignored: absence is fine on a clean checkout, but
# a present .env means they should be rendered.
if [ -f .env ]; then
	for envf in deploy/podman/env/tailscale.env deploy/podman/env/caddy.env deploy/podman/env/hermes-web.env; do
		[ -f "$envf" ] && ok "$envf rendered" || warn "$envf missing — run: bash scripts/render-quadlet-env.sh"
	done
	if [ -f deploy/podman/env/hermes-web.env ]; then
		# podman --env-file takes values literally, so quotes reach the container.
		if grep -qE '^[A-Za-z_][A-Za-z0-9_]*="' deploy/podman/env/*.env; then
			bad "an env file quotes a value; podman --env-file keeps the quotes literally"
		else
			ok "env files are unquoted (podman --env-file format)"
		fi
		grep -q '^HERMES_UID=' deploy/podman/env/hermes-web.env \
			&& bad "hermes-web.env sets HERMES_UID — the image would usermod hermes off the keep-id mapping" \
			|| ok "hermes-web.env does not set HERMES_UID"
		grep -q '^OPENROUTER_API_KEY=' deploy/podman/env/hermes-web.env \
			&& ok "hermes-web.env carries OPENROUTER_API_KEY" \
			|| bad "hermes-web.env lacks OPENROUTER_API_KEY"
	fi
else
	skip "no .env — env files not checked (copy env.example first)"
fi

# --- Generator validation (optional) -------------------------------------
stage=$(mktemp -d "${TMPDIR:-/tmp}/hermes-quadlet-check.XXXXXX")
trap 'rm -rf "$stage"' EXIT
stage_units "$stage"

rc=0
validate_units "$stage" || rc=$?
case $rc in
	0)
		ok "generator accepted the units"
		assert_generated "$stage/generated.txt" bad
		;;
	1)
		bad "generator rejected the units"
		sed -n '1,10p' "$stage/generated.err"
		;;
	*) skip "podman-system-generator unavailable — units not generated" ;;
esac

exit "$fail"
