#!/bin/bash
# Upgrade test: MTO's PostgreSQL moves from the Bitnami chart to the chart on
# Red Hat's hardened image, in place, through this operator.
#
# On a throwaway kind cluster: the operator at OLD_REF (the last commit with
# the Bitnami chart) installs PostgreSQL from MTO's own Postgres resource and
# initdb.sh (tests/fixtures/postgres-mto-*), data is written to the three
# databases MTO uses, then the operator from this checkout upgrades it. It
# must keep the volume and the data, take writes, keep password logins, and
# rebuild the indexes for the new C library's collation before serving.
#
# Usage: make test-postgres-upgrade   (needs kind, kubectl, helm, git, and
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
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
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
  exit 1
}
psql_in() { kubectl -n "$NS" exec "$POD" -c postgresql -- psql -X -v ON_ERROR_STOP=1 -U mto -tA "$@"; }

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
kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null

# The Secret and the Postgres resource as tenant-operator writes them.
kubectl -n "$NS" create secret generic "$CR" \
  --from-literal=POSTGRESQL_USER=mto --from-literal=POSTGRESQL_PASSWORD=godseye \
  --from-literal=POSTGRESQL_POSTGRES_PASSWORD=postgres --from-literal=POSTGRESQL_DATABASE=mto \
  --from-literal=password=godseye --from-literal=postgres-password=postgres \
  --from-file=initdb.sh="$ROOT/tests/fixtures/postgres-mto-initdb.sh" >/dev/null
{
  printf 'apiVersion: dependencies.tenantoperator.stakater.com/v1alpha1\nkind: Postgres\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n' "$CR" "$NS"
  grep -v '^#' "$ROOT/tests/fixtures/postgres-mto-spec.yaml" | sed 's/^/  /'
} | kubectl apply -f - >/dev/null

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
mismatch=$(psql_in -d postgres -c "select count(*) from pg_database where datallowconn and datcollversion is distinct from pg_database_collation_actual_version(oid)")
[ "$mismatch" = 0 ] || fail "$mismatch databases still record the old collation version: their indexes were not rebuilt"
kubectl -n "$NS" logs "$POD" -c prepare | grep -q "rebuilding its indexes" || fail "the prepare init container rebuilt nothing"
ok "the prepare init container rebuilt the indexes for the new collation before the server started"
