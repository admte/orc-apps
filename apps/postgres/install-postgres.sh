#!/bin/sh
set -eu

# Install phase: the PostgreSQL server and client packages for one major version
# (--version; without it, the major of a cluster already on this machine, else the
# default) from the PGDG apt repository, and nothing else. The start phase also runs it to
# install an older major it needs to read existing data, and before a major upgrade with
# --extensions-like=<old major>, which also installs the new major's build of every
# postgresql-<old>-<extension> package present. No cluster is created here and no secret is written, so the result is
# identical on every node and safe to snapshot into a reusable machine image. initdb,
# the application role, and a replica's seed all belong to the start phase, which runs
# on the node that will actually hold the data.

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_PHASE=install
# shellcheck source=postgres-common.sh
. "$SCRIPT_DIR/postgres-common.sh"
PG_FLAGS="version extensions-like $PG_LOCAL_FLAGS"
pg_parse_args "$@"
pg_init

# The extension packages of the old major, by the name of the new major's build.
extension_packages() {
	[ -n "$EXTENSIONS_LIKE" ] || return 0
	dpkg-query -W -f '${Package} ${Status}\n' "postgresql-$EXTENSIONS_LIKE-*" 2>/dev/null |
		awk '$NF == "installed" { print $1 }' |
		sed "s/^postgresql-$EXTENSIONS_LIKE-/postgresql-$PG_MAJOR-/"
}

record_major() {
	mkdir -p "$MAJORS_DIR"
	: >"$MAJORS_DIR/$PG_MAJOR"
}

# Already installed: nothing to do but the extensions. Keeps machine-image builds
# idempotent.
if [ -x "$PG_BIN/postgres" ] && [ -z "$(extension_packages)" ]; then
	"$PG_BIN/postgres" --version
	exit 0
fi

[ "$(id -u)" -eq 0 ] || pg_fail "must run as root"
command -v apt-get >/dev/null 2>&1 || pg_fail "unsupported distribution: apt-get not found"
pg_need systemctl

export DEBIAN_FRONTEND=noninteractive
# needrestart's apt hook reports on stderr which services it restarted after each
# install, and stderr is logged as a warning; a freshly built image has nothing to say.
export NEEDRESTART_SUSPEND=1

distro=debian
codename=""
if [ -r /etc/os-release ]; then
	# shellcheck disable=SC1091
	. /etc/os-release
	[ -n "${ID:-}" ] && distro=$ID
	codename=${VERSION_CODENAME:-}
fi
[ -n "$codename" ] || pg_fail "could not determine the release codename from /etc/os-release"
arch=$(dpkg --print-architecture)

# openssl is used by the start phase to generate a server certificate when the
# deployment supplies none.
pg_note "installing prerequisites (ca-certificates, curl, openssl, postgresql-common)"
apt-get update -qq
apt-get install -y -qq ca-certificates curl openssl postgresql-common

# The distro's postgresql-common creates and enables a "main" cluster the moment the
# server package lands. This app owns its clusters, so that is switched off before the
# server package is installed.
pg_note "disabling the automatic main cluster"
mkdir -p /etc/postgresql-common
if grep -q '^#\?create_main_cluster' /etc/postgresql-common/createcluster.conf 2>/dev/null; then
	sed -i 's/^#\?create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf
else
	echo 'create_main_cluster = false' >>/etc/postgresql-common/createcluster.conf
fi

pg_note "installing the PGDG signing key"
mkdir -p /etc/apt/keyrings
curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /etc/apt/keyrings/pgdg.asc
chmod a+r /etc/apt/keyrings/pgdg.asc

# Writes the PGDG repo for one codename and tries to install from it. A failure returns
# non-zero so the caller can retry with another codename rather than aborting.
install_from_repo() {
	repo_codename=$1
	pg_note "configuring the PGDG apt repo for $distro/$repo_codename ($arch)"
	printf 'deb [arch=%s signed-by=/etc/apt/keyrings/pgdg.asc] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' \
		"$arch" "$repo_codename" >/etc/apt/sources.list.d/pgdg.list
	apt-get update -qq || return 1
	# confold keeps the createcluster.conf edit above when PGDG's newer
	# postgresql-common replaces the distro's.
	# shellcheck disable=SC2046 # one package name per line
	apt-get install -y -qq -o Dpkg::Options::=--force-confold \
		"postgresql-$PG_MAJOR" "postgresql-client-$PG_MAJOR" $(extension_packages) || return 1
}

# A release newer than PGDG's coverage falls back to the previous LTS / stable
# codename, whose packages are compatible.
if ! install_from_repo "$codename"; then
	case "$distro" in
	ubuntu) fallback=noble ;;
	*) fallback=bookworm ;;
	esac
	pg_note "PGDG repo for '$codename' unavailable; falling back to '$fallback'"
	install_from_repo "$fallback" || pg_fail "postgresql-$PG_MAJOR installation failed for both '$codename' and '$fallback'"
fi

[ -x "$PG_BIN/postgres" ] || pg_fail "postgresql-$PG_MAJOR installed but $PG_BIN/postgres is missing"
record_major
id "$PG_OS_USER" >/dev/null 2>&1 || pg_fail "the $PG_OS_USER account was not created by the package"

# The packaged umbrella unit must never start a cluster behind this app's back.
systemctl disable --now postgresql >/dev/null 2>&1 || true

# Directories the start phase fills. The durable root is left alone here: whether it
# already holds a cluster is the writer's decision at start, and a deployment that
# mounts storage there expects to find it untouched.
mkdir -p "$APP_ROOT/replica" "$TLS_DIR"
chown "$PG_OS_USER:$PG_OS_USER" "$APP_ROOT/replica" "$TLS_DIR"
chmod 0700 "$APP_ROOT/replica" "$TLS_DIR"

"$PG_BIN/postgres" --version
pg_note "complete bin=$PG_BIN"
