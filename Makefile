# ====================================================================================
#  OBSERVABILITY DEMO AUTOMATION
# ====================================================================================

OC     := oc
YQ     := yq
HELM   := helm
PODMAN := podman

# --- Directories ---
OPERATORS_DIR := infrastructure/00-operators
PLATFORM_DIR  := infrastructure/01-platform
APP_INFRA_DIR := infrastructure/02-app-infra
SCRIPTS_DIR   := scripts

# --- OLS ---
OLS_NS              := openshift-lightspeed
OLS_OPERATOR_DEPLOY := lightspeed-operator-controller-manager
OLS_APP_DEPLOY      := lightspeed-app-server
ALERTS_ADAPTER_CONFIG := $(PLATFORM_DIR)/templates/alerts-adapter-config.yaml
AGENTIC_SKILLS_IMAGE ?= quay.io/openshiftanalytics/agentic-skills:ocp-5.0
AGENTIC_LLM_SECRET   ?= myreadings-agentic-credentials
AGENTIC_MODEL_CONFIG := $(PLATFORM_DIR)/templates/agentic-model.yaml
AGENTIC_READER_RBAC  := $(PLATFORM_DIR)/08-agentic-reader-rbac.yaml

INCIDENT_MCP_BASE_URL := https://raw.githubusercontent.com/openshift/cluster-health-analyzer/refs/heads/main/manifests/mcp

# --- Helm Chart (cloned from GitHub into .cache/) ---
HELM_REPO      := https://github.com/MyReadings/myreadings_helm
HELM_REF       := main
HELM_CHART_DIR := .cache/myreadings_helm
HELM_RELEASE   := myreadings

# --- Namespace & Keycloak ---
APP_NS    := myreadings-dev
KC_REALM  := my-readings
KC_CLIENT := myreadings-client

# --- Dynamic cluster lookups ---
KC_HOST  = $(shell $(OC) get route myreadings-keycloak -n $(APP_NS) -o jsonpath='https://{.spec.host}' 2>/dev/null)
APP_HOST = $(shell $(OC) get route myreadings-ui -n $(APP_NS) -o jsonpath='https://{.spec.host}' 2>/dev/null)

# --- Storage (override for clusters with different SC names) ---
STORAGE_CLASS_BLOCK ?= ocs-storagecluster-ceph-rbd
STORAGE_CLASS_OBC   ?= openshift-storage.noobaa.io
USE_OBC             ?= true

# --- Stress test (override via env or CLI) ---
KC_USERNAME    ?= testuser
KC_PASSWORD    ?= testuser
STRESS_USERS   ?= 180
STRESS_RATE    ?= 10

