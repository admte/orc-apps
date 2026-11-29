#!/bin/sh
# Drives postgres-upgrade.sh with stub binaries: every step, failures, and interruption at
# each point, then checks the next start's resume leaves one openable cluster. Needs no
# PostgreSQL, no root and no network.
#
# usage: sh upgrade-stub-test.sh <directory holding the app's scripts>, a checkout of the
# app branch (postgres-upgrade.sh landed there after this branch was cut)
set -u
APP=$1
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }

mkbins() {
	for m in 17 18; do
		d="$T/bin/$m"
		mkdir -p "$d"
		cat >"$d/postgres" <<S
#!/bin/sh
echo "postgres (PostgreSQL) $m"
S
		cat >"$d/pg_controldata" <<'S'
#!/bin/sh
echo "Database system identifier:           7300000000000000001"
echo "Latest checkpoint's TimeLineID:       3"
echo "Latest checkpoint's REDO location:    0/5000028"
echo "Minimum recovery ending location:     0/0"
echo "Min recovery ending loc's timeline:   0"
echo "Bytes per WAL segment:                16777216"
echo "WAL block size:                       8192"
echo "Data page checksum version:           1"
S
		cat >"$d/pg_waldump" <<'S'
#!/bin/sh
exit 0
S
		cat >"$d/initdb" <<S
#!/bin/sh
for a; do case \$a in -D) n=1 ;; *) [ "\${n:-}" = 1 ] && d=\$a && n= ;; esac; done
[ "\${STUB_FAIL:-}" = initdb ] && { echo "initdb boom"; exit 1; }
mkdir -p "\$d/global" "\$d/base"
echo $m >"\$d/PG_VERSION"; : >"\$d/global/pg_control"
echo "\$*" >"\$d/initdb.args"
S
		cat >"$d/pg_upgrade" <<'S'
