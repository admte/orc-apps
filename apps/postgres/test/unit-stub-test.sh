#!/bin/sh
# Drives the app's machine identity, slot naming, disk reserve and upgrade-relation logic
# with stub inputs: certificates made by openssl, a faked free-space reading. Needs no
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

cert() { # file, subjectAltName
	openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=x" -addext "subjectAltName=$2" \
		-keyout "$T/key.pem" -out "$1" >/dev/null 2>&1
}

printf 'db-1.shop.internal\ndb-2.shop.internal\ndb-3.shop.internal\n' >"$T/peers"
cert "$T/c2.pem" "DNS:db-2.shop.internal,DNS:db.shop.internal,DNS:maindb-2.shop.internal"
cert "$T/c1.pem" "DNS:db.shop.internal,DNS:db-1.shop.internal"
cert "$T/spread.pem" "DNS:db.shop.internal"
cert "$T/two.pem" "DNS:db-1.shop.internal,DNS:db-2.shop.internal"
cert "$T/wild.pem" "DNS:db.shop.example,DNS:*.db.shop.example"
cert "$T/ip.pem" "IP:127.0.0.2"
cert "$T/upper.pem" "DNS:DB-3.Shop.Internal"

pg_identify "$T/peers" "$T/c2.pem"
check "a replica finds itself by its certificate" [ "$PG_ROLE:$SELF_ENTRY:$PRIMARY_ENTRY" = "replica:db-2.shop.internal:db-1.shop.internal" ]
pg_identify "$T/peers" "$T/c1.pem"
check "the first entry is the primary" [ "$PG_ROLE:$SELF_ENTRY" = "primary:db-1.shop.internal" ]
check "the primary's others are the rest of the list" [ "$(pg_other_entries "$T/peers" | tr '\n' ' ')" = "db-2.shop.internal db-3.shop.internal " ]
pg_identify "$T/peers" "$T/upper.pem"
check "names compare without case" [ "$PG_ROLE:$SELF_ENTRY" = "replica:db-3.shop.internal" ]
if pg_identify "$T/peers" "$T/spread.pem"; then bad "a certificate naming no entry is refused"; else
	check "a certificate naming no entry is refused, naming both lists" sh -c 'case "$1" in *"names none"*"db.shop.internal"*"db-1.shop.internal db-2"*) exit 0 ;; esac; exit 1' _ "$IDENTITY_ERROR"
fi
if pg_identify "$T/peers" "$T/two.pem"; then bad "a certificate naming two entries is refused"; else
	check "a certificate naming two entries is refused" sh -c 'case "$1" in *"names 2 of"*) exit 0 ;; esac; exit 1' _ "$IDENTITY_ERROR"
fi
printf 'db-1.db.shop.example\ndb-2.db.shop.example\n' >"$T/peers.public"
if pg_identify "$T/peers.public" "$T/wild.pem"; then bad "a wildcard name matches no entry"; else ok "a wildcard name matches no entry"; fi
if pg_identify "$T/peers" ""; then bad "no certificate and a list is refused"; else
	check "no certificate and a list is refused" sh -c 'case "$1" in *"Certificate names: none"*) exit 0 ;; esac; exit 1' _ "$IDENTITY_ERROR"
fi
: >"$T/empty"
pg_identify "$T/empty" ""
check "no peers list: the primary" [ "$PG_ROLE:$SELF_ENTRY" = "primary:" ]
printf '127.0.0.1:5501\n127.0.0.2:5502\n' >"$T/peers.ip"
pg_identify "$T/peers.ip" "$T/ip.pem"
check "an IP name and an entry with a port" [ "$PG_ROLE:$SELF_ENTRY:$PRIMARY_ENTRY" = "replica:127.0.0.2:5502:127.0.0.1:5501" ]
printf 'db-1.shop.internal.\ndb-2.shop.internal.\n' >"$T/peers.dot"
pg_identify "$T/peers.dot" "$T/c2.pem"
check "a final dot is ignored" [ "$PG_ROLE:$SELF_ENTRY" = "replica:db-2.shop.internal." ]

check "slot name of an entry" [ "$(pg_slot_name db-2.shop.internal)" = db_2_shop_internal ]
check "slot name of an entry with a port" [ "$(pg_slot_name 127.0.0.2:5502)" = 127_0_0_2_5502 ]
long1=$(pg_slot_name "postgres-database-with-a-long-name-2.some-project.some-org.internal")
long2=$(pg_slot_name "postgres-database-with-a-long-name-3.some-project.some-org.internal")
check "a long slot name fits 63 characters" [ "${#long1}" -le 63 ]
check "two long slot names stay apart" [ "$long1" != "$long2" ]
check "a slot name holds only a-z 0-9 _" sh -c 'case "$1" in *[!a-z0-9_]*) exit 1 ;; esac' _ "$long1"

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
out=$(sh "$APP/start-postgres.sh" --version=19 --slot=1 2>&1); rc=$?
check "start refuses a removed flag" [ "$rc" -eq 2 ]
out=$(sh "$APP/hook-pre-postgres.sh" --app-root="$T/h" 2>&1); rc=$?
check "the capture hook runs with no role recorded and no major" [ "$rc" -eq 0 ]
mkdir -p "$T/p/state"; : >"$T/p/state/disk-full"
out=$(sh "$APP/probe-postgres.sh" --app-root="$T/p" --socket-dir="$T/p" 2>&1); rc=$?
check "the probe is unready on a full disk" [ "$rc" -eq 1 ]

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
