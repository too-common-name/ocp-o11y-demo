#!/usr/bin/env bash
set -euo pipefail

oc_cli=${OC:-oc}
yq_cli=${YQ:-yq}

prepare_secret() {
    local namespace=$1 claim=$2 secret=$3 bucket_key=$4
    local bucket host port endpoint access_key secret_key

    "$oc_cli" -n "$namespace" wait --for=jsonpath='{.status.phase}'=Bound "obc/$claim" --timeout=5m
    bucket=$("$oc_cli" -n "$namespace" get configmap "$claim" -o jsonpath='{.data.BUCKET_NAME}')
    host=$("$oc_cli" -n "$namespace" get configmap "$claim" -o jsonpath='{.data.BUCKET_HOST}')
    port=$("$oc_cli" -n "$namespace" get configmap "$claim" -o jsonpath='{.data.BUCKET_PORT}')
    access_key=$("$oc_cli" -n "$namespace" get secret "$claim" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}')
    secret_key=$("$oc_cli" -n "$namespace" get secret "$claim" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}')
    if [[ -z "$bucket" || -z "$host" || -z "$port" || -z "$access_key" || -z "$secret_key" ]]; then
        echo "Incomplete storage configuration for $namespace/$claim" >&2
        return 1
    fi

    endpoint="https://$host"
    if [[ "$port" != 443 ]]; then
        endpoint+=":$port"
    fi

    SECRET_NAME="$secret" NAMESPACE="$namespace" BUCKET_KEY="$bucket_key" \
        BUCKET="$bucket" ENDPOINT="$endpoint" ACCESS_KEY="$access_key" SECRET_KEY="$secret_key" \
        "$yq_cli" -n '
          .apiVersion = "v1" |
          .kind = "Secret" |
          .metadata.name = strenv(SECRET_NAME) |
          .metadata.namespace = strenv(NAMESPACE) |
          .metadata.labels."app.kubernetes.io/managed-by" = "ocp-o11y-demo" |
          .metadata.labels."app.kubernetes.io/component" = "object-storage" |
          .type = "Opaque" |
          .data[strenv(BUCKET_KEY)] = (strenv(BUCKET) | @base64) |
          .data.endpoint = (strenv(ENDPOINT) | @base64) |
          .data.access_key_id = strenv(ACCESS_KEY) |
          .data.access_key_secret = strenv(SECRET_KEY)
        ' | "$oc_cli" apply -f -
}

claims_manifest=$1
shift
values=$("$yq_cli" eval-all '. as $file ireduce ({}; . * $file)' "$@")
mode=$("$yq_cli" -er '.storage.mode' <<<"$values")
block_class=$("$yq_cli" -er '.loki.storageClassName | select(length > 0)' <<<"$values")
loki_secret=$("$yq_cli" -er '.loki.storageSecret | select(length > 0)' <<<"$values")
tempo_secret=$("$yq_cli" -er '.tempo.storageSecret | select(length > 0)' <<<"$values")

case "$mode" in
    obc|external) ;;
    *) echo "storage.mode must be obc or external." >&2; exit 1 ;;
esac

"$oc_cli" get storageclass "$block_class" -o name
if [[ "$mode" == obc ]]; then
    bucket_class=$("$yq_cli" -er '.storage.bucketClaimStorageClassName | select(length > 0)' <<<"$values")
    "$oc_cli" get storageclass "$bucket_class" -o name
    OBC_STORAGE_CLASS="$bucket_class" "$yq_cli" '.spec.storageClassName = strenv(OBC_STORAGE_CLASS)' "$claims_manifest" |
        "$oc_cli" apply -f -
    prepare_secret openshift-logging loki-demo-bucket "$loki_secret" bucketnames
    prepare_secret openshift-tracing tempostack-demo-bucket "$tempo_secret" bucket
fi

"$oc_cli" get secret "$loki_secret" -n openshift-logging -o name
"$oc_cli" get secret "$tempo_secret" -n openshift-tracing -o name