#!/bin/sh
for a; do case $a in --old-datadir=*) o=${a#*=} ;; --new-datadir=*) n=${a#*=} ;; --check) c=1 ;; esac; done
if [ "${c:-}" = 1 ]; then [ "${STUB_FAIL:-}" = check ] && { echo "check: missing library foo.so"; exit 1; }; exit 0; fi
mv "$o/global/pg_control" "$o/global/pg_control.old"
[ "${STUB_KILL:-}" = linking ] && kill -9 $PPID $$
ln "$o/base/rel1" "$n/base/rel1"
[ "${STUB_FAIL:-}" = link ] && { mkdir -p "$n/pg_upgrade_output.d"; echo "link failed"; exit 1; }
echo "ALTER EXTENSION x UPDATE;" >update_extensions.sql
exit 0
S
		chmod +x "$d"/*
	done
}

setup() {
	R="$T/root"
	rm -rf "$R"
	mkdir -p "$R/primary/pgdata/global" "$R/primary/pgdata/base" "$R/state"
	echo 17 >"$R/primary/pgdata/PG_VERSION"
	: >"$R/primary/pgdata/global/pg_control"
	echo data >"$R/primary/pgdata/base/rel1"
	echo "shared_preload_libraries = 'x'" >"$R/primary/pgdata/postgresql.auto.conf"
	mkdir -p "$R/primary/pgdata/pg_wal"
	printf '1\t0/1000000\tno recovery target specified\n2\t0/3000000\tno recovery target specified\n' \
		>"$R/primary/pgdata/pg_wal/00000003.history"
}

# Runs a function of the module in a fresh shell, as start would.
run() {
	(
		SCRIPT_DIR="$T/stubscripts"
		PG_PHASE=start
		. "$APP/postgres-common.sh"
		. "$APP/postgres-position.sh"
		. "$APP/postgres-upgrade.sh"
		pg_bin_of() { echo "$T/bin/$1"; }
		OPT_APP_ROOT="$R" OPT_OS_USER=$(id -un)
		PG_VERSION_ARG=18
		pg_init
		pg_init_major
		BOOTSTRAP_LOG="$R/bootstrap.log"
		: >"$BOOTSTRAP_LOG"
		prepare_dir() { mkdir -p "$1"; }
		start_private() { [ "${STUB_FAIL:-}" = start ] && return 1; :; }
		stop_server() { :; }
		pg_running() { return 1; }
		psql_local() { echo "UTF8 C.UTF-8 C.UTF-8 c"; }
		pg_fail() { echo "HOLD: $*"; exit 3; }
		"$@"
	)
}

mkbins
mkdir -p "$T/stubscripts"

openable() { # one cluster, of major $1, nothing half-done
	[ "$(cat "$R/primary/pgdata/PG_VERSION")" = "$1" ] && [ -e "$R/primary/pgdata/global/pg_control" ] &&
		[ ! -e "$R/primary/pgdata.next" ] && [ ! -e "$R/primary/pgdata.prev" ] && [ ! -e "$R/primary/upgrade" ] &&
		[ "$(cat "$R/primary/pgdata/base/rel1")" = data ]
}

setup
out=$(run upgrade_cluster 17 18 2>&1); rc=$?
if [ $rc -eq 0 ] && openable 18 && [ ! -e "$R/primary/pgdata/orc-analyze-pending" ] &&
	[ -s "$R/state/update_extensions.sql" ] && grep -q 'shared_preload' "$R/primary/pgdata/postgresql.auto.conf" &&
	grep -q -- '--data-checksums' "$R/primary/pgdata/initdb.args"; then ok "upgrade succeeds, swaps, cleans up"; else bad "upgrade: rc=$rc $out"; fi
echo "$out" | grep -q 'step 6/6' && ok "each step logged" || bad "steps not logged"
want="17 7300000000000000001 3 83886120,1 16777216,2 50331648"
[ "$(cat "$R/primary/pgdata/orc-upgraded-from" 2>/dev/null)" = "$want" ] &&
	ok "the upgraded cluster names the data it was upgraded from" ||
	bad "upgraded-from: '$(cat "$R/primary/pgdata/orc-upgraded-from" 2>/dev/null)', want '$want'"

for f in check link initdb start; do
	setup
	out=$(STUB_FAIL=$f run upgrade_cluster 17 18 2>&1); rc=$?
	if [ $rc -eq 1 ] && openable 17; then ok "failed $f rolls back to an intact 17"; else bad "failed $f: rc=$rc $out"; ls -R "$R/primary"; fi
done

# Killed while linking: next start's resume restores pg_control and the old cluster.
setup
STUB_KILL=linking run upgrade_cluster 17 18 >/dev/null 2>&1
[ -e "$R/primary/upgrade" ] && [ -e "$R/primary/pgdata/global/pg_control.old" ] && ok "kill mid-link leaves journal 'building'" || bad "kill mid-link state"
out=$(run upgrade_resume 2>&1)
openable 17 && ok "resume after kill mid-link rolls back: $(echo "$out" | cut -c1-60)..." || bad "resume after kill mid-link: $out"

# Power loss after the commit point, at each rename.
for at in none prev-moved; do
	setup
	run upgrade_cluster 17 18 >/dev/null 2>&1
	# rebuild the state as it was at the commit point
	setup
	mkdir -p "$R/primary/pgdata.next/global" "$R/primary/pgdata.next/base"
	echo 18 >"$R/primary/pgdata.next/PG_VERSION"; : >"$R/primary/pgdata.next/global/pg_control"
	ln "$R/primary/pgdata/base/rel1" "$R/primary/pgdata.next/base/rel1"
	mv "$R/primary/pgdata/global/pg_control" "$R/primary/pgdata/global/pg_control.old"
	echo "17 18 linked" >"$R/primary/upgrade"
	[ "$at" = prev-moved ] && mv "$R/primary/pgdata" "$R/primary/pgdata.prev"
	out=$(run upgrade_resume 2>&1)
	openable 18 && ok "resume after the commit point ($at) completes the swap" || { bad "resume linked $at: $out"; ls -R "$R/primary"; }
done

# Swap done, journal still there (old dir partly deleted).
setup
mv "$R/primary/pgdata" "$R/primary/pgdata.prev"
mkdir -p "$R/primary/pgdata/global" "$R/primary/pgdata/base"; echo 18 >"$R/primary/pgdata/PG_VERSION"; : >"$R/primary/pgdata/global/pg_control"
ln "$R/primary/pgdata.prev/base/rel1" "$R/primary/pgdata/base/rel1"
echo "17 18 linked" >"$R/primary/upgrade"
run upgrade_resume >/dev/null 2>&1
openable 18 && ok "resume after the swap finishes deleting the old cluster" || bad "resume after swap"

# Journal 'building' with no pg_control rename yet.
setup
mkdir -p "$R/primary/pgdata.next"; echo "17 18 building" >"$R/primary/upgrade"
run upgrade_resume >/dev/null 2>&1
openable 17 && ok "resume of 'building' before linking rolls back" || bad "resume building"

# Too little space.
setup
out=$( (SCRIPT_DIR="$T/stubscripts"; PG_PHASE=start; . "$APP/postgres-common.sh"; . "$APP/postgres-position.sh"; . "$APP/postgres-upgrade.sh"
	UPGRADE_MIN_FREE_MB=999999999; pg_bin_of() { echo "$T/bin/$1"; }; OPT_APP_ROOT="$R"; OPT_OS_USER=$(id -un); PG_VERSION_ARG=18; pg_init; pg_init_major
	upgrade_cluster 17 18; echo "rc=$? $UPGRADE_FAILED") 2>&1)
echo "$out" | grep -q 'rc=1 only' && openable 17 && ok "too little space refuses before touching anything" || bad "space: $out"

# A major that is not installed: refused before anything is touched (start never installs).
setup
mv "$T/bin/18/pg_upgrade" "$T/bin/18/pg_upgrade.off"
out=$( (SCRIPT_DIR="$T/stubscripts"; PG_PHASE=start; . "$APP/postgres-common.sh"; . "$APP/postgres-position.sh"; . "$APP/postgres-upgrade.sh"
	pg_bin_of() { echo "$T/bin/$1"; }; OPT_APP_ROOT="$R"; OPT_OS_USER=$(id -un); PG_VERSION_ARG=18; pg_init; pg_init_major
	upgrade_cluster 17 18; echo "rc=$? $UPGRADE_FAILED") 2>&1)
mv "$T/bin/18/pg_upgrade.off" "$T/bin/18/pg_upgrade"
echo "$out" | grep -q 'rc=1 PostgreSQL 17 or 18 is not installed' && openable 17 && ok "a missing major refuses before touching anything" || bad "missing major: $out"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
