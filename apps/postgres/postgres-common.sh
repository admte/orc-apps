#!/bin/sh
# Shared definitions for the postgres app. Sourced, never executed.
#
# Layout on the machine:
#   /var/lib/orc-postgres/primary   durable root; the primary keeps its cluster in
#                                   primary/pgdata. The only directory worth backing up.
#   /var/lib/orc-postgres/replica   a replica's cluster, in replica/standby/pgdata. It sits
#                                   on the same data volume as the durable root (it can be
#                                   as large as the primary's), but standby/ is never
#                                   captured: a replica's copy is the primary's data.
#   /var/lib/orc-postgres/reserve   space.reserve, a file holding back a little of the data
#                                   volume so a full disk can be recovered from (see
#                                   pg_disk_check). On the data volume, never captured.
#   /var/lib/orc-postgres/tls       the postgres account's copies of the certificates and
#                                   keys the server uses, re-staged on every start.
#   /var/lib/orc-postgres/state     machine-local facts that must never travel with the
#                                   data to another machine: the last peers list, this
#                                   machine's role, the marker that this machine opened the
#                                   primary's cluster, the recovery, parked and disk-full
#                                   states, the empty stand-in.

# Every value a script uses arrives as a flag (--name=value), never from the environment:
# a variable the host or a parent process exported must not change what runs. Each script
# sets PG_FLAGS to the flags it takes, then calls pg_parse_args "$@" and pg_init, and
# pg_init_major when it runs the binaries of one PostgreSQL major.
# Every variable a flag fills starts empty here, whatever the environment held.
PG_VERSION_ARG=
PEERS=
DB_NAME=
DB_SUPERUSER=
DB_PASSWORD_FILE=
MAX_CONNECTIONS=
CA_FILE=
SERVER_CERT_FILE=
SERVER_KEY_FILE=
CLIENT_CERT_FILE=
CLIENT_KEY_FILE=
OPT_APP_ROOT=
OPT_PORT=
OPT_SOCKET_DIR=
OPT_OS_USER=
PG_ROLE=

pg_usage_error() {
	echo "postgres $PG_PHASE: $*" >&2
	echo "postgres $PG_PHASE: flags taken: $(for f in $PG_FLAGS; do printf -- '--%s=VALUE ' "$f"; done)" >&2
	exit 2
}

pg_parse_args() {
	flags=" $(printf '%s' "$PG_FLAGS" | tr '\n\t' '  ') "
	for arg; do
		case $arg in
		--help)
			echo "usage: $0 $(for f in $PG_FLAGS; do printf -- '[--%s=VALUE] ' "$f"; done)"
			exit 0
			;;
		--*=*) ;;
		*) pg_usage_error "not a --name=value flag: $arg" ;;
		esac
		name=${arg%%=*}
		name=${name#--}
		value=${arg#*=}
		case "$flags" in
		*" $name "*) ;;
		*) pg_usage_error "unknown flag: --$name" ;;
		esac
		case $name in
		version) PG_VERSION_ARG=$value ;;
		peers) PEERS=$value ;;
		db-name) DB_NAME=$value ;;
		db-superuser) DB_SUPERUSER=$value ;;
		db-password-file) DB_PASSWORD_FILE=$value ;;
		max-connections) MAX_CONNECTIONS=$value ;;
		ca-file) CA_FILE=$value ;;
		server-cert-file) SERVER_CERT_FILE=$value ;;
		server-key-file) SERVER_KEY_FILE=$value ;;
		client-cert-file) CLIENT_CERT_FILE=$value ;;
		client-key-file) CLIENT_KEY_FILE=$value ;;
		app-root) OPT_APP_ROOT=$value ;;
		port) OPT_PORT=$value ;;
		socket-dir) OPT_SOCKET_DIR=$value ;;
		os-user) OPT_OS_USER=$value ;;
		esac
	done
}

