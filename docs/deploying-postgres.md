# Deploying PostgreSQL

The Postgres CR deploys one PostgreSQL server on Stakater's hardened PostgreSQL
image (`ghcr.io/stakater/ubi/postgresql-18`, PostgreSQL 18), pulled by digest.
The image is rebuilt from source on Red Hat UBI 9, signed, ships an SBOM, and
is public. It is built for linux/amd64 only.

## Prerequisites

- MTO Dependencies Operator installed on the cluster
- A namespace for the PostgreSQL deployment
- A StorageClass available in the cluster (or use the default)

## Minimal Example

```yaml
apiVersion: dependencies.tenantoperator.stakater.com/v1alpha1
kind: Postgres
metadata:
  name: postgres
  namespace: postgres-system
spec:
  auth:
    username: "appuser"
    password: "change-me"
    database: "appdb"
  primary:
    persistence:
      enabled: true
      size: 8Gi
```

`appuser` is the server's one role, and its superuser, and
`appdb` its database. On a new volume the chart's `prepare` init container
creates them, with the same settings and login rules as Docker's official
PostgreSQL image: passwords (SCRAM) over the network, none inside the pod.
Without `auth.username` the role is
`postgres` and takes `auth.postgresPassword`.

## Common Customizations

**Use an existing Secret for the password:**

```yaml
spec:
  auth:
    username: appuser
    existingSecret: my-postgres-secret
    secretKeys:
      userPasswordKey: password
```

**Run scripts when the database is first created:**

```yaml
spec:
  primary:
    extraVolumes:
      - name: initdb
        secret:
          secretName: my-initdb-scripts
    extraVolumeMounts:
      - name: initdb
        mountPath: /docker-entrypoint-initdb.d
```

`.sh` and `.sql` files run in name order, once, before the server takes
connections; any other file is an error. If a script fails or the first start
is interrupted, the half-made database is thrown away and the next start begins
again.

**Pull from a mirror:** set `image.registry`; the chart keeps the pinned digest.

## What it does not do

Replication, the metrics exporter, scheduled backups, TLS, LDAP and custom
configuration files are not supported. Asking for one (for example
`metrics.enabled: true`) is an error, so a setting never silently does nothing.

## Upgrading from the Bitnami chart (before 17.0.0)

The upgrade happens in place, on the same volume. The StatefulSet keeps the
Bitnami chart's name, selector and volume claim, and the data stays where it
was. Before the server starts, an init container (`prepare`) checks the data
is from the same PostgreSQL major version (18) and rebuilds indexes if the
collation of the C library or ICU changed. The previous image was built on Debian 13
(glibc 2.41), this one on UBI 9 (glibc 2.34). `make test-postgres-upgrade`
proves this on a kind cluster with MTO's own settings. For an existing MTO
install, follow [the migration runbook](postgres-migration.md).

Data from another major version (for example the Bitnami image 17.x) is
refused with a message: it needs `pg_upgrade`, which the chart does not do.

## Verification

```bash
kubectl get pods -n postgres-system -l app.kubernetes.io/name=postgresql
kubectl get postgres -n postgres-system
```

## Further Reading

- [The chart and its values](../helm-charts/postgresql/README.md)
- [Migrating an existing MTO install](postgres-migration.md)
- [Stakater Hardened Images](https://stakater.github.io/hardened-images/)
