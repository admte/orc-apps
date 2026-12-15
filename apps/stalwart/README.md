stalwart

Runs a Stalwart mail server: receives mail for your domain, keeps the mailboxes, and serves mail,
calendar and contact apps over IMAP, JMAP, CalDAV and CardDAV. The version is the Stalwart
release, 1.2.4 by default.

- `domain` (required): the mail domain, for example `example.com`
- `admin_password` (required): initial password of `admin@<domain>`, the administrator
- `server_cert`, `server_key` (optional): PEM certificate and key for the server's host name; the
  host name is the certificate's first DNS name, and a self-signed pair is generated without them
- `primary` (optional): `false` parks the machine, which then runs no mail server; left out, the
  machine serves. Only one machine may serve, because each keeps its own data

`domain` and `admin_password` are read only on the first start of an empty server. After that,
sign in to the web admin at `https://<host name>/admin` as `admin@<domain>`, change the password
and enrol two-factor sign-in, then manage everything there: accounts, aliases, more domains, DKIM
keys, the outgoing relay, spam settings. Those settings are kept with the mail and never reset by
a restart.

Ports: SMTP 25, submission 465 (TLS) and 587 (STARTTLS), IMAP 993 (TLS), HTTPS 443 (web admin,
JMAP, CalDAV, CardDAV, client autoconfiguration). All mail and settings live in
`/var/lib/orc-stalwart/data`. Run one machine per server: each machine keeps its own data.

Runs on Linux (amd64, arm64).
