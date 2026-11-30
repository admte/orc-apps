#!/bin/sh
set -eu

# Start phase. Prepares this machine's cluster and ends by exec'ing the postmaster under
# the postgres account, so PostgreSQL is the service's own process and the stop signal
# (SIGINT, fast shutdown) reaches it directly. Nothing else runs beside it.
#
# Which machine this is. The primary param says it: true (the default) for the primary,
# false for a replica. The primary keeps its cluster in the durable root and owns the
# superuser login and the database; a replica streams from the first entry of the peers
# list, which by convention names the primary first and then every replica. A primary
# needs no peers list to run alone.
#
# Authentication: the postgres account has no password and is reachable over the Unix
# socket alone. The superuser login the app creates (db_superuser) uses SCRAM, and TLS is
# always on -- a server certificate is generated on first start when none is supplied, and
# pg_hba.conf has only hostssl rules. Replication is authenticated by certificate: a
# replica presents a client certificate, and the primary accepts any certificate the
# configured CA issued, so no replication secret is shared (use a CA scoped to this
# database).
#
# Recovery and durability. Replication is asynchronous, so losing the primary loses at
# most the replication lag -- provided the newest copy is never thrown away:
#
# 1. The machine started with primary=true is always the primary. No replica is promoted,
#    nothing moves the primary, and a running primary keeps running whatever else is
#    unreachable.
# 2. A primary that cannot be sure it holds the newest data proves it before taking
#    writes. A marker in the machine-local state, keyed by the cluster's system identifier,
#    says this machine opened this cluster before (a restart, a reboot): its data is the
#    newest by construction and it asks nobody. Otherwise (a restored cluster, a first
#    start) it asks every peers entry after the first (the first names the primary
#    itself) where its data ends
#    (IDENTIFY_SYSTEM and TIMELINE_HISTORY over a certificate-authenticated replication
#    connection; a machine holding no cluster answers "empty" through a stand-in server).
#    Any machine that does not answer -> WAIT, asking again with a pause doubling from 5 s
#    to 60 s. A machine holding newer data -> copy from the freshest one with pg_basebackup.
#    No data anywhere -> initdb. Existing data is replayed and opened on a new timeline, so
#    every replica can follow it and none can follow it by accident from past its fork.
# 3. A replica never deletes data the primary lacks. It keeps its cluster across restarts
#    and streams when the primary contains its data; copies afresh when its data is
#    provably contained in the primary's (the primary no longer holds the WAL it needs, or
#    upgraded it to a new major); and PARKS -- read-only, disconnected, probe unready, data
#    kept -- when it holds anything the primary does not.
#
# A position is (system identifier, timeline, WAL position); data A contains data B when
# they share the identifier and B's position lies on A's history (postgres-position.sh).
#
# WAL retention. No replication slots: the primary keeps a fixed amount of WAL
# (wal_keep_size, an eighth of the data volume, at most 2 GB) whether or not a replica
# needs it, so no replica can fill the primary's disk. A replica that falls further
# behind than that cannot stream again: its walreceiver keeps failing with "requested WAL
# segment ... has already been removed" and it serves stale reads until it is restarted;
# then its start finds it cannot catch up and copies afresh.
#
# Major versions. The version is the PostgreSQL major. A primary holding data of an older
# major upgrades it in place with pg_upgrade --link (postgres-upgrade.sh has the steps and
# what an interruption does); a replica keeps serving its old copy read-only until the
# primary answers on the new major, then copies afresh once the primary shows its data is
# an upgrade of that copy. Data or a primary of a NEWER major than the one asked for is
# refused with a HOLD: a downgrade needs a dump and a restore.
#
# A full data volume: see pg_disk_check in postgres-common.sh. Each start keeps a reserve
# of the volume, and a start that finds it full gives the reserve back and runs read-only.
#
# Exit or hold. A setup error the same start would hit again (not root, a missing binary,
# a bad value, missing certificates, a replica with no peers list) exits
# non-zero with the reason. A start that stops where exiting could lose data holds
# instead: it logs "HOLD:" with the reason every ten minutes and keeps the server down
# until the app is restarted, because a supervisor may replace a machine whose app keeps
# failing, and a replaced machine takes its data with it. Those are pg_hold's callers:
# data of a newer major than asked for, a cluster that does not start or cannot be read,
# and files in a data directory that are not a cluster. While it holds, waits or copies,
# nothing listens for clients.
#
# Operator escape hatches, one-shot files on the machine itself:
#   touch /var/lib/orc-postgres/force-start     the primary stops waiting for the machines
#       that do not answer and goes on with the freshest data among those that did, its
#       own included; writes only the silent machines hold are given up. With no data among
#       them it creates a NEW, EMPTY database, and says so first.
#   touch /var/lib/orc-postgres/release-parked  a parked replica moves its cluster aside to
#       replica/standby/parked-<time> (kept) and copies afresh from the primary.
#   touch /var/lib/orc-postgres/promote-replica  a machine started as the primary while it
#       holds a replica's copy takes that copy as its data: it moves into the durable root
#       and opens on a new timeline. Without the file such a start exits instead (a
#       replica is never promoted by a flag alone).
#
# Every decision is a log line prefixed "postgres start:", naming each machine and its
# position. Progress goes to stdout (information); HOLD, WAIT, FORCED, PARKED, DISK FULL
# and failed copies go to stderr (warning). The server's own log is routed by
# postgres-log.awk.

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_PHASE=start
# shellcheck source=postgres-common.sh
. "$SCRIPT_DIR/postgres-common.sh"
# shellcheck source=postgres-position.sh
. "$SCRIPT_DIR/postgres-position.sh"
# shellcheck source=postgres-upgrade.sh
. "$SCRIPT_DIR/postgres-upgrade.sh"

PG_FLAGS="version primary peers db-name db-superuser db-password-file max-connections
ca-file server-cert-file server-key-file client-cert-file client-key-file $PG_LOCAL_FLAGS"
pg_parse_args "$@"
pg_init
pg_init_major

# Stops this start for good, without exiting: used only where exiting could lose data
# (see "Exit or hold" above). Everything else that cannot go on exits with pg_fail.
pg_hold() {
	pg_warn "HOLD: $*"
	pg_warn "HOLD: this machine's PostgreSQL stays down until the app is restarted"
	while :; do
		sleep 600
		pg_warn "HOLD: $*"
	done
}

# The bootstrap postmaster's log, in the app's own root rather than the distro's
# /var/log/postgresql, which belongs to the package and may not exist.
BOOTSTRAP_LOG="$APP_ROOT/bootstrap.log"
SEED_INTERVAL=10
# Set by stage_tls: whether a CA was supplied, which is what makes certificate
# authentication -- and therefore replication -- possible.
PG_HAVE_CA=no
PG_HAVE_CLIENT=no

if [ "$(id -u)" -ne 0 ] && [ "$(id -un)" != "$PG_OS_USER" ]; then
	pg_fail "must run as root"
fi
[ "$(id -u)" -ne 0 ] || pg_need setpriv
[ -x "$PG_BIN/postgres" ] || pg_fail "no install found; install must run first bin=$PG_BIN"
id "$PG_OS_USER" >/dev/null 2>&1 || pg_fail "the $PG_OS_USER account is missing"

DB_SUPERUSER=${DB_SUPERUSER:-admin}
DB_NAME=${DB_NAME:-app}
MAX_CONNECTIONS=${MAX_CONNECTIONS:-100}
case "$MAX_CONNECTIONS" in
'' | *[!0-9]*) pg_fail "max_connections must be a positive whole number, got '$MAX_CONNECTIONS'" ;;
esac
[ "$MAX_CONNECTIONS" -ge 1 ] || pg_fail "max_connections must be a positive whole number, got '$MAX_CONNECTIONS'"
case "$DB_SUPERUSER" in
"$PG_OS_USER" | "$REPLICATION_ROLE")
	pg_fail "db_superuser cannot be '$DB_SUPERUSER': that name is kept for the app's own use; choose another"
	;;
