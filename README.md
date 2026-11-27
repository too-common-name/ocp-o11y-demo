# Observability Demo - Developer Days

End-to-end observability demo on OpenShift using the **MyReadings** microservices application.
Demonstrates AI-driven incident investigation with OpenShift Lightspeed, distributed tracing with Tempo, log correlation with Loki, and dynamic dashboards with Perses.

## Architecture

![MyReadings C4 Architecture](doc/myreadings-c4-diagram.svg)

The demo is deployed in four layers:

| Layer | Components |
|---|---|
| **0 — Operators** | OTel, Loki, Tempo, COO, OLS |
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
make verify
```

Platform-only setup (no demo app):

```bash
make deploy-platform-operators
make deploy-platform LLM_URL=https://... LLM_API_TOKEN=...
```

### Observability platform

`make deploy-platform` installs the `observability-platform` Helm release after the platform operators register their CRDs. It selects `values/platform-obc.yaml` by default and `values/platform-external.yaml` when `USE_OBC=false`. Set `STORAGE_CLASS_BLOCK` for Loki and, if using OBCs, `STORAGE_CLASS_OBC` for bucket provisioning. With external S3, prepare the two Secrets first. Their names can be set with `LOKI_S3_SECRET` and `TEMPO_S3_SECRET`.

The chart expects a fresh platform installation. Existing Loki, Tempo and UIPlugin resources installed with `oc apply` require a separate handover. The chart references external buckets by Secret. External bucket lifecycle is managed by their provisioner.

### MyReadings infrastructure

`make deploy-infra` installs the `myreadings-infra` Helm release. PostgreSQL 16, Keycloak and RabbitMQ run as standalone, single-instance workloads. The demo needs one instance of each, so Helm manages these workloads directly and keeps cluster operator prerequisites limited to the observability platform. PostgreSQL stores the application and Keycloak databases on its PVC. RabbitMQ uses a separate PVC and imports the demo vhost, user, queue and binding at startup. Keycloak uses the demo image with the RabbitMQ event provider.

The deploy creates backing service credentials once. Helm waits for the `configure-keycloak` Job on every install or upgrade. The Job uses the Keycloak Admin API to configure the realm, client, roles, and demo user. Keycloak's startup realm import only runs when the realm is absent from PostgreSQL. A checksum on a mounted realm JSON would restart Keycloak when the file changes, but updates to an existing realm, such as a client redirect URI change, still need the API. The Job handles both the initial setup and those updates.

Set `KC_USERNAME` and `KC_PASSWORD` consistently when running `make deploy-infra`, `make verify`, and `make stress`. For an ingress with a local CA, set `CURL_CA_BUNDLE` for `make verify`.

Both PVCs use the default StorageClass. Set `postgres.storageClass` and `rabbitmq.storageClass` before creating the claims to use a different one.

```bash
make deploy-infra INFRA_HELM_ARGS='--set postgres.storageClass=gp3-csi --set rabbitmq.storageClass=gp3-csi'
make deploy-app
make verify
```

`INFRA_HELM_ARGS` can also pass a file with `-f`. Use the same overrides on each deploy.

### Upgrading an existing demo

For a first install with this chart, start with a fresh namespace. For an existing deployment, the old standalone manifests and operator-managed instances require an explicit handover. Make a backup if you need the PostgreSQL database or pending RabbitMQ messages. Remove an old Crunchy, Keycloak, or RabbitMQ custom resource while its operator is still running and only after planning the data migration or confirming you can start with a clean namespace.

Keep the backing service Secrets with their corresponding PVCs. PostgreSQL initialization SQL and Keycloak bootstrap credentials are applied on a fresh database. RabbitMQ imports definitions at startup and preserves existing entries, including the user password.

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
make destroy-infra        # remove MyReadings, its namespace, PVCs and credentials
make destroy-platform     # remove LokiStack, TempoStack, OLS, UI plugins
make delete-operators     # remove operator subscriptions
make destroy-all          # remove MyReadings and its data, then the platform and operators
```

`make destroy-infra` deletes the dedicated `myreadings-dev` namespace, including the PostgreSQL and RabbitMQ claims and credentials.

## Known Caveats

- **Lightspeed demo prompt** — the demo cluster already enables `observability/traces` on its OpenShift MCP server. `make prep-demo` pauses the Lightspeed operator and applies the local prompt to `olsconfig`. `make fix-all` resumes operator reconciliation.

- **Korrel8r OTLP rules** — default Korrel8r log/metric rules expect Viaq (`kubernetes_*`) and Prometheus (`namespace`/`pod`) labels. This demo ships OTLP, so labels are `k8s_*`. The platform chart installs the rules ConfigMap, and the Makefile applies `06-korrel8r-deployment-patch.yaml` (Server Side Apply) to add pod↔log OTEL rules, include `metric.yaml`, and add `AllToMetricOtel` (`k8s_namespace_name` / `k8s_pod_name`). Fold into upstream korrel8r later; then drop the overlay.

- **Korrel8r deployment timing** — the Korrel8r deployment is created asynchronously by the Cluster Observability Operator. `make deploy-platform` waits up to 5 minutes for it to appear before applying the patch. The deploy reports a timeout if the Deployment is still missing.

- **PostgreSQL storage** — the demo uses one instance and one PVC. Initialization SQL runs only on an empty data directory.

## Repository Layout

```
charts/
  myreadings-infra/        Standalone PostgreSQL, Keycloak, RabbitMQ and Keycloak setup
  observability-platform/ Loki, Tempo, UI plugins, Perses and Korrel8r rules
infrastructure/
  00-operators/
    platform/             o11y operator subscriptions (COO, Loki, Tempo, OTel, OLS)
  01-platform/            Cluster-wide observability stack (LokiStack, TempoStack, Korrel8r, Perses, OLS)
  02-app-infra/           Credential templates, app telemetry and demo resources
scripts/                  Setup and wait helper scripts
stress/                   Locust load test (locustfile.py)
```

The Helm chart for the application is at [MyReadings/myreadings_helm](https://github.com/MyReadings/myreadings_helm) and is cloned automatically on first `make deploy-app`.
