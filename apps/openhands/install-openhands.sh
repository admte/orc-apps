#!/bin/sh
set -eu

# Installs one release of OpenHands Agent Canvas: makes sure Docker is there,
# pulls the release's image and records the exact digest it pulled, so that
# start-openhands.sh runs that image and nothing a moved tag points at later.

usage() {
	cat <<'USAGE'
Usage: install-openhands.sh [--version=VERSION] [--install-root=DIR]
                            [--projects-dir=DIR]

Installs one release of OpenHands Agent Canvas as a Docker image, installing the
Docker engine first when the machine has none. Run as root.

  --version=VERSION    Agent Canvas release, e.g. 1.57.0 (default: the latest
                       stable release)
  --install-root=DIR   directory install records are kept under
                       (default: /opt/openhands)
  --projects-dir=DIR   directory on this machine mounted as /projects
                       (default: /var/lib/openhands/projects)
  --help               show this help
USAGE
}

note() {
	echo "openhands install: $*"
}

fail() {
	echo "openhands install: $*" >&2
	exit 1
}

usage_error() {
	echo "openhands install: $*" >&2
	usage >&2
	exit 2
}

version=
root=/opt/openhands
projects=/var/lib/openhands/projects
for arg; do
	case $arg in
	--version=*) version=${arg#--version=} ;;
	--install-root=*) root=${arg#--install-root=} ;;
	--projects-dir=*) projects=${arg#--projects-dir=} ;;
	--help) usage; exit 0 ;;
	*) usage_error "unknown argument $arg" ;;
	esac
done
[ -n "$root" ] || usage_error "--install-root must not be empty"
case "$projects" in
/*) : ;;
*) usage_error "--projects-dir must be an absolute path, not '$projects'" ;;
esac

# Validated before it reaches a path or an image reference. Empty is the
# catalog's default version: the latest stable release, resolved below.
if [ -n "$version" ]; then
	printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
		fail "invalid version: $version"
fi

[ "$(id -u)" -eq 0 ] || fail "must run as root"

image_repo=ghcr.io/openhands/agent-canvas
# The uid the image runs as. The projects directory must be writable by it.
image_uid=10001
volume=openhands-state

# Docker, the same way the docker app installs it, so this app works on its own
# in a pool. install-docker.sh does nothing when docker is already installed.
here=$(dirname -- "$0")
if ! command -v docker >/dev/null 2>&1; then
	note "docker is not installed; installing the Docker engine"
	sh "$here/install-docker.sh" || fail "could not install docker"
fi

# Installed but not running is a machine problem this app should not paper over
# by restarting someone else's daemon, but the daemon may still be coming up.
i=0
until docker info >/dev/null 2>&1; do
	i=$((i + 1))
	[ "$i" -lt 30 ] || fail "the docker daemon is not answering; check 'systemctl status docker'"
	sleep 2
done

command -v curl >/dev/null 2>&1 || fail "curl is required"

# The latest stable release, read from the redirect of github.com's releases/latest
# page rather than the API, which allows sixty anonymous calls an hour per address.
# Releases are tagged vX.Y.Z; the image tag is X.Y.Z.
if [ -z "$version" ]; then
	if latest=$(curl -fsS -o /dev/null -w '%{redirect_url}' --max-time 60 \
		https://github.com/OpenHands/OpenHands/releases/latest); then :; else latest=; fi
	tag=${latest##*/}
	version=${tag#v}
	printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
		fail "could not determine the latest release from github.com/OpenHands/OpenHands redirect=$latest"
	label=default
	note "no version given; the latest stable release is $version"
else
	label=$version
fi

prefix="$root/$label"
ref="$image_repo:$version"

# Pulled by tag, then pinned by digest: ghcr serves the image content-addressed,
# and start runs the digest recorded here, so a tag moved upstream later cannot
# change what this install runs. Upstream publishes no signature or checksum for
# the image to check it against beyond that.
note "pulling $ref — about 1.8 GB to download and 7 GB on disk"
# Three attempts: a reset connection or a DNS hiccup should not fail a pool, and
# a later attempt keeps the layers an earlier one finished.
attempt=1
until docker pull -q "$ref" >/dev/null; do
	[ "$attempt" -lt 3 ] || fail "could not pull $ref after $attempt attempts"
	note "pull failed attempt=$attempt; retrying"
	attempt=$((attempt + 1))
	sleep 10
done
digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" |
	grep -m1 "^$image_repo@sha256:" || true)
[ -n "$digest" ] || fail "no registry digest recorded for $ref"

mkdir -p "$prefix"
printf '%s\n' "$digest" >"$prefix/image.tmp"
printf '%s\n' "$version" >"$prefix/version.tmp"
mv -f "$prefix/image.tmp" "$prefix/image"
mv -f "$prefix/version.tmp" "$prefix/version"

# State (settings, secrets, conversations, the session key) lives in a named
# volume and projects in a directory on the machine. Both are shared by every
# installed version, so a version change keeps them; uninstall leaves them too.
docker volume inspect "$volume" >/dev/null 2>&1 ||
	docker volume create "$volume" >/dev/null || fail "could not create volume $volume"
if [ ! -d "$projects" ]; then
	mkdir -p "$projects"
	chown "$image_uid" "$projects"
	chmod 0750 "$projects"
	note "created the projects directory $projects (owned by uid $image_uid, the image's user)"
fi

note "installed Agent Canvas $version image=$digest"