esac

# The superuser's password, from the file --db-password-file names, or empty when none
# was given. Whoever starts the app supplies the file at every start, so it is read here,
# as the start runs, and never kept. A start without it is not an error once the cluster
# exists: the login is already there.
app_password() {
	if [ -z "${DB_PASSWORD_FILE:-}" ] || [ ! -r "$DB_PASSWORD_FILE" ]; then
		return 0
	fi
	tr -d '\r\n' <"$DB_PASSWORD_FILE"
}

# Copies one supplied PEM into the postgres account's TLS directory, and reports
# whether there was one. A caller's own file is typically unreadable to the postgres
# account, and PostgreSQL insists the server key be owned by the database user and be
# 0600; re-staged on every start, because certificates are short-lived and a renewal
# reaches this app as a restart. Never deletes: what to do about a file that is no
# longer supplied differs per file, so that is the caller's call.
stage_pem() {
	dest="$TLS_DIR/$2"
	eval "src=\${$1:-}"
	if [ -z "$src" ] || [ ! -s "$src" ]; then
		return 1
	fi
	cat "$src" >"$dest"
	chmod 0600 "$dest"
	chown "$PG_OS_USER:" "$dest"
	return 0
}

# Forgets a staged file that is no longer supplied, so a deployment that stops sending
# one is not left running on yesterday's copy.
drop_pem() {
	rm -f "$TLS_DIR/$1"
}

# A certificate for the listener when the deployment supplies none. Generated once and
# reused, so clients are not asked to trust a new key on every restart. Self-signed, so
# a client verifies nothing beyond the connection being encrypted (sslmode=require);
# supply server_cert, server_key and ca to get a verifiable one.
generate_server_cert() {
	pg_need openssl
	cn=$(hostname 2>/dev/null || echo postgres)
	pg_note "no server certificate supplied; generating a self-signed one cn=$cn"
	openssl req -new -x509 -days 3650 -nodes -subj "/CN=$cn" \
		-keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.crt" >/dev/null 2>&1 ||
		pg_fail "could not generate a self-signed server certificate"
	chmod 0600 "$TLS_DIR/server.key" "$TLS_DIR/server.crt"
	chown "$PG_OS_USER:" "$TLS_DIR/server.key" "$TLS_DIR/server.crt"
	: >"$TLS_DIR/server.self-signed"
}

stage_tls() {
	mkdir -p "$TLS_DIR"
	chown "$PG_OS_USER:" "$TLS_DIR"
	chmod 0700 "$TLS_DIR"

	if stage_pem CA_FILE ca.pem; then
		PG_HAVE_CA=yes
	else
		drop_pem ca.pem
	fi

	# A supplied pair replaces a generated one and vice versa, so switching either way
	# takes effect on the next start rather than leaving yesterday's certificate behind.
	if stage_pem SERVER_CERT_FILE server.crt && stage_pem SERVER_KEY_FILE server.key; then
		rm -f "$TLS_DIR/server.self-signed"
	elif [ -s "$TLS_DIR/server.crt" ] && [ -s "$TLS_DIR/server.key" ] &&
		[ -e "$TLS_DIR/server.self-signed" ]; then
		pg_note "reusing the generated server certificate"
	else
		generate_server_cert
	fi

	# A replica dials the primary, so the client identity is required there; the primary
	# uses it only to ask the other machines where their data ends.
	if stage_pem CLIENT_CERT_FILE client.crt && stage_pem CLIENT_KEY_FILE client.key; then
		PG_HAVE_CLIENT=yes
	else
		drop_pem client.crt
		drop_pem client.key
	fi
	pg_note "staged the TLS material dir=$TLS_DIR ca=$PG_HAVE_CA client=$PG_HAVE_CLIENT"
}

# Which machine this is, from the primary param; a replica needs the primary's name (the
# first peers entry) and the certificates to reach it.
identify() {
	pg_role "$PEERS_CACHE"
	PRIMARY_ENTRY=""
	[ ! -s "$PEERS_CACHE" ] || PRIMARY_ENTRY=$(sed -n 1p "$PEERS_CACHE")
	if pg_is_primary; then
		pg_note "this machine is the primary"
		return 0
	fi
	[ -n "$PRIMARY_ENTRY" ] ||
		pg_fail "this machine is a replica (primary=false) but no peers list names the primary to copy from; give peers, with the primary first"
	pg_note "this machine is a replica of $PRIMARY_ENTRY, the first peers entry"
	[ "$PG_HAVE_CLIENT" = yes ] ||
		pg_fail "this machine is a replica: it needs client_cert and client_key to authenticate to the primary"
	[ "$PG_HAVE_CA" = yes ] ||
		pg_fail "this machine is a replica: it needs ca to verify the primary"
}

# Memory and WAL sizes from this machine, in MB, into TUNE_* for write_config.
#   shared_buffers        25 % of memory
#   effective_cache_size  75 % of memory
#   maintenance_work_mem  1/16 of memory, 64 MB to 1 GB
#   max_wal_size          a quarter of the data directory's file system, 96 MB to 4 GB:
#                         room for bulk loads to checkpoint on time rather than on size,
#                         without letting pg_wal take over a small volume
#   min_wal_size          an eighth of that, at least 32 MB (two segments)
#   wal_keep_size         an eighth of the file system, 96 MB to 2 GB: the WAL the primary
#                         keeps for replicas that fall behind or restart (no slots). Never
#                         more than max_wal_size, so pg_wal stays near max_wal_size and
#                         the disk reserve's 2 % stays on top of it
size_from_machine() {
	mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || true)
	case "$mem_kb" in '' | *[!0-9]*) mem_kb=1048576 ;; esac
	mem_mb=$((mem_kb / 1024))
	TUNE_SHARED_BUFFERS_MB=$((mem_mb / 4))
	[ "$TUNE_SHARED_BUFFERS_MB" -ge 16 ] || TUNE_SHARED_BUFFERS_MB=16
	TUNE_CACHE_MB=$((mem_mb * 3 / 4))
	[ "$TUNE_CACHE_MB" -ge 64 ] || TUNE_CACHE_MB=64
	TUNE_MAINTENANCE_MB=$(clamp $((mem_mb / 16)) 64 1024)

	fs_kb=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $2 }')
	case "$fs_kb" in '' | *[!0-9]*) fs_kb=4194304 ;; esac
	TUNE_MAX_WAL_MB=$(clamp $((fs_kb / 1024 / 4)) 96 4096)
	TUNE_MIN_WAL_MB=$(clamp $((TUNE_MAX_WAL_MB / 8)) 32 1024)
	TUNE_WAL_KEEP_MB=$(clamp $((fs_kb / 1024 / 8)) 96 2048)
	[ "$TUNE_WAL_KEEP_MB" -le "$TUNE_MAX_WAL_MB" ] || TUNE_WAL_KEEP_MB=$TUNE_MAX_WAL_MB
	pg_note "sized from the machine memory=${mem_mb}MB fs=$((fs_kb / 1024))MB shared_buffers=${TUNE_SHARED_BUFFERS_MB}MB effective_cache_size=${TUNE_CACHE_MB}MB max_wal_size=${TUNE_MAX_WAL_MB}MB wal_keep_size=${TUNE_WAL_KEEP_MB}MB"
}

clamp() {
	if [ "$1" -lt "$2" ]; then
		echo "$2"
	elif [ "$1" -gt "$3" ]; then
		echo "$3"
	else
		echo "$1"
	fi
}

