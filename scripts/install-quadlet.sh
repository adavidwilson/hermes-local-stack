#!/usr/bin/env bash
# Install the Quadlet units into the user's systemd search path, render the
# per-service env files, and validate the result with Podman's generator.
#
# Run as the user that will own the rootless containers (never with sudo).
#
# Usage: scripts/install-quadlet.sh [--dry-run] [--start]
#   --dry-run   render + validate only; do not install or reload systemd
#   --start     start hermes-web.service after installing (pulls in deps)
set -euo pipefail
. "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT"

dry_run=false
start=false
while [ $# -gt 0 ]; do
	case "$1" in
		--dry-run) dry_run=true ;;
		--start) start=true ;;
		-h|--help) sed -n '2,10p' "$0"; exit 0 ;;
		*) die "unknown argument: $1" ;;
	esac
	shift
done

# --- Host preflight ------------------------------------------------------
preflight() {
	local version runtime image image_uid linger

	[ "$(id -u)" != 0 ] || die "run as your normal user, not root (rootless units live in the user's systemd session)"
	[ -f .env ] || die ".env not found — run: cp env.example .env && edit it"
	[ -d "$UNITS_DIR" ] || die "deploy/quadlet missing"
	command -v podman >/dev/null 2>&1 || die "podman is not installed"

	version=$(podman --version 2>/dev/null | awk '{print $3}')
	if [ -n "$version" ] && [ "$(printf '%s\n5.4.0\n' "$version" | sort -V | head -n1)" != "5.4.0" ]; then
		warn "podman $version is older than 5.4; Network=<unit>.container ordering is broken before 5.4"
	fi
	ok "podman ${version:-unknown}"

	if ! podman info --format '{{.Host.Security.Rootless}}' >/dev/null 2>&1; then
		warn "podman info failed; rootless mode could not be confirmed"
	elif [ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" = "false" ]; then
		warn "podman reports rootful mode; these units are written for rootless"
	fi

	# runc cannot mount sysfs inside the keep-id user namespace; the unit pins crun.
	command -v crun >/dev/null 2>&1 \
		|| die "crun is not installed. hermes-web pins --runtime=crun because runc cannot mount sysfs inside a keep-id user namespace (e.g. sudo pacman -S crun), then re-run"
	ok "crun available ($(command -v crun))"

	runtime=$(podman info --format '{{.Host.OCIRuntime.Name}}' 2>/dev/null || true)
	case $runtime in
		crun) ok "podman's default OCI runtime is crun" ;;
		'') warn "podman's default OCI runtime could not be read" ;;
		*) warn "podman's default OCI runtime is $runtime; hermes-web overrides it with crun" ;;
	esac

	grep -q "^$(id -un):" /etc/subuid /etc/subgid 2>/dev/null \
		&& ok "subuid/subgid range exists for $(id -un)" \
		|| warn "no /etc/subuid + /etc/subgid entry for $(id -un); rootless userns will fail"

	# keep-id maps the image's hermes account: a tag bump that changes that UID
	# would silently miss the mapping and put files back in the subuid range.
	image=$(sed -n 's/^Image=//p' "$UNITS_DIR/hermes-web.container" | head -n1)
	if [ -n "$image" ] && podman image exists "$image" 2>/dev/null; then
		image_uid=$(podman run --rm --userns=host --entrypoint /usr/bin/id "$image" -u hermes 2>/dev/null || true)
		case $image_uid in
			10000) ok "image hermes UID is 10000 (matches UserNS=keep-id:uid=10000)" ;;
			'') warn "could not read the hermes UID from $image; skipped keep-id mapping check" ;;
			*) die "image hermes UID is $image_uid, but the unit pins keep-id:uid=10000,gid=10000 — update both values in the unit (and docs/quadlet.md), then re-run" ;;
		esac
	else
		warn "image $image not present locally; skipped keep-id mapping check (podman pull it, then re-run)"
	fi

	command -v pasta >/dev/null 2>&1 \
		&& ok "pasta present" \
		|| warn "pasta not found; Podman 6 requires pasta (slirp4netns was removed)"

	if command -v loginctl >/dev/null 2>&1; then
		linger=$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)
		[ "$linger" = "yes" ] \
			&& ok "systemd linger enabled" \
			|| warn "linger is off; run: loginctl enable-linger $(id -un) (otherwise units stop at logout)"
	fi
}

