#!/bin/sh
# Drives the app's role param, disk reserve and upgrade-relation logic with stub inputs
# (a faked free-space reading, a faked primary). Needs no
# PostgreSQL, no root and no network.
#
# usage: sh unit-stub-test.sh <directory holding the app's scripts>
set -u
APP=$1
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
check() { # description, then a command that must succeed
	d=$1
	shift
	if "$@"; then ok "$d"; else bad "$d"; fi
}

PG_PHASE=test
# shellcheck source=/dev/null
. "$APP/postgres-common.sh"
# shellcheck source=/dev/null
. "$APP/postgres-position.sh"
OPT_APP_ROOT="$T/root"
pg_init

printf 'db-1.shop.internal\n' >"$T/one"
printf 'db-1.shop.internal\ndb-2.shop.internal\n' >"$T/two"
PRIMARY=; pg_role "$T/none"
check "no primary flag, no peers: the primary" [ "$PG_ROLE" = primary ]
PRIMARY=; pg_role "$T/one"
check "no primary flag, one peers entry: the primary" [ "$PG_ROLE" = primary ]
out=$( (PRIMARY=; pg_role "$T/two") 2>&1); rc=$?
check "no primary flag, several peers entries: exits 1, never a second primary" [ "$rc" -eq 1 ] &&
	echo "$out" | grep -q "several machines (peers) but this machine was not told whether it is the primary; give --primary=true or --primary=false"
PRIMARY=true; pg_role "$T/two"
check "primary=true: the primary" [ "$PG_ROLE" = primary ]
PRIMARY=false; pg_role "$T/two"
check "primary=false: a replica" [ "$PG_ROLE" = replica ]
out=$( (PRIMARY=yes; pg_role "$T/two") 2>&1); rc=$?
check "any other value exits 1, naming it" [ "$rc" -eq 1 ] && echo "$out" | grep -q "primary must be true or false, got 'yes'"
PRIMARY=

# A replica's copy on a machine started as the primary.
mkdir -p "$REPLICA_PGDATA/conf.d" "$STATE_DIR"
echo 18 >"$REPLICA_PGDATA/PG_VERSION"; : >"$REPLICA_PGDATA/standby.signal"
out=$( (take_replica_copy) 2>&1); rc=$?
check "a replica's copy is never promoted by the flag alone: exit 1" [ "$rc" -eq 1 ] && [ -s "$REPLICA_PGDATA/PG_VERSION" ] && [ ! -e "$PRIMARY_PGDATA" ]
check "  and the message names --primary=false and the promote file" sh -c 'case "$1" in *"--primary=false"*"promote-replica"*) exit 0 ;; esac; exit 1' _ "$out"
mkdir -p "$PRIMARY_PGDATA"; echo 18 >"$PRIMARY_PGDATA/PG_VERSION"; : >"$PROMOTE_REPLICA"
out=$( (take_replica_copy) 2>&1); rc=$?
check "asked to promote with a primary cluster already there: exit 1, both kept" [ "$rc" -eq 1 ] && [ -s "$REPLICA_PGDATA/PG_VERSION" ] && [ -s "$PRIMARY_PGDATA/PG_VERSION" ]
rm -rf "$PRIMARY_PGDATA"; : >"$PRIMARY_OPEN"
PROMOTE_COPY=no; take_replica_copy >/dev/null 2>&1
check "asked to promote: the copy becomes the primary's data, standby settings gone" [ "$PROMOTE_COPY" = yes ] && [ -s "$PRIMARY_PGDATA/PG_VERSION" ] && [ ! -e "$REPLICA_PGDATA" ] && [ ! -e "$PRIMARY_PGDATA/standby.signal" ]
check "  one-shot, and the copy is checked against the others again" [ ! -e "$PROMOTE_REPLICA" ] && [ ! -e "$PRIMARY_OPEN" ]
PROMOTE_COPY=no; take_replica_copy
check "no replica copy: nothing to do" [ "$PROMOTE_COPY" = no ]
rm -rf "$PRIMARY_PGDATA" "$STATE_DIR"

