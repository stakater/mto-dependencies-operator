# Migrating MTO's PostgreSQL to the Stakater image

For an existing MTO install, whose PostgreSQL runs
`ghcr.io/stakater/public/mto/postgresql:18.2` (a mirror of Docker's official
image, Debian 13) under the Bitnami chart. The new operator moves it to
`ghcr.io/stakater/ubi/postgresql-18` (PostgreSQL 18.7, UBI 9), in place.

## What happens by itself

When the operator is updated, it patches the StatefulSet and the pod restarts
on the same volume. The database is down from then until the new pod is Ready.
Before the server takes connections, the `prepare` init container:

1. refuses data from another PostgreSQL major version, and changes nothing;
2. rebuilds every index in every database and records the new collation
   version, because the two images sort text with different versions of the C
   library (glibc 2.41, now 2.34) and ICU. The larger the databases, the longer
   this takes.

Roles, passwords, settings and `pg_hba.conf` stay as they are in the data
directory. If `prepare` fails, the server does not start, and
`kubectl logs <pod> -c prepare` says why.

## Before

The names below are MTO's defaults.

```bash
NS=multi-tenant-operator POD=tenant-operator-postgresql-0
psql_in() { kubectl -n "$NS" exec -i "$POD" -c postgresql -- psql -X -U mto -At "$@"; }
```

1. The image is linux/amd64 only, as the old one was: the cluster needs an
   amd64 node that can mount the volume. A disconnected cluster must mirror the
   new image first; it is in the operator bundle's `relatedImages`.
2. Run the preflight, [`postgres-preflight.sql`](postgres-preflight.sql), in
   every database. It only reads.

   ```bash
   for db in $(psql_in -d postgres -c "select datname from pg_database where datallowconn"); do
     echo "== $db"; psql_in -d "$db" < docs/postgres-preflight.sql
   done
   ```

   - `reindex|...`: expected. `prepare` does it; ignore the instruction to do it
     by hand.
   - `blocker|...`: do not update the operator before it is solved. MTO's own
     databases have none; one means something was added to this server.
3. Back up, and check the file is complete (its last lines say
   `PostgreSQL database cluster dump complete`). It holds password hashes.

   ```bash
   kubectl -n "$NS" exec "$POD" -c postgresql -- pg_dumpall -U mto > mto-postgres.sql
   ```

   A snapshot of the volume, if the storage class has them, is faster to
   restore.
4. Note a number to compare afterwards, for example the row count of a table
   in each database.

## Update and verify

Update the operator as usual, then:

```bash
kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=15m
kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.containers[0].image}{"\n"}'  # ghcr.io/stakater/ubi/postgresql-18@sha256:...
kubectl -n "$NS" logs "$POD" -c prepare                                          # "rebuilding its indexes" per database, then "done"
psql_in -d postgres -c "select version()"                                        # PostgreSQL 18.7 ... Red Hat
psql_in -d postgres -c "select count(*) from pg_database
  where datallowconn and datcollversion is distinct from pg_database_collation_actual_version(oid)"  # 0
```

Compare the numbers from before, and log in to the MTO console (Dex's data is
in this server).

The log of `prepare` is of the pod's last start. After a later restart it says
`collation unchanged`.

## Rolling back

Both images are PostgreSQL 18, so the old operator version takes the volume
back, and the data written since stays. The old chart does not rebuild the
indexes, so this must be done by hand, and nothing should write before it is:

1. Scale MTO and Dex down.
2. Put back the previous operator version, and wait until the pod is Ready on
   the old image.
3. In every database (the loop above), run:

   ```sql
   -- rollback:begin
   REINDEX DATABASE;
   DO $$
   DECLARE c text;
   BEGIN
     FOR c IN SELECT format('%I.%I', nspname, collname)
       FROM pg_collation JOIN pg_namespace n ON n.oid = collnamespace WHERE collversion IS NOT NULL
     LOOP
       BEGIN
         EXECUTE format('ALTER COLLATION %s REFRESH VERSION', c);
       EXCEPTION WHEN undefined_object THEN NULL; -- a locale the old image does not have
       END;
     END LOOP;
   END $$;
   ALTER DATABASE :"DBNAME" REFRESH COLLATION VERSION;
   -- rollback:end
   ```

   (`:"DBNAME"` is psql's: pipe this into `psql_in -d "$db"`.)
4. Scale MTO and Dex up.

If the server does not start at all, restore the backup or the snapshot.

## What is tested

`make test-postgres-upgrade`, in CI on every pull request that changes the
chart, with MTO's own Postgres resource and `initdb.sh`, on kind (amd64, under
restricted pod security): the preflight, the update, the checks above, a fresh
install, a first start killed half-way, and this rollback.

Not tested:

- OpenShift. A fresh install is tested under an arbitrary user ID as OpenShift
  assigns, but not on OpenShift itself, and not the update.
- An update through OLM, or of a whole running MTO. The test runs the operator
  from the two checkouts and talks to PostgreSQL only.
- Large databases: how long the rebuild takes, and whether the volume has the
  free space it needs (about the size of the largest index).
- Other storage than kind's local volumes.
- Restoring the backup.
