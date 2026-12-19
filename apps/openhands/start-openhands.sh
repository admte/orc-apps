#!/bin/sh
set -eu

# Runs Agent Canvas in the foreground as one container, so the service this
# script is the command of supervises it: a container that exits takes the
# service with it, and the service's restart policy brings it back.

usage() {
	cat <<'USAGE'
Usage: start-openhands.sh [--version=VERSION] [--port=PORT] [--install-root=DIR]
                          [--projects-dir=DIR]

Runs the Agent Canvas image that install-openhands.sh pulled, in the
foreground, with its web UI published on PORT. Run as root, after install.

  --version=VERSION   installed release to run (default: the one installed
                      with no version)
  --port=PORT         host port the web UI is published on (default: 3000)
  --install-root=DIR  directory install records are kept under
                      (default: /opt/openhands)
  --projects-dir=DIR  directory on this machine mounted as /projects
                      (default: /var/lib/openhands/projects)
  --help              show this help
USAGE
}

note() {
	echo "openhands start: $*"
}

fail() {
	echo "openhands start: $*" >&2
	exit 1
}

usage_error() {
	echo "openhands start: $*" >&2
	usage >&2
	exit 2
}

version=
port=3000
root=/opt/openhands
projects=/var/lib/openhands/projects
for arg; do
	case $arg in
	--version=*) version=${arg#--version=} ;;
	--port=*) port=${arg#--port=} ;;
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
case "$port" in
'' | *[!0-9]*) usage_error "--port must be a port number, not '$port'" ;;
esac
[ "$port" -ge 1 ] && [ "$port" -le 65535 ] || usage_error "--port is out of range: $port"

if [ -n "$version" ]; then
	printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
		fail "invalid version: $version"
	label=$version
else
	label=default
fi

name=openhands
volume=openhands-state
prefix="$root/$label"
[ -r "$prefix/image" ] || fail "no install found; install must run first path=$prefix/image"
image=$(head -n 1 "$prefix/image")
[ -n "$image" ] || fail "empty install record path=$prefix/image"
running_version=$(head -n 1 "$prefix/version" 2>/dev/null || echo "$label")

command -v docker >/dev/null 2>&1 || fail "docker is required; install must run first"

# After a reboot this can run before the docker daemon is up. Bounded, and loud
# when it gives up.
i=0
until docker info >/dev/null 2>&1; do
	i=$((i + 1))
	[ "$i" -lt 60 ] || fail "the docker daemon is not answering; check 'systemctl status docker'"
	sleep 2
done

# A container left over from a run that was killed rather than stopped would hold
# the name and the port. Remove it only when it is ours, by its label.
if docker container inspect "$name" >/dev/null 2>&1; then
	owner=$(docker container inspect --format '{{index .Config.Labels "org.orc8r.app"}}' "$name" 2>/dev/null || true)
	[ "$owner" = openhands ] ||
		fail "a container named $name exists and was not started by this app; remove or rename it"
	note "removing a leftover container from an earlier run"
	docker rm -f "$name" >/dev/null || fail "could not remove the leftover container $name"
fi

[ -d "$projects" ] || fail "projects directory missing; install must run first path=$projects"

note "starting Agent Canvas $running_version on port $port image=$image"
note "the UI is at http://<this machine>:$port/canvas and asks for the session key; see the app's README for how to read it"

# The port is published on every interface, IPv4 and IPv6, so the endpoint can
# reach it. AGENT_CANVAS_ALLOW_LAN_SESSION_KEY is deliberately not set: with it
# the session key is embedded in the served page, so anyone who can reach the
# port gets it. Without it the UI asks for the key, and the key never leaves the
# state volume.
#
# LOCAL_BACKEND_API_KEY is deliberately not set either. In 1.57.0 the entrypoint
# hands the key to the agent server only when it generated or read it itself, so
# a key given this way leaves the agent API answering without one.
#
# --rm and no --restart: the service, not docker, decides whether this runs, so
# a stopped app stays stopped across a reboot. In the foreground, docker passes
# the service's SIGTERM on to the container, whose entrypoint shuts down.
exec docker run --rm \
	--name "$name" \
	--label org.orc8r.app=openhands \
	--label "org.orc8r.app.version=$running_version" \
	--publish "$port:8000" \
	--volume "$volume:/home/openhands/.openhands" \
	--volume "$projects:/projects" \
	"$image"
