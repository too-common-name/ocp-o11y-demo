#!/usr/bin/env bash
set -euo pipefail

oc_cli=${OC:-oc}
yq_cli=${YQ:-yq}

console=$("$oc_cli" get consoles.operator.openshift.io cluster --ignore-not-found -o json)
[[ -n "$console" ]] || exit 0
configured=$("$yq_cli" -o=json -I=0 '.spec.plugins // []' <<<"$console")
[[ "$configured" != '[]' ]] || exit 0

backends=$("$oc_cli" get consoleplugins.console.openshift.io \
    -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}')

# COO registers these names for the UIPlugins installed by the platform chart.
remaining=$configured
for plugin in console-dashboards-plugin distributed-tracing-console-plugin logging-view-plugin \
    monitoring-console-plugin troubleshooting-panel-console-plugin; do
    if ! grep -Fxq -- "$plugin" <<<"$backends"; then
        remaining=$(DEMO_PLUGIN="$plugin" "$yq_cli" -o=json -I=0 \
            'map(select(. != strenv(DEMO_PLUGIN)))' <<<"$remaining")
    fi
done
[[ "$configured" != "$remaining" ]] || exit 0

# Check the original list atomically so concurrent console edits are preserved.
patch=$(CONFIGURED="$configured" REMAINING="$remaining" "$yq_cli" -n -o=json -I=0 '[
    {"op": "test", "path": "/spec/plugins", "value": env(CONFIGURED)},
    {"op": "replace", "path": "/spec/plugins", "value": env(REMAINING)}
]')
"$oc_cli" patch consoles.operator.openshift.io cluster --type=json --patch "$patch"
