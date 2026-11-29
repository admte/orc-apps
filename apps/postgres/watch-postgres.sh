#!/bin/sh
set -u

# Runs next to the server for as long as it runs, started by the start phase just before
# it execs the postmaster (whose pid is --pid), and writes to the same log. The start phase
# passes it the flags it needs; it reads nothing from the environment.
#
# After a major upgrade it first analyzes the upgraded cluster (vacuumdb --all
# --analyze-in-stages: the planner starts with no statistics) and removes the packages of
# a major this app installed once no cluster on the machine uses it. A writer still on an
# older major because its upgrade failed repeats why, as a warning, every ten minutes.
#
# On node 1 it reports replication lag per replica: every minute while any replica is more
# than LAG_WARN_SECONDS behind or disconnected, otherwise every ten minutes. On a replica
# it reports a parked state every ten minutes, and every minute while it is not streaming
# from node 1. It reads and logs, with one exception: a replica that is not streaming
# because node 1 lacks its replication slot creates that slot on node 1, which is what
# the replica's own start would do.

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_PHASE=watch
# shellcheck source=postgres-common.sh
. "$SCRIPT_DIR/postgres-common.sh"
# shellcheck source=postgres-position.sh
. "$SCRIPT_DIR/postgres-position.sh"

PG_FLAGS="pid version slot pool writer $PG_LOCAL_FLAGS"
pg_parse_args "$@"
pg_init
server=$WATCH_PID
LAG_WARN_SECONDS=1
QUIET_EVERY=600
LOUD_EVERY=60

# Routine readings go to stdout (information); a replica too far behind, or not
# streaming at all, goes to stderr, which the supervisor logs as a warning.
pg_note() {
	echo "postgres lag: $*"
}

pg_warn() {
	echo "postgres lag: $*" >&2
}

sql() {
	pg_as_postgres "$PG_BIN/psql" -X -q -w -A -t -F ' ' -h "$PG_SOCKET_DIR" -p "$PG_PORT" -d postgres -c "$1" 2>/dev/null
}

alive() {
	kill -0 "$server" 2>/dev/null
}

# Sleeps up to $1 seconds, returning early (non-zero) when the server is gone.
nap() {
	left=$1
	while [ "$left" -gt 0 ]; do
		alive || return 1
		sleep 5
		left=$((left - 5))
	done
}

writer_report() {
	# One line per replica slot, plus any replica streaming without one.
	sql "
SELECT COALESCE(s.slot_name, r.application_name, '?'),
       COALESCE(r.state, 'disconnected'),
       COALESCE(round(extract(epoch FROM r.flush_lag)::numeric, 2), 0),
       COALESCE(round(extract(epoch FROM r.replay_lag)::numeric, 2), 0),
       COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), r.flush_lsn),
                pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn), 0)::bigint,
       COALESCE(s.wal_status, '-')
FROM pg_replication_slots s
FULL JOIN pg_stat_replication r ON r.pid = s.active_pid
WHERE s.slot_name IS NULL OR s.slot_name LIKE 'replica\\_%'
ORDER BY 1"
}

human_bytes() {
	b=$1
	if [ "$b" -ge 1073741824 ]; then
		echo "$((b / 1073741824)) GB"
	elif [ "$b" -ge 1048576 ]; then
		echo "$((b / 1048576)) MB"
	elif [ "$b" -ge 1024 ]; then
		echo "$((b / 1024)) kB"
	else
		echo "$b B"
	fi
}

# The statistics an upgraded cluster lacks, gathered in stages so the planner has rough
# ones within seconds and full ones after. Run on the writer once it takes connections.
analyze_after_upgrade() {
	marker="$PRIMARY_PGDATA/orc-analyze-pending"
	pg_is_writer && [ -e "$marker" ] || return 0
	tries=0
	until pg_as_postgres "$PG_BIN/pg_isready" -q -h "$PG_SOCKET_DIR" -p "$PG_PORT"; do
		tries=$((tries + 1))
		[ "$tries" -lt 120 ] || return 0
		nap 5 || return 0
	done
	echo "postgres upgrade: analyzing every database (vacuumdb --analyze-in-stages)"
	started=$(date +%s)
	if pg_as_postgres "$PG_BIN/vacuumdb" --all --analyze-in-stages -h "$PG_SOCKET_DIR" -p "$PG_PORT" \
		>"$STATE_DIR/analyze.log" 2>&1; then
		rm -f "$marker"
		echo "postgres upgrade: analyzed in $(($(date +%s) - started)) s"
	else
		echo "postgres upgrade: analyzing failed, it runs again on the next start: $(tail -n 2 "$STATE_DIR/analyze.log" | tr '\n' ' ')" >&2
	fi
}

