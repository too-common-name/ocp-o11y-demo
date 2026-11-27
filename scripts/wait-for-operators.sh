#!/bin/bash
set -e

PLATFORM_SUBS=("cluster-observability-operator:openshift-cluster-observability-operator" "loki-operator:openshift-operators-redhat" "opentelemetry-product:openshift-opentelemetry-operator" "tempo-operator:openshift-tracing" "lightspeed-operator:openshift-lightspeed")

TIMEOUT_SECONDS=300

echo "⏳ Checking Operator installation status..."

for entry in "${PLATFORM_SUBS[@]}"; do
    sub="${entry%%:*}"
    ns="${entry##*:}"

    echo "   👉 Verifying $sub in $ns..."

    start_time=$(date +%s)
    while true; do
        current_time=$(date +%s)
        elapsed=$((current_time - start_time))

        if [[ $elapsed -gt $TIMEOUT_SECONDS ]]; then
            echo "      ❌ Timeout waiting for Subscription '$sub' in '$ns' after ${TIMEOUT_SECONDS}s"
            exit 1
        fi

        CSV_NAME=$(oc get sub "$sub" -n "$ns" -o jsonpath='{.status.currentCSV}' 2>/dev/null)

        if [[ -z "$CSV_NAME" ]]; then
            echo "      - Waiting for OLM to resolve $sub..."
            sleep 5
            continue
        fi

        PHASE=$(oc get csv "$CSV_NAME" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo "NotFound")

        if [[ "$PHASE" == "Succeeded" ]]; then
            echo "      ✅ $CSV_NAME is Succeeded."
            break
        else
            echo "      - $CSV_NAME status is '$PHASE'..."
            sleep 5
        fi
    done
done

echo "All platform operators are ready."
