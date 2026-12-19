#!/bin/sh
set -eu

usage() {
	cat <<'USAGE'
Usage: start-opencode.sh --base-url=URL --model=NAME [--api-key-file=PATH] [--config-dir=DIR]

Writes OpenCode's system configuration so that every user on the machine uses
an OpenAI-compatible server (such as vLLM) as the default provider and model.
The API key goes into its own file, readable by root only, which the
configuration references; it is never printed or put on a command line.

  --base-url=URL       server's OpenAI-compatible API, including /v1
  --model=NAME         model name the server serves, as in its /v1/models
  --api-key-file=PATH  file holding the server's API key (optional)
  --config-dir=DIR     OpenCode's system configuration directory (default: /etc/opencode)
  --help               show this help
USAGE
}

fail() {
	echo "opencode configure: $*" >&2
	exit 1
}

usage_error() {
	echo "opencode configure: $*" >&2
	usage >&2
	exit 2
}

# Arguments win; the environment ORC8R also provides lets the script run by hand.
base_url=${BASE_URL:-}
model=${MODEL:-}
key_file=${API_KEY_FILE:-}
config_dir=/etc/opencode
for arg; do
	case $arg in
	--base-url=*) base_url=${arg#--base-url=} ;;
	--model=*) model=${arg#--model=} ;;
	--api-key-file=*) key_file=${arg#--api-key-file=} ;;
	--config-dir=*) config_dir=${arg#--config-dir=} ;;
	--help) usage; exit 0 ;;
	*) usage_error "unknown argument $arg" ;;
	esac
done
[ -n "$base_url" ] || usage_error "--base-url is required"
[ -n "$model" ] || usage_error "--model is required"
[ -n "$config_dir" ] || usage_error "--config-dir must not be empty"

# Both values are written into a JSON string, and OpenCode expands {env:…} and
# {file:…} inside strings, so quotes, backslashes, braces and control characters
# are refused rather than escaped.
case "$base_url" in
*[![:print:]]*) fail "base_url contains a control character" ;;
esac
printf '%s\n' "$base_url" | grep -Eq '^https?://[]A-Za-z0-9._~:/?#@!$&()*+,;=%[-]+$' ||
	fail "base_url must be an http:// or https:// URL without quotes, braces or spaces"
# The URL is logged and lands in a file every user can read.
authority=${base_url#*://}
authority=${authority%%/*}
case "$authority" in
*@*) fail "base_url must not carry credentials; give the key as api_key" ;;
esac
case "$model" in
*[![:print:]]*) fail "model contains a control character" ;;
esac
printf '%s\n' "$model" | grep -Eq '^[A-Za-z0-9._:/@+-]+$' ||
	fail "model may contain only letters, digits and . _ : / @ + -"

command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required"
command -v opencode >/dev/null 2>&1 || fail "opencode is not installed; install must run first"

provider=vllm-server
config="$config_dir/opencode.json"
key_path="$config_dir/api-key"
marker="$config_dir/.orc8r-opencode"

# The system configuration outranks every user's and project's. Replace it only
# when this app wrote it and nobody has changed it since.
if [ -e "$config" ]; then
	if [ ! -f "$marker" ] ||
		[ "$(sha256sum "$config" | awk '{ print $1 }')" != "$(cat "$marker")" ]; then
		fail "$config exists and was not written by this app; not replacing it"
	fi
fi
[ ! -e "$config_dir/opencode.jsonc" ] ||
	fail "$config_dir/opencode.jsonc exists; remove it or merge it by hand"

umask 077
mkdir -p "$config_dir"
chmod 0755 "$config_dir"
work=$(mktemp -d "$config_dir/.configure.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'rm -rf "$work"; exit 1' HUP INT TERM

api_key_setting=
if [ -n "$key_file" ] || [ -n "${API_KEY:-}" ]; then
	# The file carries a trailing newline; the key itself must not, and OpenCode
	# pastes the file's contents into a JSON string.
	if [ -n "$key_file" ]; then
		[ -r "$key_file" ] || fail "the API key file is not readable"
		tr -d '\r\n' <"$key_file" >"$work/api-key"
	else
		printf '%s' "$API_KEY" | tr -d '\r\n' >"$work/api-key"
	fi
	[ -s "$work/api-key" ] || fail "api_key is empty"
	if grep -q '["\\[:cntrl:]]' "$work/api-key"; then
		fail "api_key contains a quote, a backslash or a control character"
	fi
	chmod 0600 "$work/api-key"
	api_key_setting=",
        \"apiKey\": \"{file:$key_path}\""
fi

cat >"$work/opencode.json" <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "update": "disable",
  "model": "$provider/$model",
  "providers": {
    "$provider": {
      "name": "vLLM server",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "$base_url"$api_key_setting
      },
      "models": {
        "$model": {
          "name": "$model"
        }
      }
    }
  }
}
EOF
chmod 0644 "$work/opencode.json"

if [ -f "$work/api-key" ]; then
	mv -f "$work/api-key" "$key_path"
else
	rm -f "$key_path"
fi
sha256sum "$work/opencode.json" | awk '{ print $1 }' >"$work/marker"
chmod 0644 "$work/marker"
mv -f "$work/opencode.json" "$config"
mv -f "$work/marker" "$marker"

if [ -n "$api_key_setting" ]; then
	echo "opencode configure: configured base_url=$base_url model=$model api_key=set" >&2
else
	echo "opencode configure: configured base_url=$base_url model=$model api_key=none" >&2
fi
