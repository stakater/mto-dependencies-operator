# MTO Dependencies Operator

[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)
[![Go Report Card](https://goreportcard.com/badge/github.com/stakater-ab/mto-dependencies-operator)](https://goreportcard.com/report/github.com/stakater-ab/mto-dependencies-operator)

A Kubernetes operator that manages common infrastructure dependencies required by Multi-Tenant Operator (MTO) as Custom Resources using Helm charts.

## Overview

The MTO Dependencies Operator simplifies the deployment and management of essential infrastructure components needed by the Multi-Tenant Operator ecosystem. Instead of manually managing multiple Helm releases, this operator provides a declarative way to deploy and configure dependencies through Kubernetes Custom Resources.

Each Custom Resource's `.spec` maps directly to the underlying Helm chart values, so any value supported by the chart can be set in the CR. The operator handles the full lifecycle — install, upgrade, and deletion — automatically.

```
┌─────────────────┐    ┌───────────────────┐    ┌─────────────────┐
│   User/GitOps   │    │  MTO Dependencies │    │   Infrastructure│
│                 │    │     Operator      │    │   Components    │
│                 │────▶                   │────▶                 │
│ Custom Resource │    │  (Helm Operator)  │    │  Helm Releases  │
│  (Dex, etc.)    │    │                   │    │  (Pods, SVCs)   │
└─────────────────┘    └───────────────────┘    └─────────────────┘
```

## Supported Components

| Component | Custom Resource | Description |
|-----------|----------------|-------------|
| **Dex** | `Dex` | OpenID Connect (OIDC) identity provider with pluggable connectors |
| **PostgreSQL** | `Postgres` | One PostgreSQL server on Stakater's hardened image |
| **Prometheus** | `Prometheus` | Monitoring and alerting system with time series database |
| **Kube State Metrics** | `KubeStateMetrics` | Kubernetes object metrics exporter |
| **OpenCost** | `OpenCost` | Kubernetes cost monitoring and management platform |
| **Dex Config Operator** | `DexConfigOperator` | Dynamic Dex connector and OAuth client management |
| **FinOps Operator** | `FinOpsOperator` | MTO cost monitoring and management platform |

All CRs use the API group `dependencies.tenantoperator.stakater.com/v1alpha1`.

## Documentation

| Page | Description |
|------|-------------|
| [Overview](docs/overview.md) | What the operator does, managed components, and how it works |
| [CR Reference](docs/cr-reference.md) | Field reference for all 7 Custom Resources |
| [Deploying Dex](docs/deploying-dex.md) | Deploy an OIDC identity provider |
| [Deploying PostgreSQL](docs/deploying-postgres.md) | Deploy a PostgreSQL database |
| [Deploying Prometheus](docs/deploying-prometheus.md) | Deploy a monitoring stack |
| [Deploying Kube State Metrics](docs/deploying-kube-state-metrics.md) | Deploy a Kubernetes metrics exporter |
| [Deploying OpenCost](docs/deploying-opencost.md) | Deploy cost monitoring |
| [Deploying DexConfigOperator](docs/deploying-dex-config-operator.md) | Deploy dynamic Dex configuration management |
| [Deploying FinOps Operator](docs/deploying-finops-operator.md) | Deploy MTO cost management |
| [Upgrading CRDs](docs/upgrading-crds.md) | How vendored chart CRDs are kept current and why Helm does not own them |

## Quick Start

### Prerequisites

- Kubernetes cluster (v1.14+)
- kubectl configured to access your cluster
- Operator Lifecycle Manager (OLM) installed (optional)

### Installation

#### Option 1: Using kubectl

```bash
# Install the operator
kubectl apply -f https://raw.githubusercontent.com/stakater-ab/mto-dependencies-operator/refs/heads/main/dist/install.yaml

# Verify installation
kubectl get pods -n mto-dependencies-operator-system
```

#### Option 2: From Source

```bash
# Clone the repository
git clone https://github.com/stakater-ab/mto-dependencies-operator.git
cd mto-dependencies-operator

# Deploy to your cluster
make deploy
```

### Basic Usage

Create a simple Dex identity provider:

```yaml
apiVersion: dependencies.tenantoperator.stakater.com/v1alpha1
kind: Dex
metadata:
  name: my-dex
  namespace: auth-system
spec:
  config:
    issuer: https://dex.example.com
    storage:
      type: kubernetes
      config:
        inCluster: true
    staticClients:
    - id: my-app
      name: 'My Application'
      redirectURIs:
      - 'https://my-app.example.com/callback'
      secret: my-secret-key
```

```bash
kubectl apply -f dex-example.yaml
```

The operator will automatically deploy and configure Dex using the embedded Helm chart.

## Development

### Prerequisites

- Go 1.21+
- Docker
- kubectl
- kind (for local testing)
- Helm 3.x

### Local Development

```bash
# Clone the repository
git clone https://github.com/stakater-ab/mto-dependencies-operator.git
cd mto-dependencies-operator

# Install dependencies
make kind                    # Install kind locally
make cluster                 # Create local test cluster
make install                 # Install CRDs

# Run the operator locally
make run

# In another terminal, test with sample resources
kubectl apply -f examples/
```

#### Adding a new Helm Chart

1. Dowload the desired Helm chart and place it in the `helm-charts/` directory.
2. Create a new API type
```bash
  # make sure you have create a feature branch prior to running below commands.
  
  # downloads operator sdk and places it in ./bin/operator-sdk if not already present
  make operator-sdk 
  
  # Create a new API
  ./bin/operator-sdk create api \
    --plugins=helm \
    --group=dependencies \
    --version=v1alpha1 \
    --kind=<name-of-operator-kind> \
    --helm-chart=helm-charts/<name-of-helm-chart>
    
  # commit your changes.
```

### Testing

```bash
# Lint Helm charts
make lint

# Run all integration tests
make test

# Run specific tests
make test-dex
make test-prometheus
make test-postgres

# Upgrade MTO's PostgreSQL from the Bitnami chart, install it fresh, interrupt
# a first start, and roll back, on a throwaway kind cluster
make test-postgres-upgrade

# Run tests in parallel
make test-integration-parallel
```

### Building and Deployment

```bash
# Build Docker image
make docker-build IMG=your-registry/mto-dependencies-operator:latest

# Push image
make docker-push IMG=your-registry/mto-dependencies-operator:latest

# Deploy to cluster
make deploy IMG=your-registry/mto-dependencies-operator:latest
```

### Validating a PR build on an OpenShift cluster

Every PR build pushes a catalog image, `ghcr.io/stakater/mto-dependencies-operator-catalog:v<VERSION>-SNAPSHOT-PR-<N>-<SHA>`, that serves the PR bundle in channel `alpha`. Use it to upgrade a cluster that already runs the released operator and MTO through OLM, which is the state every customer upgrades from.

```bash
export NS=multi-tenant-operator
export CATALOG_IMG=ghcr.io/stakater/mto-dependencies-operator-catalog:v0.0.16-SNAPSHOT-PR-37-4db97dc0

# 1. Where OLM put the released operator. On a cluster where MTO was installed
#    first, OLM resolves it next to MTO; on a cluster where it was installed
#    first, it sits in openshift-operators.
oc get sub,csv -A | grep mto-dependencies
export SUB=$(oc -n $NS get sub -o name | grep mto-dependencies | cut -d/ -f2)

# 2. Make the released operator create the releases whose CRDs matter: an
#    IntegrationConfig with components.console and components.showback enabled.
#    Both CRs must reach Deployed=True before the upgrade.
oc get finopsoperators,dexconfigoperators -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,DEPLOYED:'.status.conditions[?(@.type=="Deployed")].status',FAILED:'.status.conditions[?(@.type=="ReleaseFailed")].reason'

# 3. Baseline. CRD UIDs and instance counts must be identical after the upgrade.
oc get crd -o custom-columns=NAME:.metadata.name,UID:.metadata.uid | grep -E 'finops.stakater|auth.stakater' | tee /tmp/crds-before
oc get costjobs,clients.auth.stakater.com -A --no-headers | wc -l

# 4. Upgrade to the PR build.
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: mdo-snapshot
  namespace: $NS
spec:
  sourceType: grpc
  image: $CATALOG_IMG
  secrets: [saap-dockerconfigjson]
EOF
oc -n $NS get catalogsource mdo-snapshot -o jsonpath='{.status.connectionState.lastObservedState}{"\n"}'   # READY
oc -n $NS patch sub $SUB --type merge -p "{\"spec\":{\"source\":\"mdo-snapshot\",\"sourceNamespace\":\"$NS\",\"channel\":\"alpha\"}}"
oc -n $NS get csv -w | grep mto-dependencies   # until the PR version is Succeeded

# 5. Verify.
oc -n $NS logs deploy/mto-dependencies-operator-controller-manager -c apply-crds
oc -n $NS logs deploy/mto-dependencies-operator-controller-manager -c manager | grep -i 'skipping delete'
oc get finopsoperators,dexconfigoperators -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,DEPLOYED:'.status.conditions[?(@.type=="Deployed")].status',FAILED:'.status.conditions[?(@.type=="ReleaseFailed")].reason'
oc get crd -o custom-columns=NAME:.metadata.name,UID:.metadata.uid | grep -E 'finops.stakater|auth.stakater' | diff /tmp/crds-before -
oc get costjobs,clients.auth.stakater.com -A --no-headers | wc -l
```

Expected in step 5: `updated` for every finops and dex CRD and `skipped template-operator-v2`, one `Skipping delete ... due to annotation` per CRD on the first reconcile, both CRs `Deployed=True` with no `ReleaseFailed`, an empty diff, and the same instance count. See [Upgrading CRDs](docs/upgrading-crds.md) for why each of these matters.

OLM never downgrades, so going back to the released operator means deleting the Subscription and the PR CSV, deleting the `mdo-snapshot` CatalogSource, and reinstalling from `certified-operators`. The CRs and their releases are untouched by that.

## Configuration

### Operator Configuration

The operator can be configured through environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `WATCH_NAMESPACE` | `""` | Namespace to watch (empty = all namespaces) |
| `LEADER_ELECTION_NAMESPACE` | `mto-dependencies-operator-system` | Namespace for leader election |
| `ANSIBLE_VERBOSITY` | `0` | Ansible verbosity level |

### Helm Chart Values

Each Custom Resource spec is passed directly to the underlying Helm chart. Refer to individual chart documentation:

- [Dex Helm Chart](https://github.com/dexidp/helm-charts/tree/master/charts/dex)
- [Prometheus Helm Chart](https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus)
- [PostgreSQL chart](helm-charts/postgresql/README.md) (this repository's own, on Stakater's hardened image)
- [OpenCost Helm Chart](https://github.com/opencost/opencost-helm-chart)
- [Kube State Metrics Helm Chart](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-state-metrics)

## Monitoring and Observability

The operator exposes metrics and supports monitoring through:

- **Metrics**: Prometheus metrics on port 8443
- **Health Checks**: Liveness and readiness probes
- **Logging**: Structured logging with configurable verbosity

### Available Metrics

- `controller_runtime_reconcile_total`: Total reconciliations per Custom Resource
- `controller_runtime_reconcile_errors_total`: Failed reconciliations
- `workqueue_adds_total`: Items added to work queue
- `rest_client_requests_total`: Kubernetes API requests

## Troubleshooting

### Common Issues

1. **Custom Resource not reconciling**
   ```bash
   # Check operator logs
   kubectl logs -n mto-dependencies-operator-system deployment/mto-dependencies-operator-controller-manager
   
   # Check Custom Resource status
   kubectl describe dex my-dex-instance
   ```

2. **Helm chart deployment failing**
   ```bash
   # List Helm releases
   helm list -A
   
   # Check release status
   helm status my-dex-instance -n target-namespace
   ```

3. **Resource conflicts**
   ```bash
   # Check for existing resources
   kubectl get all -l app.kubernetes.io/managed-by=Helm
   ```

### Debug Mode

Enable debug logging:

```bash
kubectl patch deployment mto-dependencies-operator-controller-manager \
  -n mto-dependencies-operator-system \
  --type='json' \
  -p='[{"op": "replace", "path": "/spec/template/spec/containers/0/env/0/value", "value": "2"}]'
```

## Contributing

We welcome contributions! Please see our [Contributing Guide](CONTRIBUTING.md) for details.

### Development Workflow

1. Fork the repository
2. Create a feature branch
3. Make your changes
4. Add tests for new functionality
5. Run the test suite: `make test`
6. Submit a pull request

### Code Standards

- Follow Go best practices
- Add comprehensive tests
- Update documentation
- Use conventional commit messages

## License

This project is licensed under the Apache License 2.0 - see the [LICENSE](LICENSE) file for details.

## Support

- **Issues**: [GitHub Issues](https://github.com/stakater-ab/mto-dependencies-operator/issues)
- **Discussions**: [GitHub Discussions](https://github.com/stakater-ab/mto-dependencies-operator/discussions)
- **Slack**: [Stakater Community](https://slack.stakater.com)

## Acknowledgments

- Built on the [Operator SDK](https://sdk.operatorframework.io/)
- Uses the [Helm Operator](https://sdk.operatorframework.io/docs/building-operators/helm/) approach
- Integrates community-maintained Helm charts for each dependency
