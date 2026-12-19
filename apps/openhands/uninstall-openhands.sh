#!/bin/sh
set -eu

# Removes one installed release: its install record and its image, when no other
# installed release uses the same image. The state volume and the projects
# directory hold the user's settings, conversations and code, and are shared by
# every release, so they are never removed here; the README says how to remove
# them by hand. Docker stays too: other things on the machine may use it.

usage() {
	cat <<'USAGE'
Usage: uninstall-openhands.sh [--version=VERSION] [--install-root=DIR]

Removes one Agent Canvas release that install-openhands.sh installed. Keeps the
openhands-state volume, the projects directory and Docker itself. Run as root.

  --version=VERSION   release to remove (default: the one installed with no
                      version)
  --install-root=DIR  directory install records are kept under
                      (default: /opt/openhands)
  --help              show this help
USAGE
}

note() {
	echo "openhands uninstall: $*"
}

fail() {
	echo "openhands uninstall: $*" >&2
	exit 1
}

usage_error() {
	echo "openhands uninstall: $*" >&2
	usage >&2
	exit 2
}

version=
root=/opt/openhands
for arg; do
	case $arg in
	--version=*) version=${arg#--version=} ;;
	--install-root=*) root=${arg#--install-root=} ;;
	--help) usage; exit 0 ;;
	*) usage_error "unknown argument $arg" ;;
	esac
done
[ -n "$root" ] || usage_error "--install-root must not be empty"

if [ -n "$version" ]; then
	printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
		fail "invalid version: $version"
	label=$version
else
	label=default
fi

prefix="$root/$label"
if [ ! -d "$prefix" ]; then
	note "no install to remove dir=$prefix"
	rmdir "$root" 2>/dev/null || true
	exit 0
fi

image=$(head -n 1 "$prefix/image" 2>/dev/null || true)
rm -rf "$prefix" || fail "could not remove $prefix"
note "removed $prefix"

# The same image may be recorded by another install: the default install and a
# pinned one of the same release. It stays while any record still names it.
if [ -n "$image" ] && command -v docker >/dev/null 2>&1; then
	shared=0
	for record in "$root"/*/image; do
		[ -r "$record" ] || continue
		if [ "$(head -n 1 "$record")" = "$image" ]; then
			shared=1
		fi
	done
	if [ "$shared" -eq 1 ]; then
		note "kept image $image: another installed release uses it"
	elif ! docker image inspect "$image" >/dev/null 2>&1; then
		note "image already gone image=$image"
	else
		# Removes the tags of that one image and its layers. Not forced: an image a
		# container still uses is left, with a message, rather than pulled from
		# under it.
		tags=$(docker image inspect --format '{{range .RepoTags}}{{println .}}{{end}}' "$image" |
			grep '^ghcr.io/openhands/agent-canvas:' || true)
		# Judged by whether the image is still there, not by the exit status:
		# removing the last tag deletes the image, and docker then fails on the
		# digest reference that went with it.
		# shellcheck disable=SC2086 # one tag per word, none contains a space
		docker image rm $tags "$image" >/dev/null 2>&1 || true
		if docker image inspect "$image" >/dev/null 2>&1; then
			note "kept image $image: a container may still use it; remove it later with: docker image rm $image"
		else
			note "removed image $image"
		fi
	fi
fi

rmdir "$root" 2>/dev/null || true
if [ ! -d "$root" ]; then
	note "no release left installed; kept the openhands-state volume and the projects directory (see the README to remove them)"
fi
