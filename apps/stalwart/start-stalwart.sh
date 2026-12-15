#!/bin/sh
set -eu

# Start phase. Stalwart keeps its whole configuration in its data store; config.json only
# says where that store is. Before the server starts, this script brings up the server in
# recovery mode (management API on loopback only, no mail services), applies the settings
# the app owns, and stops it again:
#
#   every start   the listeners matching the declared endpoints, the TLS certificate, the
#                 host name taken from it, and a console log the host collects
#   empty store   also the mail domain and its administrator, admin@<domain>
#
# The recovery administrator is a random credential that lives only for that step and is
# never written to disk. The script then execs the server, which binds its ports as root
# and continues as the stalwart account. Everything else (accounts, more domains, the
# outgoing relay, spam settings) is managed in the web admin and never overwritten here.

VERSION=
PRIMARY=
DOMAIN=
ADMIN_PASSWORD_FILE=
SERVER_CERT_FILE=
SERVER_KEY_FILE=
for arg; do
	case $arg in
	--version=*) VERSION=${arg#--version=} ;;
	--primary=*) PRIMARY=${arg#--primary=} ;;
	--domain=*) DOMAIN=${arg#--domain=} ;;
	--admin-password-file=*) ADMIN_PASSWORD_FILE=${arg#--admin-password-file=} ;;
	--server-cert-file=*) SERVER_CERT_FILE=${arg#--server-cert-file=} ;;
	--server-key-file=*) SERVER_KEY_FILE=${arg#--server-key-file=} ;;
	*) echo "stalwart start: unknown argument: $arg" >&2; exit 2 ;;
	esac
done
VERSION=${VERSION#v}

fail() {
	echo "stalwart start: $*" >&2
	exit 1
}

BIN=/opt/orc-stalwart/$VERSION/stalwart
CLI=/opt/orc-stalwart/$VERSION/stalwart-cli
DATA=/var/lib/orc-stalwart/data
ETC=/etc/orc-stalwart
CONFIG=$ETC/config.json
TLS=$ETC/tls
SETUP_PORT=47380

[ "$(id -u)" -eq 0 ] || fail "must run as root"

# Each machine keeps its own database, so a second machine would be a separate, empty mail
# server. It parks instead: the service stays up, serves nothing, and its endpoints stay
# unready.
case $PRIMARY in
'' | true) ;;
false)
	echo "stalwart start: another machine serves this mail server; this one stays parked"
	exec sleep infinity
	;;
*) fail "--primary must be true or false, got '$PRIMARY'" ;;
esac
[ -x "$BIN" ] && [ -x "$CLI" ] || fail "Stalwart $VERSION is not installed; run the install phase"
id stalwart >/dev/null 2>&1 || fail "the stalwart account is missing; run the install phase"

# JSON string body of a value. Control characters (newlines included) are refused: none
# belongs in a domain, a host name, a password or a path.
json() {
	case $1 in
	*[[:cntrl:]]*) fail "a value contains a control character" ;;
	esac
	printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

install -d -m 0750 -o stalwart -g stalwart /var/lib/orc-stalwart "$DATA"
# The server opens its store before it drops to the stalwart account, so files it created
# then belong to root; a restore point carries them back the same way. Hand them over.
chown -R stalwart:stalwart "$DATA"
install -d -m 0750 -o root -g stalwart "$ETC"
install -d -m 0750 -o stalwart -g stalwart "$TLS"

# The certificate, staged where the stalwart account can read it. Without one, a
# self-signed pair for this machine's host name, kept across restarts.
if [ -n "$SERVER_CERT_FILE" ] && [ -n "$SERVER_KEY_FILE" ]; then
	install -m 0644 -o stalwart -g stalwart "$SERVER_CERT_FILE" "$TLS/cert.pem"
	install -m 0600 -o stalwart -g stalwart "$SERVER_KEY_FILE" "$TLS/key.pem"
elif [ ! -s "$TLS/cert.pem" ] || [ ! -s "$TLS/key.pem" ]; then
	name=$(hostname -f 2>/dev/null || hostname)
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
		-subj "/CN=$name" -addext "subjectAltName=DNS:$name" \
		-keyout "$TLS/key.pem" -out "$TLS/cert.pem" 2>/dev/null
	chown stalwart:stalwart "$TLS/key.pem" "$TLS/cert.pem"
	chmod 0600 "$TLS/key.pem"
fi

# The host name is the certificate's first DNS name that is not a wildcard.
HOSTNAME=$(openssl x509 -in "$TLS/cert.pem" -noout -ext subjectAltName 2>/dev/null |
	tr ',' '\n' | sed -n 's/^ *DNS://p' | grep -v '^\*' | head -n 1)
[ -n "$HOSTNAME" ] || HOSTNAME=$(openssl x509 -in "$TLS/cert.pem" -noout -subject -nameopt multiline |
	sed -n 's/^ *commonName *= *//p')
[ -n "$HOSTNAME" ] || fail "the certificate names no host"

