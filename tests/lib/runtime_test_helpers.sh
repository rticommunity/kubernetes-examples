#!/usr/bin/env bash

runtime_kubectl() {
    local kubectl_bin="${KUBECTL:-kubectl}"

    if [[ -n "${KUBECTL_CONTEXT:-}" ]]; then
        command "$kubectl_bin" --context "$KUBECTL_CONTEXT" "$@"
    else
        command "$kubectl_bin" "$@"
    fi
}

render_manifest() {
    local source_manifest="$1"
    local destination_manifest="$2"
    local node_port="${3:-}"

    if [[ -z "${RTI_TEST_NAMESPACE:-}" ]]; then
        echo "RTI_TEST_NAMESPACE is required" >&2
        return 1
    fi
    if [[ ! -f "$source_manifest" ]]; then
        echo "Manifest not found: $source_manifest" >&2
        return 1
    fi
    if ! grep -Eq '^[[:space:]]*namespace:[[:space:]]*rti-examples[[:space:]]*$' "$source_manifest"; then
        echo "Manifest has no rti-examples namespace to replace: $source_manifest" >&2
        return 1
    fi

    mkdir -p "$(dirname "$destination_manifest")" || return 1
    local rendered_manifest
    rendered_manifest=$(mktemp "$destination_manifest.tmp.XXXXXX") || return 1
    if ! sed "s/^\([[:space:]]*namespace:\)[[:space:]]*rti-examples[[:space:]]*$/\1 $RTI_TEST_NAMESPACE/" \
        "$source_manifest" > "$rendered_manifest"; then
        echo "Failed to render manifest: $source_manifest" >&2
        rm -f "$rendered_manifest"
        return 1
    fi
    if cmp -s "$source_manifest" "$rendered_manifest"; then
        echo "Manifest namespace substitution was a no-op: $source_manifest" >&2
        rm -f "$rendered_manifest"
        return 1
    fi

    if [[ -n "$node_port" ]]; then
        if ! sed -i.bak "/^[[:space:]]*port: 7400$/a\\
      nodePort: $node_port" "$rendered_manifest"; then
            echo "Failed to inject nodePort into manifest: $source_manifest" >&2
            rm -f "$rendered_manifest.bak" "$rendered_manifest"
            return 1
        fi
        rm -f "$rendered_manifest.bak"
    fi
    if ! mv "$rendered_manifest" "$destination_manifest"; then
        echo "Failed to write rendered manifest: $destination_manifest" >&2
        rm -f "$rendered_manifest"
        return 1
    fi
}

render_external_participant() {
    local source_xml="$1"
    local destination_xml="$2"
    local address="$3"
    local port="$4"

    if [[ ! -f "$source_xml" ]]; then
        echo "Participant XML not found: $source_xml" >&2
        return 1
    fi
    if [[ -z "$address" ]]; then
        echo "External participant address is required" >&2
        return 1
    fi
    if [[ -z "$port" ]]; then
        echo "External participant port is required" >&2
        return 1
    fi
    if ! grep -Eq 'udpv4_wan://[^<:]+:[0-9]+' "$source_xml"; then
        echo "Participant XML has no WAN peer to replace: $source_xml" >&2
        return 1
    fi

    mkdir -p "$(dirname "$destination_xml")" || return 1
    local rendered_xml
    rendered_xml=$(mktemp "$destination_xml.tmp.XXXXXX") || return 1
    if ! sed -E "s#udpv4_wan://[^<:]+:[0-9]+#udpv4_wan://$address:$port#" \
        "$source_xml" > "$rendered_xml"; then
        echo "Failed to render participant XML: $source_xml" >&2
        rm -f "$rendered_xml"
        return 1
    fi
    if cmp -s "$source_xml" "$rendered_xml"; then
        echo "Participant XML substitution was a no-op: $source_xml" >&2
        rm -f "$rendered_xml"
        return 1
    fi
    if ! mv "$rendered_xml" "$destination_xml"; then
        echo "Failed to write rendered participant XML: $destination_xml" >&2
        rm -f "$rendered_xml"
        return 1
    fi
}

subscriber_log_has_data() {
    printf '%s\n' "$1" | grep -Eq '(Received sample|samples received|Samples received|Latency:|issue received)'
}

require_runtime_prerequisites() {
    local missing=0

    if [[ -z "${RTI_TEST_NAMESPACE:-}" ]]; then
        echo "RTI_TEST_NAMESPACE is required" >&2
        missing=1
    fi
    if [[ -z "${RTI_TEST_RESULTS_DIR:-}" ]]; then
        echo "RTI_TEST_RESULTS_DIR is required" >&2
        missing=1
    fi
    if [[ -z "${RTI_TEST_RENDER_DIR:-}" ]]; then
        echo "RTI_TEST_RENDER_DIR is required" >&2
        missing=1
    fi
    if [[ -z "${RTI_LICENSE_FILE:-}" || ! -f "${RTI_LICENSE_FILE:-}" ]]; then
        echo "RTI_LICENSE_FILE must point to an existing file" >&2
        missing=1
    fi
    if ! command -v "${KUBECTL:-kubectl}" >/dev/null 2>&1; then
        echo "kubectl is required" >&2
        missing=1
    fi

    [[ "$missing" -eq 0 ]]
}

collect_diagnostics() {
    local case_name="$1"
    local diagnostics_dir="$RTI_TEST_RESULTS_DIR/$case_name"
    local pod
    local pods

    mkdir -p "$diagnostics_dir" || return 1
    runtime_kubectl get pods -n "$RTI_TEST_NAMESPACE" -o wide > "$diagnostics_dir/pods.txt" 2>&1 || true
    runtime_kubectl get services -n "$RTI_TEST_NAMESPACE" > "$diagnostics_dir/services.txt" 2>&1 || true
    runtime_kubectl get service rti-routingservice -n "$RTI_TEST_NAMESPACE" -o yaml \
        > "$diagnostics_dir/rti-routingservice.yaml" 2>&1 || true
    runtime_kubectl get endpoints -n "$RTI_TEST_NAMESPACE" > "$diagnostics_dir/endpoints.txt" 2>&1 || true
    runtime_kubectl get events -n "$RTI_TEST_NAMESPACE" --sort-by=.lastTimestamp > "$diagnostics_dir/events.txt" 2>&1 || true

    pods=$(runtime_kubectl get pods -n "$RTI_TEST_NAMESPACE" --no-headers \
        -o custom-columns=":metadata.name" 2>/dev/null) || pods=""
    for pod in $pods; do
        runtime_kubectl logs "$pod" -n "$RTI_TEST_NAMESPACE" --all-containers=true \
            > "$diagnostics_dir/$pod.log" 2>&1 || true
    done
}

require_log_match() {
    local pod="$1"
    local container="$2"
    local pattern="$3"
    local timeout_seconds="${4:-0}"
    local logs
    local case_name="${RTI_TEST_CASE:-runtime-log-match}"
    local deadline

    deadline=$(( $(date +%s) + timeout_seconds ))

    while true; do
        if logs=$(runtime_kubectl logs "$pod" -n "$RTI_TEST_NAMESPACE" -c "$container" --tail=200 2>&1) &&
            printf '%s\n' "$logs" | grep -Eq "$pattern"; then
            return 0
        fi

        if [[ "$timeout_seconds" -eq 0 || "$(date +%s)" -ge "$deadline" ]]; then
            echo "Log match not found for $pod/$container: $pattern" >&2
            collect_diagnostics "$case_name"
            return 1
        fi
        sleep 5
    done
}