# Each start that is handed the peers list keeps a copy outside the durable root, and a
# start without one (run by hand, or with the flag left out) uses that copy.
stage_peers() {
	mkdir -p "$STATE_DIR"
	chmod 0755 "$STATE_DIR"
	# awk ends every line with a newline, the last one included: the list arrives
	# without a final one, and `read` drops a last line that has none.
	if [ -n "$PEERS" ]; then
		printf '%s\n' "$PEERS" | tr -d '\r' | awk 'NF { print $1 }' >"$PEERS_CACHE.new"
		mv -f "$PEERS_CACHE.new" "$PEERS_CACHE"
	fi
	if [ -s "$PEERS_CACHE" ]; then
		pg_note "peers: $(tr '\n' ' ' <"$PEERS_CACHE")"
	fi
}

# The settings this app owns, written to an include directory so the files initdb (or
# pg_basebackup) produced stay untouched, and regenerated on every start. The role decides
# the rest: a primary has no standby settings; a standby streams from the primary; a
# parked standby has nothing to stream from. postgresql.auto.conf is
# read after this directory, so any connection settings an older version or a copy left
# there are removed first.
write_config() {
	pgdata=$1
	role=$2
	conf_dir="$pgdata/conf.d"
	mkdir -p "$conf_dir"
	size_from_machine "$pgdata"
	if ! grep -q "^include_dir = 'conf.d'" "$pgdata/postgresql.conf"; then
		printf "\n# Settings managed by the postgres app.\ninclude_dir = 'conf.d'\n" >>"$pgdata/postgresql.conf"
	fi
	if [ -f "$pgdata/postgresql.auto.conf" ]; then
		sed -i '/^[[:space:]]*primary_conninfo[[:space:]]*=/d; /^[[:space:]]*primary_slot_name[[:space:]]*=/d' \
			"$pgdata/postgresql.auto.conf"
	fi
	cat >"$conf_dir/orc.conf" <<CONF
# Written by the postgres app on every start. Edits here are lost on restart.
listen_addresses = '*'
port = $PG_PORT
unix_socket_directories = '$PG_SOCKET_DIR'
max_connections = $MAX_CONNECTIONS
cluster_name = '$CLUSTER_NAME'

ssl = on
ssl_cert_file = '$TLS_DIR/server.crt'
ssl_key_file = '$TLS_DIR/server.key'
ssl_min_protocol_version = 'TLSv1.2'
password_encryption = scram-sha-256

# Streaming replication, with no replication slots: the primary keeps wal_keep_size of
# WAL for its replicas, sized from the data volume, and never more. A replica further
# behind than that copies afresh at its next start.
wal_level = replica
max_wal_senders = 16
wal_keep_size = '${TUNE_WAL_KEEP_MB}MB'
hot_standby = on
hot_standby_feedback = on
recovery_target_timeline = 'latest'

# Sized from this machine: memory for the caches, the data directory's file system for
# WAL. The defaults are for a 128 MB machine; a 1 GB max_wal_size made a bulk load
# checkpoint every few seconds. Change any of them with ALTER SYSTEM, which is read
# after this file.
shared_buffers = '${TUNE_SHARED_BUFFERS_MB}MB'
effective_cache_size = '${TUNE_CACHE_MB}MB'
maintenance_work_mem = '${TUNE_MAINTENANCE_MB}MB'
max_wal_size = '${TUNE_MAX_WAL_MB}MB'
min_wal_size = '${TUNE_MIN_WAL_MB}MB'
checkpoint_timeout = '15min'
checkpoint_completion_target = 0.9

# A segment no longer needed is deleted at the checkpoint rather than renamed and kept
# for reuse. Kept segments are rewritten with new WAL as they are reused, so under writes
# every capture carried pg_wal at close to max_wal_size, nearly all of it spares; with
# them deleted, a capture after the pre-capture checkpoint holds only the WAL still
# needed. Write throughput measured the same either way. min_wal_size is moot with it.
wal_recycle = off

# Logs go to the service's stderr, through the filter that sets each line's level.
log_destination = 'stderr'
logging_collector = off
log_line_prefix = '%m [%p] %q%u@%d '
CONF
	if [ "$PG_HAVE_CA" = yes ]; then
		echo "ssl_ca_file = '$TLS_DIR/ca.pem'" >>"$conf_dir/orc.conf"
	fi
	# What an upgraded cluster was upgraded from, readable by a replica over its
	# replication connection (postgres-upgrade.sh).
	if [ -s "$pgdata/$UPGRADED_FROM_FILE" ]; then
		echo "$UPGRADED_FROM_SETTING = '$(tr -d "\r\n'" <"$pgdata/$UPGRADED_FROM_FILE")'" >>"$conf_dir/orc.conf"
	fi

	rm -f "$conf_dir/orc-standby.conf"
	case "$role" in
	primary)
		rm -f "$pgdata/standby.signal" "$pgdata/recovery.signal"
		;;
	standby)
		{
			echo "# Written by the postgres app on every start. Edits here are lost on restart."
			echo "primary_conninfo = '$(primary_conninfo)'"
		} >"$conf_dir/orc-standby.conf"
		: >"$pgdata/standby.signal"
		;;
	parked | recovering)
		# A standby with nothing to stream from: it replays what it holds and serves it
		# read-only, and answers where its data ends.
		: >"$pgdata/standby.signal"
		;;
	esac

	# Order matters: the first matching line decides. The superuser and the replication
	# role are refused over the network before the general rules, so neither can be
	# reached with a password even if one were ever set. Plain TCP is never matched, so
	# every network client speaks TLS.
	hba_line() {
		printf '%-10s %-13s %-20s %-9s %s\n' "$1" "$2" "$3" "$4" "$5" >>"$pgdata/pg_hba.conf"
	}
	cat >"$pgdata/pg_hba.conf" <<HBA
# Written by the postgres app on every start. Edits here are lost on restart.
HBA
	hba_line "# TYPE" DATABASE USER ADDRESS METHOD
	hba_line local all "$PG_OS_USER" "" peer
	hba_line local all "$REPLICATION_ROLE" "" reject
	hba_line local all all "" scram-sha-256
	hba_line hostssl all "$PG_OS_USER" all reject
	hba_line hostssl all "$REPLICATION_ROLE" all reject
	# Certificate authentication needs a CA to verify against, so replication is offered
	# only once one is configured. A primary running alone has no replicas and needs no CA.
	if [ "$PG_HAVE_CA" = yes ]; then
		hba_line hostssl replication "$REPLICATION_ROLE" all "cert map=$IDENT_MAP"
	fi
	hba_line hostssl all all all scram-sha-256

	write_ident "$pgdata"
	chown -R "$PG_OS_USER:" "$conf_dir" "$pgdata/postgresql.conf" "$pgdata/pg_hba.conf" "$pgdata/pg_ident.conf"
	[ ! -e "$pgdata/standby.signal" ] || chown "$PG_OS_USER:" "$pgdata/standby.signal"
	chmod 0600 "$pgdata/pg_hba.conf" "$pgdata/pg_ident.conf"
}

# Any client certificate the configured CA issued may replicate; which certificates
# exist is the CA's business, not this file's. Scope the CA accordingly.
write_ident() {
	{
		echo "# Written by the postgres app on every start. Edits here are lost on restart."
		printf '%-14s %-18s %s\n' "# MAPNAME" SYSTEM-USERNAME PG-USERNAME
		printf '%-14s %-18s %s\n' "$IDENT_MAP" '/^.*$' "$REPLICATION_ROLE"
	} >"$1/pg_ident.conf"
}



prepare_dir() {
	mkdir -p "$1"
	chown "$PG_OS_USER:" "$1"
	chmod 0700 "$1"
}

# A cluster's system identifier, from its control file.
cluster_sysid() {
	LC_ALL=C pg_as_postgres "$PG_BIN/pg_controldata" -D "$1" 2>/dev/null |
		sed -n 's/^Database system identifier:[[:space:]]*//p'
}

