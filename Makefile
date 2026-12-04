# ====================================================================================
#  OBSERVABILITY DEMO AUTOMATION
# ====================================================================================

OC     := oc
YQ     := yq
HELM   := helm
PODMAN := podman

# --- Directories ---
OPERATORS_CHART := charts/observability-operators
OPERATORS_RELEASE := observability-operators
OPERATORS_NS := openshift-operators
PLATFORM_BOOTSTRAP_DIR := bootstrap/platform
PLATFORM_CHART := charts/observability-platform
PLATFORM_RELEASE := observability-platform
PLATFORM_NS := openshift-cluster-observability-operator
MYREADINGS_BOOTSTRAP_DIR := bootstrap/myreadings
INFRA_CHART   := charts/myreadings-infra
INFRA_RELEASE := myreadings-infra
SCRIPTS_DIR   := scripts

# --- Optional AI configuration ---
AI_VALUES := values/platform-ai.yaml
AI_VALUES_FILE = $(if $(wildcard $(AI_VALUES)),"$(AI_VALUES)")
export LLM_API_TOKEN AGENTIC_API_TOKEN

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

# --- Platform Helm values ---
PLATFORM_VALUES := values/platform-obc.yaml
PLATFORM_CONFIG_FILES = "$(PLATFORM_CHART)/values.yaml" "$(PLATFORM_VALUES)" $(AI_VALUES_FILE)
PLATFORM_HELM_OPTIONS = -n $(PLATFORM_NS) -f "$(PLATFORM_VALUES)" $(if $(AI_VALUES_FILE),-f $(AI_VALUES_FILE))

# --- Demo login ---
KC_USERNAME ?= testuser
KC_PASSWORD ?= testuser
export KC_USERNAME KC_PASSWORD

.PHONY: help check-tools \
	deploy-operators \
	deploy-platform deploy-infra deploy-app deploy-all verify \
	stress break fix \
	destroy-app destroy-infra destroy-platform destroy-operators destroy-all

