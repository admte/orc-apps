#!/bin/sh
# A major upgrade of the primary's cluster, in place, with pg_upgrade --link. Sourced by the
# start phase, never executed; uses its helpers (start_private, stop_server, prepare_dir,
# psql_local, pg_fail).
#
# When the stored cluster is an older major N than the one asked for (M), the primary runs,
# with writes down throughout and each step logged:
#
#  1. Binaries: postgresql-N (to read the old cluster) and postgresql-M must both be
#     installed. The install phase put them there, with the M build of every
#     postgresql-N-<extension> package; the start phase never runs apt.
#  2. Space: at least UPGRADE_MIN_FREE_MB free beside the cluster. --link shares the data
#     files between the two clusters, so the new one needs room only for its catalogs.
#  3. The old cluster is started privately on N, which finishes any crash recovery, its
#     template0 encoding and locale are read, and it is shut down cleanly (pg_upgrade
#     refuses anything else).
#  4. The journal (primary/upgrade) is written: "N M building". From here until it is
#     removed the capture hook refuses captures, so no half-upgraded state becomes a
#     restore point.
#  5. initdb of M in primary/pgdata.next, same file system as primary/pgdata, matching the
#     old cluster's encoding, locale and data checksums; the old postgresql.auto.conf
#     (ALTER SYSTEM settings) is carried over. The new cluster gets the file
#     orc-upgraded-from: the old cluster's major, system identifier, timeline, end and
#     timeline history. The server publishes it as the setting orc_postgres.upgraded_from,
#     which is how a replica tells that the primary's new data is an upgrade of its own copy
#     (pg_upgrade gives the new cluster a new system identifier and starts it on timeline 1,
#     so nothing else relates the two).
#  6. pg_upgrade --check, then pg_upgrade --link.
#  7. The commit point: everything is synced and the journal becomes "N M linked".
#  8. Swap by rename: pgdata -> pgdata.prev, pgdata.next -> pgdata; pgdata.prev is deleted
#     (little space comes back: the data files live on in the new cluster), and so is the
#     journal. Captures resume: the next one is the first restore point of the new major.
#  9. The start goes on as ever: roles are reconciled, the extension updates pg_upgrade
#     wrote are applied, and the server opens. pg_upgrade carries no replication slots: each
#     replica creates its own as it copies the new data. The planner starts with no
#     statistics until autovacuum's analyze, or an ANALYZE run by hand, gathers them; the
#     old major's packages stay installed.
#
# Interrupted (power loss, a kill, a failed step), the next start reads the journal:
#   - "building": nothing of the new cluster was ever started, so the old cluster is intact
#     but for global/pg_control, which pg_upgrade renames to pg_control.old when linking
#     begins. It is renamed back, pgdata.next is deleted, and the upgrade starts over.
#   - "linked": pg_upgrade finished; the renames are completed (whichever of them were
#     not done) and the start goes on with the new cluster. The old one is never started
#     again: once the new cluster has run, the shared files are no longer the old one's.
# The renames and the journal writes are each atomic and synced, so every interruption
# leaves one of those two states and never a data directory that cannot be opened.
#
# A failed check or upgrade rolls back the same way and the primary keeps serving the old
# major, with a warning saying that the upgrade did not happen and why; the next restart
# tries again. A cluster of a NEWER major than the one asked for is refused: going
# back needs a dump and a restore.

UPGRADE_MIN_FREE_MB=512
# pg_upgrade runs its servers on this port, on a socket in its own work directory, so
# nothing can connect to them.
UPGRADE_PORT=50432

# Points PG_BIN at major N. The start phase never installs anything: the install phase
# adds the major of a cluster already on the machine, so a missing one means the data
# arrived after install (copied from a peer of another major). That is a setup error:
# the start exits, and the data stays as it is.
pg_use_major() {
	pg_bin_for "$1"
	[ -x "$PG_BIN/postgres" ] ||
		pg_fail "PostgreSQL $1, which this machine's data needs, is not installed; install the app again, which adds it"
}

upgrade_sync() {
	sync "$@" 2>/dev/null || sync
}

upgrade_journal() {
	printf '%s %s %s\n' "$1" "$2" "$3" >"$UPGRADE_JOURNAL.tmp"
	upgrade_sync "$UPGRADE_JOURNAL.tmp"
	mv -f "$UPGRADE_JOURNAL.tmp" "$UPGRADE_JOURNAL"
	upgrade_sync "$PRIMARY_ROOT"
}

# Puts the old cluster back as it was before pg_upgrade touched it.
upgrade_roll_back() {
	rm -rf "$PRIMARY_PGDATA.next"
	if [ ! -e "$PRIMARY_PGDATA/global/pg_control" ] && [ -e "$PRIMARY_PGDATA/global/pg_control.old" ]; then
		mv "$PRIMARY_PGDATA/global/pg_control.old" "$PRIMARY_PGDATA/global/pg_control"
	fi
	upgrade_sync "$PRIMARY_PGDATA/global" "$PRIMARY_ROOT"
	rm -f "$UPGRADE_JOURNAL"
	upgrade_sync "$PRIMARY_ROOT"
}