# The flags that run several machines on one host by hand (tests); a deployment never
# passes them. Scripts that take them list them in PG_FLAGS through this.
PG_LOCAL_FLAGS="app-root port socket-dir os-user"

# The major a version string names: "18" and "18.1" both mean 18.
pg_major_of() {
	m=${1%%.*}
	case "$m" in
	'' | *[!0-9]*) return 1 ;;
	esac
	echo "$m"
}

# The PostgreSQL major of the cluster in a data directory, or nothing.
cluster_major() {
	[ -s "$1/PG_VERSION" ] || return 0
	tr -d '\r\n' <"$1/PG_VERSION"
}

pg_bin_of() {
	echo "/usr/lib/postgresql/$1/bin"
}

# Points PG_BIN at one major's binaries. Every tool a script runs on a cluster comes from
# the major the cluster was made with; tools that talk to a server over a connection work
# across majors.
pg_bin_for() {
	PG_BIN=$(pg_bin_of "$1")
}

# The paths every script uses. Resolves no PostgreSQL major: the readiness probe and the
# capture hook run without one.
pg_init() {
	PG_PORT=${OPT_PORT:-5432}
	PG_OS_USER=${OPT_OS_USER:-postgres}
	PG_SOCKET_DIR=${OPT_SOCKET_DIR:-/var/run/postgresql}

	APP_ROOT=${OPT_APP_ROOT:-/var/lib/orc-postgres}
	PRIMARY_ROOT="$APP_ROOT/primary"
	PRIMARY_PGDATA="$PRIMARY_ROOT/pgdata"
	REPLICA_ROOT="$APP_ROOT/replica"
	# standby/ is excluded from capture by the manifest's `!standby/**` filter.
	REPLICA_LOCAL="$REPLICA_ROOT/standby"
	REPLICA_PGDATA="$REPLICA_LOCAL/pgdata"
	# A root of its own on the data volume; the manifest's `!*.reserve` filter keeps the
	# file out of every capture.
	RESERVE_ROOT="$APP_ROOT/reserve"
	RESERVE_FILE="$RESERVE_ROOT/space.reserve"
	TLS_DIR="$APP_ROOT/tls"
	# Machine-local state: on this machine's own disk, outside every persisted root, so a
	# restore onto a new machine does not bring it along.
	STATE_DIR="$APP_ROOT/state"
	PEERS_CACHE="$STATE_DIR/peers"
	# "primary" or "replica", written by every start once it knows; the capture hook reads it.
	ROLE_FILE="$STATE_DIR/role"
	# This machine opened the primary's cluster; holds the cluster's system identifier.
	PRIMARY_OPEN="$STATE_DIR/writer-open"
	# The primary is deciding, copying or upgrading; the capture hook refuses while it exists.
	RECOVERING="$STATE_DIR/recovering"
	# This replica holds data the primary does not; holds the reason.
	PARKED="$STATE_DIR/parked"
	# The data volume was full at start, so the server runs read-only; holds the reason.
	DISK_FULL="$STATE_DIR/disk-full"
	# This machine holds no cluster and runs the stand-in that answers "empty".
	STANDIN_DIR="$STATE_DIR/standin"
	STANDIN_MARK="orc-postgres-empty"
	# The journal of a major upgrade in progress; on the durable root's file system, beside
	# the clusters it describes (postgres-upgrade.sh).
	UPGRADE_JOURNAL="$PRIMARY_ROOT/upgrade"
	# A file in an upgraded cluster's data directory naming the data it was upgraded from,
	# which the server publishes as the setting UPGRADED_FROM_SETTING (postgres-upgrade.sh).
	UPGRADED_FROM_FILE=orc-upgraded-from
	UPGRADED_FROM_SETTING=orc_postgres.upgraded_from
	# One-shot operator files.
	FORCE_START="$APP_ROOT/force-start"
	RELEASE_PARKED="$APP_ROOT/release-parked"

	# PostgreSQL's cluster_name, shown in its process titles. A fixed label: the machines
	# of one database are told apart by their own names, never by this.
	CLUSTER_NAME=postgres
}

