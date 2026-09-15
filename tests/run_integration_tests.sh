#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/lib/runtime_test_helpers.sh"

export RTI_TEST_NAMESPACE="rti-test-${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-0}"
export RTI_TEST_RESULTS_DIR="${RTI_TEST_RESULTS_DIR:-$REPO_ROOT/tests/results/$RTI_TEST_NAMESPACE}"
export RTI_TEST_RENDER_DIR="${RTI_TEST_RENDER_DIR:-$RTI_TEST_RESULTS_DIR/rendered}"

readonly WORKLOAD_TIMEOUT="300s"
namespace_created=false

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_error() {
    printf '[ERROR] %s\n' "$*" >&2
}

usage() {
    cat >&2 <<'USAGE'
Usage: ./tests/run_integration_tests.sh kind CASE...

Cases:
  pod_to_pod_unicast_disc
  pod_to_pod_multicast_disc
  intra_pod_shmem
USAGE
}

cleanup() {
    local exit_status=$?
    local cleanup_status=0

    if [[ "$namespace_created" == true ]]; then
        if ! runtime_kubectl delete namespace "$RTI_TEST_NAMESPACE" --ignore-not-found=true --timeout=60s; then
            log_error "Failed to delete test namespace: $RTI_TEST_NAMESPACE"
            cleanup_status=1
        fi
    fi
    rm -rf "$RTI_TEST_RENDER_DIR"
    if [[ "$exit_status" -ne 0 ]]; then
        exit "$exit_status"
    fi
    exit "$cleanup_status"
}
trap cleanup EXIT

manifest_declares_source_namespace_for_every_resource() {
    local manifest="$1"

    awk '
        function validate_document() {
            if (has_resource && !has_namespace) {
                exit 1
            }
        }
        /^---[[:space:]]*$/ {
            validate_document()
            has_resource = 0
            has_namespace = 0
            in_metadata = 0
            next
        }
        /^apiVersion:[[:space:]]/ {
            has_resource = 1
            next
        }
        /^metadata:[[:space:]]*$/ {
            in_metadata = 1
            next
        }
        in_metadata && /^[^[:space:]]/ {
            in_metadata = 0
        }
        in_metadata && /^[[:space:]]+namespace:[[:space:]]*rti-examples[[:space:]]*$/ {
            has_namespace = 1
        }
        END {
            validate_document()
            if (!has_resource) {
                exit 1
            }
        }
    ' "$manifest"
}

workload_references() {
    awk '
        /^---[[:space:]]*$/ {
            kind = ""
            name = ""
            in_metadata = 0
            next
        }
        /^kind:[[:space:]]*(Deployment|StatefulSet)[[:space:]]*$/ {
            kind = $2
            next
        }
        /^metadata:[[:space:]]*$/ {
            in_metadata = 1
            next
        }
        in_metadata && /^[^[:space:]]/ {
            in_metadata = 0
        }
        in_metadata && kind != "" && /^[[:space:]]+name:[[:space:]]/ {
            print tolower(kind) "/" $2
            kind = ""
            name = ""
            in_metadata = 0
        }
    ' "$@"
}

wait_for_workloads() {
    local workload

    while IFS= read -r workload; do
        [[ -n "$workload" ]] || continue
        log_info "Waiting for $workload"
        runtime_kubectl rollout status "$workload" -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT" || return 1
    done < <(workload_references "$@")
}

