#!/bin/sh
set -eu

# Runs after every exit of the app. The container normally goes with the docker
# client that start-openhands.sh exec'd: the client passes the stop signal on and
# --rm removes the container. When the client was killed instead (the grace ran
# out, or it crashed) the container keeps running and keeps the port, so a
# stopped app would still answer. Remove it here, whatever the reason: nothing
# outside this machine is registered, so there is nothing else to release.
#
# Bounded to fit the fifteen seconds a forced stop allows, and safe to run again.

note() {
	echo "openhands stopped: $*"
}

name=openhands

for arg; do
	case $arg in
	--help)
		echo "Usage: stopped-openhands.sh"
		echo "Removes the Agent Canvas container if it outlived the app's process."
		exit 0
		;;
	*)
		echo "openhands stopped: unknown argument $arg" >&2
		exit 2
		;;
	esac
done

command -v docker >/dev/null 2>&1 || exit 0
docker container inspect "$name" >/dev/null 2>&1 || exit 0

owner=$(docker container inspect --format '{{index .Config.Labels "org.orc8r.app"}}' "$name" 2>/dev/null || true)
if [ "$owner" != openhands ]; then
	note "a container named $name exists that this app did not start; leaving it"
	exit 0
fi

note "the container outlived the app reason=${APP_STOP_REASON:-exit}; stopping it"
if ! timeout 12 docker stop --time 8 "$name" >/dev/null 2>&1; then
	timeout 2 docker rm -f "$name" >/dev/null 2>&1 ||
		note "could not remove the container; remove it by hand with: docker rm -f $name"
fi
