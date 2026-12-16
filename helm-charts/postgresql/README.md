# postgresql

One PostgreSQL server on Stakater's hardened image,
`ghcr.io/stakater/ubi/postgresql-18:18.7-1` (linux/amd64), pulled by digest
(pinned in `templates/_helpers.tpl`).

This chart replaced the Bitnami chart (16.x) in 17.0.0. It keeps Bitnami's
value names for what it does, and refuses what it does not do.

## What it runs

| Object | Notes |
|---|---|
| StatefulSet, one replica | Read-only root filesystem, non-root, no capabilities, `RuntimeDefault` seccomp: passes restricted pod security. User and group 1001 (Bitnami's); on OpenShift the namespace assigns them |
| `prepare` init container | Same image, `files/prepare.sh`: creates the database server on a new volume and runs the scripts in `/docker-entrypoint-initdb.d` (the image's entrypoint is PostgreSQL itself, which does neither); writes a `passwd` entry for the pod's user ID; refuses data from another major version; rebuilds indexes when the collation of the C library or ICU changed |
| Service and headless Service | Port 5432 |
| NetworkPolicy | Ingress to 5432 only, **no egress** |
| Secret | Only without `auth.existingSecret` |

## Values

See `values.yaml`. The ones that matter:

- `auth.username`, `auth.password` / `auth.postgresPassword`, `auth.database`,
  `auth.existingSecret`, `auth.secretKeys.*` (or the same under
  `global.postgresql.auth`, which wins).
- `primary.persistence.*`, `primary.resources`, `primary.extraVolumes`,
  `primary.extraVolumeMounts`, `primary.extraEnvVars`, scheduling
  (`nodeSelector`, `tolerations`, `affinity`).
- `image.registry` for a mirror. Changing `image.repository` or `image.tag`
  selects another image, pulled by that tag or by `image.digest`.

Refused with an error: `architecture: replication`, `metrics.enabled`,
`backup.enabled`, `tls.enabled`, `ldap.enabled`, `primary.configuration` and
the other configuration-file values, `primary.initdb.scripts*` (mount scripts
with `extraVolumes` instead), `primary.persistence.existingClaim`.

## Upgrading from the Bitnami chart

In place, on the same volume: the StatefulSet's name, selector, service name
and volume claim template are Bitnami's, byte for byte, because Kubernetes
does not allow them to change. MTO ran Docker's official PostgreSQL 18.2 image
(Debian 13, glibc 2.41) under the Bitnami chart, and this image is 18.7 on
UBI 9 (glibc 2.34, ICU 67). Same major version, so the data directory is used as is, and
`prepare` rebuilds the indexes that depend on collation before the server
takes connections, as PostgreSQL advises for a collation version mismatch.

A first start creates everything in `data.initialising`, beside the data
directory, and renames it when it is complete. If it is interrupted there is no
data directory, and the next start begins again.

Existing MTO installs: `docs/postgres-migration.md`.

Tested by `make test-postgres-upgrade` (`tests/upgrade/`), through this
operator, with MTO's own Postgres resource and `initdb.sh`,
in CI on every pull request that changes this chart.
