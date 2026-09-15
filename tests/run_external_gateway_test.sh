#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/lib/runtime_test_helpers.sh"

MODE="${1:-}"
export RTI_TEST_NAMESPACE="rti-test-${MODE}-${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-0}"
export RTI_TEST_RESULTS_DIR="${RTI_TEST_RESULTS_DIR:-$REPO_ROOT/tests/results/$RTI_TEST_NAMESPACE}"
export RTI_TEST_RENDER_DIR="${RTI_TEST_RENDER_DIR:-$RTI_TEST_RESULTS_DIR/rendered}"

readonly WORKLOAD_TIMEOUT="300s"
readonly LOAD_BALANCER_TIMEOUT_SECONDS=900
readonly PUBLISHER_CONTAINER_NAME="rti-dds-ping-${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-0}"
namespace_created=false
publisher_pid=""
publisher_log=""

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_error() {
    printf '[ERROR] %s\n' "$*" >&2
}

usage() {
    cat >&2 <<'USAGE'
Usage: ./tests/run_external_gateway_test.sh MODE

MODE must be one of:
  nodeport
  loadbalancer
USAGE
}

cleanup() {
    local exit_status=$?
    local cleanup_status=0

    if ! stop_and_reap_external_publisher; then
        cleanup_status=1
    fi
    if [[ -n "${RTI_TEST_RESULTS_DIR:-}" && -n "${RTI_TEST_NAMESPACE:-}" ]]; then
        collect_diagnostics "$MODE" || true
    fi
    if [[ "$namespace_created" == true ]]; then
        if ! runtime_kubectl delete namespace "$RTI_TEST_NAMESPACE" --ignore-not-found=true --timeout=60s; then
            log_error "Failed to delete test namespace: $RTI_TEST_NAMESPACE"
            cleanup_status=1
        fi
    fi
    if [[ "$exit_status" -ne 0 ]]; then
        exit "$exit_status"
    fi
    exit "$cleanup_status"
}
trap cleanup EXIT

configure_mode() {
    case "$MODE" in
        nodeport)
            example_dir="$REPO_ROOT/external_to_pod_gw"
            external_address="127.0.0.1"
            external_port="30395"
            service_manifest="rtiroutingservice_nodeport.yaml"
            routing_workload="statefulset/rs-rwt"
            ;;
        loadbalancer)
            example_dir="$REPO_ROOT/external_to_pod_lb_gw"
            external_address=""
            external_port="7400"
            service_manifest="rtiroutingservice_loadbalancer.yaml"
            routing_workload="deployment/rti-routingservice"
            ;;
        *)
            usage
            return 2
            ;;
    esac
}

require_gateway_prerequisites() {
    require_runtime_prerequisites || return 1
    if ! command -v docker >/dev/null 2>&1; then
        log_error "docker is required"
        return 1
    fi
}

render_routing_service_config() {
    local render_dir="$RTI_TEST_RENDER_DIR/$MODE"
    local source_xml="$example_dir/USER_ROUTING_SERVICE.xml"
    local rendered_xml="$render_dir/USER_ROUTING_SERVICE.xml"

    if [[ ! -f "$source_xml" ]]; then
        log_error "Routing Service XML not found: $source_xml"
        return 1
    fi
    if ! cp "$source_xml" "$rendered_xml"; then
        log_error "Failed to render Routing Service XML: $source_xml"
        return 1
    fi
}

set_routing_service_public_address() {
    local routing_service_manifest="$1"
    local updated_manifest

    updated_manifest=$(mktemp "$routing_service_manifest.tmp.XXXXXX") || return 1
    if ! runtime_kubectl set env --local -f "$routing_service_manifest" -o yaml \
        "PUBLIC_IP=$external_address" > "$updated_manifest"; then
        log_error "Failed to set Routing Service public address"
        rm -f "$updated_manifest"
        return 1
    fi
    if ! mv "$updated_manifest" "$routing_service_manifest"; then
        log_error "Failed to render Routing Service manifest"
        rm -f "$updated_manifest"
        return 1
    fi
}

