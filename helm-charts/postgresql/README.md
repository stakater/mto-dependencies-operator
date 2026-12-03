# postgresql

One PostgreSQL server on Red Hat's hardened image,
`registry.access.redhat.com/hi/postgresql:18`, pulled by digest (pinned in
`templates/_helpers.tpl`).

This chart replaced the Bitnami chart (16.x) in 17.0.0. It keeps Bitnami's
value names for what it does, and refuses what it does not do.

## What it runs

| Object | Notes |
|---|---|
| StatefulSet, one replica | Read-only root filesystem, non-root, no capabilities, `RuntimeDefault` seccomp: passes restricted pod security. User and group 1001 (Bitnami's); on OpenShift the namespace assigns them |
| `prepare` init container | Same image, `files/prepare.sh`: a `passwd` entry for the pod's user ID (Red Hat's entrypoint would write one to `/etc/passwd`, which the read-only root refuses); refuses data from another major version; rebuilds indexes when the C library's collation changed |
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
(Debian, glibc 2.41) under the Bitnami chart, and Red Hat's image is 18.7 on
glibc 2.43. Same major version, so the data directory is used as is, and
`prepare` rebuilds the indexes that depend on collation before the server
takes connections, as PostgreSQL advises for a collation version mismatch.

Tested by `make test-postgres-upgrade` (`tests/upgrade/`), through this
operator, with MTO's own Postgres resource and `initdb.sh`.