printf '{"@type":"RocksDb","path":"%s/"}\n' "$(json "$DATA")" >"$CONFIG"
chown root:stalwart "$CONFIG"
chmod 0640 "$CONFIG"

FIRST_START=false
[ -n "$(ls -A "$DATA")" ] || FIRST_START=true
if $FIRST_START; then
	[ -n "$DOMAIN" ] || fail "--domain is required on the first start"
	[ -n "$ADMIN_PASSWORD_FILE" ] && [ -s "$ADMIN_PASSWORD_FILE" ] ||
		fail "--admin-password-file is required on the first start"
	ADMIN_PASSWORD=$(cat "$ADMIN_PASSWORD_FILE")
fi

# Bind every listener to all addresses: dual-stack where the machine has IPv6.
if [ -e /proc/net/if_inet6 ]; then ANY='[::]'; else ANY='0.0.0.0'; fi

# The setup plan, one operation per line (stalwart-cli apply). Upserts match on a natural
# key, so applying it on every start converges instead of duplicating.
plan() {
	if $FIRST_START; then
		printf '{"@type":"upsert","object":"Domain","matchOn":["name"],"value":{"dom":{"name":"%s"}}}\n' \
			"$(json "$DOMAIN")"
		printf '{"@type":"upsert","object":"Account","matchOn":["name"],"value":{"adm":{"@type":"User","name":"admin","domainId":"#dom","roles":{"@type":"Admin"},"credentials":{"0":{"@type":"Password","secret":"%s"}}}}}\n' \
			"$(json "$ADMIN_PASSWORD")"
		printf '{"@type":"update","object":"SystemSettings","value":{"defaultHostname":"%s","defaultDomainId":"#dom"}}\n' \
			"$(json "$HOSTNAME")"
	else
		printf '{"@type":"update","object":"SystemSettings","value":{"defaultHostname":"%s"}}\n' "$(json "$HOSTNAME")"
	fi
	printf '{"@type":"upsert","object":"Tracer","matchOn":["@type"],"value":{"out":{"@type":"Stdout","level":"info","ansi":false,"enable":true}}}\n'
	printf '{"@type":"upsert","object":"Certificate","matchOn":["certificate"],"value":{"crt":{"certificate":{"@type":"File","filePath":"%s"},"privateKey":{"@type":"File","filePath":"%s"}}}}\n' \
		"$(json "$TLS/cert.pem")" "$(json "$TLS/key.pem")"
	printf '{"@type":"upsert","object":"NetworkListener","matchOn":["name"],"value":{'
	printf '"smtp":{"name":"smtp","protocol":"smtp","bind":{"%s:25":true}},' "$ANY"
	printf '"submissions":{"name":"submissions","protocol":"smtp","bind":{"%s:465":true},"useTls":true,"implicitTls":true},' "$ANY"
	printf '"submission":{"name":"submission","protocol":"smtp","bind":{"%s:587":true}},' "$ANY"
	printf '"imaps":{"name":"imaps","protocol":"imap","bind":{"%s:993":true},"useTls":true,"implicitTls":true},' "$ANY"
	printf '"https":{"name":"https","protocol":"http","bind":{"%s:443":true},"useTls":true,"implicitTls":true}' "$ANY"
	printf '}}\n'
}

# Recovery mode, as the stalwart account so every file it creates stays the server's.
SETUP_SECRET=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin \
	STALWART_RECOVERY_MODE=1 \
	STALWART_RECOVERY_MODE_BIND=127.0.0.1 \
	STALWART_RECOVERY_MODE_PORT=$SETUP_PORT \
	STALWART_RECOVERY_ADMIN="orc-setup:$SETUP_SECRET" \
	setpriv --reuid=stalwart --regid=stalwart --init-groups \
	"$BIN" --config "$CONFIG" &
SETUP_PID=$!
trap 'kill "$SETUP_PID" 2>/dev/null || :' EXIT

i=0
until curl -fsS -o /dev/null "http://127.0.0.1:$SETUP_PORT/healthz/live" 2>/dev/null; do
	kill -0 "$SETUP_PID" 2>/dev/null || fail "the server exited during setup"
	i=$((i + 1))
	[ "$i" -lt 120 ] || fail "the server did not open its setup listener"
	sleep 0.5
done

# The plan goes over stdin and the secret over the environment: neither reaches the disk
# or the process list.
plan | STALWART_PASSWORD=$SETUP_SECRET "$CLI" --url "http://127.0.0.1:$SETUP_PORT" \
	--user orc-setup --no-color apply --stdin --quiet ||
	fail "applying the setup plan failed"

kill "$SETUP_PID"
wait "$SETUP_PID" 2>/dev/null || :
trap - EXIT
unset SETUP_SECRET ADMIN_PASSWORD

if $FIRST_START; then
	echo "stalwart start: created $DOMAIN and its administrator admin@$DOMAIN"
fi
echo "stalwart start: serving as $HOSTNAME"

exec env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin \
	RUN_AS_USER=stalwart RUN_AS_GROUP=stalwart \
	"$BIN" --config "$CONFIG"
