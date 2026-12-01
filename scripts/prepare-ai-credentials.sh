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
            "$oc_cli" apply --server-side --field-manager="ocp-o11y-demo-$section" -f -
        return
    fi

    if [[ -z $("$oc_cli" get secret "$secret" -n "$namespace" -o "jsonpath={.data.$key}") ]]; then
        echo "Set the token for $section or provide Secret $namespace/$secret with key $key." >&2
        return 1
    fi
}

prepare_credentials lightspeed apitoken "${LLM_API_TOKEN:-}"
prepare_credentials agentic OPENAI_API_KEY "${AGENTIC_API_TOKEN:-}"