render_gateway_manifests() {
    local render_dir="$RTI_TEST_RENDER_DIR/$MODE"

    mkdir -p "$render_dir"
    render_manifest \
        "$example_dir/rticlouddiscoveryservice.yaml" \
        "$render_dir/rticlouddiscoveryservice.yaml"
    if [[ "$MODE" == "nodeport" ]]; then
        render_manifest \
            "$example_dir/$service_manifest" \
            "$render_dir/$service_manifest" \
            "$external_port"
    else
        render_manifest \
            "$example_dir/$service_manifest" \
            "$render_dir/$service_manifest"
    fi
    render_manifest \
        "$example_dir/rtiddsping_cds_sub.yaml" \
        "$render_dir/rtiddsping_cds_sub.yaml"
    render_routing_service_config
}

render_endpoint_dependent_manifests() {
    local render_dir="$RTI_TEST_RENDER_DIR/$MODE"
    local routing_service_manifest="$render_dir/rtiroutingservice.yaml"

    if [[ -z "$external_address" ]]; then
        log_error "External address is required after endpoint discovery"
        return 1
    fi
    render_manifest \
        "$example_dir/rtiroutingservice.yaml" \
        "$routing_service_manifest"
    set_routing_service_public_address "$routing_service_manifest"
    render_external_participant \
        "$example_dir/rwt_participant.xml" \
        "$render_dir/rwt_participant.xml" \
        "$external_address" \
        "$external_port"
}

apply_gateway_resources() {
    local render_dir="$RTI_TEST_RENDER_DIR/$MODE"

    runtime_kubectl apply -f "$render_dir/rticlouddiscoveryservice.yaml"
    runtime_kubectl rollout status deployment/rti-clouddiscoveryservice \
        -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"

    runtime_kubectl create configmap routingservice-rwt \
        --from-file="USER_ROUTING_SERVICE.xml=$render_dir/USER_ROUTING_SERVICE.xml" \
        -n "$RTI_TEST_NAMESPACE"
    runtime_kubectl apply -f "$render_dir/rtiroutingservice.yaml"
    runtime_kubectl rollout status "$routing_workload" \
        -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"

    runtime_kubectl apply -f "$render_dir/$service_manifest"
    runtime_kubectl apply -f "$render_dir/rtiddsping_cds_sub.yaml"
    runtime_kubectl rollout status deployment/rtiddsping-sub \
        -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"
}

apply_load_balancer_service() {
    runtime_kubectl apply -f "$RTI_TEST_RENDER_DIR/$MODE/$service_manifest"
}

wait_for_load_balancer() {
    local deadline=$(( $(date +%s) + LOAD_BALANCER_TIMEOUT_SECONDS ))
    local hostname

    while [[ "$(date +%s)" -lt "$deadline" ]]; do
        hostname="$(runtime_kubectl get service rti-routingservice -n "$RTI_TEST_NAMESPACE" \
            -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
        if [[ -n "$hostname" ]]; then
            external_address="$hostname"
            log_info "LoadBalancer hostname is $hostname"
            return 0
        fi
        sleep 10
    done

    log_error "Timed out waiting for the rti-routingservice LoadBalancer hostname"
    return 1
}

start_external_publisher() {
    local rendered_participant_xml="$RTI_TEST_RENDER_DIR/$MODE/rwt_participant.xml"
    local diagnostics_dir="$RTI_TEST_RESULTS_DIR/$MODE"

    mkdir -p "$diagnostics_dir"
    publisher_log="$diagnostics_dir/external-publisher.log"
    docker run --rm --name "$PUBLISHER_CONTAINER_NAME" --network host \
        -v "$rendered_participant_xml:/config/rwt_participant.xml:ro" \
        -v "$RTI_LICENSE_FILE:/opt/rti.com/rti_connext_dds-7.7.0/rti_license.dat:ro" \
        rticom/dds-ping:7.7.0 \
        -qosFile /config/rwt_participant.xml \
        -qosProfile RWT_Demo::RWT_Profile \
        -publisher -domainId 100 > "$publisher_log" 2>&1 &
    publisher_pid=$!

    sleep 1
    if ! kill -0 "$publisher_pid" 2>/dev/null; then
        if wait "$publisher_pid"; then
            log_error "External publisher exited during startup"
        else
            log_error "External publisher failed during startup"
        fi
        publisher_pid=""
        return 1
    fi
}