render_case_manifests() {
    local case_name="$1"
    local case_dir="$REPO_ROOT/$case_name"
    local render_dir="$RTI_TEST_RENDER_DIR/$case_name"
    local manifest
    local rendered_manifest

    if [[ ! -d "$case_dir" ]]; then
        log_error "Unknown runtime case: $case_name"
        return 1
    fi

    shopt -s nullglob
    local manifests=("$case_dir"/*.yaml "$case_dir"/*.yml)
    shopt -u nullglob
    if [[ "${#manifests[@]}" -eq 0 ]]; then
        log_error "No Kubernetes manifests found for $case_name"
        return 1
    fi

    mkdir -p "$render_dir"
    for manifest in "${manifests[@]}"; do
        if ! manifest_declares_source_namespace_for_every_resource "$manifest"; then
            log_error "Every resource must declare namespace rti-examples: $manifest"
            return 1
        fi

        rendered_manifest="$render_dir/$(basename "$manifest")"
        render_manifest "$manifest" "$rendered_manifest"
    done
}

apply_manifests() {
    local manifest

    for manifest in "$@"; do
        log_info "Applying $manifest"
        runtime_kubectl apply -f "$manifest" || return 1
    done
}

case_manifests() {
    local case_name="$1"

    shopt -s nullglob
    local manifests=("$RTI_TEST_RENDER_DIR/$case_name"/*.yaml "$RTI_TEST_RENDER_DIR/$case_name"/*.yml)
    shopt -u nullglob
    printf '%s\n' "${manifests[@]}"
}

apply_case_resources() {
    local case_name="$1"
    local manifest
    local cds_manifests=()
    local other_manifests=()

    while IFS= read -r manifest; do
        if [[ "$(basename "$manifest")" == *clouddiscoveryservice* ]]; then
            cds_manifests+=("$manifest")
        else
            other_manifests+=("$manifest")
        fi
    done < <(case_manifests "$case_name")

    if [[ "${#cds_manifests[@]}" -gt 0 ]]; then
        apply_manifests "${cds_manifests[@]}" || return 1
        wait_for_workloads "${cds_manifests[@]}" || return 1
    fi

    if [[ "${#other_manifests[@]}" -gt 0 ]]; then
        apply_manifests "${other_manifests[@]}" || return 1
        wait_for_workloads "${other_manifests[@]}" || return 1
    fi
}

pod_for_label() {
    local label="$1"

    runtime_kubectl get pods -n "$RTI_TEST_NAMESPACE" -l "$label" \
        -o jsonpath='{.items[0].metadata.name}'
}

require_subscriber_data_flow() {
    local label="$1"
    local container="$2"
    local deadline=$(( $(date +%s) + 60 ))
    local pod
    local logs

    while [[ "$(date +%s)" -lt "$deadline" ]]; do
        pod="$(pod_for_label "$label")"
        if [[ -n "$pod" ]] && logs="$(runtime_kubectl logs "$pod" -n "$RTI_TEST_NAMESPACE" -c "$container" --tail=200 2>&1)" \
            && subscriber_log_has_data "$logs"; then
            log_info "Verified data flow in $pod/$container"
            return 0
        fi
        sleep 5
    done

    log_error "Subscriber selected by $label did not report received data"
    return 1
}

rendered_workload_exists() {
    local case_name="$1"
    local workload="$2"
    local manifests

    shopt -s nullglob
    manifests=("$RTI_TEST_RENDER_DIR/$case_name"/*.yaml "$RTI_TEST_RENDER_DIR/$case_name"/*.yml)
    shopt -u nullglob
    [[ "${#manifests[@]}" -gt 0 ]] || return 1

    workload_references "${manifests[@]}" | grep -Fxq "$workload"
}

verify_case_data_flow() {
    local case_name="$1"

    case "$case_name" in
        pod_to_pod_unicast_disc|pod_to_pod_multicast_disc)
            require_subscriber_data_flow "app=rtiddsping-sub" "rtiddsping-sub"
            if [[ "$case_name" == "pod_to_pod_unicast_disc" ]] &&
                rendered_workload_exists "$case_name" "deployment/rtiddsping-sub-ha"; then
                require_subscriber_data_flow "app=rtiddsping-sub-ha" "rtiddsping-sub-ha"
            fi
            ;;
        intra_pod_shmem)
            require_subscriber_data_flow "app=rtiddsping" "rtiddsping-sub"
            if rendered_workload_exists "$case_name" "deployment/rtiddsping-sub"; then
                require_subscriber_data_flow "app=rtiddsping-sub" "rtiddsping-sub"
            fi
            ;;
        *)
            log_error "Unknown runtime case: $case_name"
            return 1
            ;;
    esac
}

delete_case_resources() {
    local case_name="$1"
    local render_dir="$RTI_TEST_RENDER_DIR/$case_name"

    runtime_kubectl delete -f "$render_dir" -n "$RTI_TEST_NAMESPACE" --ignore-not-found=true --timeout=60s
}

run_case() {
    local case_name="$1"

    export RTI_TEST_CASE="$case_name"
    log_info "Running $case_name"
    render_case_manifests "$case_name" || return 1
    apply_case_resources "$case_name" || return 1
    verify_case_data_flow "$case_name" || return 1
}

main() {
    local platform="${1:-}"
    local case_name
    local failed=0

    if [[ "$platform" != "kind" || "$#" -lt 2 ]]; then
        usage
        return 2
    fi
    shift

    export KUBECTL_CONTEXT="kind-rti-test"
    require_runtime_prerequisites
    mkdir -p "$RTI_TEST_RESULTS_DIR" "$RTI_TEST_RENDER_DIR"
    runtime_kubectl create namespace "$RTI_TEST_NAMESPACE"
    namespace_created=true
    runtime_kubectl create configmap rti-license --from-file="rti_license.dat=$RTI_LICENSE_FILE" \
        -n "$RTI_TEST_NAMESPACE"

    for case_name in "$@"; do
        if ! run_case "$case_name"; then
            failed=1
            log_error "$case_name failed"
        else
            log_info "$case_name passed"
        fi

        collect_diagnostics "$case_name"
        if ! delete_case_resources "$case_name"; then
            failed=1
            log_error "Failed to delete resources for $case_name"
        fi
    done

    return "$failed"
}

main "$@"
