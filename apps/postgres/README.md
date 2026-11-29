# postgres

Runs a PostgreSQL server that accepts only TLS connections and comes with a database and a login
ready for your application. Give further machines a number above 1 and each keeps a read-only copy
of the first, which takes the writes. The version is the PostgreSQL major (15 to 19 today, each one
the PostgreSQL project still supports): choosing a newer major upgrades the data in place, and an
older one is refused, because going back needs a dump and a restore.

- `db_password` (required): password of the database login
- `db_name` (optional): database created for your application, default `app`
- `db_user` (optional): login your application connects as, default `app`
- `max_connections` (optional): most client connections at once, default `100`
- `slot` (optional): this machine's number, default `1`; 1 takes the writes, every other number
  keeps a copy
- `pool` (optional): name shared by the machines of one database, shown in its logs
- `writer` (optional): host name of machine 1; required above 1
- `peers` (optional): host name of every machine of the database, one per line; lets machine 1
  check that no copy is newer than its own data before it takes writes
- `ca` (optional): PEM chain of the CA that issued the certificates below; required for copies
- `server_cert`, `server_key` (optional): PEM certificate and key the server presents; a
  self-signed pair is generated without them
- `client_cert`, `client_key` (optional): PEM certificate and key a copy presents to machine 1;
  required above 1

Runs on Debian and Ubuntu Linux (amd64, arm64).
