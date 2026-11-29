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
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }

config=$REPO_ROOT/runtime/hermes-home/config.yaml
section() { awk -v key="$1:" '$0 ~ "^"key"$"{f=1;next} /^[^[:space:]#]/{f=0} f' "$config"; }

# --- Units ---------------------------------------------------------------
for f in hermes-stack.network hermes-tailscale.container hermes-web.container; do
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
assert_line hermes-web.container 'Network=hermes-tailscale.container' \
	'the gateway must share the tailscale network namespace'
assert_line hermes-tailscale.container 'Network=hermes-stack.network' \
	'the sidecar must join the stack network'
grep -qx 'NetworkName=hermes-stack' "$UNITS_DIR/hermes-stack.network" \
	&& ok 'network name is hermes-stack' \
	|| warn 'hermes-stack.network does not set NetworkName=hermes-stack'

# Notify=healthy is what makes After= wait for readiness.
for f in hermes-tailscale.container hermes-web.container; do
	assert_line "$f" 'Notify=healthy' 'After= will not wait for healthy'
done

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

if grep -qE '^(providers:|[[:space:]]+llama-cpp:|[[:space:]]+base_url:)' "$config"; then
	bad "config.yaml still defines a local/self-hosted provider"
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
for src in runtime/hermes-home runtime/tailscale-state runtime/hermes-home/home/.ssh; do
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
	for envf in deploy/podman/env/tailscale.env deploy/podman/env/hermes-web.env; do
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
