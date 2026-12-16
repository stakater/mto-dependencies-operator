#!/bin/bash
# Runs before PostgreSQL starts, in an init container from the same image. The
# image has PostgreSQL's programs but no entrypoint that creates a data
# directory, so this does, with the result Docker's official image gives.
# Needs PGDATA, POSTGRES_USER, POSTGRES_DB, POSTGRES_PASSWORD_FILE, and a
# writable /nss and /tmp.
set -euo pipefail
shopt -s nullglob

# 1. A passwd entry for the pod's user ID, which PostgreSQL's programs look up
#    and OpenShift's arbitrary IDs do not have. /etc/passwd is on the read-only
#    root filesystem: here nss_wrapper serves this copy, and the server's
#    container mounts it over /etc/passwd.
cp /etc/passwd /nss/passwd
if ! whoami >/dev/null 2>&1; then
  echo "postgres:x:$(id -u):$(id -g):PostgreSQL:/var/lib/postgresql:/sbin/nologin" >>/nss/passwd
fi
export LD_PRELOAD=libnss_wrapper.so NSS_WRAPPER_PASSWD=/nss/passwd NSS_WRAPPER_GROUP=/etc/group

# A temporary server, on a socket in /tmp only. It trusts local connections
# through its own pg_hba file, not the data directory's. Crash recovery of a
# large volume may take long, and a restart would only begin it again: no
# timeout (pg_ctl's default is 60 seconds).
export PGHOST=/tmp PGCTLTIMEOUT=86400
start() { # $1: data directory
  printf 'local all all trust\n' >/tmp/prepare-hba.conf
  pg_ctl -D "$1" -w -s -l /tmp/prepare.log \
    -o "-c listen_addresses= -c unix_socket_directories=/tmp -c hba_file=/tmp/prepare-hba.conf" start \
    || { cat /tmp/prepare.log >&2; exit 1; }
  running=$1
  trap stop EXIT
}
stop() { trap - EXIT; pg_ctl -D "$running" -w -s -m fast stop; }
sql() { psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" "$@"; }

# 2. A new volume. Everything happens in a directory beside PGDATA, which takes
#    PGDATA's name only once it is complete: an interrupted first start leaves
#    no PGDATA, and the next one begins again. Roles, databases, encoding,
#    locale, time zone, listen address and pg_hba.conf are the Docker official
#    image's.
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  if [ -e "$PGDATA" ] && ! rmdir "$PGDATA"; then
    echo "prepare: $PGDATA has files but no PG_VERSION, so it is not a PostgreSQL data directory; not touching it" >&2
    exit 1
  fi
  new=$PGDATA.initialising
  [ ! -e "$new" ] || echo "prepare: an earlier first start was interrupted; beginning again"
  rm -rf "$new"
  TZ=Etc/UTC initdb -D "$new" --username="$POSTGRES_USER" --pwfile="$POSTGRES_PASSWORD_FILE" \
    --encoding=UTF8 --locale=en_US.utf8 --auth=trust -c listen_addresses='*'
  printf '\nhost all all all scram-sha-256\n' >>"$new/pg_hba.conf"
  start "$new"
  if [ "$POSTGRES_DB" != postgres ]; then
    sql -d postgres -v db="$POSTGRES_DB" <<<'CREATE DATABASE :"db";'
  fi
  for script in /docker-entrypoint-initdb.d/*; do
    echo "prepare: running $script"
    case $script in
      *.sh) PGDATA=$new POSTGRES_PASSWORD=$(<"$POSTGRES_PASSWORD_FILE") bash -eo pipefail "$script" ;;
      *.sql) sql -d "$POSTGRES_DB" -f "$script" ;;
      *) echo "prepare: only .sh and .sql scripts are supported" >&2; exit 1 ;;
    esac
  done
  stop
  sync
  mv -T "$new" "$PGDATA"
  sync
  echo "prepare: created the database server in $PGDATA"
  exit 0
fi

# 3. Same major version only: data from another one needs pg_upgrade.
major=$(cat "$PGDATA/PG_VERSION")
image_major=$(postgres --version | sed 's/[^0-9]*\([0-9]*\).*/\1/')
if [ "$major" != "$image_major" ]; then
  echo "prepare: the data in $PGDATA is PostgreSQL $major and this image is PostgreSQL $image_major;" \
    "moving across major versions needs pg_upgrade, which this chart does not do" >&2
  exit 1
fi

# 4. When the C library's or ICU's sort order is another version than the one
#    an index was built with (a new image, or data from another distribution's
#    image), rebuild the indexes and record the new version, before any client
#    connects. This is PostgreSQL's own advice for a collation version
#    mismatch. The versions are recorded last, so an interrupted rebuild is
#    done again. A database also lists collations of other encodings, which it
#    cannot use: "outdated" leaves them out.
start "$PGDATA"
databases=$(sql -d postgres -tA -c "SELECT datname FROM pg_database WHERE datallowconn")
while IFS= read -r db; do
  sql -d "$db" -v db="$db" -tA <<'SQL'
SET client_min_messages = warning;
CREATE TEMP VIEW outdated AS
  SELECT format('%I.%I', nspname, collname) AS name
    FROM pg_collation c JOIN pg_namespace n ON n.oid = collnamespace
    WHERE collencoding IN (-1, (SELECT encoding FROM pg_database WHERE datname = current_database()))
      AND collversion <> pg_collation_actual_version(c.oid);
SELECT EXISTS (SELECT FROM pg_database WHERE datname = current_database()
                 AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid))
    OR EXISTS (SELECT FROM outdated) AS changed \gset
\if :changed
  \echo prepare: :db: the collation of the C library or ICU changed; rebuilding its indexes
  REINDEX DATABASE;
  SELECT format('ALTER COLLATION %s REFRESH VERSION', name) FROM outdated \gexec
  ALTER DATABASE :"db" REFRESH COLLATION VERSION;
\else
  \echo prepare: :db: collation unchanged
\endif
SQL
done <<<"$databases"
stop
echo "prepare: done"
