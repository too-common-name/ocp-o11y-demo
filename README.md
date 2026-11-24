# Observability Demo - Developer Days

End-to-end observability demo on OpenShift using the **MyReadings** microservices application.
Demonstrates AI-driven incident investigation with OpenShift Lightspeed, distributed tracing with Tempo, log correlation with Loki, and dynamic dashboards with Perses.

## Architecture

![MyReadings C4 Architecture](doc/myreadings-c4-diagram.svg)

The demo is deployed in four layers:

| Layer | Components |
|---|---|
| **0 — Operators** | OTel, Loki, Tempo, COO, OLS, RabbitMQ |
| **1 — Platform** | UWM, LokiStack, TempoStack, Korrel8r, Perses, OLS |
| **2a — Infrastructure** | PostgreSQL, Keycloak, RabbitMQ (namespace-scoped) |
| **2b — Application** | 4 Quarkus microservices + Vue.js UI via Helm chart |

**Observability pipeline:** Apps → OTLP → OTel Collector → Tempo (traces), Loki (logs), Prometheus (metrics via pull)

### Demo error scenario

![Demo Error Scenario](doc/demo-error-scenario.png)

## Prerequisites

- OpenShift **4.22+** cluster with `cluster-admin` access
- **Block storage class** for LokiStack PVCs (default `STORAGE_CLASS_BLOCK=ocs-external-storagecluster-ceph-rbd`; override with your own, e.g. a Trident SC)
- **S3-compatible object storage** for Loki and Tempo buckets. Two options:
  - Any `ObjectBucketClaim` provisioner (ODF/NooBaa, Rook-Ceph, etc.) — override `STORAGE_CLASS_OBC` with your provisioner's storage class
  - External S3 (StorageGRID, MinIO, AWS S3, …) — set `USE_OBC=false`, fill in `infrastructure/01-platform/templates/external-s3-secrets.yaml` with your credentials, and apply it before deploying the platform
- Container images pre-built and pushed to a registry (default: `quay.io/rh-ee-drossi`; override via `global.imageRegistry` in the Helm chart)
- CLI tools: `oc`, `helm`, `yq`, `git`, `podman`, `python3`, `curl`, `envsubst`
- (Optional) `LLM_URL` and `LLM_API_TOKEN` for OpenShift Lightspeed

## Quick Start

All Makefile targets are **idempotent** — safe to re-run if interrupted or on error.

```bash
# Full install (operators -> platform -> infra -> app)
make deploy-all LLM_URL=https://... LLM_API_TOKEN=...

# Or step by step
make deploy-operators
make deploy-platform LLM_URL=https://... LLM_API_TOKEN=...
make deploy-infra
make deploy-app
```

Platform-only setup (no demo app):

```bash
make deploy-platform-operators
make deploy-platform LLM_URL=https://... LLM_API_TOKEN=...
```

### Standalone PostgreSQL