# Stops a postmaster this script started on the given directory, if one runs. The wait
# stays inside the service's stop grace (120 s), so a stop during a start still ends
# with this script.
stop_server() {
	if pg_running "$1"; then
		pg_as_postgres "$PG_BIN/pg_ctl" stop -w -t 90 -s -m fast -D "$1" >/dev/null 2>&1 || true
	fi
}

# A postmaster on the given directory for this script's own use: Unix socket only, so
# no client and no other machine can reach it.
start_private() {
	pgdata=$1
	shift
	mkdir -p "$(dirname "$BOOTSTRAP_LOG")"
	: >"$BOOTSTRAP_LOG"
	chown "$PG_OS_USER:" "$BOOTSTRAP_LOG"
	pg_as_postgres "$PG_BIN/pg_ctl" start -w -t 3600 -s -D "$pgdata" -l "$BOOTSTRAP_LOG" \
		-o "-c listen_addresses='' -c unix_socket_directories='$PG_SOCKET_DIR' $*" || return
	# Crash recovery runs here, before the server the service runs, so this log is the
	# only place it shows. Information, not a warning: a cluster restored from a capture
	# of a running server recovers the same way.
	if grep -q 'not properly shut down' "$BOOTSTRAP_LOG"; then
		pg_note "the cluster was not shut down cleanly (the server was killed, the machine stopped, or it was restored from a capture); PostgreSQL recovered from its WAL: $(grep -E 'redo (starts|done|is not required)' "$BOOTSTRAP_LOG" | sed 's/^.*LOG:  //' | tr '\n' ' ')"
	fi
}

psql_local() {
	pg_as_postgres "$PG_BIN/psql" -X -q -w -h "$PG_SOCKET_DIR" -p "$PG_PORT" "$@"
}

# ---------------------------------------------------------------------------------------
# The primary

start_primary() {
	pgdata=$PRIMARY_PGDATA
	pg_note "primary pgdata=$pgdata"
	prepare_dir "$PRIMARY_ROOT"
	password=$(app_password)
	promote=no
	UPGRADE_FAILED=""
	PROMOTE_COPY=no
	# Before any server starts on the data: crash recovery needs room too.
	pg_disk_check "$PRIMARY_ROOT"
	take_replica_copy

	upgrade_resume
	if [ -s "$pgdata/PG_VERSION" ]; then
		have=$(cluster_major "$pgdata")
		refuse_newer "$have" "the stored cluster"
		# Everything run on the stored cluster before an upgrade -- reading its position,
		# replaying, promoting -- uses its own major's binaries.
		pg_use_major "$have"
		adopt_cluster "$pgdata"
	fi

	others=$(pg_other_entries "$PEERS_CACHE")
	sysid=""
	[ ! -s "$pgdata/PG_VERSION" ] || sysid=$(cluster_sysid "$pgdata")
	if [ -n "$sysid" ] && [ -s "$PRIMARY_OPEN" ] && [ "$(cat "$PRIMARY_OPEN")" = "$sysid" ]; then
		pg_note "this machine opened this cluster before; its data is the newest, asking nobody"
	elif [ -z "$others" ]; then
		pg_note "no other machines listed; this machine's data is the database's"
	else
		if [ "$PG_HAVE_CA" != yes ] || [ "$PG_HAVE_CLIENT" != yes ]; then
			pg_fail "the primary must ask the other machines where their data ends, which needs ca, client_cert and client_key"
		fi
		: >"$RECOVERING"
		primary_decide "$pgdata" "$others"
	fi
	# A promoted replica's copy always opens on a new timeline, whoever was asked.
	[ "$PROMOTE_COPY" = no ] || [ ! -s "$pgdata/PG_VERSION" ] || promote=yes

	if [ ! -s "$pgdata/PG_VERSION" ]; then
		pg_bin_for "$PG_MAJOR"
		init_cluster "$pgdata" "$password"
	fi

	have=$(cluster_major "$pgdata")
	# Without a version asked for, the data keeps the major it has, whatever it was copied
	# from: nothing upgrades unasked.
	[ "$PG_MAJOR_EXPLICIT" = yes ] || PG_MAJOR=$have
	if [ "$have" -lt "$PG_MAJOR" ]; then
		: >"$RECOVERING"
		pg_use_major "$have"
		if [ "$promote" = yes ]; then
			# Existing data opens on a new timeline before anything else happens to it, on
			# the major it was written with.
			write_config "$pgdata" primary
			: >"$pgdata/standby.signal"
			open_session "$pgdata" "$password" yes
			promote=no
		fi
		upgrade_cluster "$have" "$PG_MAJOR" || pg_warn "upgrade: NOT UPGRADED: $UPGRADE_FAILED; this machine keeps serving PostgreSQL $have and tries again on its next restart"
	fi
	pg_bin_for "$(cluster_major "$pgdata")"

	write_config "$pgdata" primary
	[ "$promote" = no ] || : >"$pgdata/standby.signal"
	open_session "$pgdata" "$password" "$promote"
	password=""
	cluster_sysid "$pgdata" >"$PRIMARY_OPEN"
	rm -f "$RECOVERING"
	if [ "$PG_READ_ONLY" = yes ]; then
		pg_warn "starting the primary READ-ONLY (PostgreSQL $(cluster_major "$pgdata")): the data volume is full; see DISK FULL above"
	else
		pg_note "starting the primary (PostgreSQL $(cluster_major "$pgdata"))"
	fi
	exec_postgres "$pgdata"
}

# Data, or a primary, of a newer major than the one asked for: a downgrade, which only a
# dump and a restore can do. Held rather than attempted, and the data is left untouched:
# exiting would invite a replacement of this machine, and its data with it.
refuse_newer() {
	[ "$1" -gt "$PG_MAJOR" ] || return 0
	pg_hold "$2 is PostgreSQL $1 and this app is set to $PG_MAJOR: moving to an older major is refused, because it needs a dump and a restore (pg_dump on $1, restored into a new $PG_MAJOR database). Set the version back to $1 to keep running"
}

# A restored or crash-stopped cluster may carry a pid file from a postmaster that no
# longer exists, and a restore may have changed its owner.
adopt_cluster() {
	if [ -e "$1/postmaster.pid" ] && ! pg_running "$1"; then
		pg_note "removing a stale postmaster.pid"
		rm -f "$1/postmaster.pid"
	fi
	if [ "$(stat -c %U "$1")" != "$PG_OS_USER" ]; then
		pg_note "taking ownership of the stored cluster for $PG_OS_USER"
		chown -R "$PG_OS_USER:" "$1"
	fi
	chmod 0700 "$1"
}

init_cluster() {
	pgdata=$1
	[ -n "$2" ] || pg_fail "a password is required to create the cluster: give db_password, as a file holding it (--db-password-file=<path>)"
	if [ -d "$pgdata" ] && [ -n "$(ls -A "$pgdata")" ]; then
		pg_hold "$pgdata holds files but no PostgreSQL cluster; refusing to initialize over them"
	fi
	prepare_dir "$pgdata"
	pg_note "initializing a new cluster"
	# No --pwfile: the superuser gets no password, on purpose. Host access is closed
	# until pg_hba.conf is written. Its report is routine; it is shown only on failure.
	if ! pg_as_postgres "$PG_BIN/initdb" -D "$pgdata" \
		--auth-local=peer --auth-host=reject \
		--encoding=UTF8 --locale=C.UTF-8 --data-checksums >"$STATE_DIR/initdb.log" 2>&1; then
		cat "$STATE_DIR/initdb.log" >&2
		pg_fail "initdb failed"
	fi
	rm -f "$STATE_DIR/initdb.log"
}

