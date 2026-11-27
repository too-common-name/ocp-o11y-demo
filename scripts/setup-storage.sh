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

prepare_secret openshift-logging loki-demo-bucket "${1:?Loki secret name required}" bucketnames
prepare_secret openshift-tracing tempostack-demo-bucket "${2:?Tempo secret name required}" bucket