# Which major to run. A version given names it; without one, a cluster already on this
# machine keeps its own major (nothing upgrades unasked). With neither there is nothing to
# go by: the major is never read from anywhere else, so that is a usage error.
pg_init_major() {
	PG_MAJOR_EXPLICIT=no
	if [ -n "$PG_VERSION_ARG" ]; then
		PG_MAJOR=$(pg_major_of "$PG_VERSION_ARG") ||
			pg_usage_error "--version must start with a major version number, got '$PG_VERSION_ARG'"
		PG_MAJOR_EXPLICIT=yes
	else
		PG_MAJOR=$(cluster_major "$PRIMARY_PGDATA")
		[ -n "$PG_MAJOR" ] || PG_MAJOR=$(cluster_major "$REPLICA_PGDATA")
		[ -n "$PG_MAJOR" ] ||
			pg_usage_error "no --version given and no cluster on this machine to take the major from; give --version=<PostgreSQL major>, e.g. --version=19"
	fi
	pg_bin_for "$PG_MAJOR"
}

# Every DB role and map name the app owns. The replication role has no password: it is
# reachable only by presenting a client certificate the configured CA issued.
REPLICATION_ROLE=replicator
IDENT_MAP=certmap

# The supervisor logs what an app prints on stdout as information and what it prints on
# stderr as a warning, so the two say different things: pg_note is the app going about
# its work, pg_warn is something wrong that a person may need to look at.
pg_note() {
	echo "postgres $PG_PHASE: $*"
}

pg_warn() {
	echo "postgres $PG_PHASE: $*" >&2
}

pg_fail() {
	echo "postgres $PG_PHASE: $*" >&2
	exit 1
}

pg_need() {
	command -v "$1" >/dev/null 2>&1 || pg_fail "$1 is required"
}

# Runs a command as the postgres account inside the same session, so a server started
# this way stays the service's own process and the stop signal reaches it. setpriv,
# never su or runuser: those start a new session, where the signal no longer lands.
pg_as_postgres() {
	if [ "$(id -u)" -eq "$(id -u "$PG_OS_USER")" ]; then
		env PATH="$PG_BIN:/usr/bin:/bin" "$@"
		return
	fi
	setpriv --reuid="$PG_OS_USER" --regid="$PG_OS_USER" --init-groups \
		env HOME=/var/lib/postgresql PATH="$PG_BIN:/usr/bin:/bin" "$@"
}

# A host name with an optional :port, as the peers list carries them; split into PEER_HOST
# and PEER_PORT. Only hand-run machines sharing one host add a port.
pg_split_host() {
	case "$1" in
	*:*)
		PEER_HOST=${1%:*}
		PEER_PORT=${1##*:}
		;;
	*)
		PEER_HOST=$1
		PEER_PORT=$PG_PORT
		;;
	esac
}

# Whether a postmaster is running on the given data directory.
pg_running() {
	pg_as_postgres "$PG_BIN/pg_ctl" status -D "$1" >/dev/null 2>&1
}

# --- Which machine this is ---------------------------------------------------------------
#
# The peers list names every machine of the database, one per line; its first entry is
# the primary. A machine finds itself in the list through its own server certificate: it
# is the entry one of the certificate's names (subjectAltName, DNS or IP) equals. Nothing
# else identifies it: no DNS lookup, no number read out of a name. With no list the
# machine runs alone, as the primary.

# The host part of a peers entry as it is compared: lower case, no :port, no final dot.
pg_entry_host() {
	pg_split_host "$1"
	printf '%s\n' "${PEER_HOST%.}" | tr 'A-Z' 'a-z'
}

