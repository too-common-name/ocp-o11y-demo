# Observability Demo - Developer Days

End-to-end observability demo on OpenShift using the **MyReadings** microservices application.
Demonstrates AI-driven incident investigation with OpenShift Lightspeed, distributed tracing with Tempo, log correlation with Loki, and dynamic dashboards with Perses.

## Architecture

![MyReadings C4 Architecture](doc/myreadings-c4-diagram.svg)

The four deployment steps install these Helm releases in order.

| Layer | Helm release | Components |
|---|---|---|
| Operators | `observability-operators` | Cluster Observability, Loki, Tempo, OpenTelemetry, and Lightspeed operators through OLM |
| Platform | `observability-platform` | LokiStack, TempoStack, console plugins, Perses data source, Korrel8r rules, Incident MCP, and optional Lightspeed and Agentic Runs configuration. The chart can also configure OpenShift user workload monitoring. |
| MyReadings infrastructure | `myreadings-infra` | PostgreSQL, Keycloak, RabbitMQ, the Keycloak setup Job, the infrastructure collector, alert rules, Perses dashboard, and optional Agentic alert route |
| MyReadings app | `myreadings` | Four Quarkus microservices, Vue UI, and the application OpenTelemetry collector from the MyReadings chart |

The application collector receives OTLP from MyReadings, sends traces to Tempo and logs to Loki, and exposes application metrics for Prometheus to scrape. The infrastructure collector exposes Kubernetes and kubelet metrics separately.

## Deploy

From the repository root, log in to OpenShift 4.22+ as a cluster admin. Install `oc`, Helm 3.14+, `yq` v4, and Git. The verification command also uses `curl` and Python 3.

The machine running `make` needs access to GitHub to clone the MyReadings Helm chart. The cluster also needs access to GitHub because the `configure-keycloak` Job fetches its playbook during installation.

```bash
oc whoami --show-server
oc get storageclass
```

