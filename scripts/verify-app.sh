#!/usr/bin/env bash
set -euo pipefail

: "${KC_HOST:?Keycloak route is not available}"
: "${APP_HOST:?MyReadings route is not available}"
: "${KC_REALM:?Set the Keycloak realm}"
: "${KC_CLIENT:?Set the Keycloak client}"
: "${KC_USERNAME:?Set the demo username}"
: "${KC_PASSWORD:?Set the demo password}"

curl_flags=(--silent --show-error --fail --max-time 30)
if [[ "${VERIFY_INSECURE:-false}" == true ]]; then
    curl_flags+=(--insecure)
fi

token_response=$(printf '%s' "$KC_PASSWORD" | curl "${curl_flags[@]}" \
    --data-urlencode grant_type=password \
    --data-urlencode "client_id=$KC_CLIENT" \
    --data-urlencode "username=$KC_USERNAME" \
    --data-urlencode password@- \
    "${KC_HOST}/realms/${KC_REALM}/protocol/openid-connect/token")
token=$(printf '%s' "$token_response" | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')

status=$(printf 'Authorization: Bearer %s\n' "$token" | curl "${curl_flags[@]}" --output /dev/null --write-out "%{http_code}" \
    --header @- \
    "${APP_HOST}/api/v1/books?page=0&size=1")
if [[ "$status" != 200 ]]; then
    echo "Catalog returned HTTP $status." >&2
    exit 1
fi
echo "Demo login and authenticated catalog request succeeded."
