# postgres

Runs a PostgreSQL server that takes only TLS connections and comes with a database and a
superuser login ready for your application. Run it on more machines as replicas and each keeps a
read-only copy of the primary, which takes the writes. The version is the PostgreSQL major,
any of the majors the PostgreSQL project still supports, 19 by default: choosing a newer one
upgrades the data in place.

- `db_password` (required): password of the superuser login
- `db_name` (optional): database created for your application, default `app`
- `db_superuser` (optional): PostgreSQL superuser your application connects as, which owns the
  database, default `admin`
- `max_connections` (optional): most client connections at once, default `100`
- `primary` (optional): `true` on the machine that takes the writes, `false` on a replica;
  required when `peers` names more than one machine, and a single machine is the primary
- `peers` (optional): host name of every machine of the database, one per line, the primary
  first; a replica copies from the first line, and needs the list
- `ca` (optional): PEM chain of the CA that issued the certificates below; required for replicas
- `server_cert`, `server_key` (optional): PEM certificate and key the server presents, valid for
  the names clients and replicas dial; a self-signed pair is generated without them
- `client_cert`, `client_key` (optional): PEM certificate and key a replica presents to the
  primary; required on a replica

Runs on Debian and Ubuntu Linux (amd64, arm64).
