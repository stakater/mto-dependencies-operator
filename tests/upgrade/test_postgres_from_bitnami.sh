#!/bin/bash
# Upgrade and install test: MTO's PostgreSQL moves from the Bitnami chart to the
# chart on Stakater's hardened image, in place, through this operator.
#
# On a throwaway kind cluster: the operator at OLD_REF (the last commit with
# the Bitnami chart) installs PostgreSQL from MTO's own Postgres resource and
# initdb.sh (tests/fixtures/postgres-mto-*), data is written to the three
# databases MTO uses, then the operator from this checkout upgrades it. It
# must keep the volume and the data, take writes, keep password logins, and
# rebuild the indexes for the new C library's collation before serving. Then,
# with the same operator: a fresh install must have the same roles, databases,
# settings and login rules as the old one had; a first start killed half-way
# must begin again, never serve what it left; and the operator at OLD_REF must
# be able to take both back (docs/postgres-migration.md, "Rolling back").
#
# Usage: make test-postgres-upgrade   (needs docker, kind, kubectl, helm, git, and
# helm-operator: HELM_OPERATOR, or the Makefile's bin/helm-operator)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OLD_REF=${OLD_REF:-91282d3}
OP=${HELM_OPERATOR:-$ROOT/bin/helm-operator}
CLUSTER=${CLUSTER:-mto-deps-pg-upgrade}
NS=multi-tenant-operator
CR=tenant-operator-postgresql
POD=$CR-0
WORK=$(mktemp -d)
export KUBECONFIG=$WORK/kubeconfig
pids=()

cleanup() {
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  [ -n "${KEEP_CLUSTER:-}" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  git -C "$ROOT" worktree remove --force "$WORK/old" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" describe pod "$POD" 2>/dev/null | tail -30 >&2 || true
  kubectl -n "$NS" logs "$POD" --all-containers --prefix --tail=40 >&2 || true
  tail -5 "$WORK"/operator-*.log >&2 || true
  exit 1
}
psql_in() { kubectl -n "$NS" exec -i "$POD" -c postgresql -- psql -X -v ON_ERROR_STOP=1 -U mto -tA "$@"; }

run_operator() { # $1: checkout, $2: log
  (cd "$1" && exec "$OP" run --watches-file=./watches.yaml --leader-elect=false \
    --health-probe-bind-address=0 --metrics-bind-address=0 >"$2" 2>&1) &
  pids+=($!)
}
wait_ready() { # $1: the image the pod must run
  for _ in $(seq 1 120); do
    img=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null || true)
    ready=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    [ "$img" = "$1" ] && [ "$ready" = True ] && return 0
    sleep 5
  done
  return 1
}

[ -x "$OP" ] || fail "helm-operator not found at $OP (make helm-operator, or set HELM_OPERATOR)"
git -C "$ROOT" worktree add --detach "$WORK/old" "$OLD_REF" >/dev/null 2>&1 || fail "cannot check out $OLD_REF"
kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --wait 120s >/dev/null
kubectl apply -k "$WORK/old/config/crd" >/dev/null

