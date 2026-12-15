#!/bin/sh
set -eu

# Install phase: the Stalwart server release named by --version and the command-line
# client that configures it, unpacked under /opt/orc-stalwart/<version>, and the system
# account the server runs as. Each download is checked against the checksum published
# with it. Nothing machine-specific is written, so the result is image-safe.

# The client is released separately from the server; this release speaks the 1.x API.
CLI_VERSION=2.0.1

VERSION=
for arg; do
	case $arg in
	--version=*) VERSION=${arg#--version=} ;;
	*) echo "stalwart install: unknown argument: $arg" >&2; exit 2 ;;
	esac
done
VERSION=${VERSION#v}
case $VERSION in
1.[0-9]*.[0-9]*) ;;
*) echo "stalwart install: --version must be a 1.x release, got '$VERSION'" >&2; exit 2 ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "stalwart install: must run as root" >&2; exit 1; }
for tool in curl tar xz sha256sum openssl setpriv; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "stalwart install: '$tool' is required" >&2
		exit 1
	}
done

case $(uname -m) in
x86_64 | amd64) TRIPLE=x86_64-unknown-linux-gnu ;;
aarch64 | arm64) TRIPLE=aarch64-unknown-linux-gnu ;;
*) echo "stalwart install: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

DEST=/opt/orc-stalwart/$VERSION
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# fetch <url> <file>: downloads <file> and its .sha256 and verifies it.
fetch() {
	curl -fsSL --retry 3 -o "$TMP/$2" "$1/$2"
	curl -fsSL --retry 3 -o "$TMP/$2.sha256" "$1/$2.sha256"
	want=$(awk '{ print $1; exit }' "$TMP/$2.sha256")
	have=$(sha256sum "$TMP/$2" | awk '{ print $1 }')
	[ -n "$want" ] && [ "$want" = "$have" ] || {
		echo "stalwart install: checksum mismatch for $2" >&2
		exit 1
	}
}

if [ ! -x "$DEST/stalwart" ] || [ ! -x "$DEST/stalwart-cli" ]; then
	fetch "https://github.com/stalwartlabs/stalwart/releases/download/v$VERSION" "stalwart-$TRIPLE.tar.gz"
	fetch "https://github.com/stalwartlabs/cli/releases/download/v$CLI_VERSION" "stalwart-cli-$TRIPLE.tar.xz"
	mkdir -p "$TMP/server" "$TMP/cli"
	tar -xzf "$TMP/stalwart-$TRIPLE.tar.gz" -C "$TMP/server"
	tar -xJf "$TMP/stalwart-cli-$TRIPLE.tar.xz" -C "$TMP/cli"
	mkdir -p "$DEST"
	install -m 0755 "$(find "$TMP/server" -type f -name stalwart | head -n 1)" "$DEST/stalwart"
	install -m 0755 "$(find "$TMP/cli" -type f -name stalwart-cli | head -n 1)" "$DEST/stalwart-cli"
fi

if ! id stalwart >/dev/null 2>&1; then
	useradd --system --no-create-home --home-dir /var/lib/orc-stalwart --shell /usr/sbin/nologin stalwart
fi

"$DEST/stalwart" --version