# --- Runtime directories -------------------------------------------------
runtime_dirs() {
	local uid gid path foreign
	uid=$(id -u)
	gid=$(id -g)

	install -d -m 755 runtime/hermes-home
	install -d -m 700 runtime/tailscale-state runtime/caddy-data runtime/hermes-home/home/.ssh

	for path in runtime/hermes-home runtime/tailscale-state runtime/caddy-data; do
		if [ "$(stat -c %u "$path")" != "$uid" ]; then
			die "$path is owned by uid $(stat -c %u "$path"), not $uid. Fix as root: sudo chown -R $uid:$gid $path (subuid files: podman unshare chown -R 0:0 $path)"
		fi
		# Anything not owned by us is a subuid leftover: a container chowned it to
		# UID 10000 without the mapping, which lands as 109999, and hermes cannot
		# read it on the next boot.
		foreign=$(find "$path" ! -user "$uid" -print -quit 2>/dev/null || true)
		if [ -n "$foreign" ]; then
			die "$path contains files not owned by $uid (e.g. $foreign) — subuid leftover. Repair: podman unshare chown -R 0:0 $path"
		fi
	done
	ok "runtime directories are owned by $uid:$gid"
}

# --- Stage + validate ----------------------------------------------------
# Sets STAGE for the install step.
stage_and_validate() {
	local rc=0
	STAGE=$(mktemp -d "${TMPDIR:-/tmp}/hermes-quadlet.XXXXXX")
	trap 'rm -rf "$STAGE"' EXIT
	stage_units "$STAGE"

	validate_units "$STAGE" 2>/dev/null || rc=$?
	case $rc in
		0)
			ok "podman-system-generator accepted the units"
			assert_generated "$STAGE/generated.txt" warn
			;;
		1)
			sed -n '1,20p' "$STAGE/generated.err" >&2
			die "podman-system-generator rejected the units (see above)"
			;;
		*) warn "podman-system-generator not found; skipped generator validation" ;;
	esac
}

# --- Install -------------------------------------------------------------
install_units() {
	local unit_dir=$1 src
	install -d -m 755 "$unit_dir"
	for src in "$STAGE"/*.container "$STAGE"/*.network; do
		[ -f "$src" ] || continue
		install -m 644 "$src" "$unit_dir/$(basename "$src")"
	done
	ok "installed units to $unit_dir"
}

# Optional extra workspace mount, as a drop-in so the base unit stays static.
extra_workspace_dropin() {
	local unit_dir=$1 dropin_dir=$1/hermes-web.container.d extra extra_path
	extra=$(sed -n 's/^[[:space:]]*\(export[[:space:]]*\)\{0,1\}HERMES_EXTRA_WORKSPACE[[:space:]]*=[[:space:]]*//p' .env | tail -n1)
	case $extra in
		\"*) extra=${extra#\"}; extra=${extra%\"} ;;
		\'*) extra=${extra#\'}; extra=${extra%\'} ;;
	esac
	if [ -z "$extra" ]; then
		rm -f "$dropin_dir/10-extra-workspace.conf"
		rmdir "$dropin_dir" 2>/dev/null || true
		return 0
	fi
	case $extra in
		/*) extra_path=$extra ;;
		*) extra_path=$REPO_ROOT/$extra ;;
	esac
	extra_path=$(realpath -m "$extra_path")
	[ -d "$extra_path" ] || warn "HERMES_EXTRA_WORKSPACE=$extra does not exist; Podman will create it"
	install -d -m 755 "$dropin_dir"
	{
		printf '# Generated by scripts/install-quadlet.sh\n'
		printf '[Container]\n'
		printf 'Volume=%s:/opt/data/workspace/projects/Organize\n' "$extra_path"
	} >"$dropin_dir/10-extra-workspace.conf"
	ok "extra workspace mounted from $extra_path"
}

reload_systemd() {
	if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
		systemctl --user daemon-reload
		ok "systemctl --user daemon-reload"
		systemctl --user cat hermes-web.service >/dev/null 2>&1 \
			&& ok "generated hermes-web.service is visible" \
			|| warn "hermes-web.service not visible yet; check: systemctl --user daemon-reload"
	else
		warn "systemd user manager unavailable here; run 'systemctl --user daemon-reload' on the host"
	fi
}

# --- Main ----------------------------------------------------------------
preflight
runtime_dirs
bash "$REPO_ROOT/scripts/render-quadlet-env.sh"
stage_and_validate

if $dry_run; then
	printf '\nDry run complete: units rendered and checked (staging dir removed).\n'
	exit 0
fi

unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd"
install_units "$unit_dir"
extra_workspace_dropin "$unit_dir"
reload_systemd

if podman ps --format '{{.Names}}' 2>/dev/null | grep -qE '^(hermes-web|hermes-tailscale|hermes-caddy)$'; then
	warn "containers with these names are already running; restart the units to pick up new definitions"
fi

cat <<EOF

Installed. Next:
  systemctl --user start hermes-caddy.service      # pulls in web + tailscale
  systemctl --user status hermes-caddy.service hermes-web.service hermes-tailscale.service
  journalctl --user -u hermes-caddy.service -n 50

hermes-caddy does not start until hermes-web is healthy, which does not start
until tailscale is healthy (Notify=healthy).
EOF

if $start; then
	systemctl --user start hermes-caddy.service
	ok "started hermes-caddy.service"
fi