# A namespace with the Secret and the Postgres resource as tenant-operator
# writes them.
install() { # $1: namespace, $2: initdb.sh, $3: extra lines under "primary:"
  kubectl create namespace "$1" >/dev/null
  kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted >/dev/null
  kubectl -n "$1" create secret generic "$CR" \
    --from-literal=POSTGRESQL_USER=mto --from-literal=POSTGRESQL_PASSWORD=godseye \
    --from-literal=POSTGRESQL_POSTGRES_PASSWORD=postgres --from-literal=POSTGRESQL_DATABASE=mto \
    --from-literal=password=godseye --from-literal=postgres-password=postgres \
    --from-file=initdb.sh="$2" >/dev/null
  {
    printf 'apiVersion: dependencies.tenantoperator.stakater.com/v1alpha1\nkind: Postgres\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n' "$CR" "$1"
    grep -v '^#' "$ROOT/tests/fixtures/postgres-mto-spec.yaml" | sed 's/^/  /' |
      EXTRA=${3:-} awk '{print} $0 == "  primary:" && ENVIRON["EXTRA"] != "" {print ENVIRON["EXTRA"]}'
  } | kubectl apply -f - >/dev/null
}
# What MTO and its operator can see of a new server: roles, databases, rights,
# settings from the configuration file, and who may log in from where.
shape() {
  psql_in -d dex <<'SQL'
select 'role', rolname, rolsuper, rolcanlogin, rolcreatedb, rolcreaterole, rolreplication, left(rolpassword, 13)
  from pg_authid where rolname !~ '^pg_' order by 2;
select 'database', datname, pg_get_userbyid(datdba), pg_encoding_to_char(encoding), datlocprovider, datcollate, datctype, datacl
  from pg_database order by 2;
select 'dex: schema public', nspacl from pg_namespace where nspname = 'public';
select 'dex: default rights', defaclobjtype, defaclacl from pg_default_acl order by 2;
select 'setting', name, setting from pg_settings where source = 'configuration file' order by 2;
select 'checksums', current_setting('data_checksums');
select 'login', type, database, user_name, address, netmask, auth_method from pg_hba_file_rules order by rule_number;
SQL
}
mismatched() { # databases that record another collation version than the server's
  psql_in -d postgres -c "select count(*) from pg_database where datallowconn and datcollversion is distinct from pg_database_collation_actual_version(oid)"
}

install "$NS" "$ROOT/tests/fixtures/postgres-mto-initdb.sh"
old_image=$(helm template x "$WORK/old/helm-charts/postgresql" -f "$ROOT/tests/fixtures/postgres-mto-spec.yaml" | awk '/image: /{print $2; exit}')
run_operator "$WORK/old" "$WORK/operator-old.log"
wait_ready "$old_image" || fail "the Bitnami chart ($OLD_REF): the pod did not become Ready on $old_image"
ok "the Bitnami chart at $OLD_REF: $old_image is Ready under restricted pod security"

# MTO's data: a cached object in mto, an OAuth client in dex, cost rows in finopsdb.
psql_in -d mto -c "create table \"_Namespace_v1\" (uid text primary key, name text); insert into \"_Namespace_v1\" values ('u1','tenant-a'),('u2','Ärger')" >/dev/null
psql_in -d dex -c "create table client (id text primary key); insert into client values ('mto-console')" >/dev/null
psql_in -d finopsdb -c "create table costs (day date, ns text, cost numeric); create index costs_ns on costs(ns); insert into costs select current_date - g, 'ns-'||g, g from generate_series(1,500) g" >/dev/null
before=$(psql_in -d postgres -c "select string_agg(distinct datcollversion, ',') from pg_database where datallowconn")
[ -n "$before" ] || fail "control: the old data should record a collation version"
ok "control: the old data records the old image's C library collation ($before)"
shape >"$WORK/shape-old" || fail "cannot describe the old server"
for db in mto dex finopsdb postgres template1; do
  psql_in -d "$db" <"$ROOT/docs/postgres-preflight.sql" >"$WORK/preflight-$db"
done
! grep -h '^blocker' "$WORK"/preflight-* || fail "preflight: something blocks the upgrade"
grep -q '^reindex|index costs_ns ' "$WORK/preflight-finopsdb" || fail "preflight does not name the text index that must be rebuilt"
ok "preflight (docs/postgres-preflight.sql): nothing blocks the upgrade, and it names the index to rebuild"
volume=$(kubectl -n "$NS" get pvc "data-$POD" -o jsonpath='{.spec.volumeName}')

kill "${pids[0]}"; wait "${pids[0]}" 2>/dev/null || true
new_image=$(helm template x "$ROOT/helm-charts/postgresql" -f "$ROOT/tests/fixtures/postgres-mto-spec.yaml" | awk '/image: /{print $2; exit}')
run_operator "$ROOT" "$WORK/operator-new.log"
wait_ready "$new_image" || fail "after the upgrade the pod did not become Ready on $new_image"
ok "upgraded in place to $new_image, Ready under restricted pod security"