printf 'db-1.shop.internal\ndb-2.shop.internal\n\ndb-3.shop.internal\n' >"$T/peers"
check "the primary's others are the entries after the first" [ "$(pg_other_entries "$T/peers" | tr '\n' ' ')" = "db-2.shop.internal db-3.shop.internal " ]
check "no peers list: no others" [ -z "$(pg_other_entries "$T/none")" ]

# --- disk reserve ----------------------------------------------------------------------
mkdir -p "$PRIMARY_ROOT"
FS=102400 FREE=0
pg_df_kb() { echo "$FS $FREE"; }
disk() { pg_disk_check "$PRIMARY_ROOT" >"$T/disk.out" 2>&1; }
reserve_kb() { [ -f "$RESERVE_FILE" ] && du -k "$RESERVE_FILE" | cut -f1 || echo 0; }
FREE=90000; disk
check "room to spare: writable, reserve made (2 % of the volume)" [ "$PG_READ_ONLY:$(reserve_kb)" = "no:2048" ]
check "no disk-full marker while writable" [ ! -e "$DISK_FULL" ]
FREE=500; disk
check "almost full: read-only, reserve given back, marker written" [ "$PG_READ_ONLY:$(reserve_kb)" = "yes:0" ] && [ -e "$DISK_FULL" ]
check "the warning says what to do" grep -q 'DISK FULL.*writes are off.*grow the App-data volume.*restart' "$T/disk.out"
FREE=3000; disk
check "a restart without room enough stays read-only" [ "$PG_READ_ONLY" = yes ] && [ -e "$DISK_FULL" ]
FREE=5000; disk
check "room again: writable, reserve made again, marker gone" [ "$PG_READ_ONLY:$(reserve_kb)" = "no:2048" ] && [ ! -e "$DISK_FULL" ]
rm -f "$RESERVE_FILE"; FREE=1500; disk
check "no reserve and little room: writable, no reserve made" [ "$PG_READ_ONLY:$(reserve_kb)" = "no:0" ]
FREE=900; disk
check "no reserve and under half its size free: read-only" [ "$PG_READ_ONLY" = yes ]
rm -f "$DISK_FULL"
FS=104857600 FREE=90000000; disk_big_want=$((1048576))
pg_make_reserve() { echo "$2" >"$T/asked"; : >"$1"; }
disk
check "the reserve is at most 1 GiB" [ "$(cat "$T/asked")" = "$disk_big_want" ]
pg_device_of() { case "$1" in "$RESERVE_ROOT") echo 1 ;; *) echo 2 ;; esac; }
: >"$RESERVE_FILE"; disk
check "a reserve not on the data's file system is not kept" [ "$PG_READ_ONLY" = no ] && [ ! -e "$RESERVE_FILE" ]

# --- what an upgraded primary was upgraded from ---------------------------------------
parse_upgraded_from "18 7300000000000000001 3 90000,1 1000,2 50000"
check "the published form parses" [ "$UPG_MAJOR:$UPG_SYSID:$UPG_TLI:$UPG_LSN" = "18:7300000000000000001:3:90000" ]
check "with its history" [ "$(printf '%s' "$UPG_HISTORY" | tr '\n' ';')" = "1 1000;2 50000" ]
CONTAINS_HISTORY=$UPG_HISTORY
check "a copy on the same timeline, behind: contained" pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" 7300000000000000001 3 89000
check "a copy on an earlier timeline, before the switch: contained" pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" 7300000000000000001 2 40000
if pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" 7300000000000000001 2 60000; then bad "a copy past the switch: not contained"; else ok "a copy past the switch: not contained"; fi
if pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" 7300000000000000009 3 100; then bad "another cluster: not contained"; else ok "another cluster: not contained"; fi
if pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" 7300000000000000001 3 95000; then bad "a copy ahead of the upgrade: not contained"; else ok "a copy ahead of the upgrade: not contained"; fi
parse_upgraded_from "18 7300000000000000001 1 90000"
check "a timeline-1 origin parses with no history" [ "$UPG_TLI:$UPG_HISTORY" = "1:" ]
if parse_upgraded_from "unrecognized configuration parameter"; then bad "a missing setting reads as no origin"; else ok "a missing setting reads as no origin"; fi
if parse_upgraded_from ""; then bad "an empty setting reads as no origin"; else ok "an empty setting reads as no origin"; fi