# The names a certificate file carries, one per line, lower case. A wildcard name stays
# as written, so it never equals an entry.
pg_cert_names() {
	openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null |
		sed -n '2,$p' | tr ',' '\n' |
		sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^DNS://; s/^IP Address://; s/\.$//' |
		tr 'A-Z' 'a-z' | grep -v '^$' || true
}

# Sets PRIMARY_ENTRY, SELF_ENTRY and PG_ROLE (primary or replica) from the peers list in
# file $1 and the server certificate in file $2. Returns 1, with IDENTITY_ERROR saying
# why, when the certificate names no entry of a list, or more than one.
pg_identify() {
	PRIMARY_ENTRY="" SELF_ENTRY="" IDENTITY_ERROR=""
	if [ ! -s "$1" ]; then
		PG_ROLE=primary
		return 0
	fi
	PRIMARY_ENTRY=$(sed -n 1p "$1")
	names=""
	if [ -n "$2" ] && [ -s "$2" ]; then
		names=$(pg_cert_names "$2")
	fi
	matches=0 self=""
	while IFS= read -r entry || [ -n "$entry" ]; do
		[ -n "$entry" ] || continue
		if [ -n "$names" ] && printf '%s\n' "$names" | grep -qxF -- "$(pg_entry_host "$entry")"; then
			matches=$((matches + 1))
			self=$entry
		fi
	done <"$1"
	if [ "$matches" -ne 1 ]; then
		if [ "$matches" -eq 0 ]; then
			IDENTITY_ERROR="this machine's server certificate names none of the peers entries"
		else
			IDENTITY_ERROR="this machine's server certificate names $matches of the peers entries"
		fi
		IDENTITY_ERROR="$IDENTITY_ERROR, so it cannot tell which machine it is. Certificate names: $(printf '%s' "${names:-none}" | tr '\n' ' '); peers: $(tr '\n' ' ' <"$1" | sed 's/ *$//'). Give each machine a server certificate that names its own peers entry, and no other"
		return 1
	fi
	SELF_ENTRY=$self
	if [ "$SELF_ENTRY" = "$PRIMARY_ENTRY" ]; then
		PG_ROLE=primary
	else
		PG_ROLE=replica
	fi
	return 0
}

# The other machines of the database, one per line: the peers list in file $1 without
# this machine's own entry.
pg_other_entries() {
	[ -s "$1" ] || return 0
	while IFS= read -r entry || [ -n "$entry" ]; do
		[ -n "$entry" ] || continue
		[ "$entry" = "$SELF_ENTRY" ] && continue
		echo "$entry"
	done <"$1"
}

# The replication slot a replica holds on the primary, named after its own peers entry:
# lower-case letters, digits and _ only, as PostgreSQL requires, and at most 63 characters
# (a longer name is cut and ends in a checksum of the whole entry, so two stay apart).
pg_slot_name() {
	n=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_' '_')
	if [ "${#n}" -gt 63 ]; then
		sum=$(printf '%s' "$1" | cksum | cut -d' ' -f1)
		n="$(printf '%s' "$n" | cut -c1-52)_$(printf '%010d' "$sum")"
	fi
	echo "$n"
}

pg_is_primary() {
	[ "$PG_ROLE" = primary ]
}

# --- The disk reserve --------------------------------------------------------------------
#
# A full data volume stops PostgreSQL hard: it cannot write WAL, and the crash recovery
# of its next start cannot either. So every start holds back a reserve of the volume, 2 %
# of it and at most 1 GiB, in RESERVE_FILE, and checks the free space before any server
# starts on the data:
#   - Room to spare: the reserve is made when it is missing, and the server takes writes.
#   - (Almost) none left, under half the reserve's size: the reserve is deleted, which
#     gives crash recovery and reads the room they need, and the server starts read-only
#     (default_transaction_read_only). DISK_FULL holds the reason, the readiness probe
#     reports unready, and a warning says what to do.
#   - Once read-only for a full disk, starts stay read-only until the volume has room for
#     the reserve and as much again, so a plain restart does not take a full disk back to
#     writing. Then the reserve is made again and writes come back.
# Nothing watches the space while the server runs: the start after a full disk acts.