_ := $(shell chmod +x $(SCRIPTS_DIR)/*.sh 2>/dev/null)

# --- RabbitMQ (installed from upstream manifest, not OLM) ---
RABBITMQ_OPERATOR_URL := https://github.com/rabbitmq/cluster-operator/releases/latest/download/cluster-operator.yml

.PHONY: help check-tools \
	deploy-operators deploy-platform-operators deploy-app-operators delete-operators \
	deploy-platform deploy-infra deploy-app deploy-demo-alerts deploy-observability deploy-agentic deploy-all \
	stress break fix fix-all prep-demo \
	destroy-app destroy-infra destroy-platform destroy-all

help: ## Show this help message
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-25s\033[0m %s\n", $$1, $$2}'

check-tools: ## Verify required CLI tools are installed
	@which $(OC) > /dev/null   || (echo "Error: oc not found"   && exit 1)
	@which $(YQ) > /dev/null   || (echo "Error: yq not found"   && exit 1)
	@which $(HELM) > /dev/null || (echo "Error: helm not found" && exit 1)
	@which git > /dev/null     || (echo "Error: git not found"  && exit 1)
	@which $(PODMAN) > /dev/null || (echo "Error: podman not found" && exit 1)
	@which python3 > /dev/null || (echo "Error: python3 not found" && exit 1)
	@which curl > /dev/null    || (echo "Error: curl not found" && exit 1)
	@which envsubst > /dev/null || (echo "Error: envsubst not found (install gettext)" && exit 1)
	@echo "Cluster: $$($(OC) whoami --show-server)"

# ====================================================================================
#  LAYER 0 -- OPERATORS
# ====================================================================================

deploy-platform-operators: check-tools ## Install o11y operators only
	@echo "[Layer 0a] Installing platform operators..."
	@$(OC) apply -R -f $(OPERATORS_DIR)/platform
	@./$(SCRIPTS_DIR)/wait-for-operators.sh platform

deploy-app-operators: check-tools ## Install RabbitMQ operator
	@echo "[Layer 0b] Installing app operators..."
	@$(OC) apply -f $(APP_INFRA_DIR)/namespace.yaml
	@$(OC) apply -f $(RABBITMQ_OPERATOR_URL)
	@./$(SCRIPTS_DIR)/wait-for-operators.sh app

deploy-operators: deploy-platform-operators deploy-app-operators ## Install all operators

delete-operators: check-tools ## Uninstall operator subscriptions
	@$(OC) delete -R -f $(OPERATORS_DIR)/platform --ignore-not-found
	@$(OC) delete -f $(RABBITMQ_OPERATOR_URL) --ignore-not-found

# ====================================================================================
#  LAYER 1 -- PLATFORM (cluster-wide observability + OLS)
# ====================================================================================

deploy-platform: check-tools ## Deploy UWM, Loki, Tempo, Korrel8r, Perses, MCP, OLS
	@echo "[Layer 1] Deploying platform..."
	@$(OC) apply -f $(INCIDENT_MCP_BASE_URL)/01_service_account.yaml
	@$(OC) apply -f $(INCIDENT_MCP_BASE_URL)/02_deployment.yaml
	@$(OC) apply -f $(INCIDENT_MCP_BASE_URL)/03_mcp_service.yaml
	@$(OC) apply -f $(PLATFORM_DIR)/00-monitoring-config.yaml
	@if [ "$(USE_OBC)" = "true" ]; then \
		sed 's|openshift-storage.noobaa.io|$(STORAGE_CLASS_OBC)|g' $(PLATFORM_DIR)/01-storage-claims.yaml | $(OC) apply -f -; \
		./$(SCRIPTS_DIR)/setup-storage.sh; \
	else \
		echo "Skipping OBC (USE_OBC=false). Ensure Loki/Tempo secrets exist."; \
	fi
	@if [ "$(USE_OBC)" = "true" ]; then \
		sed 's|ocs-external-storagecluster-ceph-rbd|$(STORAGE_CLASS_BLOCK)|g' $(PLATFORM_DIR)/02-logging-stack.yaml | $(OC) apply -f -; \
	else \
		sed 's|ocs-external-storagecluster-ceph-rbd|$(STORAGE_CLASS_BLOCK)|g' $(PLATFORM_DIR)/02-logging-stack.yaml | \
			$(YQ) 'del(.spec.storage.tls)' | $(OC) apply -f -; \
	fi
	@if [ "$(USE_OBC)" = "true" ]; then \
		$(OC) apply -f $(PLATFORM_DIR)/03-tracing-stack.yaml; \
	else \
		$(YQ) 'del(.spec.storage.tls)' $(PLATFORM_DIR)/03-tracing-stack.yaml | $(OC) apply -f -; \
	fi
	@$(OC) apply -f $(PLATFORM_DIR)/04-ui-plugins.yaml
	@$(OC) apply -f $(PLATFORM_DIR)/05-korrel8r-otel-rules.yaml
	@echo "Waiting for Korrel8r deployment..."
	@for i in $$(seq 1 30); do \
		$(OC) get deployment korrel8r -n openshift-cluster-observability-operator >/dev/null 2>&1 && break; \
		sleep 10; \
	done
	@$(OC) apply --server-side --field-manager=korrel8r-otel-customization --force-conflicts \
		-f $(PLATFORM_DIR)/06-korrel8r-deployment-patch.yaml 2>/dev/null || \
		echo "Korrel8r deployment not found (apply patch manually later)."
	@$(OC) apply -f $(PLATFORM_DIR)/07-perses-datasource.yaml
	@if [ -n "$(LLM_URL)" ] && [ -n "$(LLM_API_TOKEN)" ]; then \
		model_info=$$(curl -sk "$(LLM_URL)/models" -H "Authorization: Bearer $(LLM_API_TOKEN)"); \
		model_name=$$(echo "$$model_info" | yq '.data[0].id'); \
		ctx_window=$$(echo "$$model_info" | yq -r '.data[0].max_model_len // 131072'); \
		export LLM_URL="$(LLM_URL)" \
			   LLM_API_TOKEN="$$(echo -n '$(LLM_API_TOKEN)' | base64 -w0)" \
			   LLM_MODEL="$$model_name" \
			   LLM_CONTEXT_WINDOW="$$ctx_window"; \
		APP_NS="$(APP_NS)" AGENTIC_SKILLS_IMAGE="$(AGENTIC_SKILLS_IMAGE)" \
			envsubst '$${APP_NS} $${AGENTIC_SKILLS_IMAGE}' < $(ALERTS_ADAPTER_CONFIG) | $(OC) apply -n $(OLS_NS) -f - || exit 1; \
		envsubst < $(PLATFORM_DIR)/templates/ols-config.yaml > $(PLATFORM_DIR)/_generated/ols-config.yaml; \
		$(OC) apply -f $(PLATFORM_DIR)/_generated/ols-config.yaml; \
		echo "OLS configured (model: $$model_name, context: $$ctx_window)."; \
	else \
		echo "OLS skipped (set LLM_URL and LLM_API_TOKEN to enable)."; \
	fi
	@echo "Platform deployed."

# ====================================================================================
#  LAYER 2a -- APP INFRASTRUCTURE (Postgres, RabbitMQ, Keycloak)
# ====================================================================================

# Check for a legacy operator-owned instance before creating its replacement.
define require-standalone
	@set -e; \
	crd=$$($(OC) get crd "$(1)" --ignore-not-found -o name); \
	if [ -n "$$crd" ]; then \
		resource=$$($(OC) get "$(1)" "$(2)" -n "$(APP_NS)" --ignore-not-found -o name); \
		if [ -n "$$resource" ]; then \
			echo "Legacy resource $$resource still exists. See the migration instructions in README.md." >&2; \
			exit 1; \
		fi; \
	fi
endef

# Create each generated Secret once to keep the password stable on reruns.
define create-demo-secret
	@set -e; \
	existing=$$($(OC) get secret "$(1)" -n "$(APP_NS)" --ignore-not-found -o name); \
	if [ -z "$$existing" ]; then \
		$(OC) process --local -f "$(APP_INFRA_DIR)/$(2)/credentials.yaml" $(3) | \
			$(OC) create -n "$(APP_NS)" -f -; \
	fi
endef

deploy-infra: check-tools ## Deploy backing services, wait, configure, enable grants
	@echo "[Layer 2a] Deploying infrastructure..."
	@$(OC) apply -f $(APP_INFRA_DIR)/namespace.yaml
	@$(OC) apply -f $(APP_INFRA_DIR)/perses-dashboards.yaml
	$(call require-standalone,postgresclusters.postgres-operator.crunchydata.com,myreadings-db)
	$(call create-demo-secret,myreadings-db-admin,postgres,-p SECRET_NAME=myreadings-db-admin -p DB_USER=postgres)
	$(call create-demo-secret,myreadings-db-pguser-myreadings-user,postgres,-p SECRET_NAME=myreadings-db-pguser-myreadings-user -p DB_USER=myreadings-user)
	$(call create-demo-secret,myreadings-db-pguser-keycloak-user,postgres,-p SECRET_NAME=myreadings-db-pguser-keycloak-user -p DB_USER=keycloak-user)
	@$(OC) apply -f $(APP_INFRA_DIR)/rabbitmq/scc-privileged.yaml
	@$(OC) apply -f $(APP_INFRA_DIR)/postgres/init-sql.yaml          -n $(APP_NS)
	@$(OC) apply -f $(APP_INFRA_DIR)/postgres/postgres.yaml          -n $(APP_NS)
	@$(OC) apply -f $(APP_INFRA_DIR)/rabbitmq/rabbitmqcluster.yaml   -n $(APP_NS)
	@echo "Waiting for RabbitMQ secret..."
	@for i in $$(seq 1 60); do \
		$(OC) get secret myreadings-rabbitmq-default-user -n $(APP_NS) >/dev/null 2>&1 && break; \
		sleep 5; \
	done
	@$(OC) get secret myreadings-rabbitmq-default-user -n $(APP_NS) >/dev/null 2>&1 || \
		(echo "Error: RabbitMQ secret not ready after 5 min" && exit 1)
	$(call require-standalone,keycloaks.k8s.keycloak.org,myreadings-keycloak)
	$(call create-demo-secret,myreadings-keycloak-initial-admin,keycloak)
	@$(OC) apply -f $(APP_INFRA_DIR)/keycloak/keycloak.yaml -n $(APP_NS)
	@$(OC) apply -f $(APP_INFRA_DIR)/keycloak/route.yaml    -n $(APP_NS)
	@echo "Waiting for infrastructure pods..."
	@$(OC) rollout status deployment/myreadings-db -n $(APP_NS) --timeout=300s
	@$(OC) wait --for=condition=Ready pod -l app.kubernetes.io/name=myreadings-rabbitmq -n $(APP_NS) --timeout=300s
	@$(OC) rollout status deployment/myreadings-keycloak -n $(APP_NS) --timeout=600s
	@echo "Running configuration jobs..."
	@APPS_DOMAIN=$$($(OC) get ingresses.config/cluster -o jsonpath='{.spec.domain}'); \
	$(OC) create configmap myreadings-app-config \
		--from-literal=FRONTEND_URL="https://myreadings-ui-$(APP_NS).$$APPS_DOMAIN" \
		--from-literal=KC_TEST_USER="$(KC_USERNAME)" \
		--from-literal=KC_TEST_PASSWORD="$(KC_PASSWORD)" \
		-n $(APP_NS) --dry-run=client -o yaml | $(OC) apply -f -
	@$(OC) apply -f $(APP_INFRA_DIR)/config-jobs/ -n $(APP_NS)
	@$(OC) apply -f $(APP_INFRA_DIR)/otel-infra-collector.yaml
	@echo "Infrastructure deployed."

# ====================================================================================
#  LAYER 2b -- APP DEPLOYMENT (Helm from GitHub)
# ====================================================================================

$(HELM_CHART_DIR):
	@git clone --depth 1 -b $(HELM_REF) $(HELM_REPO) $(HELM_CHART_DIR)

deploy-app: check-tools $(HELM_CHART_DIR) ## Deploy microservices via Helm (chart from GitHub)
	@KC_ISSUER="$$($(OC) get route myreadings-keycloak -n $(APP_NS) -o jsonpath='https://{.spec.host}/realms/$(KC_REALM)')"; \
	$(HELM) upgrade --install $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --wait --timeout 5m \
		--set alerts.enabled=false --set keycloak.tokenIssuer="$$KC_ISSUER"
	@$(MAKE) deploy-observability
	@echo "App deployed: $(APP_HOST)"

deploy-demo-alerts: ## Apply the MyReadings alerts
	@sed 's/myreadings-dev/$(APP_NS)/g' $(APP_INFRA_DIR)/myreadings-alerts.yaml | $(OC) apply -f -

deploy-observability: deploy-demo-alerts ## Apply the MyReadings alerts and Perses dashboard
	@$(OC) apply -f $(APP_INFRA_DIR)/perses-dashboards.yaml

deploy-all: deploy-operators deploy-platform deploy-infra deploy-app ## Full install from scratch

# ====================================================================================
#  DEMO SCENARIOS
# ====================================================================================

break: check-tools $(HELM_CHART_DIR) ## Inject N+1 + constrain resources
	@$(HELM) upgrade $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --reset-then-reuse-values \
		--set alerts.enabled=false \
		--set catalog.searchStrategy=broken \
		--set catalog.searchDelayMs=60 \
		--set readinglist.resources.requests.cpu=100m \
		--set readinglist.resources.limits.cpu=175m \
		--set readinglist.resources.limits.memory=512Mi
	@$(MAKE) deploy-observability
	@$(OC) rollout status deployment/catalog-service -n $(APP_NS) --timeout=120s
	@$(OC) rollout status deployment/readinglist-service -n $(APP_NS) --timeout=120s

fix: check-tools $(HELM_CHART_DIR) ## Restore everything (single helm upgrade)
	@$(HELM) upgrade $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --reset-then-reuse-values \
		--set alerts.enabled=false \
		--set catalog.searchStrategy=normal \
		--set catalog.searchDelayMs=0 \
		--set catalog.resources.requests.cpu=300m \
		--set catalog.resources.limits.cpu=1 \
		--set catalog.resources.requests.memory=128Mi \
		--set catalog.resources.limits.memory=256Mi \
		--set readinglist.resources.requests.cpu=150m \
		--set readinglist.resources.limits.cpu=500m \
		--set readinglist.resources.requests.memory=128Mi \
		--set readinglist.resources.limits.memory=256Mi
	@$(MAKE) deploy-observability
	@$(OC) rollout status deployment/catalog-service -n $(APP_NS) --timeout=120s
	@$(OC) rollout status deployment/readinglist-service -n $(APP_NS) --timeout=120s
	@echo "All restored."

DEMO_PROMPT := $(PLATFORM_DIR)/templates/ols-demo-prompt.txt
DEMO_ALERT_ROUTING := $(APP_INFRA_DIR)/agentic-alert-routing.yaml

deploy-agentic: check-tools $(AGENTIC_MODEL_CONFIG) $(AGENTIC_READER_RBAC) ## Configure the Agentic Runs model and read permissions
	@test -n "$(AGENTIC_LLM_URL)" && test -n "$(AGENTIC_LLM_MODEL)" || \
		(echo "Set AGENTIC_LLM_URL and AGENTIC_LLM_MODEL" >&2; exit 1)
	@$(OC) get secret "$(AGENTIC_LLM_SECRET)" -n $(OLS_NS) -o name >/dev/null
	@AGENTIC_LLM_URL="$(AGENTIC_LLM_URL)" AGENTIC_LLM_MODEL="$(AGENTIC_LLM_MODEL)" AGENTIC_LLM_SECRET="$(AGENTIC_LLM_SECRET)" \
		envsubst '$${AGENTIC_LLM_URL} $${AGENTIC_LLM_MODEL} $${AGENTIC_LLM_SECRET}' < $(AGENTIC_MODEL_CONFIG) | $(OC) apply -f -
	@$(OC) apply -f $(AGENTIC_READER_RBAC)

prep-demo: check-tools $(DEMO_PROMPT) $(DEMO_ALERT_ROUTING) $(ALERTS_ADAPTER_CONFIG) ## Prepare Lightspeed and MyReadings alert routing
	@$(MAKE) deploy-demo-alerts
	@$(OC) apply -n $(APP_NS) -f $(DEMO_ALERT_ROUTING)
	@APP_NS="$(APP_NS)" AGENTIC_SKILLS_IMAGE="$(AGENTIC_SKILLS_IMAGE)" \
		envsubst '$${APP_NS} $${AGENTIC_SKILLS_IMAGE}' < $(ALERTS_ADAPTER_CONFIG) | $(OC) apply -n $(OLS_NS) -f -
	@echo "Applying Lightspeed demo prompt..."
	@python3 -c 'import json, sys; from pathlib import Path; print(json.dumps({"data": {"system_prompt": Path(sys.argv[1]).read_text(encoding="utf-8")}}))' "$(DEMO_PROMPT)" | \
		$(OC) patch configmap olsconfig -n $(OLS_NS) --type=merge --patch-file=/dev/stdin
	@$(OC) rollout restart deployment/$(OLS_APP_DEPLOY) -n $(OLS_NS)
	@$(OC) rollout status deployment/$(OLS_APP_DEPLOY) -n $(OLS_NS) --timeout=180s
	@echo "Lightspeed demo prompt ready."

fix-all: fix ## Full reset: fix app + unpause OLS operator (reconciles the prompt)
	@echo "Unpausing OLS operator."
	@$(OC) scale deployment $(OLS_OPERATOR_DEPLOY) -n $(OLS_NS) --replicas=1
	@echo "All restored."

stress: check-tools ## Run Locust load test via Podman
	@test -n "$(KC_USERNAME)" || (echo "Error: set KC_USERNAME and KC_PASSWORD" && exit 1)
	@$(PODMAN) rm -f myreadings-locust 2>/dev/null || true
	@$(PODMAN) run -d --name myreadings-locust --network host -v ./stress:/stress:Z \
		-e KC_TOKEN_URL="$(KC_HOST)/realms/$(KC_REALM)/protocol/openid-connect/token" \
		-e KC_CLIENT_ID="$(KC_CLIENT)" \
		-e KC_USERNAME="$(KC_USERNAME)" \
		-e KC_PASSWORD="$(KC_PASSWORD)" \
		docker.io/locustio/locust -f /stress/locustfile.py --host $(APP_HOST) \
			--users $(STRESS_USERS) --spawn-rate $(STRESS_RATE)
	@echo "Locust running → http://localhost:8089"
	@echo "Stop: podman stop myreadings-locust"

# ====================================================================================
#  TEARDOWN
# ====================================================================================

destroy-app: check-tools ## Uninstall Helm release (keeps infra)
	@$(HELM) uninstall $(HELM_RELEASE) -n $(APP_NS) || true
	@$(OC) delete -f $(DEMO_ALERT_ROUTING) -n $(APP_NS) --ignore-not-found
	@$(OC) delete prometheusrule myreadings-demo-alerts -n $(APP_NS) --ignore-not-found

destroy-infra: check-tools ## Delete Postgres, Keycloak, RabbitMQ, dashboards, SCC, namespace
	@$(OC) delete -f $(APP_INFRA_DIR)/otel-infra-collector.yaml                  --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/config-jobs/                  -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/keycloak/keycloak.yaml        -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/keycloak/route.yaml           -n $(APP_NS) --ignore-not-found
	@$(OC) delete secret myreadings-keycloak-initial-admin -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/rabbitmq/rabbitmqcluster.yaml -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/postgres/postgres.yaml        -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/postgres/init-sql.yaml        -n $(APP_NS) --ignore-not-found
	@$(OC) delete secret myreadings-db-admin myreadings-db-pguser-myreadings-user myreadings-db-pguser-keycloak-user -n $(APP_NS) --ignore-not-found
	@$(OC) delete configmap myreadings-app-config                   -n $(APP_NS) --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/perses-dashboards.yaml                     --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/rabbitmq/scc-privileged.yaml               --ignore-not-found
	@$(OC) delete -f $(APP_INFRA_DIR)/namespace.yaml                             --ignore-not-found

destroy-platform: check-tools ## Delete platform stack (Loki, Tempo, Korrel8r, OLS, MCP, UI plugins)
	@$(OC) delete -f $(PLATFORM_DIR)/07-perses-datasource.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/06-korrel8r-deployment-patch.yaml --ignore-not-found 2>/dev/null || true
	@$(OC) delete -f $(PLATFORM_DIR)/05-korrel8r-otel-rules.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/04-ui-plugins.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/03-tracing-stack.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/02-logging-stack.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/01-storage-claims.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/00-monitoring-config.yaml --ignore-not-found
	@$(OC) delete -f $(PLATFORM_DIR)/_generated/ols-config.yaml --ignore-not-found --timeout=30s 2>/dev/null || \
		($(OC) patch olsconfig cluster --type=merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true)
	@$(OC) delete configmap alerts-adapter-config -n $(OLS_NS) --ignore-not-found
	@if [ -n "$$($(OC) get crd agents.agentic.openshift.io --ignore-not-found -o name)" ]; then \
		$(OC) delete agent.agentic.openshift.io myreadings --ignore-not-found; \
	fi
	@if [ -n "$$($(OC) get crd llmproviders.agentic.openshift.io --ignore-not-found -o name)" ]; then \
		$(OC) delete llmprovider.agentic.openshift.io myreadings-agentic --ignore-not-found; \
	fi
	@$(OC) delete -f $(AGENTIC_READER_RBAC) --ignore-not-found
	@$(OC) delete -f $(INCIDENT_MCP_BASE_URL)/03_mcp_service.yaml --ignore-not-found 2>/dev/null || true
	@$(OC) delete -f $(INCIDENT_MCP_BASE_URL)/02_deployment.yaml --ignore-not-found 2>/dev/null || true
	@$(OC) delete -f $(INCIDENT_MCP_BASE_URL)/01_service_account.yaml --ignore-not-found 2>/dev/null || true
	@echo "Platform stack removed."

destroy-all: destroy-app destroy-infra destroy-platform delete-operators ## Full cleanup: app + infra + platform + operators