# Removes the packages of a major this app installed once no cluster on this machine is
# of that major: what the start phase needed to read old data, or what an upgrade left.
remove_unused_majors() {
	[ "$(id -u)" -eq 0 ] && [ -d "$MAJORS_DIR" ] || return 0
	# A writer still on the old major after a failed upgrade needs both on its next try.
	[ ! -e "$STATE_DIR/upgrade-failed" ] || return 0
	used=$(find "$APP_ROOT" -maxdepth 5 -name PG_VERSION -exec cat {} + 2>/dev/null | sort -u)
	for f in "$MAJORS_DIR"/*; do
		[ -e "$f" ] || continue
		m=$(basename "$f")
		[ "$m" != "$PG_MAJOR" ] || continue
		if printf '%s\n' "$used" | grep -qx "$m"; then
			continue
		fi
		pkgs=$(dpkg-query -W -f '${Package} ${Status}\n' "postgresql-$m" "postgresql-client-$m" "postgresql-$m-*" 2>/dev/null |
			awk '$NF == "installed" { print $1 }')
		if [ -n "$pkgs" ]; then
			# shellcheck disable=SC2086 # one package name per line
			if DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get remove -y -qq \
				-o DPkg::Lock::Timeout=120 $pkgs >"$STATE_DIR/remove-$m.log" 2>&1; then
				echo "postgres upgrade: removed PostgreSQL $m, which no cluster here uses any more"
			else
				echo "postgres upgrade: could not remove PostgreSQL $m: $(tail -n 2 "$STATE_DIR/remove-$m.log" | tr '\n' ' ')" >&2
				continue
			fi
		fi
		rm -f "$f"
	done
}

# Give the server a moment to open before the first look.
nap 30 || exit 0
analyze_after_upgrade
remove_unused_majors
last=0
while alive; do
	now=$(date +%s)
	loud=no
	parked=no
	line=""
	if pg_is_writer; then
		if [ -s "$STATE_DIR/upgrade-failed" ] && [ $((now - ${upgrade_said:-0})) -ge "$QUIET_EVERY" ]; then
			echo "postgres upgrade: NOT UPGRADED: $(cat "$STATE_DIR/upgrade-failed"); restart the app to try again" >&2
			upgrade_said=$now
		fi
		rows=$(writer_report || true)
		if [ -n "$rows" ]; then
			while read -r name state flush replay bytes walst; do
				[ -n "$name" ] || continue
				if [ "$state" = streaming ]; then
					part="$name streaming, flush ${flush}s replay ${replay}s behind, $(human_bytes "$bytes") behind"
					awk -v f="$flush" -v w="$LAG_WARN_SECONDS" 'BEGIN { exit !(f > w) }' && loud=yes
				else
					part="$name $state, $(human_bytes "$bytes") behind (slot $walst)"
					loud=yes
				fi
				line="${line:+$line; }$part"
			done <<ROWS
$rows
ROWS
		fi
	else
		if [ -s "$PARKED" ]; then
			line="PARKED: $(cat "$PARKED"); release with: touch $RELEASE_PARKED, then restart the app"
			parked=yes
		else
			row=$(sql "SELECT status, COALESCE(round(extract(epoch FROM now() - pg_last_xact_replay_timestamp())::numeric, 1)::text, '-') FROM pg_stat_wal_receiver" || true)
			status=${row%% *}
			if [ "$status" = streaming ]; then
				line="streaming from node 1"
			else
				line="NOT streaming from node 1 (receiver: ${status:-none}); this replica falls behind until it does"
				loud=yes
				ensure_slot 2>/dev/null || true
			fi
		fi
	fi
	every=$QUIET_EVERY
	[ "$loud" = no ] || every=$LOUD_EVERY
	if [ -n "$line" ] && [ $((now - last)) -ge "$every" ]; then
		if [ "$loud" = yes ]; then
			pg_warn "WARNING: $line"
		elif [ "$parked" = yes ]; then
			pg_warn "$line"
		else
			pg_note "$line"
		fi
		last=$now
	fi
	nap "$LOUD_EVERY" || break
done