# The primary without proof that it holds the newest data: ask every other machine where
# its data ends, and go on only when every machine that may hold newer data has answered.
# Leaves the cluster to open in $pgdata (or nothing, for a new database) and sets
# promote=yes when existing data must start a new timeline before it opens.
primary_decide() {
	pgdata=$1
	others=$2
	ask_dir="$STATE_DIR/ask"
	pause=5
	round=0
	while :; do
		round=$((round + 1))
		rm -rf "$ask_dir"
		mkdir -p "$ask_dir"

		have_local=no
		LOCAL_MAJOR=0
		if [ -s "$pgdata/PG_VERSION" ]; then
			LOCAL_MAJOR=$(cluster_major "$pgdata")
			pg_use_major "$LOCAL_MAJOR"
			if pg_local_position "$pgdata"; then
				have_local=yes
				local_desc=$(pg_show_position "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN")
			else
				pg_hold "the cluster in $pgdata has a control file that cannot be read; move it away by hand to let this machine decide again"
			fi
		elif [ -d "$pgdata" ] && [ -n "$(ls -A "$pgdata" 2>/dev/null)" ]; then
			pg_hold "$pgdata holds files but no PostgreSQL cluster; move them away by hand to let this machine decide again"
		fi

		unknown="" report="" candidates=0 n=0
		for peer in $others; do
			n=$((n + 1))
			pg_ask_peer "$peer"
			case "$ASK_KIND" in
			unknown)
				unknown="$unknown $peer"
				report="$report; $peer: unknown, $ASK_REASON"
				;;
			empty)
				report="$report; $peer: empty"
				;;
			data)
				refuse_newer "$ASK_MAJOR" "the data on $peer"
				desc="PostgreSQL $ASK_MAJOR, $(pg_show_position "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN")"
				CONTAINS_HISTORY=$LOCAL_HISTORY
				if [ "$have_local" = yes ] &&
					pg_contains_major "$LOCAL_MAJOR" "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN" "$ASK_MAJOR" "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN"; then
					report="$report; $peer: $desc, contained in this machine's"
				else
					CONTAINS_HISTORY=$ASK_HISTORY
					if [ "$have_local" = no ] ||
						pg_contains_major "$ASK_MAJOR" "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN" "$LOCAL_MAJOR" "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN"; then
						report="$report; $peer: $desc, newer"
						candidates=$((candidates + 1))
						echo "$peer $ASK_MAJOR $ASK_SYSID $ASK_TLI $ASK_LSN" >"$ask_dir/$candidates"
						printf '%s\n' "$ASK_HISTORY" >"$ask_dir/$candidates.history"
					else
						report="$report; $peer: $desc, DIVERGED from this machine's data (not used)"
					fi
				fi
				;;
			esac
		done
		if [ "$have_local" = yes ]; then
			report="this machine: PostgreSQL $LOCAL_MAJOR, $local_desc$report"
		else
			report="this machine: no cluster$report"
		fi

		# The freshest candidate is the one containing every other; candidates that do
		# not line up are a conflict only an operator can settle.
		source="" conflict=no
		i=1
		while [ "$i" -le "$candidates" ]; do
			read -r c_peer c_major c_sysid c_tli c_lsn <"$ask_dir/$i"
			CONTAINS_HISTORY=$(cat "$ask_dir/$i.history")
			all=yes
			j=1
			while [ "$j" -le "$candidates" ]; do
				read -r _ o_major o_sysid o_tli o_lsn <"$ask_dir/$j"
				pg_contains_major "$c_major" "$c_sysid" "$c_tli" "$c_lsn" "$o_major" "$o_sysid" "$o_tli" "$o_lsn" || all=no
				j=$((j + 1))
			done
			if [ "$all" = yes ]; then
				source=$i
				break
			fi
			i=$((i + 1))
		done
		if [ "$candidates" -gt 0 ] && [ -z "$source" ]; then
			conflict=yes
		fi

		forced=no
		if [ -e "$FORCE_START" ]; then
			rm -f "$FORCE_START"
			forced=yes
		fi

		if [ "$forced" = no ] && { [ -n "$unknown" ] || [ "$conflict" = yes ]; }; then
			count=$(echo "$unknown" | wc -w)
			why="$count of $n machines unknown"
			[ "$conflict" = no ] || why="$why, and the machines ahead of this one hold data that diverged from each other"
			pg_warn "WAIT round $round: $why: $report; asking again in ${pause}s; to stop waiting: touch $FORCE_START"
			sleep "$pause"
			pause=$((pause * 2))
			[ "$pause" -le 60 ] || pause=60
			continue
		fi

		if [ "$forced" = yes ]; then
			pg_warn "FORCED by $FORCE_START: going on without$unknown; writes only they hold are given up: $report"
			if [ "$conflict" = yes ]; then
				# Of candidates that diverged from each other, take the newest major, then
				# the newest timeline, then the furthest position.
				source=$(for f in "$ask_dir"/[0-9]*; do
					case "$f" in *.history) continue ;; esac
					read -r _ m _ t l <"$f"
					echo "$m $t $l $(basename "$f")"
				done | sort -k1,1n -k2,2n -k3,3n | tail -n 1 | cut -d' ' -f4)
			fi
		else
			pg_note "decided: $report"
		fi

		if [ -n "$source" ]; then
			read -r c_peer c_major c_sysid c_tli c_lsn <"$ask_dir/$source"
			# The copy is made with the source's own major.
			pg_use_major "$c_major"
			if [ "$have_local" = yes ]; then
				pg_note "copying from $c_peer ($(pg_show_position "$c_sysid" "$c_tli" "$c_lsn"); this machine $local_desc)"
			else
				pg_note "copying from $c_peer ($(pg_show_position "$c_sysid" "$c_tli" "$c_lsn"); this machine holds no cluster)"
			fi
			if ! copy_from "$c_peer" "$pgdata"; then
				pg_warn "the copy from $c_peer failed; deciding again"
				sleep "$pause"
				continue
			fi
			promote=yes
		elif [ "$have_local" = yes ]; then
			promote=yes
		elif [ "$forced" = yes ]; then
			pg_warn "FORCED with no data on any machine that answered: creating a NEW, EMPTY database"
		else
			pg_note "no machine holds data: creating a new database"
		fi
		rm -rf "$ask_dir"
		return 0
	done
}

# Replaces this machine's cluster with a copy of a peer's. The local cluster is provably
# contained in the source's (or absent), and the durable root holds one cluster, so it is
# discarded first; the capture hook refuses while $RECOVERING exists, so the half-built
# copy never becomes a restore point.
copy_from() {
	peer=$1
	pgdata=$2
	stop_server "$pgdata"
	rm -rf "$pgdata"
	prepare_dir "$pgdata"
	log="$STATE_DIR/copy.log"
	if ! pg_as_postgres "$PG_BIN/pg_basebackup" -D "$pgdata" -X stream --checkpoint=fast \
		--no-password -d "$(pg_peer_conninfo "$peer")" 2>"$log"; then
		pg_warn "pg_basebackup from $peer failed: $(tail -n 3 "$log" | tr '\n' ' ')"
		rm -rf "$pgdata"
		prepare_dir "$pgdata"
		return 1
	fi
	# The copy is of a standby: drop its standby settings, so it opens as nothing but
	# what this machine makes of it.
	rm -f "$pgdata/standby.signal" "$pgdata/recovery.signal" "$pgdata/conf.d/orc-standby.conf"
	pg_note "copied from $peer"
	return 0
}