[ "$(kubectl -n "$NS" get pvc "data-$POD" -o jsonpath='{.spec.volumeName}')" = "$volume" ] || fail "the upgrade changed the volume"
ok "same volume as before"
[ "$(psql_in -d mto -c 'select string_agg(name, chr(44) order by uid) from "_Namespace_v1"')" = "tenant-a,Ärger" ] || fail "mto's rows are not there"
[ "$(psql_in -d dex -c 'select id from client')" = "mto-console" ] || fail "dex's client is not there"
[ "$(psql_in -d finopsdb -c 'select count(*) from costs')" = "500" ] || fail "finopsdb's cost rows are not there"
ok "every database kept its data (mto, dex, finopsdb)"
psql_in -d finopsdb -c "insert into costs values (current_date, 'ns-new', 1)" >/dev/null || fail "a new write failed"
ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
kubectl -n "$NS" exec "$POD" -c postgresql -- env PGPASSWORD=godseye psql -X -h "$ip" -U dex -d dex -tAc "select 1" >/dev/null \
  || fail "dex cannot log in with its password over the network"
! kubectl -n "$NS" exec "$POD" -c postgresql -- env PGPASSWORD=wrong psql -X -h "$ip" -U dex -d dex -tAc "select 1" >/dev/null 2>&1 \
  || fail "a wrong password was accepted over the network"
ok "takes new writes; over the network, dex's password logs in and a wrong one is refused"
mismatch=$(mismatched)
[ "$mismatch" = 0 ] || fail "$mismatch databases still record the old collation version: their indexes were not rebuilt"
for db in mto dex finopsdb postgres template1; do
  [ "$(psql_in -d "$db" -c "select count(*) from pg_collation where collversion <> pg_collation_actual_version(oid)")" = 0 ] \
    || fail "$db: collations still record the old image's version"
done
psql_in -d finopsdb -c "create extension amcheck; select bt_index_check('costs_ns', true)" >/dev/null || fail "costs_ns is not in order"
kubectl -n "$NS" logs "$POD" -c prepare | grep "rebuilding its indexes" >/dev/null || fail "the prepare init container rebuilt nothing"
ok "the prepare init container rebuilt the indexes for the new collation before the server started"

# A fresh install, under an arbitrary user ID as on OpenShift.
upgraded=$NS
NS=mto-fresh
install "$NS" "$ROOT/tests/fixtures/postgres-mto-initdb.sh" \
  "    podSecurityContext: {fsGroup: 1000680000}
    containerSecurityContext: {runAsUser: 1000680000, runAsGroup: 1000680000}"
wait_ready "$new_image" || fail "a fresh install did not become Ready on $new_image"
[ "$(kubectl -n "$NS" exec "$POD" -c postgresql -- id -u)" = 1000680000 ] || fail "the fresh install does not run as the arbitrary user ID"
shape >"$WORK/shape-new" || fail "a fresh install is not complete"
diff "$WORK/shape-old" "$WORK/shape-new" >&2 || fail "a fresh install differs from the old image's (above: < old, > new)"
ok "a fresh install under an arbitrary user ID has the old one's roles, databases, rights, settings and login rules"
ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
# A client outside the chart: its own NetworkPolicy lets the server open no connection.
kubectl -n default run client --image="$new_image" --command -- sleep infinity >/dev/null
kubectl -n default wait --for=condition=Ready pod/client --timeout=120s >/dev/null
kubectl -n default exec client -- env PGPASSWORD=godseye psql -X -h "$ip" -U casbin -d mto -tAc "select 1" >/dev/null \
  || fail "casbin cannot log in to the fresh install from another pod"
! kubectl -n default exec client -- env PGPASSWORD=wrong psql -X -h "$ip" -U casbin -d mto -tAc "select 1" >/dev/null 2>&1 \
  || fail "the fresh install accepts a wrong password from another pod"
ok "from another pod, casbin's password logs in to the fresh install and a wrong one is refused"
psql_in -d mto -c "create table kept (t text); insert into kept values ('yes')" >/dev/null
# As if the image's C library and ICU had changed since: the restart must rebuild.
for db in mto dex finopsdb postgres template1; do
  psql_in -d "$db" -c "update pg_collation set collversion = '0' where collversion is not null;
    update pg_database set datcollversion = '0' where datname = current_database()" >/dev/null
done
psql_in -d mto -c "select pg_sleep(600)" >/dev/null 2>&1 &
pids+=($!)
for _ in $(seq 1 30); do
  [ "$(psql_in -d mto -c "select count(*) from pg_stat_activity where query = 'select pg_sleep(600)'")" = 1 ] && break
  sleep 1
