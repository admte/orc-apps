#!/bin/sh
set -eu

# Install phase: the PostgreSQL server and client packages for one major version
# (--version; without it, the major of a cluster already on this machine) from the PGDG
# apt repository, at the newest minor it offers for this OS release. Installing again is how a minor moves: the start phase never runs
# apt, so a restart never changes the minor.
#
# When this machine already holds a cluster of an older major (a version change, or data
# restored onto a new machine), that major is installed too, with the new major's build of
# each of its extension packages: the start phase upgrades the cluster with pg_upgrade,
# which needs both.
#
# A major the repository does not offer for this OS release is an error, never a quiet
# switch to another major or another release's packages.
#
# This app runs its own PostgreSQL on port 5432. A machine already running a PostgreSQL
# cluster of its own (a distribution package's, or another install's) is refused before
# anything is changed.
#
# No cluster is created here and no secret is written, so the result is identical on
# every machine and safe to snapshot into a reusable machine image. initdb, the
# application role, and a replica's seed all belong to the start phase.

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PG_PHASE=install
# shellcheck source=postgres-common.sh
. "$SCRIPT_DIR/postgres-common.sh"
PG_FLAGS="version $PG_LOCAL_FLAGS"
pg_parse_args "$@"
pg_init
pg_init_major

# The older major of a cluster already here, or nothing.
OLD_MAJOR=""
for d in "$PRIMARY_PGDATA" "$REPLICA_PGDATA"; do
	m=$(cluster_major "$d")
	if [ -n "$m" ] && [ "$m" -lt "$PG_MAJOR" ]; then
		[ -n "$OLD_MAJOR" ] && [ "$OLD_MAJOR" -ge "$m" ] || OLD_MAJOR=$m
	fi
done

# The old major's extension packages, by the name of the new major's build.
extension_packages() {
	[ -n "$OLD_MAJOR" ] || return 0
	dpkg-query -W -f '${Package} ${Status}\n' "postgresql-$OLD_MAJOR-*" 2>/dev/null |
		awk '$NF == "installed" { print $1 }' |
		sed "s/^postgresql-$OLD_MAJOR-/postgresql-$PG_MAJOR-/"
}

# The fingerprint of the key that signs the PGDG repository (www.postgresql.org/download).
PGDG_KEY_FINGERPRINT=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8

# Clusters running on this machine that this app does not own: the ones registered with
# postgresql-common (this app never registers its own), and any postgresql@ unit. One
# line each, nothing when there are none.
foreign_clusters() {
	if command -v pg_lsclusters >/dev/null 2>&1; then
		pg_lsclusters -h 2>/dev/null | awk '$4 ~ /^online/ { print "cluster " $1 "/" $2 " on port " $3 }'
	fi
	if systemctl is-active --quiet 'postgresql@*' 2>/dev/null; then
		systemctl list-units --plain --no-legend --state=active 'postgresql@*' 2>/dev/null |
			awk '{ print "service " $1 }'
	fi
}

[ "$(id -u)" -eq 0 ] || pg_fail "must run as root"
command -v apt-get >/dev/null 2>&1 || pg_fail "unsupported distribution: apt-get not found"
pg_need systemctl

foreign=$(foreign_clusters)
if [ -n "$foreign" ]; then
	pg_fail "PostgreSQL is already running on this machine ($(printf '%s' "$foreign" | tr '\n' ';' | sed 's/;$//; s/;/; /g')); this app needs its own install and port 5432. Nothing was changed"
fi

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
VERSION_ID=${VERSION_ID:-?}
[ -n "$codename" ] || pg_fail "could not determine the release codename from /etc/os-release"
arch=$(dpkg --print-architecture)
release="$distro $VERSION_ID ($codename, $arch)"
# One error for every way the major cannot be had here, naming what to do about it.
unavailable() {
	pg_fail "PostgreSQL $1 cannot be installed on $release: $2. Choose another PostgreSQL major version"
}