# One private session on the primary's cluster before it opens: replay and start a new
# timeline when asked (promote=yes), reconcile the roles and the database when a password
# was supplied, and drop replication slots earlier versions of this app left behind.
open_session() {
	pgdata=$1
	password=$2
	promote=$3
	password_file="$TLS_DIR/app.password"
	if [ -n "$password" ]; then
		(
			umask 077
			printf '%s' "$password" >"$password_file"
		)
		chown "$PG_OS_USER:" "$password_file"
	fi
	if ! start_private "$pgdata"; then
		rm -f "$password_file"
		cat "$BOOTSTRAP_LOG" >&2
		pg_hold "the cluster did not start"
	fi
	status=0
	if [ "$promote" = yes ]; then
		pg_note "replaying the data this machine holds, then starting a new timeline"
		if pg_as_postgres "$PG_BIN/pg_ctl" promote -w -t 3600 -s -D "$pgdata"; then
			pg_note "on a new timeline: $(psql_local -d postgres -A -t -c "SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int || ', at ' || pg_current_wal_lsn()" 2>/dev/null || echo '?')"
		else
			status=1
			pg_warn "promotion failed"
		fi
	fi
	if [ "$status" -eq 0 ] && [ -n "$password" ]; then
		pg_note "reconciling roles and the database over the socket"
		# The superuser login is a PostgreSQL superuser, as in the official container image,
		# and owns the database.
		psql_local -v ON_ERROR_STOP=1 -d postgres \
			-v replicator="$REPLICATION_ROLE" -v superuser="$DB_SUPERUSER" -v app_db="$DB_NAME" \
			-v password_file="$password_file" \
			>/dev/null <<'SQL' || status=$?
\set pw `cat :'password_file'`
SELECT format('CREATE ROLE %I WITH REPLICATION LOGIN', :'replicator')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'replicator')
\gexec
SELECT format('CREATE ROLE %I WITH SUPERUSER LOGIN', :'superuser')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'superuser')
\gexec
SELECT format('ALTER ROLE %I WITH SUPERUSER LOGIN PASSWORD %L', :'superuser', :'pw')
\gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'app_db', :'superuser')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'app_db')
\gexec
SELECT format('ALTER DATABASE %I OWNER TO %I', :'app_db', :'superuser')
\gexec
SQL
		[ "$status" -ne 0 ] || pg_note "roles reconciled superuser=$DB_SUPERUSER db=$DB_NAME replication_role=$REPLICATION_ROLE"
	elif [ "$status" -eq 0 ]; then
		pg_note "no password supplied this start; leaving the existing roles as they are"
	fi
	rm -f "$password_file"
	ext_sql="$STATE_DIR/update_extensions.sql"
	if [ "$status" -eq 0 ] && [ "$promote" = no ] && [ -s "$ext_sql" ]; then
		# Written by pg_upgrade: ALTER EXTENSION ... UPDATE for each extension whose new
		# major ships a newer version.
		chown "$PG_OS_USER:" "$ext_sql"
		if psql_local -v ON_ERROR_STOP=1 -d postgres -f "$ext_sql" >/dev/null 2>"$STATE_DIR/update_extensions.log"; then
			pg_note "upgrade: extensions updated to the versions PostgreSQL $(cluster_major "$pgdata") ships"
		else
			pg_warn "upgrade: updating the extensions failed (run $ext_sql.done by hand): $(tail -n 2 "$STATE_DIR/update_extensions.log" | tr '\n' ' ')"
		fi
		mv -f "$ext_sql" "$ext_sql.done"
	fi
	[ "$status" -ne 0 ] || drop_old_slots || status=$?
	stop_server "$pgdata"
	if [ "$status" -ne 0 ]; then
		cat "$BOOTSTRAP_LOG" >&2
		pg_hold "preparing the primary failed (exit $status)"
	fi
}

# Earlier versions of this app held a physical replication slot per replica: replica_<N>,
# or the replica's peers entry in lower case with every other character made _. Nothing
# streams through them any more, and a slot left behind would pin WAL for good, so each
# start drops the inactive ones. Slots of any other name are left alone.
drop_old_slots() {
	names=" "
	if [ -s "$PEERS_CACHE" ]; then
		names=" $(tr 'A-Z' 'a-z' <"$PEERS_CACHE" | sed 's/[^a-z0-9_]/_/g' | tr '\n' ' ')"
	fi
	for slot in $(psql_local -d postgres -A -t -c \
		"SELECT slot_name FROM pg_replication_slots WHERE slot_type = 'physical' AND NOT active"); do
		case "$slot" in
		replica_[0-9]*) ;;
		*)
			case "$names" in *" $slot "*) ;; *) continue ;; esac
			;;
		esac
		pg_note "dropping replication slot $slot, left by an earlier version of this app; nothing uses it"
		# Slot names are lower-case letters, digits and _ only, so the quoting is safe.
		psql_local -d postgres -c "SELECT pg_drop_replication_slot('$slot')" >/dev/null || true
	done
}

# ---------------------------------------------------------------------------------------
# Replicas