Set up AI below if you want it, then choose [ODF](#fresh-cluster-with-openshift-data-foundation), [external S3](#fresh-cluster-with-external-s3), or [an existing cluster](#existing-cluster).

For either storage path, PostgreSQL and RabbitMQ use the cluster's default block StorageClass. If there is no suitable default, set `postgres.storageClass` and `rabbitmq.storageClass` in [the MyReadings infrastructure values](charts/myreadings-infra/values.yaml) before installing.

### Optional AI setup

Skip this section for the base demo. To enable Lightspeed or Agentic Runs, create a local values file before deploying.

```bash
cp values/platform-ai.example.yaml values/platform-ai.yaml
```

1. For **Lightspeed**, edit `values/platform-ai.yaml` and set `lightspeed.enabled: true`, `lightspeed.providerType`, `lightspeed.url`, and `lightspeed.model`. Load the provider token into your shell.

   ```bash
   read -rs -p 'Lightspeed API token: ' LLM_API_TOKEN
   export LLM_API_TOKEN
   ```

2. For **Agentic Runs**, keep Lightspeed enabled, set `agentic.enabled: true`, and fill in `agentic.url` and `agentic.model` for your OpenAI-compatible provider. Load its token too.

   ```bash
   read -rs -p 'Agentic Runs API token: ' AGENTIC_API_TOKEN
   export AGENTIC_API_TOKEN
   ```

`Make` automatically loads the Git-ignored values file and creates the provider Secrets. Run the install commands below from the same shell. To reuse existing Secrets in `openshift-lightspeed`, set the corresponding `credentialsSecret` and use key `apitoken` for Lightspeed or `OPENAI_API_KEY` for Agentic Runs.

AI is optional. Without an AI values file, the base demo deploys with Lightspeed and Agentic Runs disabled. If an enabled feature has neither a token nor an existing Secret with the required key, Make reports that it is skipping the feature and continues deploying the base demo. Skipping Lightspeed also disables Agentic Runs and its alert route. The local values file is not modified, so supplying credentials on a later run enables the requested features.

Agentic Runs uses the upstream `investigate-alert` skill by default and receives `ContainerOOMKilled` alerts. To use the demo's [published skill](skills/investigate-alert), which adds Tempo trace investigation, set this in `values/platform-ai.yaml`:

```yaml
agentic:
  skillsImage: quay.io/rh-ee-drossi/myreadings-agentic-skills:ocp-5.0-tempo
```

The published demo image is built from [`skills/investigate-alert`](skills/investigate-alert). To build your own, customize the files in that directory and run these commands from the repository root. Use a registry your cluster can pull from.

```bash
SKILLS_IMAGE=quay.io/YOUR_ORG/myreadings-agentic-skills:custom
podman build -t "$SKILLS_IMAGE" skills/investigate-alert
podman push "$SKILLS_IMAGE"
```

Set `agentic.skillsImage` in `values/platform-ai.yaml` to the image you pushed.

To enable AI on an existing demo install, rerun `make deploy-platform` and then `make deploy-infra` with the same `PLATFORM_VALUES` used for the install.

### Fresh cluster with OpenShift Data Foundation

1. Confirm ODF and NooBaa are ready. In [`values/platform-obc.yaml`](values/platform-obc.yaml), match `storage.bucketClaimStorageClassName` and `loki.storageClassName` to your cluster. The defaults are `openshift-storage.noobaa.io` and `ocs-storagecluster-ceph-rbd`.
2. Run the install and verify it. Make provisions the two bucket claims and creates the Loki and Tempo Secrets.

   ```bash
   make deploy-all
   make verify
   ```

### Fresh cluster with external S3

If you need new AWS buckets, run the Ansible steps below first. If you already have two S3-compatible buckets and credentials, skip to [Install with external S3](#install-with-external-s3).

#### Provision buckets and an IAM user on AWS

1. From the repository root, install the Ansible dependencies and copy the example values. The `.aws-demo/` directory keeps local setup files together and is ignored by Git.

   ```bash
   mkdir -p -m 700 .aws-demo
   python3 -m venv .aws-demo/venv
   source .aws-demo/venv/bin/activate
   python -m pip install ansible-core boto3 botocore
   ansible-galaxy collection install -r bootstrap/platform/aws/requirements.yml
   cp -n bootstrap/platform/aws/values.example.yml .aws-demo/values.yml
   ```

2. Edit `.aws-demo/values.yml`. Set `aws_region`, choose two globally unique bucket names, and choose a dedicated `demo_iam_user`. Use a different user name for each separate demo environment.
3. Authenticate with an AWS identity that can configure S3 buckets and create an IAM user with an inline policy. If your administrator gave you an access key, enter it in the current shell. Ansible reads these variables directly.

   ```bash
   read -r -p 'AWS access key ID: ' AWS_ACCESS_KEY_ID
   read -rs -p 'AWS secret access key: ' AWS_SECRET_ACCESS_KEY
   export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
   ```

   If you were also given a session token, enter it with `read -rs -p 'AWS session token: ' AWS_SESSION_TOKEN` and run `export AWS_SESSION_TOKEN`.

   If you use an AWS CLI profile, run `export AWS_PROFILE=your-profile` in a shell without AWS access key variables. For SSO, sign in with `aws sso login --profile "$AWS_PROFILE"` first. To create an SSO profile, follow the [AWS CLI SSO setup](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html).

   Run the playbook in the same shell.

   ```bash
   ansible-playbook -i localhost, bootstrap/platform/aws/provision-s3.yml \
     -e "@.aws-demo/values.yml"
   ```

4. In the AWS console, open **IAM → Users → your demo IAM user → Security credentials → Create access key**. Save the key ID and secret when AWS shows them. Use this same pair for both Kubernetes Secrets below. The playbook creates or updates the buckets and the user's bucket-scoped policy. Create the key once and reuse it on subsequent installs.

#### Install with external S3

1. In [`values/platform-external.yaml`](values/platform-external.yaml), check `loki.storageClassName`. It defaults to `gp3-csi`. Copy the Secret template to a private file.

   ```bash
   mkdir -p -m 700 .aws-demo
   cp -n bootstrap/platform/templates/external-s3-secrets.yaml .aws-demo/s3-secrets.yaml
   chmod 600 ".aws-demo/s3-secrets.yaml"
   ```

2. Edit `.aws-demo/s3-secrets.yaml`. Set Loki's `bucketnames` and Tempo's `bucket` and fill in the endpoint and access keys for both. For AWS, use the regional endpoint for both, for example `https://s3.us-east-2.amazonaws.com`, and set Loki's `region` to match. Keep the Secret names in sync with the platform profile.
3. Create the namespaces, apply the Secrets, and install.

   ```bash
   oc apply -f bootstrap/operators/namespaces.yaml
   oc apply -f ".aws-demo/s3-secrets.yaml"
   make deploy-all PLATFORM_VALUES=values/platform-external.yaml
   make verify
   ```

### Existing cluster

Check the existing monitoring config and operator subscriptions before choosing a storage profile.

```bash
oc -n openshift-monitoring get configmap cluster-monitoring-config -o yaml
oc get subscriptions -A
```

1. If your cluster already manages `cluster-monitoring-config`, set `monitoring.manageConfig: false` in the selected platform profile before the first install. In the existing ConfigMap, ensure `enableUserWorkload: true`. For Agentic Runs with the main Alertmanager, also ensure `alertmanagerMain.enableUserAlertmanagerConfig: true`. Changing Helm ownership after installation can delete the ConfigMap on upgrade.
2. For each preinstalled operator, disable its subscription in [`charts/observability-operators/values.yaml`](charts/observability-operators/values.yaml), for example `operators.loki.enabled: false`.
3. Check that the names `logging-loki` in `openshift-logging` and `platform` in `openshift-tracing` are available, along with the demo console plugins. Reserve `myreadings-dev` for the demo because teardown deletes that namespace. Then follow the ODF or external S3 steps.

On upgrades, keep the generated PostgreSQL Secrets with their PVCs. Recreating a Secret generates a new password while the database on the existing volume keeps the old one.

### Verify the install

`make verify` checks Keycloak login and one authenticated catalog request. If it fails with a certificate trust error, set `CURL_CA_BUNDLE` to your cluster's ingress CA bundle and retry.

If the install stalls at `configure-keycloak`, check whether the Job could fetch its playbook.

```bash
oc -n myreadings-dev logs job/configure-keycloak -c clone-repo
```

## Run the demo

1. **Break the app.** `make break` enables an N+1 query in catalog search and lowers the reading-list service's CPU limit.
2. **Generate load.** Run `make stress` with Podman installed. Open [Locust](http://localhost:8089) and start the test with **180 users** and a **spawn rate of 10 users per second**. Confirm that the **MyReadings — Service Health** dashboard in Perses shows data after traffic starts. [Tune the alert storm for your cluster](#tune-the-alert-storm-for-your-cluster) if needed.
3. **Investigate the alert storm.** Open **Observe → Alerting → Incidents** to see how related alerts are grouped. In the **MyReadings — Service Health** Perses dashboard, compare catalog latency and reading-list CPU throttling. Use Korrel8r to find a slow catalog trace in Tempo and look for repeated database spans. If enabled, use Lightspeed to correlate the signals or open the Agentic Run for an OOMKilled alert.
4. **Recover.** Run `make fix` and watch the signals return toward baseline. Then stop the load test with `podman stop myreadings-locust`.

### Tune the alert storm for your cluster

Across the clusters tested, reproducing the alert storm required tuning Locust, the `make break` settings, or both. Start at **180 users and 10 users/s**, then change one setting at a time.

- **Tune the load in Locust.** Increase the user count if the app stays responsive and few alerts fire. Lower the user count if requests mostly fail, or slow the spawn rate if the app struggles during ramp-up. Hold steady for a few minutes after reaching the target so the latency and throttling alerts can evaluate their two-minute windows.
- **Tune the fault in [`values/myreadings-break.yaml`](values/myreadings-break.yaml).** Increase `catalog.searchDelayMs` if the catalog latency spike is too small. Lower `readinglist.resources.limits.cpu` if CPU throttling stays low. If the reading-list pods keep restarting and obscure the CPU signal, check for `OOMKilled` and raise `readinglist.resources.limits.memory` if needed. Rerun `make break` after editing the file.
- **Check the result in Perses and Alerting.** Aim for a visible catalog latency spike and reading-list throttling with several related alerts firing while the app still serves enough requests to investigate.

## Teardown

```bash
make destroy-all
```

This removes the demo releases, the dedicated `myreadings-dev` namespace and its data, and the demo PVCs. It removes the cluster monitoring ConfigMap if Helm owns it. External S3 buckets, the AWS demo IAM user and its key, external S3 Secrets, shared platform namespaces, and OLM-installed CRDs stay in place. For demo-created bucket claims, the provisioner's reclaim policy determines whether the buckets and their data are deleted.

For partial teardown, use `make destroy-app` to remove the microservices, `make destroy-infra` to also remove the app namespace and its data, or `make destroy-platform` followed by `make destroy-operators` to remove the platform and demo-installed operators after removing the app infrastructure.
