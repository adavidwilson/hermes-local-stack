#!/usr/bin/env bash
# Shared helpers for this repo's scripts. Sourced, never executed.
#
#   . "$(dirname "$0")/lib.sh"
#
# Holds the pieces both check.sh and install-quadlet.sh need — generator lookup,
# unit staging, and the assertions on the generated units — so a rule is stated
# once and cannot drift between validation and install.
# shellcheck shell=bash

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UNITS_DIR=$REPO_ROOT/deploy/quadlet
ENV_DIR=$REPO_ROOT/deploy/podman/env

ok()   { printf '  ok    %s\n' "$1"; }
warn() { printf '  warn  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; }
skip() { printf '  skip  %s\n' "$1"; }
die()  { printf '%s: %s\n' "${0##*/}" "$*" >&2; exit 1; }

# Strip one layer of matching single or double quotes. Values pulled out of .env
# with sed keep their quotes; render-quadlet-env.sh sources the file instead, so
# it never needs this. Like the inline code this replaced, a value that opens with
# a quote but does not close with one loses a character — .env values are quoted
# in pairs.
strip_quotes() {
	local v=$1
	case $v in
		\"*) v=${v#\"}; v=${v%\"} ;;
		\'*) v=${v#\'}; v=${v%\'} ;;
	esac
	printf '%s' "$v"
}

# Podman's systemd generator, wherever the distro puts it.
generator_bin() {
	local c
	for c in "$(command -v podman-system-generator 2>/dev/null || true)" \
		/usr/lib/systemd/system-generators/podman-system-generator \
		/usr/libexec/systemd/system-generators/podman-system-generator; do
		[ -n "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return 0; }
	done
	return 1
}

# Copy the units into DIR with @REPO@ substituted. Untranslated paths abort the
# install, so a leftover placeholder is a hard error.
stage_units() {
	local dir=$1 src escaped
	escaped=${REPO_ROOT//|/\\|}
	for src in "$UNITS_DIR"/*; do
		[ -f "$src" ] || continue
		sed "s|@REPO@|$escaped|g" "$src" >"$dir/$(basename "$src")"
	done
	if grep -q '@REPO@' "$dir"/* 2>/dev/null; then
		die "@REPO@ left unsubstituted in a staged unit"
	fi
}

# Run the generator over a staged dir. Returns 0 accepted, 1 rejected, 2 when no
# generator is available. Output lands in DIR/generated.txt, errors in
# DIR/generated.err.
validate_units() {
	local dir=$1 gen
	gen=$(generator_bin) || return 2
	QUADLET_UNIT_DIRS=$dir "$gen" --user --dryrun >"$dir/generated.txt" 2>"$dir/generated.err" || return 1
	return 0
}

# Assert the generated command carries the keep-id pair and --user 0.
# LEVEL is "bad" for checks, "warn" for a dry-run install.
assert_generated() {
	local out=$1 level=${2:-bad}
	if grep -qE -- '--userns(=| )keep-id:uid=10000,gid=10000' "$out"; then
		ok "generated command maps the host user onto container UID 10000"
	else
		"$level" "generated command lacks --userns keep-id:uid=10000,gid=10000"
	fi
	if grep -qE -- '--user(=| )0' "$out"; then
		ok "generated command has --user 0"
	else
		"$level" "generated command lacks --user 0"
	fi
}

# Assert a literal line exists in a unit file.
# assert_line <unit-file> <line> <why it matters>
assert_line() {
	if grep -qxF -- "$2" "$UNITS_DIR/$1" 2>/dev/null; then
		ok "$1: $2"
	else
		bad "$1 missing '$2' — $3"
	fi
}