start_replica() {
	pgdata=$REPLICA_PGDATA
	pg_note "replica of $PRIMARY_ENTRY pgdata=$pgdata"
	prepare_dir "$REPLICA_ROOT"
	prepare_dir "$REPLICA_LOCAL"
	rm -f "$RECOVERING" "$PRIMARY_OPEN"
	# Before any server starts on the data: replaying WAL needs room too. A replica is
	# read-only anyway; on a full volume it only gives its reserve back and reports unready.
	pg_disk_check "$REPLICA_ROOT"

	if [ -e "$RELEASE_PARKED" ]; then
		rm -f "$RELEASE_PARKED"
		if [ -e "$pgdata" ]; then
			aside="$REPLICA_LOCAL/parked-$(date -u +%Y%m%dT%H%M%SZ)"
			mv "$pgdata" "$aside"
			pg_note "released by $RELEASE_PARKED: this replica's cluster is kept at $aside (remove it when done); copying afresh"
		fi
		rm -f "$PARKED"
	fi

	have_local=no
	local_major=0
	if [ -s "$pgdata/PG_VERSION" ]; then
		local_major=$(cluster_major "$pgdata")
		pg_use_major "$local_major"
		adopt_cluster "$pgdata"
		if pg_local_position "$pgdata"; then
			have_local=yes
		else
			aside="$REPLICA_LOCAL/unreadable-$(date -u +%Y%m%dT%H%M%SZ)"
			rm -rf "$REPLICA_LOCAL"/unreadable-*
			mv "$pgdata" "$aside"
			pg_warn "this replica's control file cannot be read; its files are kept at $aside and it copies afresh"
		fi
	elif [ -d "$pgdata" ]; then
		rm -rf "$pgdata"
	fi

	if [ "$have_local" = no ]; then
		rm -f "$PARKED"
		seed_replica "$pgdata"
		follow "$pgdata"
	fi

	local_desc="PostgreSQL $local_major, $(pg_show_position "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN")"
	pg_ask_peer "$PRIMARY_ENTRY"
	if [ "$ASK_KIND" = data ]; then
		# Without a version asked for, a replica runs whatever major the primary runs.
		[ "$PG_MAJOR_EXPLICIT" = yes ] || PG_MAJOR=$ASK_MAJOR
		refuse_newer "$ASK_MAJOR" "the primary ($PRIMARY_ENTRY)"
	fi
	refuse_newer "$local_major" "this replica's copy"
	if [ "$local_major" -lt "$PG_MAJOR" ]; then
		# The major is moving up. The primary upgrades its own data; this copy is of the
		# old major, which no newer server can stream into. Until the primary runs the new
		# major the copy keeps serving reads as it is, so this replica stays ready while the
		# primary waits its turn.
		if [ "$ASK_KIND" != data ] || [ "$ASK_MAJOR" -ne "$PG_MAJOR" ]; then
			serve_old_major "$pgdata" "$local_major"
			pg_local_position "$pgdata" || true
			local_desc="PostgreSQL $local_major, $(pg_show_position "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN")"
		fi
		# pg_upgrade gives the upgraded data a new system identifier and starts it on
		# timeline 1, so neither says what it was upgraded from; the primary publishes that
		# itself (postgres-upgrade.sh). This copy is replaced only when the data it was
		# upgraded from contains this copy's: then the upgraded data holds everything this
		# copy does. Anything else -- the primary forced onto a new, empty database, or
		# upgraded from other data -- parks, keeping the copy.
		desc="PostgreSQL $ASK_MAJOR, $(pg_show_position "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN")"
		attempt=0
		while :; do
			rc=0
			pg_ask_upgraded_from || rc=$?
			[ "$rc" -eq 2 ] || break
			attempt=$((attempt + 1))
			if [ $((attempt % 6)) -eq 1 ]; then
				pg_warn "the primary runs PostgreSQL $PG_MAJOR but did not answer what its data was upgraded from ($UPG_REASON); asking again every ${SEED_INTERVAL}s"
			fi
			sleep "$SEED_INTERVAL"
		done
		if [ "$rc" -ne 0 ]; then
			pg_use_major "$local_major"
			park "$pgdata" "the primary runs PostgreSQL $PG_MAJOR ($desc) and does not say it was upgraded from data that contains this replica's copy ($local_desc)"
		fi
		upg_desc="PostgreSQL $UPG_MAJOR, $(pg_show_position "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN")"
		CONTAINS_HISTORY=$UPG_HISTORY
		if [ "$UPG_MAJOR" -ne "$local_major" ] ||
			! pg_contains "$UPG_SYSID" "$UPG_TLI" "$UPG_LSN" "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN"; then
			pg_use_major "$local_major"
			park "$pgdata" "the primary runs PostgreSQL $PG_MAJOR ($desc), upgraded from data that does not contain this replica's copy (upgraded from $upg_desc; this replica $local_desc)"
		fi
		pg_note "the primary runs PostgreSQL $PG_MAJOR ($desc), upgraded from $upg_desc, which contains this replica's copy ($local_desc); copying afresh"
		stop_server "$pgdata"
		rm -rf "$pgdata"
		rm -f "$PARKED"
		pg_use_major "$PG_MAJOR"
		seed_replica "$pgdata"
		follow "$pgdata"
	fi
	case "$ASK_KIND" in
	data)
		desc="PostgreSQL $ASK_MAJOR, $(pg_show_position "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN")"
		CONTAINS_HISTORY=$ASK_HISTORY
		if pg_contains "$ASK_SYSID" "$ASK_TLI" "$ASK_LSN" "$LOCAL_SYSID" "$LOCAL_TLI" "$LOCAL_LSN"; then
			rm -f "$PARKED"
			pg_note "the primary ($desc) contains this replica's data ($local_desc); keeping it"
			if catch_up "$pgdata" "$ASK_LSN"; then
				follow "$pgdata"
			fi
			pg_warn "this replica cannot catch up from the primary (the WAL it needs is gone); its data is contained in the primary's, so it copies afresh"
			rm -rf "$pgdata"
			seed_replica "$pgdata"
			follow "$pgdata"
		fi
		reason="this replica holds data the primary does not: this replica $local_desc, the primary $desc"
		if [ "$ASK_MAJOR" -lt "$local_major" ]; then
			reason="this replica holds PostgreSQL $local_major data and the primary runs the older PostgreSQL $ASK_MAJOR ($local_desc; the primary $desc)"
		elif [ "$ASK_SYSID" != "$LOCAL_SYSID" ]; then
			reason="this replica holds another cluster than the primary's (system $LOCAL_SYSID, $local_desc; the primary system $ASK_SYSID)"
		fi
		park "$pgdata" "$reason"
		;;
	*)
		pg_warn "the primary does not answer ($ASK_REASON); keeping this replica's data ($local_desc) and following the primary when it is back"
		follow "$pgdata"
		;;
	esac
}

# Serves this replica's copy of an older major read-only, as a standby of the primary on
# that major's binaries, until the primary answers on the major this machine is set to;
# then stops it and returns. The server runs as this script's child rather than in its
# place, so the script can ask the primary; the stop signal reaches both, and the script
# then waits for the server's fast shutdown. Its log is in $STATE_DIR/old-major.log.
serve_old_major() {
	pgdata=$1
	old=$2
	pg_use_major "$old"
	write_config "$pgdata" standby
	trap 'stop_server "$pgdata"; exit 0' INT TERM HUP
	log="$STATE_DIR/old-major.log"
	: >"$log"
	chown "$PG_OS_USER:" "$log"
	if ! pg_as_postgres "$PG_BIN/pg_ctl" start -w -t 3600 -s -D "$pgdata" -l "$log"; then
		trap - INT TERM HUP
		pg_hold "this replica's PostgreSQL $old copy did not start: $(tail -n 3 "$log" | tr '\n' ' ')"
	fi
	pg_warn "the primary still runs PostgreSQL $old and this machine is set to $PG_MAJOR: serving this replica's PostgreSQL $old copy read-only until the primary has upgraded, then copying afresh"
	rounds=0
	while :; do
		sleep "$SEED_INTERVAL" &
		wait $! || true
		pg_ask_peer "$PRIMARY_ENTRY"
		if [ "$ASK_KIND" = data ]; then
			if [ "$ASK_MAJOR" -gt "$PG_MAJOR" ]; then
				stop_server "$pgdata"
				trap - INT TERM HUP
				refuse_newer "$ASK_MAJOR" "the primary ($PRIMARY_ENTRY)"
			fi
			[ "$ASK_MAJOR" -ne "$PG_MAJOR" ] || break
		fi
		if ! pg_running "$pgdata"; then
			trap - INT TERM HUP
			pg_hold "this replica's PostgreSQL $old copy stopped: $(tail -n 3 "$log" | tr '\n' ' ')"
		fi
		rounds=$((rounds + 1))
		if [ $((rounds % 60)) -eq 0 ]; then
			pg_note "still serving the PostgreSQL $old copy; the primary: ${ASK_REASON:-PostgreSQL $ASK_MAJOR}"
		fi
	done
	stop_server "$pgdata"
	trap - INT TERM HUP
}

# Runs as a standby of the primary. Never returns.
follow() {
	write_config "$1" standby
	pg_note "starting the replica"
	exec_postgres "$1"
}

# Keeps the data, refuses to stream over it, and serves it read-only: an operator can read
# it, a later primary can ask where it ends, and the readiness probe reports unready.
park() {
	printf '%s\n' "$2" >"$PARKED"
	pg_warn "PARKED: $2. The data is kept and served read-only; nothing streams into it. To discard it from this replica (it is moved aside, not deleted) and copy afresh from the primary: touch $RELEASE_PARKED and restart the app"
	write_config "$1" parked
	exec_postgres "$1"
}