help: ## Show this help message
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-25s\033[0m %s\n", $$1, $$2}'

check-tools: ## Check the OpenShift, Helm and YAML tools
	@set -e; \
	for tool in $(OC) $(HELM) $(YQ); do \
		command -v "$$tool" >/dev/null || { echo "Error: $$tool not found" >&2; exit 1; }; \
	done; \
	server=$$($(OC) whoami --show-server); \
	printf 'Cluster: %s\n' "$$server"

# ====================================================================================
#  LAYER 0 -- OPERATORS
# ====================================================================================

deploy-operators: check-tools ## Install the platform operators through OLM
	@$(HELM) template $(OPERATORS_RELEASE) $(OPERATORS_CHART) $(OPERATORS_HELM_ARGS) >/dev/null
	@$(OC) apply -f bootstrap/operators/namespaces.yaml
	@$(HELM) upgrade --install $(OPERATORS_RELEASE) $(OPERATORS_CHART) -n $(OPERATORS_NS) $(OPERATORS_HELM_ARGS)
	@set -e; \
	manifest=$$($(HELM) get manifest $(OPERATORS_RELEASE) -n $(OPERATORS_NS)); \
	printf '%s\n' "$$manifest" | $(YQ) -N -r \
		'select(.kind == "Subscription") | [.metadata.namespace, .metadata.name] | @tsv' | \
		OC="$(OC)" ./$(SCRIPTS_DIR)/wait-for-operators.sh

# OLM trims the package.namespace label to a valid Kubernetes label key.
destroy-operators: check-tools ## Remove the demo's OLM subscriptions and installed operators
	@set -e; \
	releases=$$($(HELM) list -n $(OPERATORS_NS) --all --filter '^$(OPERATORS_RELEASE)$$' -q); \
	[ -n "$$releases" ] || exit 0; \
	manifest=$$($(HELM) get manifest $(OPERATORS_RELEASE) -n $(OPERATORS_NS)); \
	subscriptions=$$(printf '%s\n' "$$manifest" | $(YQ) -N -r 'select(.kind == "Subscription") | [.metadata.namespace, .metadata.name, .spec.name] | @tsv'); \
	printf '%s\n' "$$subscriptions" | while read -r namespace name package; do \
		[ -n "$$name" ] || continue; \
		$(OC) delete subscription "$$name" -n "$$namespace" --ignore-not-found --timeout=5m; \
		operator_label=$$(printf '%s' "$$package.$$namespace" | cut -c1-63 | sed 's/[-_.]*$$//'); \
		$(OC) delete csv -n "$$namespace" -l "operators.coreos.com/$$operator_label" --ignore-not-found --timeout=5m; \
	done; \
	$(HELM) uninstall $(OPERATORS_RELEASE) -n $(OPERATORS_NS) --ignore-not-found --wait --timeout 5m

# ====================================================================================
#  LAYER 1 -- PLATFORM (cluster-wide observability + OLS)
# ====================================================================================

deploy-platform: check-tools ## Deploy Loki, Tempo and the OpenShift observability UI via Helm
	@$(OC) wait --for=condition=Established --timeout=120s \
		crd/lokistacks.loki.grafana.com crd/tempostacks.tempo.grafana.com \
		crd/uiplugins.observability.openshift.io crd/persesglobaldatasources.perses.dev
	@set -e; \
	ai_values=$$(OC="$(OC)" YQ="$(YQ)" ./$(SCRIPTS_DIR)/prepare-ai-credentials.sh $(PLATFORM_CONFIG_FILES)); \
	printf '%s\n' "$$ai_values" | $(HELM) upgrade --install $(PLATFORM_RELEASE) $(PLATFORM_CHART) $(PLATFORM_HELM_OPTIONS) -f - --dry-run=server >/dev/null; \
	OC="$(OC)" YQ="$(YQ)" ./$(SCRIPTS_DIR)/setup-storage.sh \
		"$(PLATFORM_BOOTSTRAP_DIR)/object-bucket-claims.yaml" $(PLATFORM_CONFIG_FILES); \
	printf '%s\n' "$$ai_values" | $(HELM) upgrade --install $(PLATFORM_RELEASE) $(PLATFORM_CHART) $(PLATFORM_HELM_OPTIONS) -f - --wait --timeout 10m
	@$(OC) wait --for=condition=Ready lokistack/logging-loki -n openshift-logging --timeout=10m
	@$(OC) wait --for=condition=Ready tempostack/platform -n openshift-tracing --timeout=10m
	@set -e; \
	for i in $$(seq 1 30); do \
		if $(OC) get deployment korrel8r -n $(PLATFORM_NS) --ignore-not-found -o name | grep -q .; then break; fi; \
		if [ "$$i" -eq 30 ]; then echo "Timed out waiting for Korrel8r" >&2; exit 1; fi; \
		sleep 10; \
	done
	@KORREL8R_RULES_CHECKSUM="$$($(YQ) -r '.data."demo-rules.yaml"' $(PLATFORM_CHART)/files/korrel8r-rules.yaml | sha256sum | cut -d ' ' -f1)" \
		$(YQ) '.spec.template.metadata.annotations."ocp-o11y-demo/korrel8r-rules-checksum" = strenv(KORREL8R_RULES_CHECKSUM)' \
		$(PLATFORM_BOOTSTRAP_DIR)/korrel8r-deployment-patch.yaml | \
		$(OC) apply --server-side --field-manager=korrel8r-otel-customization --force-conflicts -f -
	@$(OC) rollout status deployment/korrel8r -n $(PLATFORM_NS) --timeout=5m
	@echo "Platform deployed."

# ====================================================================================
#  LAYER 2a -- APP INFRASTRUCTURE (Postgres, RabbitMQ, Keycloak)
# ====================================================================================

# Create each generated Secret once to keep the password stable on reruns.
define create-demo-secret
	@set -e; \
	existing=$$($(OC) get secret "$(1)" -n "$(APP_NS)" --ignore-not-found -o name); \
	if [ -z "$$existing" ]; then \
		$(OC) process --local -f "$(MYREADINGS_BOOTSTRAP_DIR)/$(2)/credentials.yaml" $(3) | \
			$(OC) create -n "$(APP_NS)" -f -; \
	fi
endef

deploy-infra: check-tools ## Install the standalone backing services via Helm
	@$(OC) apply -f $(MYREADINGS_BOOTSTRAP_DIR)/namespace.yaml
	$(call create-demo-secret,myreadings-db-admin,postgres,-p SECRET_NAME=myreadings-db-admin -p DB_USER=postgres)
	$(call create-demo-secret,myreadings-db-pguser-myreadings-user,postgres,-p SECRET_NAME=myreadings-db-pguser-myreadings-user -p DB_USER=myreadings-user)
	$(call create-demo-secret,myreadings-db-pguser-keycloak-user,postgres,-p SECRET_NAME=myreadings-db-pguser-keycloak-user -p DB_USER=keycloak-user)
	$(call create-demo-secret,myreadings-keycloak-initial-admin,keycloak)
	$(call create-demo-secret,myreadings-rabbitmq-default-user,rabbitmq)
	@set -e; \
	: "$${KC_USERNAME:?Set the demo username}" "$${KC_PASSWORD:?Set the demo password}"; \
	credentials=$$(printf '%s' "$$KC_PASSWORD" | $(OC) create secret generic myreadings-demo-login -n $(APP_NS) \
		--from-literal="username=$$KC_USERNAME" --from-file=password=/dev/stdin --dry-run=client -o yaml); \
	printf '%s\n' "$$credentials" | $(OC) apply --server-side -f -
	@set -e; \
	apps_domain=$$($(OC) get ingresses.config/cluster -o jsonpath='{.spec.domain}'); \
	test -n "$$apps_domain"; \
	ai_values=$$(OC="$(OC)" YQ="$(YQ)" ./$(SCRIPTS_DIR)/prepare-ai-credentials.sh $(PLATFORM_CONFIG_FILES)); \
	agentic_enabled=$$(printf '%s\n' "$$ai_values" | $(YQ) '.agentic.enabled'); \
	$(HELM) upgrade --install $(INFRA_RELEASE) $(INFRA_CHART) -n $(APP_NS) --reset-then-reuse-values --wait --timeout 10m \
		--set-string keycloak.setup.frontendURL="https://myreadings-ui-$(APP_NS).$$apps_domain" \
		--set "observability.agenticRouting=$$agentic_enabled" $(INFRA_HELM_ARGS)

# ====================================================================================
#  LAYER 2b -- APP DEPLOYMENT (Helm from GitHub)
# ====================================================================================

$(HELM_CHART_DIR):
	@git clone --depth 1 -b $(HELM_REF) $(HELM_REPO) $(HELM_CHART_DIR)

deploy-app: check-tools $(HELM_CHART_DIR) ## Deploy microservices via Helm (chart from GitHub)
	@set -e; \
	keycloak_host=$$($(OC) get route myreadings-keycloak -n $(APP_NS) -o jsonpath='{.spec.host}'); \
	: "$${keycloak_host:?Keycloak route has no hostname}"; \
	$(HELM) upgrade --install $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --wait --timeout 5m \
		--set alerts.enabled=false --set-string keycloak.tokenIssuer="https://$$keycloak_host/realms/$(KC_REALM)"
	@echo "App deployed: $$($(OC) get route myreadings-ui -n $(APP_NS) -o jsonpath='https://{.spec.host}')"

verify: ## Verify demo login and the authenticated catalog endpoint
	@KC_HOST="$(KC_HOST)" APP_HOST="$(APP_HOST)" KC_REALM="$(KC_REALM)" KC_CLIENT="$(KC_CLIENT)" \
		./$(SCRIPTS_DIR)/verify-app.sh

deploy-all: ## Full install from scratch
	@$(MAKE) deploy-operators
	@$(MAKE) deploy-platform
	@$(MAKE) deploy-infra
	@$(MAKE) deploy-app

# ====================================================================================
#  DEMO SCENARIOS
# ====================================================================================

break: check-tools $(HELM_CHART_DIR) ## Inject N+1 and constrain resources
	@$(HELM) upgrade $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --reset-then-reuse-values \
		-f values/myreadings-break.yaml
	@$(OC) rollout status deployment/catalog-service -n $(APP_NS) --timeout=120s
	@$(OC) rollout status deployment/readinglist-service -n $(APP_NS) --timeout=120s

fix: check-tools $(HELM_CHART_DIR) ## Restore healthy MyReadings settings
	@$(HELM) upgrade $(HELM_RELEASE) $(HELM_CHART_DIR) -n $(APP_NS) --reset-then-reuse-values \
		-f values/myreadings-fix.yaml
	@$(OC) rollout status deployment/catalog-service -n $(APP_NS) --timeout=120s
	@$(OC) rollout status deployment/readinglist-service -n $(APP_NS) --timeout=120s
	@echo "All restored."

stress: ## Run Locust load test via Podman
	@command -v $(PODMAN) >/dev/null || { echo "Error: $(PODMAN) not found" >&2; exit 1; }
	@set -e; \
	: "$${KC_USERNAME:?Set the demo username}" "$${KC_PASSWORD:?Set the demo password}"; \
	keycloak_host="$(KC_HOST)"; app_host="$(APP_HOST)"; \
	: "$${keycloak_host:?Keycloak route is not available}" "$${app_host:?MyReadings route is not available}"; \
	$(PODMAN) rm -f myreadings-locust 2>/dev/null || true; \
	$(PODMAN) run -d --name myreadings-locust --network host -v ./stress:/stress:Z \
		-e KC_TOKEN_URL="$$keycloak_host/realms/$(KC_REALM)/protocol/openid-connect/token" \
		-e KC_CLIENT_ID="$(KC_CLIENT)" -e KC_USERNAME -e KC_PASSWORD \
		docker.io/locustio/locust -f /stress/locustfile.py --host "$$app_host"
	@echo "Locust running → http://localhost:8089"
	@echo "Stop: podman stop myreadings-locust"

# ====================================================================================
#  TEARDOWN
# ====================================================================================

destroy-app: check-tools ## Uninstall the microservices release
	@$(HELM) uninstall $(HELM_RELEASE) -n $(APP_NS) --ignore-not-found --wait --timeout 5m

destroy-infra: destroy-app ## Delete MyReadings infrastructure, namespace, PVCs and credentials
	@$(HELM) uninstall $(INFRA_RELEASE) -n $(APP_NS) --ignore-not-found --wait --timeout 5m
	@$(OC) delete namespace $(APP_NS) --ignore-not-found --timeout=5m

# The cleanup can run after the operator CRD has already been removed.
define require-stack-removed
	@set -e; \
	crd=$$($(OC) get crd $(1) --ignore-not-found -o name); \
	if [ -n "$$crd" ]; then \
		stack=$$($(OC) get $(1) $(2) -n $(3) --ignore-not-found -o name); \
		if [ -n "$$stack" ]; then \
			echo "$$stack still exists. Leaving its storage in place." >&2; \
			exit 1; \
		fi; \
	fi
endef

destroy-platform: check-tools ## Uninstall the platform release and demo integrations
	@$(HELM) uninstall $(PLATFORM_RELEASE) -n $(PLATFORM_NS) --ignore-not-found --wait --timeout 10m
	$(call require-stack-removed,lokistacks.loki.grafana.com,logging-loki,openshift-logging)
	$(call require-stack-removed,tempostacks.tempo.grafana.com,platform,openshift-tracing)
	$(call require-stack-removed,perses.perses.dev,perses,$(PLATFORM_NS))
	@$(OC) delete pvc -n openshift-logging --timeout=5m \
		-l app.kubernetes.io/managed-by=lokistack-controller,app.kubernetes.io/instance=logging-loki
	@$(OC) delete pvc -n openshift-tracing --timeout=5m \
		-l app.kubernetes.io/managed-by=tempo-operator,app.kubernetes.io/instance=platform
	@$(OC) delete pvc -n $(PLATFORM_NS) --timeout=5m \
		-l app.kubernetes.io/managed-by=perses-operator,app.kubernetes.io/instance=perses
	@set -e; \
	obc_crd=$$($(OC) get crd objectbucketclaims.objectbucket.io --ignore-not-found -o name); \
	for namespace in openshift-logging openshift-tracing; do \
		if [ -n "$$obc_crd" ]; then \
			$(OC) delete obc -n "$$namespace" --timeout=5m \
				-l app.kubernetes.io/managed-by=ocp-o11y-demo,app.kubernetes.io/component=object-storage; \
		fi; \
		$(OC) delete secret -n "$$namespace" --ignore-not-found \
			-l app.kubernetes.io/managed-by=ocp-o11y-demo,app.kubernetes.io/component=object-storage; \
	done
	@$(OC) delete secret -n openshift-lightspeed -l app.kubernetes.io/managed-by=ocp-o11y-demo --ignore-not-found
	@set -e; \
	service=$$($(OC) get service cluster-health-mcp-server -n $(PLATFORM_NS) --ignore-not-found -o name); \
	if [ -z "$$service" ]; then \
		$(OC) delete secret cluster-health-analyzer-mcp-tls -n $(PLATFORM_NS) --ignore-not-found; \
	fi
	@OC="$(OC)" YQ="$(YQ)" ./$(SCRIPTS_DIR)/cleanup-console-plugins.sh
	@echo "Platform stack removed."

destroy-all: destroy-infra ## Remove MyReadings and its data, then the platform and operators
	@$(MAKE) destroy-platform
	@$(MAKE) destroy-operators