stop_and_reap_external_publisher() {
    local pid="$publisher_pid"
    local publisher_status=0
    local publisher_exit_status
    local stop_failed=false

    [[ -n "$pid" ]] || return 0
    publisher_pid=""

    if ! jobs -pr | grep -Fxq "$pid"; then
        if wait "$pid"; then
            log_error "External publisher exited before it could be stopped"
        else
            log_error "External publisher exited with a nonzero status before it could be stopped"
        fi
        return 1
    fi

    if ! docker stop "$PUBLISHER_CONTAINER_NAME" >> "$publisher_log" 2>&1; then
        log_error "Failed to stop external publisher container: $PUBLISHER_CONTAINER_NAME"
        publisher_status=1
        stop_failed=true
        if ! docker kill "$PUBLISHER_CONTAINER_NAME" >> "$publisher_log" 2>&1; then
            log_error "Failed to force-stop external publisher container: $PUBLISHER_CONTAINER_NAME"
            publisher_status=1
        fi
    fi

    if [[ "$stop_failed" == true ]] && jobs -pr | grep -Fxq "$pid"; then
        if ! kill -TERM "$pid" 2>/dev/null && jobs -pr | grep -Fxq "$pid"; then
            log_error "Failed to terminate external publisher process: $pid"
            publisher_status=1
        fi
        sleep 1
        if jobs -pr | grep -Fxq "$pid"; then
            if ! kill -KILL "$pid" 2>/dev/null; then
                log_error "Failed to force-terminate external publisher process: $pid"
                publisher_status=1
            fi
        fi
    fi

    if wait "$pid"; then
        :
    else
        publisher_exit_status=$?
        case "$publisher_exit_status" in
            137|143)
                ;;
            *)
                log_error "External publisher exited with a nonzero status while stopping"
                publisher_status=1
                ;;
        esac
    fi

    return "$publisher_status"
}

require_subscriber_data_flow() {
    local deadline=$(( $(date +%s) + 60 ))
    local subscriber_pod

    while [[ "$(date +%s)" -lt "$deadline" ]]; do
        subscriber_pod="$(runtime_kubectl get pods -n "$RTI_TEST_NAMESPACE" -l app=rtiddsping-sub \
            -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        if [[ -n "$subscriber_pod" ]]; then
            if require_log_match "$subscriber_pod" "rtiddsping-sub" \
                '(Received sample|samples received|Samples received|Latency:|issue received)' \
                "$(( deadline - $(date +%s) ))"; then
                log_info "Verified data flow in $subscriber_pod/rtiddsping-sub"
                return 0
            fi
            return 1
        fi
        sleep 5
    done

    log_error "Subscriber selected by app=rtiddsping-sub did not report received data"
    return 1
}

main() {
    if [[ "$#" -ne 1 ]]; then
        usage
        return 2
    fi

    configure_mode
    if [[ "$MODE" == "nodeport" ]]; then
        export KUBECTL_CONTEXT="kind-rti-test"
    fi
    require_gateway_prerequisites
    mkdir -p "$RTI_TEST_RESULTS_DIR" "$RTI_TEST_RENDER_DIR"
    render_gateway_manifests

    runtime_kubectl create namespace "$RTI_TEST_NAMESPACE"
    namespace_created=true
    runtime_kubectl create configmap rti-license --from-file="rti_license.dat=$RTI_LICENSE_FILE" \
        -n "$RTI_TEST_NAMESPACE"

    if [[ "$MODE" == "loadbalancer" ]]; then
        runtime_kubectl apply -f "$RTI_TEST_RENDER_DIR/$MODE/rticlouddiscoveryservice.yaml"
        runtime_kubectl rollout status deployment/rti-clouddiscoveryservice \
            -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"
        apply_load_balancer_service
        wait_for_load_balancer
        render_endpoint_dependent_manifests
        runtime_kubectl create configmap routingservice-rwt \
            --from-file="USER_ROUTING_SERVICE.xml=$RTI_TEST_RENDER_DIR/$MODE/USER_ROUTING_SERVICE.xml" \
            -n "$RTI_TEST_NAMESPACE"
        runtime_kubectl apply -f "$RTI_TEST_RENDER_DIR/$MODE/rtiroutingservice.yaml"
        runtime_kubectl rollout status "$routing_workload" \
            -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"
        runtime_kubectl apply -f "$RTI_TEST_RENDER_DIR/$MODE/rtiddsping_cds_sub.yaml"
        runtime_kubectl rollout status deployment/rtiddsping-sub \
            -n "$RTI_TEST_NAMESPACE" --timeout="$WORKLOAD_TIMEOUT"
    else
        render_endpoint_dependent_manifests
        apply_gateway_resources
    fi
    start_external_publisher
    require_subscriber_data_flow
}

main "$@"
