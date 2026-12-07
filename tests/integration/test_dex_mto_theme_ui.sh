#!/bin/bash
# MTO's Dex login theme, as a user sees it. Deploys Dex through the operator and
# runs tests/ui/dex-mto-theme.yaml with browser-runner: a real OIDC login whose
# every page (connector picker, password, approval) must carry MTO's branding,
# with the theme's static files served.
# Control: the same Dex with mtoTheme.enabled=false must FAIL at the branding
# check. A test that passes without the theme proves nothing.
# Needs a kind cluster (the browser runs as a container on the docker network
# "kind" and reaches Dex at the node's NodePort) and docker.
#   BROWSER_RUNNER_IMAGE  default ghcr.io/stakater/browser-runner:v0.4.0 (amd64 only;
#                         on arm64 build it from stakater-ab/browser-runner at v0.4.0)
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../helpers/common.sh"

TEST_NAME="Dex MTO theme UI Test"
CR_NAME="dex-ui"
FLOW="$SCRIPT_DIR/../ui/dex-mto-theme.yaml"
FIXTURE="$SCRIPT_DIR/../fixtures/dex-ui-test.yaml"
RUNNER_IMAGE="${BROWSER_RUNNER_IMAGE:-ghcr.io/stakater/browser-runner:v0.4.0}"
ARTIFACTS="${UI_ARTIFACTS_DIR:-$SCRIPT_DIR/../../e2e-logs/dex-ui}"

# The kind node's name is its container's name on the "kind" docker network.
node_name() { kubectl get nodes -o jsonpath='{.items[0].metadata.name}'; }

deploy_dex() { # $1: kind node, $2: mtoTheme.enabled
    local node=$1 theme=$2
    sed -e "s/__NODE__/$node/g" -e "s/__THEME__/$theme/" "$FIXTURE" | kubectl apply -n "$NAMESPACE" -f - >/dev/null
    wait_for_resource "deployment" "$CR_NAME" || return 1
    # The operator reconciles the CR after apply returns: until the Deployment's
    # template shows the requested theme, rollout status reports the old pods
    # (CI 2026-12-07: the theme-off control passed against the themed pods).
    local want=0 _
    [ "$theme" = true ] && want=1
    for _ in $(seq 60); do
        [ "$(kubectl get "deployment/$CR_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -c DEX_FRONTEND_DIR)" = "$want" ] && break
        sleep 2
    done
    [ "$(kubectl get "deployment/$CR_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -c DEX_FRONTEND_DIR)" = "$want" ] ||
        { log_error "the operator never applied mtoTheme.enabled=$theme to deployment/$CR_NAME"; return 1; }
    kubectl rollout status "deployment/$CR_NAME" -n "$NAMESPACE" --timeout="${TIMEOUT}s" || return 1
    # Ready (telemetry port) can come before the http listener: wait for discovery.

    for _ in $(seq 60); do
        kubectl get --raw "/api/v1/namespaces/$NAMESPACE/services/$CR_NAME:5556/proxy/dex/.well-known/openid-configuration" >/dev/null 2>&1 && return 0
        sleep 2
    done
    log_error "Dex never answered on /dex/.well-known/openid-configuration"
    return 1
}

run_flow() { # $1: artifacts subdir, $2: kind node. Prints the runner's output; returns its exit code.
    mkdir -p "$ARTIFACTS/$1"
    # The browser runs as a non-root user of its image: let it write the screenshots.
    chmod 0777 "$ARTIFACTS/$1"
    # Exit 2 is "skipped": Dex not yet reachable at the NodePort, which lags the
    # Service while the node's routing catches up with a new pod (CI 2026-12-07).
    # Not a verdict, so retry it; any other exit is the answer.
    local rc _
    for _ in $(seq 10); do
        docker run --rm --network kind -e "DEX_URL=http://$2:30556" \
            -v "$FLOW:/etc/e2e/test.yaml:ro" -v "$ARTIFACTS/$1:/tmp/e2e/artifacts" \
            "$RUNNER_IMAGE" /etc/e2e/test.yaml
        rc=$?
        [ "$rc" -eq 2 ] || return "$rc"
        sleep 3
    done
    return "$rc"
}

test_dex_mto_theme_ui() {
    local start_time node out rc
    start_time=$(date +%s)
    log_info "Starting $TEST_NAME"
    check_prerequisites || return 1
    command -v docker >/dev/null || { log_error "docker is not installed"; return 1; }
    check_operator_running
    create_test_namespace
    node=$(node_name)

    log_info "Theme on: the login must show MTO's branding on every page"
    deploy_dex "$node" true || return 1
    set +e; out=$(run_flow theme-on "$node" 2>&1); rc=$?; set -e
    echo "$out" | tail -5
    if [ "$rc" -ne 0 ]; then
        log_error "theme on: browser-runner exit $rc (0 = passed, 1 = failed, 2 = skipped, 3 = config error); screenshots in $ARTIFACTS/theme-on"
        return 1
    fi

    log_info "Control, theme off: the same flow must fail at the branding check"
    deploy_dex "$node" false || return 1
    set +e; out=$(run_flow theme-off "$node" 2>&1); rc=$?; set -e
    echo "$out" | tail -5
    if [ "$rc" -ne 1 ] || ! grep -q 'brand-heading' <<<"$out"; then
        log_error "control: expected a failure at the branding check, got exit $rc. The test cannot tell a themed login from an unthemed one."
        return 1
    fi

    log_success "$TEST_NAME completed successfully"
    print_test_summary "$TEST_NAME" "$start_time" "$(date +%s)" "PASSED"
}

cleanup_dex_ui_test() {
    log_info "Cleaning up $TEST_NAME resources"
    delete_cr_and_wait "dex" "$CR_NAME" || true
    cleanup_test_namespace || true
}

main() {
    trap cleanup_dex_ui_test EXIT
    if test_dex_mto_theme_ui; then
        log_success "$TEST_NAME PASSED"
    else
        log_error "$TEST_NAME FAILED"
        return 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