(
	primary_command() { echo 'ERROR:  unrecognized configuration parameter "orc_postgres.upgraded_from"'; return 1; }
	rc=0; pg_ask_upgraded_from || rc=$?; [ "$rc" -eq 1 ]
) && ok "a primary without the setting: no origin (park)" || bad "a primary without the setting"
(
	primary_command() { echo 'psql: error: connection to server at "db-1" failed: Connection refused'; return 2; }
	rc=0; pg_ask_upgraded_from || rc=$?; [ "$rc" -eq 2 ] && [ -n "$UPG_REASON" ]
) && ok "a primary that does not answer: unknown (ask again)" || bad "a primary that does not answer"
(
	primary_command() { echo '18 7300000000000000001 1 90000'; }
	pg_ask_upgraded_from && [ "$UPG_SYSID" = 7300000000000000001 ]
) && ok "a primary that publishes the setting: its origin" || bad "a primary that publishes the setting"

# --- the scripts' own refusals ---------------------------------------------------------
out=$(sh "$APP/install-postgres.sh" --app-root="$T/i" 2>&1); rc=$?
check "install without --version or a cluster is a usage error (exit 2)" [ "$rc" -eq 2 ]
check "  and says to give --version" sh -c 'case "$1" in *"give --version="*) exit 0 ;; esac; exit 1' _ "$out"
out=$(sh "$APP/start-postgres.sh" --app-root="$T/s" --os-user="$(id -un)" 2>&1); rc=$?
check "start without --version or a cluster is a usage error (exit 2)" [ "$rc" -eq 2 ]
out=$(sh "$APP/start-postgres.sh" --version=99 --app-root="$T/s" --os-user="$(id -un)" 2>&1); rc=$?
check "start with the major not installed exits 1 instead of holding" [ "$rc" -eq 1 ]
out=$(sh "$APP/start-postgres.sh" --version=99 --primary=false --peers=db-1 --app-root="$T/s" --os-user="$(id -un)" 2>&1); rc=$?
check "start takes --primary and --peers (exits 1 on the missing major, not 2)" [ "$rc" -eq 1 ]
out=$(sh "$APP/start-postgres.sh" --version=19 --slot=1 2>&1); rc=$?
check "start refuses a removed flag" [ "$rc" -eq 2 ]
out=$(sh "$APP/hook-pre-postgres.sh" --app-root="$T/h" 2>&1); rc=$?
check "the capture hook runs with no flags and no major" [ "$rc" -eq 0 ]
mkdir -p "$T/h/state"; printf 'a\nb\n' >"$T/h/state/peers"; : >"$T/h/state/recovering"
out=$(sh "$APP/hook-pre-postgres.sh" --app-root="$T/h" 2>&1); rc=$?
check "the hook with no --primary still refuses while a primary decides" [ "$rc" -eq 1 ]
rm -f "$T/h/state/recovering"
out=$(sh "$APP/hook-pre-postgres.sh" --primary=false --app-root="$T/h" 2>&1); rc=$?
check "the capture hook on a replica has nothing to do" [ "$rc" -eq 0 ]
out=$(sh "$APP/hook-pre-postgres.sh" --primary=maybe --app-root="$T/h" 2>&1); rc=$?
check "the capture hook refuses a bad primary value" [ "$rc" -ne 0 ]
mkdir -p "$T/p/state"; : >"$T/p/state/disk-full"
out=$(sh "$APP/probe-postgres.sh" --app-root="$T/p" --socket-dir="$T/p" 2>&1); rc=$?
check "the probe is unready on a full disk" [ "$rc" -eq 1 ]

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