# Completes the swap after the commit point, from whichever rename was reached.
upgrade_finish() {
	if [ -d "$PRIMARY_PGDATA.next" ]; then
		if [ -d "$PRIMARY_PGDATA" ]; then
			rm -rf "$PRIMARY_PGDATA.prev"
			mv "$PRIMARY_PGDATA" "$PRIMARY_PGDATA.prev"
		fi
		mv "$PRIMARY_PGDATA.next" "$PRIMARY_PGDATA"
		upgrade_sync "$PRIMARY_ROOT"
	fi
	rm -rf "$PRIMARY_PGDATA.prev"
	rm -f "$UPGRADE_JOURNAL"
	upgrade_sync "$PRIMARY_ROOT"
}

# Run first thing on machine 1: finishes or rolls back an upgrade a previous start left
# unfinished, so what follows sees one plain cluster.
upgrade_resume() {
	if [ ! -s "$UPGRADE_JOURNAL" ]; then
		# Nothing in progress, so a leftover can only be the start of a build that never
		# wrote its journal.
		rm -rf "$PRIMARY_PGDATA.next" "$UPGRADE_JOURNAL.tmp"
		return 0
	fi
	read -r j_from j_to j_phase <"$UPGRADE_JOURNAL" || true
	case "$j_phase" in
	linked)
		pg_note "upgrade: an upgrade from PostgreSQL $j_from to $j_to was interrupted after pg_upgrade finished; completing it"
		upgrade_finish
		;;
	*)
		pg_note "upgrade: an upgrade from PostgreSQL $j_from to $j_to was interrupted before pg_upgrade finished; the PostgreSQL $j_from cluster is put back as it was, and the upgrade starts over"
		upgrade_roll_back
		;;
	esac
}

# The published form of where the cluster in $1 ends, run on its own (old) major while no
# server runs on it: "MAJOR SYSID TLI LSN[,TLI SWITCHPOINT]..." (postgres-position.sh,
# parse_upgraded_from). Empty when it cannot be read.
upgrade_origin() {
	pg_local_position "$1" || return 0
	printf '%s %s %s %s' "$2" "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN"
	if [ -n "$LOCAL_HISTORY" ]; then
		printf ',%s' "$(printf '%s\n' "$LOCAL_HISTORY" | tr '\n' ',' | sed 's/,$//')"
	fi
}

# Upgrades the cluster in $PRIMARY_PGDATA from major $1 to $2. Returns 0 with the new
# cluster in place, or 1 with the old one intact and UPGRADE_FAILED saying why.
upgrade_cluster() {
	from=$1
	to=$2
	UPGRADE_FAILED=""
	work="$STATE_DIR/upgrade"
	began=$(date +%s)
	pg_warn "upgrade: the data is PostgreSQL $from and this app is set to $to: upgrading in place with pg_upgrade --link; writes are down until it finishes"

	old_bin=$(pg_bin_of "$from")
	new_bin=$(pg_bin_of "$to")
	pg_note "upgrade: step 1/6: PostgreSQL $from and $to are installed"
	if [ ! -x "$old_bin/postgres" ] || [ ! -x "$new_bin/pg_upgrade" ]; then
		UPGRADE_FAILED="PostgreSQL $from or $to is not installed; install the app again, which installs both"
		return 1
	fi

	free_mb=$(df -Pk "$PRIMARY_ROOT" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }')
	case "$free_mb" in '' | *[!0-9]*) free_mb=0 ;; esac
	pg_note "upgrade: step 2/6: ${free_mb} MB free beside the cluster (at least $UPGRADE_MIN_FREE_MB MB needed)"
	if [ "$free_mb" -lt "$UPGRADE_MIN_FREE_MB" ]; then
		UPGRADE_FAILED="only ${free_mb} MB free beside the cluster; the upgrade needs $UPGRADE_MIN_FREE_MB MB"
		return 1
	fi

	pg_note "upgrade: step 3/6: shutting the PostgreSQL $from cluster down cleanly"
	pg_bin_for "$from"
	rm -f "$PRIMARY_PGDATA/standby.signal" "$PRIMARY_PGDATA/recovery.signal"
	if ! start_private "$PRIMARY_PGDATA"; then
		UPGRADE_FAILED="the PostgreSQL $from cluster did not start: $(tail -n 3 "$BOOTSTRAP_LOG" | tr '\n' ' ')"
		return 1
	fi
	locale=$(psql_local -d postgres -A -t -F ' ' -c \
		"SELECT pg_encoding_to_char(encoding), datcollate, datctype, datlocprovider FROM pg_database WHERE datname = 'template0'" 2>/dev/null || true)
	stop_server "$PRIMARY_PGDATA"
	if pg_running "$PRIMARY_PGDATA"; then
		UPGRADE_FAILED="the PostgreSQL $from cluster did not shut down"
		return 1
	fi
	read -r enc collate ctype provider <<EOF
