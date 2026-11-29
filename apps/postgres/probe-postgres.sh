#!/bin/sh
# Readiness of the pg endpoint: the server accepts connections, and this machine is in a
# state clients should be sent to. Unready while the primary decides or copies, while a
# machine with no cluster runs the empty stand-in, while a replica is parked on data the
# primary lacks, and while a full data volume keeps the server read-only. Readiness
# steers where clients are sent only; it never causes a machine to be replaced.
#
# The probe takes no parameters and needs no PostgreSQL major, so it relies on fixed
# paths alone.

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_PHASE=probe
# shellcheck source=postgres-common.sh
. "$SCRIPT_DIR/postgres-common.sh"
PG_FLAGS="$PG_LOCAL_FLAGS"
pg_parse_args "$@"
pg_init

[ ! -e "$RECOVERING" ] || exit 1
[ ! -e "$STANDIN_DIR" ] || exit 1
[ ! -e "$PARKED" ] || exit 1
[ ! -e "$DISK_FULL" ] || exit 1
[ -S "$PG_SOCKET_DIR/.s.PGSQL.$PG_PORT" ] || exit 1
if command -v pg_isready >/dev/null 2>&1; then
	exec pg_isready -q -h "$PG_SOCKET_DIR" -p "$PG_PORT"
fi
exit 0
