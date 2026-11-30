#!/bin/sh
# Readiness of the pg endpoint: the server accepts connections, and this machine is in a
# state clients should be sent to. Unready while the primary decides or copies, while a
# machine with no cluster runs the empty stand-in, while a replica is parked on data the
# primary lacks, while a full data volume keeps the server read-only, and while the data
# volume is (almost) full under a running server. Readiness steers where clients are sent
# and which machine a rolling replacement takes first; it never causes a replacement.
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
# A volume filled while the server runs: PostgreSQL stays up when table data cannot grow,
# but new connections fail, so the machine is not one to send clients to. Below half the
# reserve's size, the same line pg_disk_check draws at start.
for root in "$PRIMARY_ROOT" "$REPLICA_ROOT"; do
	[ -d "$root" ] || continue
	sizes=$(pg_df_kb "$root")
	fs_kb=${sizes% *}
	free_kb=${sizes#* }
	case "$fs_kb:$free_kb" in *[!0-9:]* | :* | *:) break ;; esac
	want_kb=$((fs_kb / 50))
	[ "$want_kb" -le 1048576 ] || want_kb=1048576
	[ "$free_kb" -ge $((want_kb / 2)) ] || exit 1
	break
done
[ -S "$PG_SOCKET_DIR/.s.PGSQL.$PG_PORT" ] || exit 1
if command -v pg_isready >/dev/null 2>&1; then
	exec pg_isready -q -h "$PG_SOCKET_DIR" -p "$PG_PORT"
fi
exit 0