$locale
EOF
	if [ -z "${enc:-}" ] || [ "${provider:-c}" != c ]; then
		UPGRADE_FAILED="could not read the old cluster's encoding and locale (got '$locale'); only libc locales are carried over"
		return 1
	fi
	# Read after the clean shutdown, so it is where the old data ends for good.
	origin=$(upgrade_origin "$PRIMARY_PGDATA" "$from")
	checksums=$(LC_ALL=C pg_as_postgres "$old_bin/pg_controldata" -D "$PRIMARY_PGDATA" 2>/dev/null |
		sed -n 's/^Data page checksum version:[[:space:]]*//p')
	if [ "${checksums:-0}" != 0 ]; then
		sum_flag=--data-checksums
	elif [ "$to" -ge 18 ]; then
		sum_flag=--no-data-checksums
	else
		sum_flag=""
	fi

	upgrade_journal "$from" "$to" building
	pg_note "upgrade: step 4/6: creating the PostgreSQL $to cluster (encoding $enc, locale $collate/$ctype${sum_flag:+, $sum_flag})"
	rm -rf "$PRIMARY_PGDATA.next"
	prepare_dir "$PRIMARY_PGDATA.next"
	prepare_dir "$work"
	pg_bin_for "$to"
	# shellcheck disable=SC2086 # sum_flag is one word or none
	if ! pg_as_postgres "$new_bin/initdb" -D "$PRIMARY_PGDATA.next" --auth-local=peer --auth-host=reject \
		--encoding="$enc" --lc-collate="$collate" --lc-ctype="$ctype" $sum_flag >"$work/initdb.log" 2>&1; then
		UPGRADE_FAILED="initdb of PostgreSQL $to failed: $(tail -n 3 "$work/initdb.log" | tr '\n' ' ')"
		upgrade_roll_back
		return 1
	fi
	if [ -s "$PRIMARY_PGDATA/postgresql.auto.conf" ]; then
		sed '/^[[:space:]]*primary_conninfo[[:space:]]*=/d; /^[[:space:]]*primary_slot_name[[:space:]]*=/d' \
			"$PRIMARY_PGDATA/postgresql.auto.conf" >"$PRIMARY_PGDATA.next/postgresql.auto.conf"
		chown "$PG_OS_USER:" "$PRIMARY_PGDATA.next/postgresql.auto.conf"
	fi
	if [ -n "$origin" ]; then
		printf '%s\n' "$origin" >"$PRIMARY_PGDATA.next/$UPGRADED_FROM_FILE"
		chown "$PG_OS_USER:" "$PRIMARY_PGDATA.next/$UPGRADED_FROM_FILE"
	else
		pg_warn "upgrade: could not read where the PostgreSQL $from data ends; replicas will not recognise the upgraded data as theirs and will stop, keeping their copy, until released by hand"
	fi

	jobs=$(nproc 2>/dev/null || echo 1)
	for mode in check link; do
		if [ "$mode" = check ]; then
			pg_note "upgrade: step 5/6: pg_upgrade --check"
			extra=--check
		else
			pg_note "upgrade: step 6/6: pg_upgrade --link"
			extra=""
		fi
		# pg_upgrade writes its scripts to the directory it runs in.
		# shellcheck disable=SC2086 # extra is one word or none
		if ! pg_as_postgres sh -c 'cd "$1" && shift && exec "$@"' sh "$work" \
			"$new_bin/pg_upgrade" --old-bindir="$old_bin" --new-bindir="$new_bin" \
			--old-datadir="$PRIMARY_PGDATA" --new-datadir="$PRIMARY_PGDATA.next" \
			--link --jobs="$jobs" --socketdir="$work" \
			--old-port="$UPGRADE_PORT" --new-port="$UPGRADE_PORT" $extra >"$work/pg_upgrade.log" 2>&1; then
			rm -rf "$work/pg_upgrade_output.d"
			cp -r "$PRIMARY_PGDATA.next/pg_upgrade_output.d" "$work/" 2>/dev/null || true
			UPGRADE_FAILED="pg_upgrade${extra:+ $extra} failed: $(grep -v '^[[:space:]]*$' "$work/pg_upgrade.log" | tail -n 4 | tr '\n' ' ') (full output in $work)"
			upgrade_roll_back
			return 1
		fi
	done
	upgrade_sync
	upgrade_journal "$from" "$to" linked
	pg_note "upgrade: pg_upgrade finished; swapping the clusters"
	upgrade_finish
	if [ -s "$work/update_extensions.sql" ]; then
		mv -f "$work/update_extensions.sql" "$STATE_DIR/update_extensions.sql"
	fi
	pg_note "upgrade: the data is PostgreSQL $to after $(($(date +%s) - began)) s; the old cluster is deleted, and the next capture is the first restore point of PostgreSQL $to"
	return 0
}