# Streams from the primary on a private postmaster until this replica holds the primary's
# position as it was when asked. Fails when streaming does not get there within 120 s,
# which is what happens when the primary no longer keeps the WAL this replica needs.
catch_up() {
	pgdata=$1
	target=$2
	timeout=120
	write_config "$pgdata" standby
	if ! start_private "$pgdata"; then
		cat "$BOOTSTRAP_LOG" >&2
		pg_hold "this replica's cluster did not start"
	fi
	deadline=$(($(date +%s) + timeout))
	ok=no
	while [ "$(date +%s)" -lt "$deadline" ]; do
		row=$(psql_local -d postgres -A -t -c \
			"SELECT status, COALESCE(flushed_lsn::text, '') FROM pg_stat_wal_receiver" 2>/dev/null || true)
		status=${row%%|*}
		flushed=${row#*|}
		if [ "$status" = streaming ]; then
			if [ "$LOCAL_LSN" -ge "$target" ] || { [ -n "$flushed" ] && [ "$(lsn_dec "$flushed")" -ge "$target" ]; }; then
				ok=yes
				break
			fi
		fi
		sleep 2
	done
	stop_server "$pgdata"
	if [ "$ok" = yes ]; then
		pg_note "streaming from the primary and caught up to $(lsn_hex "$target")"
		return 0
	fi
	pg_warn "not caught up within ${timeout}s: $(grep -E 'FATAL|ERROR' "$BOOTSTRAP_LOG" | tail -n 2 | tr '\n' ' ')"
	return 1
}

# Copies the primary into an empty data directory; -X stream carries the WAL the copy
# needs with it. Until the primary answers, the stand-in answers for this machine as
# empty, so a primary deciding whether anyone holds newer data does not wait on a machine
# that holds none.
seed_replica() {
	pgdata=$1
	log="$REPLICA_LOCAL/seed.log"
	attempt=0
	while :; do
		standin_start
		while :; do
			pg_ask_peer "$PRIMARY_ENTRY"
			if [ "$ASK_KIND" = data ]; then
				[ "$PG_MAJOR_EXPLICIT" = yes ] || PG_MAJOR=$ASK_MAJOR
				if [ "$ASK_MAJOR" -gt "$PG_MAJOR" ]; then
					standin_stop
					refuse_newer "$ASK_MAJOR" "the primary ($PRIMARY_ENTRY)"
				fi
				[ "$ASK_MAJOR" -ne "$PG_MAJOR" ] || break
				ASK_REASON="it runs PostgreSQL $ASK_MAJOR and this machine is set to $PG_MAJOR; the primary moves after its replicas"
			fi
			attempt=$((attempt + 1))
			if [ $((attempt % 6)) -eq 1 ]; then
				pg_note "waiting for the primary to open before copying ($ASK_REASON); this machine answers as empty meanwhile"
			fi
			sleep "$SEED_INTERVAL"
		done
		standin_stop
		pg_use_major "$PG_MAJOR"
		prepare_dir "$pgdata"
		if pg_as_postgres "$PG_BIN/pg_basebackup" -D "$pgdata" -X stream --checkpoint=fast \
			--no-password -d "$(primary_conninfo)" 2>"$log"; then
			break
		fi
		pg_warn "copying from $PRIMARY_ENTRY failed, retrying in ${SEED_INTERVAL}s: $(tail -n 2 "$log" 2>/dev/null | tr '\n' ' ')"
		rm -rf "$pgdata"
		sleep "$SEED_INTERVAL"
	done
	rm -f "$log" "$pgdata/standby.signal"
	sed -i '/^[[:space:]]*primary_conninfo[[:space:]]*=/d; /^[[:space:]]*primary_slot_name[[:space:]]*=/d' \
		"$pgdata/postgresql.auto.conf" 2>/dev/null || true
	pg_note "copied from $PRIMARY_ENTRY"
	pg_local_position "$pgdata" || true
}

# ---------------------------------------------------------------------------------------
# The stand-in: a throwaway cluster that answers a replication connection, and nothing
# else, with cluster_name set to the empty marker. It never holds data, is never
# reachable by any login (there is none, and every rule but certificate replication
# rejects), is stopped and deleted before this machine copies, and the readiness probe
# fails while it exists.

standin_start() {
	standin_stop
	prepare_dir "$STANDIN_DIR"
	if [ "$PG_HAVE_CA" != yes ]; then
		pg_warn "no ca: the stand-in cannot authenticate the primary, so this machine does not answer as empty"
		return 0
	fi
	data="$STANDIN_DIR/data"
	pg_as_postgres "$PG_BIN/initdb" -D "$data" -U "$REPLICATION_ROLE" --no-sync \
		--auth-local=reject --auth-host=reject --encoding=UTF8 --locale=C.UTF-8 \
		>"$STANDIN_DIR/initdb.log" 2>&1 || {
		pg_warn "the stand-in could not be created: $(tail -n 2 "$STANDIN_DIR/initdb.log" | tr '\n' ' ')"
		return 0
	}
	{
		printf '%-10s %-13s %-20s %-9s %s\n' local all all "" reject
		printf '%-10s %-13s %-20s %-9s %s\n' hostssl replication "$REPLICATION_ROLE" all "cert map=$IDENT_MAP"
		printf '%-10s %-13s %-20s %-9s %s\n' host all all all reject
	} >"$data/pg_hba.conf"
	write_ident "$data"
	chown "$PG_OS_USER:" "$data/pg_hba.conf" "$data/pg_ident.conf"
	pg_as_postgres "$PG_BIN/pg_ctl" start -w -t 60 -s -D "$data" -l "$STANDIN_DIR/log" \
		-o "-c listen_addresses='*' -c port=$PG_PORT -c unix_socket_directories='$STANDIN_DIR' \
-c cluster_name='$STANDIN_MARK' -c max_connections=4 -c superuser_reserved_connections=0 \
-c reserved_connections=0 -c shared_buffers=1MB -c max_wal_senders=2 -c fsync=off \
-c ssl=on -c ssl_cert_file='$TLS_DIR/server.crt' -c ssl_key_file='$TLS_DIR/server.key' \
-c ssl_ca_file='$TLS_DIR/ca.pem'" || {
		pg_warn "the stand-in did not start: $(tail -n 3 "$STANDIN_DIR/log" | tr '\n' ' ')"
		return 0
	}
	pg_note "no cluster here: answering as empty until the primary opens"
}

standin_stop() {
	if [ -d "$STANDIN_DIR/data" ]; then
		stop_server "$STANDIN_DIR/data"
	fi
	rm -rf "$STANDIN_DIR"
}

# ---------------------------------------------------------------------------------------

# Runs the server in this process's place. On a full data volume (pg_disk_check) it runs
# with default_transaction_read_only for this start only: every transaction is read-only
# unless a session asks otherwise, so the application's writes stop cleanly instead of
# failing on a full disk.
exec_postgres() {
	read_only=""
	[ "${PG_READ_ONLY:-no}" != yes ] || read_only="-c default_transaction_read_only=on"
	# The server writes its whole log to stderr. It goes through a FIFO to
	# postgres-log.awk, which passes trouble on to stderr (a warning in the log) and
	# everything else to stdout (information); see postgres-log.awk. The postmaster
	# stays this process. fd 3 holds the FIFO open read-write while the two ends are
	# opened, so neither open waits for the other, and is closed before the exec: from
	# then on the filter is the only reader, so if it ever died a log write would fail
	# (the server ignores SIGPIPE) rather than block. The filter ignores the stop signal,
	# which reaches every process of the service, and ends at end of file, once the
	# postmaster and its children have exited and written their last lines.
	fifo="$STATE_DIR/log.fifo"
	rm -f "$fifo"
	mkfifo -m 600 "$fifo"
	exec 3<>"$fifo"
	(
		trap '' HUP INT TERM
		awk -f "$SCRIPT_DIR/postgres-log.awk" <"$fifo" 3<&- &
	)
	if [ "$(id -u)" -eq "$(id -u "$PG_OS_USER")" ]; then
		# shellcheck disable=SC2086 # read_only is two words or none
		exec env PATH="$PG_BIN:/usr/bin:/bin" "$PG_BIN/postgres" -D "$1" $read_only 2>"$fifo" 3<&-
	fi
	# shellcheck disable=SC2086 # read_only is two words or none
	exec setpriv --reuid="$PG_OS_USER" --regid="$PG_OS_USER" --init-groups \
		env HOME=/var/lib/postgresql PATH="$PG_BIN:/usr/bin:/bin" \
		"$PG_BIN/postgres" -D "$1" $read_only 2>"$fifo" 3<&-
}

stage_tls
stage_peers
identify
standin_stop
if pg_is_primary; then
	start_primary
else
	start_replica
fi