# The size and free space, in KiB, of the file system holding $1: "SIZE FREE".
pg_df_kb() {
	df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $2, $4 }'
}

# The device of the file system holding $1: the same for every directory of one file
# system, however each was mounted (a bind mount of a directory keeps its device).
pg_device_of() {
	stat -L -c %d "$1" 2>/dev/null
}

# Makes the reserve file $1 of $2 KiB, with its blocks allocated: a sparse file would
# hold nothing back.
pg_make_reserve() {
	rm -f "$1.new"
	if ! fallocate -l "$(($2 * 1024))" "$1.new" 2>/dev/null; then
		rm -f "$1.new"
		if ! dd if=/dev/zero of="$1.new" bs=1024 count="$2" 2>/dev/null; then
			rm -f "$1.new"
			return 1
		fi
	fi
	mv -f "$1.new" "$1"
}

# Decides, for the cluster under directory $1, whether this start takes writes: sets
# PG_READ_ONLY to yes or no, and keeps DISK_FULL and the reserve as described above.
pg_disk_check() {
	PG_READ_ONLY=no
	mkdir -p "$RESERVE_ROOT" "$STATE_DIR"
	rm -f "$RESERVE_FILE.new"
	if [ "$(pg_device_of "$RESERVE_ROOT")" != "$(pg_device_of "$1")" ]; then
		rm -f "$RESERVE_FILE" "$DISK_FULL"
		pg_note "no disk reserve: $RESERVE_ROOT is not on the file system of $1"
		return 0
	fi
	sizes=$(pg_df_kb "$1")
	fs_kb=${sizes% *}
	free_kb=${sizes#* }
	case "$fs_kb:$free_kb" in
	*[!0-9:]* | :* | *:)
		pg_warn "could not read the free space of $1; starting without the disk check"
		return 0
		;;
	esac
	want_kb=$((fs_kb / 50))
	[ "$want_kb" -le 1048576 ] || want_kb=1048576
	have_kb=0
	if [ -f "$RESERVE_FILE" ]; then
		have_kb=$(du -k "$RESERVE_FILE" 2>/dev/null | cut -f1)
		case "$have_kb" in '' | *[!0-9]*) have_kb=0 ;; esac
	fi
	# Free space with the reserve given back.
	room_kb=$((free_kb + have_kb))
	full=no
	if [ -e "$DISK_FULL" ]; then
		[ "$room_kb" -ge $((want_kb * 2)) ] || full=yes
	elif [ "$free_kb" -lt $((want_kb / 2)) ]; then
		full=yes
	fi
	if [ "$full" = yes ]; then
		rm -f "$RESERVE_FILE"
		PG_READ_ONLY=yes
		printf 'the data volume is full: %s MB free of %s MB\n' $((room_kb / 1024)) $((fs_kb / 1024)) >"$DISK_FULL" 2>/dev/null || true
		pg_warn "DISK FULL: the data volume has $((room_kb / 1024)) MB free of $((fs_kb / 1024)) MB, so writes are off and the server starts read-only. Free space on it, or grow the App-data volume, to at least $((want_kb * 2 / 1024)) MB free, then restart the app"
		return 0
	fi
	if [ -e "$DISK_FULL" ]; then
		rm -f "$DISK_FULL"
		pg_note "the data volume has room again ($((room_kb / 1024)) MB free): writes are back on"
	fi
	if [ "$have_kb" -lt "$want_kb" ] && [ "$room_kb" -ge $((want_kb * 2)) ]; then
		if pg_make_reserve "$RESERVE_FILE" "$want_kb"; then
			pg_note "holding $((want_kb / 1024)) MB of the data volume in reserve ($RESERVE_FILE), given back when the volume fills"
		else
			pg_warn "could not make the disk reserve $RESERVE_FILE"
		fi
	fi
}
