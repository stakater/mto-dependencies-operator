#!/bin/bash
# Runs before PostgreSQL starts, in an init container from the same image.
# Needs PGDATA, PG_MAJOR (set by the image), POSTGRES_USER, and a writable /nss and /tmp.
set -euo pipefail

# 1. A passwd entry for the pod's user ID. Red Hat's entrypoint adds one to
#    /etc/passwd itself when the ID has none (OpenShift's arbitrary IDs), which
#    a read-only root filesystem refuses. The server's container mounts this
#    copy over /etc/passwd instead.
cp /etc/passwd /nss/passwd
if ! whoami >/dev/null 2>&1; then
  echo "postgres:x:$(id -u):$(id -g):PostgreSQL:/var/lib/postgresql:/sbin/nologin" >>/nss/passwd
fi

# 2. A new volume: the image's entrypoint initialises it. Nothing to do.
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "prepare: no data in $PGDATA yet; the server initialises it"
  exit 0
fi

# 3. Same major version only: data from another one needs pg_upgrade.
major=$(cat "$PGDATA/PG_VERSION")
if [ "$major" != "$PG_MAJOR" ]; then
  echo "prepare: the data in $PGDATA is PostgreSQL $major and this image is PostgreSQL $PG_MAJOR;" \
    "moving across major versions needs pg_upgrade, which this chart does not do" >&2
  exit 1
fi

# 4. When the C library's sort order changed since an index was built (a new
#    image, or data from another distribution's image), rebuild the indexes
#    and record the new version, before any client connects. This is
#    PostgreSQL's own advice for a collation version mismatch. The temporary
#    server listens on a socket in /tmp only, and trusts local connections
#    through its own pg_hba file, not the data directory's.
printf 'local all all trust\n' >/tmp/prepare-hba.conf
pg_ctl -w -s -l /tmp/prepare.log \
  -o "-c listen_addresses= -c unix_socket_directories=/tmp -c hba_file=/tmp/prepare-hba.conf" start \
  || { cat /tmp/prepare.log >&2; exit 1; }
trap 'pg_ctl -w -s -m fast stop' EXIT

sql() { psql -X -q -v ON_ERROR_STOP=1 -h /tmp -U "$POSTGRES_USER" "$@"; }
changed=$(sql -d postgres -tA -c "SELECT datname FROM pg_database
  WHERE datallowconn AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)")
if [ -z "$changed" ]; then
  echo "prepare: collation unchanged; nothing to rebuild"
  exit 0
fi
while IFS= read -r db; do
  echo "prepare: $db: the C library's collation changed; rebuilding its indexes"
  sql -d "$db" -v db="$db" <<'SQL'
REINDEX DATABASE;
ALTER DATABASE :"db" REFRESH COLLATION VERSION;
SQL
done <<<"$changed"
echo "prepare: done"
