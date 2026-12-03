# Deploying PostgreSQL

The Postgres CR deploys one PostgreSQL server on Red Hat's hardened PostgreSQL
image (`registry.access.redhat.com/hi/postgresql`, PostgreSQL 18), pulled by
digest. The image is patched and rebuilt by Red Hat, signed, ships an SBOM, and
pulls without a Red Hat login, so it runs on OpenShift and on any Kubernetes.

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

`appuser` is the server's one role, and its superuser: the image follows the
Docker official PostgreSQL image's interface (`POSTGRES_USER`,
`POSTGRES_PASSWORD`, `POSTGRES_DB`). Without `auth.username` the role is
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
C library's collation changed. The previous image was built on Debian's
glibc 2.41, while Red Hat's image uses glibc 2.43. `make test-postgres-upgrade`
proves this on a kind cluster with MTO's own settings.

Data from another major version (for example the Bitnami image 17.x) is
refused with a message: it needs `pg_upgrade`, which the chart does not do.

## Verification

```bash
kubectl get pods -n postgres-system -l app.kubernetes.io/name=postgresql
kubectl get postgres -n postgres-system
```

## Further Reading

- [The chart and its values](../helm-charts/postgresql/README.md)
- [Red Hat Hardened Images](https://catalog.redhat.com/) (search "hi/postgresql")
