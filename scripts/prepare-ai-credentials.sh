#!/usr/bin/env bash
set -euo pipefail

oc_cli=${OC:-oc}
yq_cli=${YQ:-yq}
namespace=openshift-lightspeed
values=$("$yq_cli" eval-all '. as $file ireduce ({}; . * ($file // {}))' "$@")

prepare_credentials() {
    local section=$1 key=$2 token=$3 secret
    if [[ $(SECTION="$section" "$yq_cli" '.[strenv(SECTION)].enabled' <<<"$values") != true ]]; then
        return
    fi
    secret=$(SECTION="$section" "$yq_cli" -er '.[strenv(SECTION)].credentialsSecret | select(length > 0)' <<<"$values")
    if [[ -n "$token" ]]; then
        printf '%s' "$token" |
            "$oc_cli" create secret generic "$secret" -n "$namespace" \
                --from-file="$key=/dev/stdin" --dry-run=client -o yaml |
            "$yq_cli" '.metadata.labels."app.kubernetes.io/managed-by" = "ocp-o11y-demo"' |
            "$oc_cli" apply --server-side --field-manager="ocp-o11y-demo-$section" -f - >&2
        return
    fi

    local credential
    credential=$("$oc_cli" get secret "$secret" -n "$namespace" --ignore-not-found -o "jsonpath={.data.$key}")
    if [[ -z "$credential" ]]; then
        echo "Skipping $section: no token or Secret $namespace/$secret with key $key." >&2
        values=$(SECTION="$section" "$yq_cli" '.[strenv(SECTION)].enabled = false' <<<"$values")
    fi
}

prepare_credentials lightspeed apitoken "${LLM_API_TOKEN:-}"
if [[ $("$yq_cli" '.lightspeed.enabled' <<<"$values") != true ]]; then
    values=$("$yq_cli" '.agentic.enabled = false' <<<"$values")
fi
prepare_credentials agentic OPENAI_API_KEY "${AGENTIC_API_TOKEN:-}"

# Only enabled flags go to Helm; credentials and command output stay out of values.
"$yq_cli" '{"lightspeed": {"enabled": .lightspeed.enabled}, "agentic": {"enabled": .agentic.enabled}}' <<<"$values"
