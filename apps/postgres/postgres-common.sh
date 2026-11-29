#!/bin/sh
# Shared definitions for the postgres app. Sourced, never executed.
#
# Layout on the machine:
#   /var/lib/orc-postgres/primary   durable root; the writer keeps its cluster in
#                                   primary/pgdata. The only directory worth backing up.
#   /var/lib/orc-postgres/replica   a replica's cluster, in replica/standby/pgdata. It sits
#                                   on the same App-data volume as the durable root (it can
#                                   be as large as the writer's), but standby/ is never
#                                   captured: a replica's copy is the writer's data.
#   /var/lib/orc-postgres/tls       the postgres account's copies of the certificates and
#                                   keys the server uses, re-staged on every start.
#   /var/lib/orc-postgres/state     node-local facts that must never travel with the data
#                                   to another machine: the last peers list, the marker
#                                   that this machine opened the writer's cluster, the
#                                   recovery and parked states, the empty stand-in, the
#                                   majors this app installed.

# Every value a script uses arrives as a flag (--name=value), never from the environment:
# a variable the host or a parent process exported must not change what runs. Each script
# sets PG_FLAGS to the flags it takes, then calls pg_parse_args "$@" and pg_init.
# Every variable a flag fills starts empty here, whatever the environment held.
PG_VERSION_ARG=
SLOT=
POOL=
WRITER=
PEERS=
DB_NAME=
DB_USER=
DB_PASSWORD_FILE=
MAX_CONNECTIONS=
CA_FILE=
SERVER_CERT_FILE=
SERVER_KEY_FILE=
CLIENT_CERT_FILE=
CLIENT_KEY_FILE=
WATCH_PID=
OPT_APP_ROOT=
OPT_PORT=
OPT_SOCKET_DIR=
OPT_OS_USER=

# The major installed and run when no version is given and no cluster on this machine
# names one: the manifest's default_version, read from the package's own config
# (app.config.v2.json once installed, artifact.yaml beside the scripts in a checkout), so
# the default is written in one place only.
pg_default_major() {
	d=""
	if [ -r "$SCRIPT_DIR/app.config.v2.json" ]; then
		d=$(tr ',{}' '\n\n\n' <"$SCRIPT_DIR/app.config.v2.json" |
			sed -n 's/^[[:space:]]*"default_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
	fi
	if [ -z "$d" ] && [ -r "$SCRIPT_DIR/artifact.yaml" ]; then
		d=$(sed -n 's/^[[:space:]]*default_version:[[:space:]]*"\{0,1\}\([0-9.]*\)"\{0,1\}[[:space:]]*$/\1/p' \
			"$SCRIPT_DIR/artifact.yaml" | head -n 1)
	fi
	pg_major_of "$d" || pg_usage_error "no --version given, and no default_version found in $SCRIPT_DIR/app.config.v2.json or artifact.yaml; give --version=<major>"
}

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
		slot) SLOT=$value ;;
		pool) POOL=$value ;;
		writer) WRITER=$value ;;
		peers) PEERS=$value ;;
		db-name) DB_NAME=$value ;;
		db-user) DB_USER=$value ;;
		db-password-file) DB_PASSWORD_FILE=$value ;;
		max-connections) MAX_CONNECTIONS=$value ;;
		ca-file) CA_FILE=$value ;;
		server-cert-file) SERVER_CERT_FILE=$value ;;
		server-key-file) SERVER_KEY_FILE=$value ;;
		client-cert-file) CLIENT_CERT_FILE=$value ;;
		client-key-file) CLIENT_KEY_FILE=$value ;;
		pid) WATCH_PID=$value ;;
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
	TLS_DIR="$APP_ROOT/tls"
	# Node-local state: on this machine's own disk, outside every persisted root, so a
	# restore onto a new machine does not bring it along.
	STATE_DIR="$APP_ROOT/state"
	PEERS_CACHE="$STATE_DIR/peers"
	# This machine opened the writer's cluster; holds the cluster's system identifier.
	WRITER_OPEN="$STATE_DIR/writer-open"
	# Machine 1 is deciding, copying or upgrading; the capture hook refuses while it exists.
	RECOVERING="$STATE_DIR/recovering"
	# This replica holds data machine 1 does not; holds the reason.
	PARKED="$STATE_DIR/parked"
	# This machine holds no cluster and runs the stand-in that answers "empty".
	STANDIN_DIR="$STATE_DIR/standin"
	STANDIN_MARK="orc-postgres-empty"
	# The majors this app installed, one empty file each, so only those are ever removed.
	MAJORS_DIR="$STATE_DIR/majors"
	# The journal of a major upgrade in progress; on the durable root's file system, beside
	# the clusters it describes (postgres-upgrade.sh).
	UPGRADE_JOURNAL="$PRIMARY_ROOT/upgrade"
	# One-shot operator files.
	FORCE_START="$APP_ROOT/force-start"
	RELEASE_PARKED="$APP_ROOT/release-parked"

	# Which major to run. A version given names it; without one, a cluster already on
	# this machine keeps its own major (nothing upgrades unasked), and a machine with none
	# gets the default.
	PG_MAJOR_EXPLICIT=no
	if [ -n "$PG_VERSION_ARG" ]; then
		PG_MAJOR=$(pg_major_of "$PG_VERSION_ARG") ||
			pg_usage_error "--version must start with a major version number, got '$PG_VERSION_ARG'"
		PG_MAJOR_EXPLICIT=yes
	else
		PG_MAJOR=$(cluster_major "$PRIMARY_PGDATA")
		[ -n "$PG_MAJOR" ] || PG_MAJOR=$(cluster_major "$REPLICA_PGDATA")
		[ -n "$PG_MAJOR" ] || PG_MAJOR=$(pg_default_major) || exit 2
	fi
	pg_bin_for "$PG_MAJOR"

	# Which machine this is. Machines are told apart by a number that is stable for the
	# life of a machine; 1 is the writer and every other one streams from it. A single
	# machine has no one to tell apart, so the number defaults to 1.
	PG_SLOT=${SLOT:-1}
	CLUSTER_NAME=${POOL:-postgres}
}

# Every DB role and map name the recipe owns. The replication role has no password: it
# is reachable only by presenting a client certificate the configured CA issued.
REPLICATION_ROLE=replicator
IDENT_MAP=certmap

# The supervisor logs what an app prints on stdout as information and what it prints on
# stderr as a warning, so the two say different things: pg_note is the recipe going about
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

# A host name with an optional :port, as WRITER and the peers list carry them; split into
# PEER_HOST and PEER_PORT. Only hand-run nodes sharing one machine add a port.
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

pg_is_writer() {
	[ "$PG_SLOT" = "1" ]
}