# openssl is used by the start phase to read the server certificate's names and to
# generate one when none is supplied; gpg checks the repository's signing key.
pg_note "installing prerequisites (ca-certificates, curl, gnupg, openssl, postgresql-common)"
mkdir -p "$STATE_DIR"
apt-get update -qq || true
apt-get install -y -qq ca-certificates curl gnupg openssl postgresql-common ||
	unavailable "$PG_MAJOR" "the prerequisites could not be installed from the distribution's own repositories"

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
key_tmp=$(mktemp -d)
trap 'rm -rf "$key_tmp"' EXIT
curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc -o "$key_tmp/pgdg.asc" ||
	unavailable "$PG_MAJOR" "the PostgreSQL repository's signing key could not be fetched from www.postgresql.org"
# Every primary key in the file must be the one expected, before apt is told to trust it.
mkdir -m 0700 "$key_tmp/gnupg"
fingerprints=$(gpg --homedir "$key_tmp/gnupg" --batch --show-keys --with-colons "$key_tmp/pgdg.asc" 2>/dev/null |
	awk -F: '$1 == "pub" { want = 1; next } want && $1 == "fpr" { print $10; want = 0 }')
if [ "$fingerprints" != "$PGDG_KEY_FINGERPRINT" ]; then
	pg_fail "the PostgreSQL repository's signing key fetched from www.postgresql.org is not the expected one (fingerprint $PGDG_KEY_FINGERPRINT; got: $(printf '%s' "${fingerprints:-none}" | tr '\n' ' ')); not installing it"
fi
install -m 0644 "$key_tmp/pgdg.asc" /etc/apt/keyrings/pgdg.asc

pg_note "configuring the PGDG apt repo for $distro/$codename ($arch)"
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/pgdg.asc] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' \
	"$arch" "$codename" >/etc/apt/sources.list.d/pgdg.list
apt-get update -qq >"$STATE_DIR/apt-update.log" 2>&1 || true
if grep -q -E '^(E|Err|W):.*apt\.postgresql\.org' "$STATE_DIR/apt-update.log"; then
	unavailable "$PG_MAJOR" "apt.postgresql.org could not be reached, or has no repository for this release ($(grep -E '^(E|Err|W):.*apt\.postgresql\.org' "$STATE_DIR/apt-update.log" | head -n 2 | tr '\n' ' '))"
fi
for m in $OLD_MAJOR $PG_MAJOR; do
	candidate=$(LC_ALL=C apt-cache policy "postgresql-$m" 2>/dev/null | sed -n 's/^[[:space:]]*Candidate:[[:space:]]*//p')
	if [ -z "$candidate" ] || [ "$candidate" = "(none)" ]; then
		unavailable "$m" "the PostgreSQL repository has no postgresql-$m package for this release"
	fi
done

packages=""
for m in $OLD_MAJOR $PG_MAJOR; do
	packages="$packages postgresql-$m postgresql-client-$m"
done
pg_note "installing$packages $(extension_packages | tr '\n' ' ')at the newest minor offered"
# confold keeps the createcluster.conf edit above when PGDG's newer postgresql-common
# replaces the distro's. An installed package moves to the newest minor offered.
# shellcheck disable=SC2046,SC2086 # one package name per word
apt-get install -y -qq -o Dpkg::Options::=--force-confold $packages $(extension_packages) ||
	pg_fail "installing$packages failed"

for m in $OLD_MAJOR $PG_MAJOR; do
	[ -x "$(pg_bin_of "$m")/postgres" ] || pg_fail "postgresql-$m installed but $(pg_bin_of "$m")/postgres is missing"
done
id "$PG_OS_USER" >/dev/null 2>&1 || pg_fail "the $PG_OS_USER account was not created by the package"

# The packaged umbrella unit must never start a cluster behind this app's back.
systemctl disable --now postgresql >/dev/null 2>&1 || true

# Directories the start phase fills. The durable root is left alone here: whether it
# already holds a cluster is the primary's decision at start, and a deployment that
# mounts storage there expects to find it untouched.
mkdir -p "$APP_ROOT/replica" "$TLS_DIR"
chown "$PG_OS_USER:$PG_OS_USER" "$APP_ROOT/replica" "$TLS_DIR"
chmod 0700 "$APP_ROOT/replica" "$TLS_DIR"

"$PG_BIN/postgres" --version
pg_note "complete bin=$PG_BIN"