done
SECONDS=0
kubectl -n "$NS" delete pod "$POD" >/dev/null
took=$SECONDS
[ "$took" -lt 25 ] || fail "with a client connected the server took ${took}s to stop: it was killed, not shut down"
wait_ready "$new_image" || fail "the fresh install did not come back after a restart"
[ "$(psql_in -d mto -c 'select t from kept')" = yes ] || fail "the fresh install lost data in a restart"
[ "$(mismatched)" = 0 ] || fail "after a collation change the restart did not rebuild the fresh install's indexes"
ok "it stops cleanly with a client connected (${took}s), keeps its data over a restart, and rebuilds after a collation change"

# A first start killed half-way: initdb.sh makes a role and hangs, once.
NS=mto-interrupted
{
  echo 'if [ ! -e /var/lib/postgresql/first-try ]; then'
  echo '  psql --username mto -c "create role half_done"; touch /var/lib/postgresql/first-try; sleep 3600'
  echo 'fi'
  cat "$ROOT/tests/fixtures/postgres-mto-initdb.sh"
} >"$WORK/initdb-hangs.sh"
install "$NS" "$WORK/initdb-hangs.sh"
for _ in $(seq 1 60); do
  kubectl -n "$NS" exec "$POD" -c prepare -- test -e /var/lib/postgresql/first-try 2>/dev/null && break
  sleep 2
done
kubectl -n "$NS" exec "$POD" -c prepare -- test -e /var/lib/postgresql/first-try || fail "the first start never reached initdb.sh"
docker exec "$CLUSTER-control-plane" pkill -9 -f /scripts/prepare.sh || fail "could not kill the first start"
wait_ready "$new_image" || fail "after an interrupted first start the pod did not become Ready"
[ "$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.initContainerStatuses[0].restartCount}')" -ge 1 ] || fail "control: the first start was not interrupted"
shape >"$WORK/shape-again" || fail "after an interrupted first start the server is not a complete one"
diff "$WORK/shape-old" "$WORK/shape-again" >&2 || fail "after an interrupted first start the server is not a complete one (above: < expected, > found)"
kubectl -n "$NS" logs "$POD" -c prepare | grep "interrupted; beginning again" >/dev/null || fail "prepare did not begin again"
ok "a first start killed half-way begins again, and nothing of the half-made server is left"
kubectl -n "$NS" delete postgres "$CR" --timeout=120s >/dev/null

# The chart's integration test, through the same operator.
TEST_NAMESPACE=mto-test bash "$ROOT/tests/integration/test_postgres.sh" >"$WORK/integration.log" 2>&1 \
  || { cat "$WORK/integration.log" >&2; fail "tests/integration/test_postgres.sh"; }
ok "tests/integration/test_postgres.sh"

# Back to the old operator, as docs/postgres-migration.md says.
kill "${pids[1]}"; wait "${pids[1]}" 2>/dev/null || true
run_operator "$WORK/old" "$WORK/operator-back.log"
for NS in "$upgraded" mto-fresh; do
  wait_ready "$old_image" || fail "rolling back: the pod did not become Ready on $old_image"
  [ "$(mismatched)" != 0 ] || fail "control: the old image should find the new one's collation version"
  for db in mto dex finopsdb postgres template1; do
    sed -n '/-- rollback:begin/,/-- rollback:end/p' "$ROOT/docs/postgres-migration.md" | psql_in -q -d "$db" >/dev/null 2>"$WORK/rollback.log" \
      || { grep ERROR "$WORK/rollback.log" >&2; fail "rolling back: rebuilding the indexes of $db"; }
  done
  [ "$(mismatched)" = 0 ] || fail "rolling back: the rebuild did not settle the collation version"
done
[ "$(NS=$upgraded psql_in -d finopsdb -c 'select count(*) from costs')" = 501 ] || fail "rolling back lost rows"
[ "$(NS=mto-fresh psql_in -d mto -c 'select t from kept')" = yes ] || fail "rolling back lost the fresh install's rows"
NS=$upgraded psql_in -d finopsdb -c "select bt_index_check('costs_ns', true)" >/dev/null || fail "rolling back: costs_ns is not in order"
ok "the operator at $OLD_REF takes both back, with every row, after the runbook's index rebuild"