`make deploy-infra` deploys the [official PostgreSQL 16 image](https://hub.docker.com/_/postgres) with one replica and persistent storage. It creates the missing Secrets from the OpenShift template in `postgres/credentials.yaml` and keeps their generated passwords on subsequent runs. The existing `myreadings-db-primary` hostname and `myreadings-db-pguser-*` Secrets remain compatible with the Helm chart and Keycloak.

The initial setup creates the four application databases and `keycloak_db`, loads the book seed data, and gives each login ownership of its databases. No PostgreSQL operator is installed. A default storage class is required; to select a different class, set `spec.storageClassName` in `infrastructure/02-app-infra/postgres/postgres.yaml` before creating its PVC.

### Replacing an existing Crunchy installation

The new manifests initialize a **fresh database**; they do not migrate Crunchy volumes. `make deploy-infra` stops if the old `myreadings-db` PostgresCluster still exists. If you need the existing data, export it before removing the old cluster and plan a restore separately.

For a disposable demo reset, the following commands remove the existing application and database state. Keep the Crunchy operator running until its PostgresCluster has been deleted:

```bash
make destroy-app
# For a legacy operator-managed instance, first delete its Keycloak CR
# while the operator is still running (see the Keycloak replacement section).
# Stop standalone Keycloak before resetting its database.
oc delete deployment myreadings-keycloak -n myreadings-dev --ignore-not-found
oc delete job configure-keycloak -n myreadings-dev --ignore-not-found
oc delete postgrescluster myreadings-db -n myreadings-dev --wait=true
# Remove any leftover Service and credentials before creating the replacements.
oc delete service myreadings-db-primary -n myreadings-dev --ignore-not-found
oc delete secret myreadings-db-pguser-myreadings-user myreadings-db-pguser-keycloak-user -n myreadings-dev --ignore-not-found
oc delete rolebinding myreadings-db-anyuid -n myreadings-dev --ignore-not-found
make deploy-infra
make deploy-app
```

Old Crunchy PVCs may remain, depending on its retention settings. The replacement uses a new `myreadings-db-data` PVC. Once no other databases use Crunchy, uninstall its Subscription and installed CSV from `openshift-operators` through OperatorHub. The updated `make delete-operators` only manages the operators used by the current demo.

### Standalone Keycloak

Keycloak runs as a single Deployment using `quay.io/rh-ee-drossi/myreadings-keycloak:latest` (currently Keycloak 26.1.2, with the RabbitMQ provider and health endpoints built in). It uses production startup (`start --optimized`), a local cache, and PostgreSQL for persistent realm data. The existing Service, Route, RabbitMQ settings, and admin Secret names are preserved. No RHBK subscription or Keycloak CRD is required. RabbitMQ is the only remaining application operator.

`make deploy-infra` creates `myreadings-keycloak-initial-admin` once from the OpenShift template in `keycloak/credentials.yaml`, then waits for Keycloak health checks before running the configuration jobs. Bootstrap credentials only create the administrator on a fresh database: keep this Secret alongside an existing database; replacing it does not reset the administrator password. Replacement images must be built with PostgreSQL and health support enabled, as in the current image.

### Replacing the Keycloak operator

If the RHBK Subscription never resolved and no Keycloak instance exists (as on the demo OCP 5.0.1 catalog), remove the pending Subscription and deploy normally:

```bash
oc delete subscription rhbk-operator -n rhbk-operator --ignore-not-found
make deploy-app-operators
make deploy-infra
make deploy-app
```

For a previously running operator-managed instance, `make deploy-infra` stops before replacing it. Preserve its administrator credentials in a Secret without an owner reference before deleting the `keycloaks.k8s.keycloak.org/myreadings-keycloak` resource; deletion may garbage-collect the operator-owned Secret and Service. Keep the operator running until the resource is deleted, then uninstall its Subscription and CSV if unused elsewhere. Restore the same admin credentials under `myreadings-keycloak-initial-admin` before deploying against the existing database. Database version upgrades require separate planning.

### Overridable variables

| Variable | Default | Description |
|---|---|---|
| `STORAGE_CLASS_BLOCK` | `ocs-external-storagecluster-ceph-rbd` | Block storage class for LokiStack PVCs |
| `STORAGE_CLASS_OBC` | `openshift-storage.noobaa.io` | OBC storage class for Loki/Tempo buckets |
| `USE_OBC` | `true` | Set to `false` to skip OBC creation (external S3) |
| `KC_USERNAME` / `KC_PASSWORD` | `testuser` / `testuser` | Test user created in Keycloak for stress tests |
| `STRESS_USERS` / `STRESS_RATE` | `180` / `10` | Locust users and users spawned per second |
| `LLM_URL` / `LLM_API_TOKEN` | (none) | LLM endpoint for OpenShift Lightspeed |

## Running the Demo

1. Run `make prep-demo` to apply the Lightspeed demo prompt and prepare Agentic Runs alert routing, then `make fix` to start with the healthy application. Open **MyReadings — Service Health** in Perses. Generate some search traffic while the app is healthy so the latency chart has a baseline.
2. With the reading list at two Ready replicas, run `make break`. It enables the catalog search N+1 and sets the reading list to a CPU request of 100m, a CPU limit of 175m, and a memory limit of 512 MiB. It also applies the demo alerts and dashboard.
3. Start Locust with `make stress` if it is not already open. Start or ramp the load to **180 users at 10 users/s** from <http://localhost:8089>. Watch the firing alert count and the per-service golden signals. Compare the catalog p95 with reading list throttling and restarts.
4. Open the unfiltered p95 query in **Observe → Metrics** and narrow it to the affected service or route. Zoom into the spike, sync that interval in the troubleshooting panel, and follow the catalog pod to Tempo. Inspect a slow search trace for repeated child calls within the same request.
5. Ask Lightspeed to investigate alerts in `myreadings-dev` during the same interval and ask for a focused chart or trace that supports its diagnosis. Use the same namespace and interval for an external agent.
6. Run `make fix-all`. With Locust still running, check whether the alerts clear and search latency returns to baseline. Then stop Locust with `podman stop myreadings-locust`.

The 23 November rehearsal (13:10:14–13:12:19 Europe/Rome) peaked at seven firing alert instances. The catalog search stayed available with a p95 of 2.3 s. The reading list had two instances each of CPU throttling, OOM kills, and restarts, and Locust received 504 responses for that endpoint. For a live run, use its own spike interval for correlation.

`make deploy-platform` enables user alert routing on the platform Alertmanager. On an existing cluster, add `alertmanagerMain.enableUserAlertmanagerConfig: true` to the current `cluster-monitoring-config` before running `make prep-demo`.

`make prep-demo` applies the MyReadings alert rules, the namespaced `AlertmanagerConfig` and the Lightspeed alerts adapter ConfigMap. The route selects only the MyReadings `ContainerOOMKilled` alert for Agentic Runs. The other demo alert rules still fire normally. Alertmanager also evaluates subsequent routes, such as the platform's `Critical` route. On a cluster where the demo was previously configured by editing `alertmanager-main` directly, remove the old `myreadings-agentic` receiver and its two routes after verifying the new route. The `OLSConfig` deployed by `make deploy-platform` references `alerts-adapter-config`. For an existing Lightspeed installation, set `spec.ols.deployment.alertsAdapter.configMapRef.name` to `alerts-adapter-config` if the reference is missing. The adapter uses the `myreadings` Agent.

Create an Agentic Runs credentials Secret in `openshift-lightspeed` with the key `OPENAI_API_KEY`. Then apply the Agent and LLMProvider manifests and the investigation read permissions:

```bash
make deploy-agentic AGENTIC_LLM_URL=https://provider.example/v1 AGENTIC_LLM_MODEL=YOUR_MODEL
```

The command references `myreadings-agentic-credentials` by default. Set `AGENTIC_LLM_SECRET` to use a different existing Secret. The model endpoint must support the API used by the Agentic Runs OpenAI adapter. The Secret is managed outside this target.

### Agentic Runs skill with Tempo

The alerts adapter uses the upstream `investigate-alert` skill by default. To include the demo's Tempo instruction, build the derived image and publish it to a registry the cluster can pull from:

```bash
skills_image=quay.io/YOUR_ORG/myreadings-agentic-skills:ocp-5.0-tempo
podman build -t "$skills_image" skills/investigate-alert
podman push "$skills_image"
make prep-demo AGENTIC_SKILLS_IMAGE="$skills_image"
```

Pass the same `AGENTIC_SKILLS_IMAGE` to `make deploy-platform` if redeploying Lightspeed. The Containerfile starts from a pinned upstream image, keeps the original skill scripts and inserts `tempo.md` after the workload and logs step.

## Teardown

```bash
make destroy-app          # remove Helm release only
make destroy-infra        # remove Postgres, Keycloak, RabbitMQ
make destroy-platform     # remove LokiStack, TempoStack, OLS, UI plugins
make delete-operators     # remove operator subscriptions
make destroy-all          # full cleanup (all of the above)
```

## Known Caveats

- **Lightspeed demo prompt** — the demo cluster already enables `observability/traces` on its OpenShift MCP server. `make prep-demo` pauses the Lightspeed operator and applies the local prompt to `olsconfig`. `make fix-all` resumes operator reconciliation.

- **Korrel8r OTLP rules** — default Korrel8r log/metric rules expect Viaq (`kubernetes_*`) and Prometheus (`namespace`/`pod`) labels. This demo ships OTLP, so labels are `k8s_*`. The Makefile applies `05-korrel8r-otel-rules.yaml` and `06-korrel8r-deployment-patch.yaml` (Server Side Apply) to add pod↔log OTEL rules, include `metric.yaml`, and add `AllToMetricOtel` (`k8s_namespace_name` / `k8s_pod_name`). Fold into upstream korrel8r later; then drop the overlay.

- **Korrel8r deployment timing** — the Korrel8r deployment is created asynchronously by the Cluster Observability Operator. `make deploy-platform` waits up to 5 minutes for it to appear before applying the patch. If it isn't ready in time, re-run the patch manually.

- **PostgreSQL storage** — a single PostgreSQL 16 container uses a 5 GiB PVC and the cluster default storage class. Data survives pod replacement; `make destroy-infra` deletes it. There is no HA, automated backup, or Patroni. Initialization SQL runs only on an empty data directory; changing the ConfigMap or Secrets does not update an existing database. If first initialization fails, inspect the pod logs and repair the database or recreate the demo PVC before retrying.

- **RabbitMQ operator** — the RabbitMQ Cluster Operator is not available in the OCP `community-operators` catalog as of 4.22. The Makefile installs it directly from the upstream GitHub manifest.

- **SCC grants** — RabbitMQ uses a `privileged` SCC grant. PostgreSQL runs with the UID and volume group assigned by OpenShift under the restricted SCC, without an additional SCC grant.

## Repository Layout

```
infrastructure/
  00-operators/
    platform/             o11y operator subscriptions (COO, Loki, Tempo, OTel, OLS)
    # RabbitMQ operator is installed directly from its upstream manifest.
  01-platform/            Cluster-wide observability stack (LokiStack, TempoStack, Korrel8r, Perses, OLS)
  02-app-infra/           Namespace-scoped backing services (PostgreSQL, Keycloak, RabbitMQ, config jobs)
scripts/                  Setup and wait helper scripts
stress/                   Locust load test (locustfile.py)
```

The Helm chart for the application is at [MyReadings/myreadings_helm](https://github.com/MyReadings/myreadings_helm) and is cloned automatically on first `make deploy-app`.
