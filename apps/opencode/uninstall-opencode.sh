#!/bin/sh
set -eu

usage() {
	cat <<'USAGE'
Usage: uninstall-opencode.sh [--version=VERSION] [--install-root=DIR] [--bin-dir=DIR] [--config-dir=DIR]

Removes one OpenCode release that install-opencode.sh installed, and the
opencode link while it still points into it. Without --version it removes the
release the opencode link points at. When no release is left, it also removes
the configuration start-opencode.sh wrote, and nothing else in the
configuration directory.

  --version=VERSION   OpenCode release to remove, e.g. 2.5.1
  --install-root=DIR  directory each release is unpacked under (default: /opt/opencode)
  --bin-dir=DIR       where opencode is linked (default: /usr/local/bin)
  --config-dir=DIR    OpenCode's system configuration directory (default: /etc/opencode)
  --help              show this help
USAGE
}

note() {
	echo "opencode uninstall: $*" >&2
}

usage_error() {
	echo "opencode uninstall: $*" >&2
	usage >&2
	exit 2
}

requested=
root=/opt/opencode
bin_dir=/usr/local/bin
config_dir=/etc/opencode
for arg; do
	case $arg in
	--version=*) requested=${arg#--version=} ;;
	--install-root=*) root=${arg#--install-root=} ;;
	--bin-dir=*) bin_dir=${arg#--bin-dir=} ;;
	--config-dir=*) config_dir=${arg#--config-dir=} ;;
	--help) usage; exit 0 ;;
	*) usage_error "unknown argument $arg" ;;
	esac
done
[ -n "$root" ] || usage_error "--install-root must not be empty"
[ -n "$bin_dir" ] || usage_error "--bin-dir must not be empty"
[ -n "$config_dir" ] || usage_error "--config-dir must not be empty"

if [ -z "$requested" ]; then
	# The install ran without --version and took the then-latest release, so
	# the release the opencode link points at is the one to remove.
	target=$(readlink "$bin_dir/opencode" 2>/dev/null || true)
	case "$target" in
	"$root"/*/bin/opencode)
		requested=${target#"$root"/}
		requested=${requested%/bin/opencode}
		;;
	esac
fi

if [ -n "$requested" ]; then
	version=${requested#v}
	case "$version" in
	'' | *[!0-9.]* | .* | *..* | *.)
		echo "opencode uninstall: invalid version: $requested" >&2
		exit 1
		;;
	esac
	prefix="$root/$version"

	# A version change may install the new release before removing the old
	# one, so the link is removed only while it still points into this release.
	target=$(readlink "$bin_dir/opencode" 2>/dev/null || true)
	case "$target" in
	"$prefix"/*) rm -f "$bin_dir/opencode" ;;
	esac
	rm -rf "$prefix"
	note "removed version=$version"
else
	note "no installed release to remove"
fi

# Another release still installed means the app is still on the node (a
# version change, or several versions side by side): its configuration stays.
for dir in "$root"/*/bin/opencode; do
	[ -e "$dir" ] && exit 0
done
rmdir "$root" 2>/dev/null || true

# Remove only what start-opencode.sh wrote. A system configuration someone else
# put there (the marker no longer matches) is left as it is.
marker="$config_dir/.orc8r-opencode"
config="$config_dir/opencode.json"
if [ -f "$marker" ]; then
	if [ -f "$config" ] &&
		[ "$(sha256sum "$config" | awk '{ print $1 }')" = "$(cat "$marker")" ]; then
		rm -f "$config"
	elif [ -f "$config" ]; then
		note "left $config in place: it was changed after this app wrote it"
	fi
	rm -f "$config_dir/api-key" "$marker"
	rmdir "$config_dir" 2>/dev/null || true
	note "removed configuration dir=$config_dir"
fi
