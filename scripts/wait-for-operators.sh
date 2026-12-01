#!/usr/bin/env bash
set -euo pipefail

oc_cli=${OC:-oc}

while read -r namespace subscription; do
    [[ -n "$subscription" ]] || continue
    echo "Waiting for $namespace/$subscription..."
    deadline=$((SECONDS + 300))

    while (( SECONDS < deadline )); do
        csv=$("$oc_cli" get subscription "$subscription" -n "$namespace" -o jsonpath='{.status.installedCSV}')
        if [[ -n "$csv" ]]; then
            phase=$("$oc_cli" get csv "$csv" -n "$namespace" --ignore-not-found -o jsonpath='{.status.phase}')
            if [[ "$phase" == Succeeded ]]; then
                echo "$namespace/$csv is ready."
                break
            fi
        fi
        sleep 5
    done

    if [[ ${phase:-} != Succeeded ]]; then
        echo "Timed out waiting for $namespace/$subscription" >&2
        exit 1
    fi
    unset phase
done
