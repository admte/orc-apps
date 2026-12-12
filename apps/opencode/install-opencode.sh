#!/bin/sh
set -eu

usage() {
	cat <<'USAGE'
Usage: install-opencode.sh [--version=VERSION] [--install-root=DIR] [--bin-dir=DIR]

Installs one OpenCode release from its GitHub release assets under its own
directory and links opencode onto PATH. Without --version it installs the
latest stable release.

  --version=VERSION   OpenCode release to install, e.g. 2.5.1 (default: latest)
  --install-root=DIR  directory each release is unpacked under (default: /opt/opencode)
  --bin-dir=DIR       where opencode is linked (default: /usr/local/bin)
  --help              show this help
USAGE
}

fail() {
	echo "opencode install: $*" >&2
	exit 1
}

usage_error() {
	echo "opencode install: $*" >&2
	usage >&2
	exit 2
}

need() {
	command -v "$1" >/dev/null 2>&1 || fail "$1 is required"
}

requested=
root=/opt/opencode
bin_dir=/usr/local/bin
for arg; do
	case $arg in
	--version=*) requested=${arg#--version=} ;;
	--install-root=*) root=${arg#--install-root=} ;;
	--bin-dir=*) bin_dir=${arg#--bin-dir=} ;;
	--help) usage; exit 0 ;;
	*) usage_error "unknown argument $arg" ;;
	esac
done
[ -n "$root" ] || usage_error "--install-root must not be empty"
[ -n "$bin_dir" ] || usage_error "--bin-dir must not be empty"

[ "$(uname -s)" = Linux ] || fail "unsupported operating system: $(uname -s)"
need curl
need tar
need sha256sum
need awk

repo=https://github.com/anomalyco/opencode

if [ -z "$requested" ]; then
	# The redirect behind /releases/latest names the newest stable release
	# without the GitHub API, whose anonymous rate limit a pool of nodes behind
	# one address exhausts quickly.
	location=$(curl -fsSI "$repo/releases/latest" | tr -d '\r' |
		awk 'tolower($1) == "location:" { print $2; exit }') || location=
	requested=${location##*/tag/}
	[ -n "$location" ] && [ "$requested" != "$location" ] ||
		fail "could not determine the latest OpenCode release"
	case "$requested" in
	v[0-9]*) ;;
	*) fail "the latest GitHub release is not an OpenCode CLI release; choose a version tag=$requested" ;;
	esac
fi

version=${requested#v}
# The version reaches a path and a URL, so it is checked as input. The repository
# also tags other products (cli-rs-v…, process-daemon-v…); only vX.Y.Z is the CLI.
case "$version" in
'' | *[!0-9.]* | .* | *..* | *.) fail "invalid version: $requested" ;;
esac
printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
	fail "invalid version: $requested"

case "$(uname -m)" in
x86_64 | amd64) arch=x64 ;;
aarch64 | arm64) arch=arm64 ;;
*) fail "unsupported architecture: $(uname -m)" ;;
esac
# The x64 build needs AVX2; older CPUs get the baseline build, as upstream's own
# installer does.
variant=
if [ "$arch" = x64 ] && ! grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
	variant=-baseline
fi
libc=
if ls /lib/ld-musl-* >/dev/null 2>&1; then
	libc=-musl
fi
asset="opencode-linux-$arch$variant$libc.tar.gz"
base="$repo/releases/download/v$version"
prefix="$root/$version"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'rm -rf "$work"; exit 1' HUP INT TERM

# The checksum file first: releases before 2.2.0 publish none, and a release
# without one fails here, before a download of over 100 MB, rather than
# installing an unverified binary as root.
if status=$(curl -sSL --retry 3 -o "$work/sums.txt" -w '%{http_code}' "$base/SHA256SUMS"); then :; else
	fail "could not reach GitHub to fetch the checksum file version=$version"
fi
case "$status" in
200) ;;
404) fail "no checksum file is published for this release version=$version" ;;
*) fail "could not fetch the checksum file version=$version http=$status" ;;
esac
echo "opencode install: downloading version=$version asset=$asset" >&2
curl -fsSL --retry 3 "$base/$asset" -o "$work/$asset" ||
	fail "could not download $asset version=$version"

# Compared explicitly rather than with `grep … | sha256sum -c -`: BusyBox's
# sha256sum exits 0 on empty input, so a missing entry would pass on Alpine.
tr -d '\r' <"$work/sums.txt" >"$work/sums.clean"
expected=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1; exit }' "$work/sums.clean")
[ -n "$expected" ] || fail "checksum for $asset was not published version=$version"
expected=$(printf '%s' "$expected" | tr 'A-F' 'a-f')
actual=$(sha256sum "$work/$asset" | awk '{ print $1 }')
[ "$actual" = "$expected" ] || fail "checksum verification failed for $asset version=$version"

# The musl build links libstdc++ and libgcc, which a minimal Alpine lacks.
have_musl_runtime() {
	[ -e /usr/lib/libstdc++.so.6 ] &&
		{ [ -e /usr/lib/libgcc_s.so.1 ] || [ -e /lib/libgcc_s.so.1 ]; }
}
if [ -n "$libc" ] && ! have_musl_runtime; then
	command -v apk >/dev/null 2>&1 ||
		fail "libstdc++ and libgcc are required by the musl build"
	apk add --no-cache -q libstdc++ libgcc ||
		fail "could not install libstdc++ and libgcc with apk"
fi

mkdir -p "$work/unpacked"
tar -xzf "$work/$asset" -C "$work/unpacked"
[ -f "$work/unpacked/opencode" ] || fail "opencode binary is missing from $asset"

# Claim only this version's subtree: /opt/opencode may predate this app.
rm -rf "$prefix"
mkdir -p "$prefix/bin"
install -m 0755 "$work/unpacked/opencode" "$prefix/bin/opencode"

mkdir -p "$bin_dir"
ln -sfn "$prefix/bin/opencode" "$bin_dir/opencode"

actual_version=$("$prefix/bin/opencode" --version 2>/dev/null) ||
	fail "the installed binary does not run version=$version"
case "$actual_version" in
*"$version"*) ;;
*) fail "installed version '$actual_version' does not match $version" ;;
esac

echo "opencode install: installed version=$version prefix=$prefix" >&2
